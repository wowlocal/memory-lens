import LensSampling
import LensWire

/// Puts the skill where the coding agents of this user look for skills, and takes it away again.
///
/// It writes one file in a folder of its own and touches nothing else: no settings of an agent
/// are changed. A file somebody else put there, or changed by hand, is left alone.
public struct SkillInstaller: Sendable {
    public enum State: Equatable, Sendable {
        case missing, current
        /// Ours, from another version of Memory Lens or another place of the program.
        case outdated
        /// Not written by us, or changed since.
        case foreign
    }

    public struct Target: Equatable, Sendable {
        /// Agents that read this folder.
        public var agents: [String]
        public var file: String
        public var state: State
    }

    private static let marker = "\n<!-- Installed by Memory Lens. `memory-lens skill remove` deletes it. "

    let home: String
    public let program: String

    /// `program` is what the skill tells agents to run.
    public init(program: String, home: String? = nil) {
        self.program = program
        self.home = home ?? getenv("HOME").map { String(cString: $0) } ?? "/"
    }

    /// Claude Code has a folder of its own. The others share one.
    private var folders: [(agents: [String], path: String)] {
        func exists(_ path: String) -> Bool { access(home + "/" + path, F_OK) == 0 }
        let claude = getenv("CLAUDE_CONFIG_DIR").map { String(cString: $0) }.flatMap { $0.hasPrefix(home + "/") ? $0 : nil } ?? home + "/.claude"
        let shared: [(CodingAgent, String)] = [(.codex, ".codex"), (.gemini, ".gemini/settings.json"), (.cursor, ".cursor"), (.openCode, ".config/opencode"), (.copilot, ".copilot")]
        return [(access(claude, F_OK) == 0 ? [CodingAgent.claude.rawValue] : [], claude + "/skills"),
                (shared.filter { exists($0.1) }.map(\.0.rawValue), home + "/.agents/skills")]
    }

    /// One target for each folder that an agent on this computer reads, and any that still has our file.
    public func targets() -> [Target] {
        folders.compactMap { agents, path in
            let file = "\(path)/\(SkillText.name)/SKILL.md", state = state(of: file)
            return agents.isEmpty && (state == .missing || state == .foreign) ? nil : Target(agents: agents.map(CodingAgent.title), file: file, state: state)
        }
    }

    /// Writes what is missing or outdated. Doing it again changes nothing.
    public func install() throws -> [Target] {
        for target in targets() where target.state == .missing || target.state == .outdated {
            let folder = String(target.file.dropLast("/SKILL.md".count)), old = written(target.file)?.folders ?? 0
            let folders = max(old, try Self.makeFolder(folder))
            try LeaseFiles.replace(target.file, with: Array((body + Self.marker + Self.digest(body) + " \(folders) -->\n").utf8), mode: 0o644)
        }
        return targets()
    }

    /// Deletes our files, and the folders that were made for them if nothing else is in them.
    public func remove() throws -> [Target] {
        let targets = targets().filter { $0.state == .current || $0.state == .outdated }
        for target in targets {
            let folders = written(target.file)?.folders ?? 1
            guard unlink(target.file) == 0 else { throw WorkError.system("Cannot delete \(target.file)") }
            var parts = target.file.split(separator: "/").dropLast()
            for _ in 0..<min(folders, 3) {
                guard rmdir("/" + parts.joined(separator: "/")) == 0 else { break }
                parts = parts.dropLast()
            }
        }
        return targets
    }

    /// The skill with the place of the program. A mark after it tells our file from others: a sum of
    /// the text, and how many folders were made for it.
    private var body: String {
        let command = program.contains { " '\"$`\\".contains($0) } ? "'" + program.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''") + "'" : program
        var text = SkillText.source
        // The front matter has to stay first.
        if let end = text.range(ofFirst: "\n---\n") { text.insert(contentsOf: "\nOn this computer `memory-lens` below stands for `\(command)`.\n", at: end) }
        return text
    }

    private func state(of file: String) -> State {
        var info = stat()
        guard lstat(file, &info) == 0 else {
            // A link somebody made for the whole folder counts as theirs, even when it leads nowhere.
            let folder = String(file.dropLast("/SKILL.md".count))
            return lstat(folder, &info) == 0 && info.st_mode & S_IFMT != S_IFDIR ? .foreign : .missing
        }
        guard info.st_mode & S_IFMT == S_IFREG, let bytes = try? LeaseFiles.read(file) else { return .foreign }
        let folder = String(file.dropLast("/SKILL.md".count))
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .foreign }
        guard let written = Self.parse(bytes) else { return .foreign }
        return written.body == body ? .current : .outdated
    }

    private func written(_ file: String) -> (body: String, folders: Int)? { (try? LeaseFiles.read(file)).flatMap { $0 }.flatMap(Self.parse) }

    /// Nil for a file that is not ours or was changed.
    private static func parse(_ bytes: [UInt8]) -> (body: String, folders: Int)? {
        let text = String(decoding: bytes, as: UTF8.self)
        guard let end = text.range(ofFirst: marker) else { return nil }
        let body = String(text[..<text.utf8.index(end, offsetBy: -marker.utf8.count)]), tail = text[end...].split(separator: " ", omittingEmptySubsequences: false)
        guard tail.count == 3, tail[0] == digest(body), let folders = Int(tail[1]), folders >= 0, tail[2] == "-->\n" else { return nil }
        return (body, folders)
    }

    /// FNV-1a. It only has to notice a change made by hand.
    private static func digest(_ text: String) -> String {
        String(text.utf8.reduce(0xCBF2_9CE4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }, radix: 16)
    }

    /// Says how many folders were missing.
    private static func makeFolder(_ path: String) throws -> Int {
        var built = "", made = 0
        for part in path.split(separator: "/") {
            built += "/" + part
            if access(built, F_OK) == 0 { continue }
            guard mkdir(built, 0o755) == 0 else { throw WorkError.system("Cannot create \(built)") }
            made += 1
        }
        return made
    }
}

/// `skill`: installs the skill for the agents on this computer.
enum SkillCommand {
    static let usage = """
    skill status    Which coding agents were found, and whether they have the skill
    skill install   Give it to them: one file in a folder of its own, no settings are changed
    skill remove    Take it away again

      --dry-run     install, remove: only say what would be done
      -j, --json    One JSON object
    """

    static func run(_ arguments: ArraySlice<String>) throws -> Int32 {
        let isJSON = arguments.contains("--json") || arguments.contains("-j"), isDry = arguments.contains("--dry-run")
        let words = arguments.filter { !["--json", "-j", "--dry-run"].contains($0) }
        guard let action = words.first, words.count == 1 else {
            print(usage)
            return arguments.isEmpty || words.contains("--help") ? WorkExit.success : WorkExit.usage
        }
        guard let program = programPath() else { throw WorkError("Cannot find this program's own file") }
        let installer = SkillInstaller(program: program), before = installer.targets()
        var changed: [String] = [], after = before
        switch action {
        case "status": break
        case "install":
            changed = before.filter { $0.state == .missing || $0.state == .outdated }.map(\.file)
            if !isDry { after = try installer.install() }
        case "remove":
            changed = before.filter { $0.state == .current || $0.state == .outdated }.map(\.file)
            if !isDry {
                _ = try installer.remove()
                after = installer.targets()
            }
        case "-h", "--help":
            print(usage)
            return WorkExit.success
        default: throw UsageProblem("unknown skill command \(action)")
        }
        func word(_ state: SkillInstaller.State) -> String {
            switch state { case .missing: "missing"; case .current: "current"; case .outdated: "outdated"; case .foreign: "foreign" }
        }
        if isJSON {
            print(JSONText.object([
                ("targets", .list(after.map { .object([("agents", .list($0.agents.map { .text($0) })), ("file", .text($0.file)), ("state", .text(word($0.state)))]) })),
                ("changed", .list(changed.map { .text($0) })), ("isDryRun", .flag(isDry)),
            ]).encoded)
            return WorkExit.success
        }
        if after.isEmpty, before.isEmpty { print("No coding agents were found in \(installer.home)") }
        for file in changed { print("\(isDry ? "would " : "")\(action == "install" ? (isDry ? "write" : "wrote") : (isDry ? "delete" : "deleted")) \(file)") }
        for target in after {
            let note = target.state == .foreign ? " (not written by Memory Lens or changed by hand, left alone)" : ""
            print("\(target.agents.isEmpty ? "no agent" : target.agents.joined(separator: ", ")): \(word(target.state))\(note)")
        }
        return WorkExit.success
    }

    static func programPath() -> String? {
        #if canImport(Darwin)
        return KernelProcesses.executablePath(for: getpid())
        #else
        return realpath("/proc/self/exe", nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        #endif
    }
}
