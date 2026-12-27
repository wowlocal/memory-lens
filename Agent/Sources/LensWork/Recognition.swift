import LensSampling
import LensWire

extension CodingAgent {
    /// Tells a coding agent by the way it was started. Many are scripts run by Node or Python, and
    /// Claude Code is a file named after its version. A program an agent runs under another name,
    /// as Claude Code does with its own copy of `ugrep`, is a tool and not an agent.
    static func recognize(name: String, facts: ProcessFacts) -> CodingAgent? {
        guard let command = facts.arguments.first, !command.isEmpty else { return byName[name] }
        let base = last(command)
        if let agent = byName[base] { return agent }
        if command.includes("/claude/versions/"), base.first?.isNumber == true { return .claude }
        guard ["node", "bun", "deno"].contains(base) || base.lowercased().hasPrefix("python") else { return nil }
        // The script comes first, apart from options of the interpreter.
        guard let script = facts.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
        if let agent = byName[last(script)] { return agent }
        return packages.first { script.includes($0.0) }?.1
    }

    /// For a process whose command line is hidden.
    static func recognize(name: String) -> CodingAgent? { byName[name] }

    private static let byName: [String: CodingAgent] = [
        "claude": .claude, "codex": .codex, "gemini": .gemini, "cursor-agent": .cursor, "opencode": .openCode, ".opencode": .openCode,
        "copilot": .copilot, "droid": .droid, "aider": .aider,
    ]
    private static let packages: [(String, CodingAgent)] = [
        ("/@anthropic-ai/claude-code/", .claude), ("/@openai/codex/", .codex), ("/@google/gemini-cli/", .gemini), ("/cursor-agent/", .cursor),
        ("/opencode-ai/", .openCode), ("/@github/copilot/", .copilot),
    ]

    private static func last(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// What the environment of a process says about the agent that started it, or started something
/// above it. It stays when a program leaves the process tree of the agent.
struct Origin: Hashable {
    var kind: String
    var pid: Int32?
    /// Sessions are told apart by it. It never leaves this process.
    var session: String?

    init?(_ marks: [String: String]) {
        let pid = marks["CLAUDE_PID"].flatMap { Int32($0) }
        // `claude-code_2-1-358_agent`, or simply a name.
        let named = marks["AI_AGENT"].flatMap { $0.split { $0 == "_" || $0 == "/" || $0 == "@" }.first.map(String.init) }
        // The inner agent wins: Codex started by Claude Code inherits both marks.
        if let thread = marks["CODEX_THREAD_ID"] {
            (kind, self.pid, session) = (CodingAgent.codex.rawValue, nil, thread)
        } else if marks["CLAUDECODE"] != nil || pid != nil {
            (kind, self.pid, session) = (CodingAgent.claude.rawValue, pid, marks["CLAUDE_CODE_SESSION_ID"])
        } else if let named, !named.isEmpty {
            (kind, self.pid, session) = (named == "claude" ? CodingAgent.claude.rawValue : named, nil, nil)
        } else if marks["GEMINI_CLI"] != nil {
            (kind, self.pid, session) = (CodingAgent.gemini.rawValue, nil, nil)
        } else {
            return nil
        }
    }
}

extension Claimant {
    /// The one behind this process: the coding agent it runs under, or else the shell, script or
    /// program that started it.
    public static func current() -> Claimant? {
        let chain = Array(Processes.chain(from: getppid()))
        let inherited = getenv("MEMORY_LENS_LEASE").map { Set(String(cString: $0).split(separator: ",").compactMap { UInt64($0) }) } ?? []
        var buffer = [CChar](repeating: 0, count: 4097)
        let folder = getcwd(&buffer, 4096) == nil ? "" : string(buffer)
        for (index, entry) in chain.enumerated() {
            guard let agent = CodingAgent.recognize(name: entry.name, facts: Processes.facts(entry.key.pid)) else { continue }
            // Codex installed with npm is a program under a script of the same name.
            var top = entry
            for parent in chain[(index + 1)...] {
                guard CodingAgent.recognize(name: parent.name, facts: Processes.facts(parent.key.pid)) == agent,
                      Processes.folder(parent.key.pid) == Processes.folder(top.key.pid) else { break }
                top = parent
            }
            return Claimant(owner: top.key, agent: top.key, agentKind: agent.rawValue, folder: folder, inherited: inherited)
        }
        // A command that left the process tree of the agent, for example inside tmux.
        var marks: [String: String] = [:]
        for name in ProcessFacts.variables { if let value = getenv(name) { marks[name] = String(cString: value).singleLine() } }
        let origin = Origin(marks)
        if let pid = origin?.pid, let entry = Processes.entry(pid), CodingAgent.recognize(name: entry.name, facts: Processes.facts(pid)) != nil {
            return Claimant(owner: entry.key, agent: entry.key, agentKind: origin!.kind, folder: folder, inherited: inherited)
        }
        // `sh -c` around one command of an unknown agent ends with it, so the lease goes to what is above.
        // Without anything above, as in a container, only the time ends it.
        let owner = chain.first { !isOneCommand(Processes.facts($0.key.pid)) }?.key ?? chain.first?.key ?? Processes.key(getppid())
        return owner.map { Claimant(owner: $0, agentKind: origin?.kind ?? "", folder: folder, inherited: inherited) }
    }

    private static func isOneCommand(_ facts: ProcessFacts) -> Bool {
        guard let shell = facts.arguments.first?.split(separator: "/").last, ["sh", "bash", "zsh", "dash", "fish", "-zsh", "-bash"].contains(shell) else { return false }
        return facts.arguments.dropFirst().prefix(3).contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c") }
    }
}
