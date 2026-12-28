import LensSampling
import LensWire

/// Adds the MCP server to the coding agents of this user, and takes it away again.
///
/// Their settings are never written from here. Each agent is asked with its own command, which
/// knows its format, and Cursor gets a link that it confirms with the person.
public struct MCPInstaller: Sendable {
    public enum State: Equatable, Sendable {
        case missing, current
        /// Ours, but from another place of the program.
        case outdated
        /// Another server of the same name.
        case foreign
    }

    public struct Target: Equatable, Sendable {
        public var agent: CodingAgent
        public var state: State
        public var title: String { CodingAgent.title(of: agent.rawValue) }
        /// Cursor has no command for it.
        public var needsLink: Bool { agent == .cursor }
    }

    static let name = "memory-lens"

    let home: String
    public let program: String
    /// Where to look for the programs of the agents.
    let places: [String]

    public init(program: String, home: String? = nil) { self.init(program: program, home: home, places: nil) }

    init(program: String, home: String?, places: [String]?) {
        let home = home ?? getenv("HOME").map { String(cString: $0) } ?? "/"
        (self.program, self.home) = (program, home)
        // An app started from the Dock does not know the PATH of the shell.
        self.places = places ?? (getenv("PATH").map { String(cString: $0).split(separator: ":").map(String.init) } ?? [])
            + [".local/bin", ".claude/local", ".bun/bin", ".npm-global/bin", ".volta/bin"].map { "\(home)/\($0)" } + ["/opt/homebrew/bin", "/usr/local/bin"]
    }

    private var claudeFile: String {
        getenv("CLAUDE_CONFIG_DIR").map { String(cString: $0) }.flatMap { $0.hasPrefix(home + "/") ? $0 + "/.claude.json" : nil } ?? home + "/.claude.json"
    }

    /// The agents of this user that can be asked.
    public func targets() -> [Target] {
        let files: [(CodingAgent, sign: String, settings: String)] = [
            (.claude, claudeFile, claudeFile), (.codex, home + "/.codex", home + "/.codex/config.toml"),
            (.gemini, home + "/.gemini/settings.json", home + "/.gemini/settings.json"), (.cursor, home + "/.cursor", home + "/.cursor/mcp.json"),
        ]
        return files.filter { access($0.sign, F_OK) == 0 }.map { agent, _, settings in
            let bytes = ((try? LeaseFiles.read(settings, limit: 64 << 20)) ?? nil) ?? []
            return Target(agent: agent, state: state(agent == .codex ? Self.server(inTOML: bytes) : Self.server(inJSON: bytes)))
        }
    }

    /// Adds the server where it is missing or outdated. Cursor needs `link` instead.
    public func install() throws -> [Target] {
        try each([.missing, .outdated]) { target in
            if target.state == .outdated { try ask(target.agent, removal(target.agent)) }
            try ask(target.agent, addition(target.agent))
        }
    }

    /// Removes our server. In Cursor only the person can.
    public func remove() throws -> [Target] {
        try each([.current, .outdated]) { try ask($0.agent, removal($0.agent)) }
    }

    /// One agent that cannot be asked does not keep the others from it.
    private func each(_ states: [State], _ change: (Target) throws -> Void) throws -> [Target] {
        var problems: [String] = []
        for target in targets() where !target.needsLink && states.contains(target.state) {
            do { try change(target) } catch { problems.append("\(error)") }
        }
        guard problems.isEmpty else { throw WorkError(problems.joined(separator: "\n")) }
        return targets()
    }

    /// Opens Cursor, which shows the server and asks whether to add it.
    public var link: String {
        let config = Base64URL.encode(Array(entry.encoded.utf8)), padding = String(repeating: "%3D", count: (4 - config.utf8.count % 4) % 4)
        return "cursor://anysphere.cursor-deeplink/mcp/install?name=\(Self.name)&config=" + config.map { $0 == "-" ? "%2B" : $0 == "_" ? "%2F" : String($0) }.joined() + padding
    }

    /// For the settings of any other agent.
    public var settings: String { JSONText.object([("mcpServers", .object([(Self.name, entry)]))]).encoded }
    private var entry: JSONText { .object([("command", .text(program)), ("args", .list([.text("mcp")]))]) }

    // MARK: Asking

    private func addition(_ agent: CodingAgent) -> [String] {
        switch agent {
        case .claude: ["mcp", "add", "--scope", "user", Self.name, "--", program, "mcp"]
        case .gemini: ["mcp", "add", "--scope", "user", Self.name, program, "mcp"]
        default: ["mcp", "add", Self.name, "--", program, "mcp"]
        }
    }

    private func removal(_ agent: CodingAgent) -> [String] { ["mcp", "remove"] + (agent == .codex ? [] : ["--scope", "user"]) + [Self.name] }

    private func ask(_ agent: CodingAgent, _ arguments: [String]) throws {
        let command = agent == .claude ? "claude" : agent == .gemini ? "gemini" : agent.rawValue
        guard let path = places.map({ (place: String) -> String in "\(place)/\(command)" }).first(where: { (path: String) in access(path, X_OK) == 0 }) else {
            throw WorkError("Cannot find the command of \(CodingAgent.title(of: agent.rawValue)). Run it in a terminal: \(command) \(arguments.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " "))")
        }
        // Agents installed with npm look for node.
        let environment = Programs.environment().filter { !$0.hasPrefix("PATH=") && !$0.hasPrefix("HOME=") } + ["PATH=" + (places + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":"), "HOME=" + home]
        let (status, output) = Programs.run(path, arguments, environment: environment, timeout: 30)
        guard status == 0 else { throw WorkError("\(CodingAgent.title(of: agent.rawValue)) did not accept it: \(output.isEmpty ? "exit status \(status)" : output.singleLine(limit: 300))") }
    }

    // MARK: Reading the settings

    struct Server: Equatable { var command: String?, arguments: [String]? }

    private func state(_ server: Server?) -> State {
        guard let server else { return .missing }
        guard server.arguments == ["mcp"], let command = server.command else { return .foreign }
        return command == program ? .current : ["tyto", "tyto-agent", "memory-lens", "memory-lens-agent"].contains(command.split(separator: "/").last ?? "") ? .outdated : .foreign
    }

    static func server(inJSON bytes: [UInt8]) -> Server? {
        guard let entry = JSONText(parsing: bytes)?["mcpServers"]?[name] else { return nil }
        return Server(command: entry["command"]?.string, arguments: entry["args"]?.items?.compactMap(\.string))
    }

    /// Reads the two lines Codex writes. Anything unusual counts as somebody else's.
    static func server(inTOML bytes: [UInt8]) -> Server? {
        var found: Server?, isInside = false
        for line in bytes.split(separator: 10) {
            let line = String(decoding: line, as: UTF8.self).filter { $0 != "\r" }, text = line.drop { $0 == " " || $0 == "\t" }
            if text.hasPrefix("[") {
                let title = text.prefix { $0 != "#" }.filter { !" \t\"'".contains($0) }
                isInside = title == "[mcp_servers.\(name)]"
                if isInside { found = Server() }
            } else if isInside, let mark = text.firstIndex(of: "=") {
                let key = text[..<mark].filter { $0 != " " && $0 != "\t" }, value = JSONText(parsing: Array(text[text.index(after: mark)...].utf8))
                if key == "command" { found?.command = value?.string }
                if key == "args" { found?.arguments = value?.items?.compactMap(\.string) }
            }
        }
        return found
    }
}

/// `mcp`: the server itself, or adding it to the agents on this computer.
enum MCPCommand {
    static let usage = """
    mcp             Answer a coding agent over standard input and output (Model Context Protocol).
                    Agents start this by themselves
    mcp status      Which coding agents were found, and whether they have the server
    mcp install     Add it with the command of each agent. For Cursor, print a link to open
    mcp remove      Take it away again
    mcp settings    Print the entry for the settings of any other agent

      -j, --json    status, install, remove: one JSON object
    """

    static func run(_ arguments: ArraySlice<String>, isApp: Bool, version: String) throws -> Int32 {
        let isJSON = arguments.contains("--json") || arguments.contains("-j"), words = arguments.filter { $0 != "--json" && $0 != "-j" }
        guard let program = SkillCommand.programPath() else { throw WorkError("Cannot find this program's own file") }
        let installer = MCPInstaller(program: program)
        var targets: [MCPInstaller.Target] = []
        switch words.first {
        case nil:
            guard isatty(0) == 0 else {
                print(usage)
                return WorkExit.usage
            }
            var server = MCPServer(tools: MCPTool.all(isApp: isApp), program: program)
            server.version = version
            return server.serve()
        case "status": targets = installer.targets()
        case "install": targets = try installer.install()
        case "remove": targets = try installer.remove()
        case "settings":
            print(installer.settings)
            return WorkExit.success
        case "-h", "--help":
            print(usage)
            return WorkExit.success
        default: throw UsageProblem("unknown mcp command \(words.first ?? "")")
        }
        func word(_ state: MCPInstaller.State) -> String {
            switch state { case .missing: "missing"; case .current: "current"; case .outdated: "outdated"; case .foreign: "foreign" }
        }
        let link = words.first == "install" && targets.contains { $0.needsLink && ($0.state == .missing || $0.state == .outdated) } ? installer.link : nil
        if isJSON {
            print(JSONText.object([
                ("targets", .list(targets.map { .object([("agent", .text($0.title)), ("state", .text(word($0.state)))]) })), ("cursorLink", .optional(link)),
            ]).encoded)
            return WorkExit.success
        }
        if targets.isEmpty { print("No coding agents were found in \(installer.home)") }
        for target in targets { print("\(target.title): \(word(target.state))\(target.state == .foreign ? " (another server of this name, left alone)" : "")") }
        if let link { print("Open this link to add it to Cursor:\n\(link)") }
        return WorkExit.success
    }
}
