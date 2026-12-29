import LensSampling
import LensWire

/// Puts a skill where the coding agents of this user look for skills, and takes it away again.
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

    private static let marker = "\n<!-- Installed by Tyto. `tyto skill remove` deletes it. "
    private static let legacyMarker = "\n<!-- Installed by Memory Lens. `memory-lens skill remove` deletes it. "

    let home: String
    public let program: String
    public let skill: Skill

    /// `program` is what the skill tells agents to run.
    public init(program: String, skill: Skill = .leases, home: String? = nil) {
        self.program = program
        self.skill = skill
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
            let file = "\(path)/\(skill.name)/SKILL.md", state = state(of: file)
            return agents.isEmpty && (state == .missing || state == .foreign) ? nil : Target(agents: agents.map(CodingAgent.title), file: file, state: state)
        }
    }

    /// Writes what is missing or outdated. Doing it again changes nothing.
    public func install(onlyUpdating: Bool = false) throws -> [Target] {
        for target in targets() where target.state == .outdated || (!onlyUpdating && target.state == .missing) {
            // An update only replaces a still-present copy with a valid Tyto marker.
            if onlyUpdating, state(of: target.file) != .outdated { continue }
            let folder = String(target.file.dropLast("/SKILL.md".count)), old = written(target.file)?.folders ?? 0
            let folders = max(old, try Self.makeFolder(folder))
            try LeaseFiles.replace(target.file, with: Array((body + Self.marker + Self.digest(body) + " \(folders) -->\n").utf8), mode: 0o644)
        }
        return targets()
    }

    /// Keep a user's opt-in. Never install a new skill, recreate a removed one or
    /// change a hand-edited copy as a side effect of starting the application.
    public static func refreshInstalled(program: String, isApp: Bool) {
        guard let user = getpwuid(geteuid()), geteuid() != 0, let current = getenv("HOME") else { return }
        let home = String(cString: current)
        guard home == String(cString: user.pointee.pw_dir), home != "/",
              isInstalledProgram(program, home: home), access(program, X_OK) == 0 else { return }
        for skill in Skill.all(isApp: isApp) {
            let installer = SkillInstaller(program: preferredProgram(program, home: home), skill: skill)
            _ = try? installer.install(onlyUpdating: true)
        }
    }

    static func preferredProgram(_ program: String, home: String) -> String {
        #if os(macOS)
        // The app and its agent can update the same skill. Keep its command stable.
        let cli = "/Applications/Tyto.app/Contents/Helpers/tyto"
        if isInstalledProgram(program, home: home), access(cli, X_OK) == 0 { return cli }
        #endif
        return program
    }

    static func isInstalledProgram(_ path: String, home: String) -> Bool {
        let paths = [
            "/Applications/Tyto.app/Contents/Helpers/tyto",
            "\(home)/Applications/Tyto.app/Contents/Helpers/tyto",
            "\(home)/.local/bin/memory-lens-agent", "/usr/local/bin/memory-lens-agent",
            "\(home)/.local/libexec/Tyto Agent.app/Contents/MacOS/tyto-agent",
            "/usr/local/libexec/Tyto Agent.app/Contents/MacOS/tyto-agent",
            "/usr/local/libexec/memory-lens-agent",
        ]
        return paths.contains(path)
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
    var body: String {
        let safe = program.hasPrefix("/") && program.utf8.count < 4096 &&
            program.singleLine(limit: 4096) == program && !program.contains("`")
        let plain = program.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || "/-._".utf8.contains(byte)
        }
        let quoted = "'" + program.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''") + "'"
        let command = safe ? (plain ? program : quoted) : (skill == .leases ? "tyto-agent" : "tyto")
        var text = skill.source
        // The front matter has to stay first.
        if let end = text.range(ofFirst: "\n---\n") { text.insert(contentsOf: "\nOn this computer `tyto` below stands for `\(command)`.\n", at: end) }
        return text
    }

    private func state(of file: String) -> State {
        var info = stat()
        guard file.hasPrefix(home + "/") else { return .foreign }
        var parent = home
        for component in file.dropFirst(home.count + 1).split(separator: "/").dropLast() {
            if component == ".." || component == "." { return .foreign }
            parent += "/" + component
            if lstat(parent, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { return .foreign }
            } else if errno != ENOENT { return .foreign }
        }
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
        let marker = text.includes(Self.marker) ? Self.marker : legacyMarker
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

/// `skill`: installs the skills for the agents on this computer.
enum SkillCommand {
    static let usage = """
    skill show [NAME]       Print the bundled Markdown, including the local command path
    skill status            Which coding agents were found, and whether they have the skills
    skill install [NAME]    Give them the skills: one file each in a folder of its own, no settings are changed
    skill remove [NAME]     Take them away again

      --dry-run     install, remove: only say what would be done
      -j, --json    One JSON object

    Names: memory-lens-leases, to take turns over simulators, ports and builds; memory-lens, to look into
    memory and disks (with the Mac app only). Without a name, every one there is.
    """

    static func run(_ arguments: ArraySlice<String>, isApp: Bool) throws -> Int32 {
        let isJSON = arguments.contains("--json") || arguments.contains("-j"), isDry = arguments.contains("--dry-run")
        let words = arguments.filter { !["--json", "-j", "--dry-run"].contains($0) }
        guard let action = words.first, words.count <= 2 else {
            print(usage)
            return arguments.isEmpty || words.contains("--help") ? WorkExit.success : WorkExit.usage
        }
        guard let path = programPath() else { throw WorkError("Cannot find this program's own file") }
        let program = SkillInstaller.preferredProgram(path, home: getenv("HOME").map { String(cString: $0) } ?? "/")
        let skills = Skill.all(isApp: isApp).filter { words.count == 1 || $0.name == words.dropFirst().first }
        guard !skills.isEmpty else { throw UsageProblem("no skill of this name") }
        if action == "show", let skill = skills.first {
            guard !isDry else { throw UsageProblem("--dry-run applies to install and remove") }
            let body = SkillInstaller(program: program, skill: skill).body
            if isJSON { print(JSONText.object([("name", .text(skill.name)), ("text", .text(body))]).encoded) }
            else { print(body, terminator: "") }
            return WorkExit.success
        }
        let installers = skills.map { SkillInstaller(program: program, skill: $0) }, before = installers.flatMap { $0.targets() }
        var changed: [String] = [], after = before
        switch action {
        case "status": break
        case "install":
            changed = before.filter { $0.state == .missing || $0.state == .outdated }.map(\.file)
            if !isDry { after = try installers.flatMap { try $0.install() } }
        case "remove":
            changed = before.filter { $0.state == .current || $0.state == .outdated }.map(\.file)
            if !isDry {
                for installer in installers { _ = try installer.remove() }
                after = installers.flatMap { $0.targets() }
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
        if after.isEmpty, before.isEmpty { print("No coding agents were found in \(installers[0].home)") }
        for file in changed { print("\(isDry ? "would " : "")\(action == "install" ? (isDry ? "write" : "wrote") : (isDry ? "delete" : "deleted")) \(file)") }
        for target in after {
            let note = target.state == .foreign ? " (not written by Tyto or changed by hand, left alone)" : ""
            print("\(target.agents.isEmpty ? "no agent" : target.agents.joined(separator: ", ")): \(target.file.split(separator: "/").dropLast().last ?? "") \(word(target.state))\(note)")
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
