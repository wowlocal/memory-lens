import LensSampling
import LensWire

/// Adds a hook to coding agents that names the task after what the person asked for, so that no
/// agent has to think of it. Processes and builds need no hook: they are found by themselves.
///
/// One entry is added to the settings of an agent, and the same entry is removed again.
public struct HookInstaller: Sendable {
    public enum State: Equatable, Sendable {
        case missing, current
        /// Ours, but from another place of the program.
        case outdated
        /// Codex runs a new hook only after the person allowed it.
        case waiting
    }

    public struct Target: Equatable, Sendable {
        public var agent: CodingAgent
        public var file: String
        public var state: State
        public var title: String { CodingAgent.title(of: agent.rawValue) }
    }

    private static let path = ["hooks", "UserPromptSubmit"]

    let home: String
    public let program: String

    public init(program: String, home: String? = nil) {
        self.program = program
        self.home = home ?? getenv("HOME").map { String(cString: $0) } ?? "/"
    }

    /// Prints nothing, because what a hook prints would be told to the model, and never fails.
    var command: String { "'\(program.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''"))' hook prompt >/dev/null 2>&1 || true" }

    private var entry: String { "{\"hooks\": [{\"type\": \"command\", \"command\": \(JSONText.text(command).encoded), \"timeout\": 5, \"async\": true}]}" }

    private static func isOurs(_ hook: JSONText) -> Bool {
        guard let command = hook["command"]?.string else { return false }
        return (command.includes("memory-lens") || command.includes("tyto")) && command.includes(" hook prompt ")
    }

    public func targets() -> [Target] {
        let claude = getenv("CLAUDE_CONFIG_DIR").map { String(cString: $0) }.flatMap { $0.hasPrefix(home + "/") ? $0 : nil } ?? home + "/.claude"
        return [(CodingAgent.claude, claude, "settings.json"), (.codex, home + "/.codex", "hooks.json")].filter { access($0.1, F_OK) == 0 }.map { agent, folder, name in
            let file = "\(folder)/\(name)", settings = (try? LeaseFiles.read(file)).flatMap { $0 }.flatMap { JSONText(parsing: $0) }
            let hooks = Self.path.reduce(settings) { $0?[$1] }?.items?.flatMap { $0["hooks"]?.items ?? [] }.filter(Self.isOurs) ?? []
            var state: State = hooks.isEmpty ? .missing : hooks.count == 1 && hooks[0]["command"]?.string == command ? .current : .outdated
            if agent == .codex, state == .current {
                let allowed = (try? LeaseFiles.read(folder + "/config.toml")).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self).includes("hooks.json:user_prompt_submit:") }
                if allowed != true { state = .waiting }
            }
            return Target(agent: agent, file: file, state: state)
        }
    }

    public func install() throws -> [Target] {
        try each([.missing, .outdated]) { editor in
            Self.takeOut(&editor)
            return editor.append(entry, to: Self.path)
        }
    }

    public func remove() throws -> [Target] {
        try each([.current, .outdated, .waiting]) { editor in
            Self.takeOut(&editor)
            return true
        }
    }

    private static func takeOut(_ editor: inout JSONEditor) {
        editor.remove(from: path) { group in
            let hooks = group["hooks"]?.items ?? []
            // Never a group in which somebody put another hook next to ours.
            return !hooks.isEmpty && hooks.allSatisfy(isOurs)
        }
    }

    private func each(_ states: [State], _ change: (inout JSONEditor) -> Bool) throws -> [Target] {
        var problems: [String] = []
        for target in targets() where states.contains(target.state) {
            do { try edit(target, change) } catch { problems.append("\(error)") }
        }
        guard problems.isEmpty else { throw WorkError(problems.joined(separator: "\n")) }
        return targets()
    }

    private func edit(_ target: Target, _ change: (inout JSONEditor) -> Bool) throws {
        // The settings may be a link into a folder with all settings of the person.
        let file = realpath(target.file, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? target.file
        let old = try LeaseFiles.read(file) ?? []
        guard var editor = JSONEditor(old), change(&editor), JSONText(parsing: editor.bytes) != nil else {
            throw WorkError("\(target.file) could not be understood and was left as it is. Add this to hooks → UserPromptSubmit by hand: \(entry)")
        }
        guard editor.bytes != old else { return }
        var info = stat()
        let mode = stat(file, &info) == 0 ? info.st_mode & 0o777 : 0o600
        // The agent itself may have written it a moment ago.
        guard try LeaseFiles.read(file) ?? [] == old else { throw WorkError("\(target.file) was changed just now. Try again") }
        try LeaseFiles.replace(file, with: editor.bytes, mode: mode)
    }
}

enum HookCommand {
    static let usage = """
    hook status             Whether Claude Code and Codex name their tasks by themselves
    hook install            Add a hook to them: after every request it tells Tyto the first words, as the
                            name of the task. One entry in ~/.claude/settings.json and ~/.codex/hooks.json, the
                            rest stays as it is. Codex asks once whether to trust it: open /hooks there
    hook remove             Take it away again

      -j, --json    One JSON object

    The words stay in the list of leases on this computer, which only you can read, and are shown in Memory
    Lens. The model sees nothing of it. A task the agent named with `lease task` is kept.
    """

    static func run(_ arguments: ArraySlice<String>) throws -> Int32 {
        let isJSON = arguments.contains("--json") || arguments.contains("-j"), words = arguments.filter { $0 != "--json" && $0 != "-j" }
        if words == ["prompt"] {
            // An agent waits for nothing here and hears of no problem.
            try? prompt()
            return WorkExit.success
        }
        guard words.count == 1, let action = words.first, action != "-h", action != "--help" else {
            print(usage)
            return words.count == 1 || arguments.isEmpty ? WorkExit.success : WorkExit.usage
        }
        guard let program = SkillCommand.programPath() else { throw WorkError("Cannot find this program's own file") }
        let installer = HookInstaller(program: program)
        let targets = switch action {
        case "status": installer.targets()
        case "install": try installer.install()
        case "remove": try installer.remove()
        default: throw UsageProblem("unknown hook command \(action)")
        }
        func word(_ state: HookInstaller.State) -> String {
            switch state { case .missing: "missing"; case .current: "current"; case .outdated: "outdated"; case .waiting: "waiting for you to allow it: open /hooks" }
        }
        if isJSON {
            print(JSONText.object([("hooks", .list(targets.map { .object([("agent", .text($0.agent.rawValue)), ("file", .text($0.file)), ("state", .text($0.state == .waiting ? "waiting" : word($0.state)))]) }))]).encoded)
        } else {
            print(targets.isEmpty ? "Neither Claude Code nor Codex was found" : targets.map { "\($0.title): \(word($0.state))" }.joined(separator: "\n"))
        }
        return WorkExit.success
    }

    private static func prompt() throws {
        var bytes: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while bytes.count < 16 << 20 {
            let count = readBytes(0, &chunk, chunk.count)
            if count <= 0 { break }
            bytes += chunk[..<count]
        }
        guard let input = JSONText(parsing: bytes), let claimant = Claimant.current(), claimant.agent != nil else { return }
        let title = input["session_title"]?.string.flatMap(task)
        guard let task = title ?? input["prompt"]?.string.flatMap(task) else { return }
        try LeaseBook().change { table, now in table.suggest(task, for: claimant, duration: 28_800, now: now, id: LeaseBook.newID()) }
    }

    /// The first words of a request. Nil for commands and for what programs write in the name of
    /// the person. Long words are left out: addresses, paths and, above all, keys.
    static func task(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).lazy.map { $0.drop { $0.isWhitespace || "#*->•".contains($0) } }
        guard let first = text.first(where: { !$0.isWhitespace }), !"</!{".contains(first), let line = lines.first(where: { !$0.isEmpty }) else { return nil }
        var result = ""
        for word in line.split(whereSeparator: \.isWhitespace) {
            let word = word.utf8.count > 48 ? "…" : String(word)
            guard result.count + word.count < 64 else {
                result += "…"
                break
            }
            result += (result.isEmpty ? "" : " ") + word
        }
        result = result.singleLine(limit: 200)
        return result.filter(\.isLetter).count >= 3 ? result : nil
    }
}
