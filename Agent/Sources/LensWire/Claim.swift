/// The programs that write code on a person's behalf. In this project "agent" alone means
/// `memory-lens-agent`, so what these programs do on a computer is called their work.
public enum CodingAgent: String, CaseIterable, Sendable {
    case claude = "claude-code", codex, gemini = "gemini-cli", cursor = "cursor-agent", openCode = "opencode", copilot, droid, aider

    /// A name for people. An agent this version does not know keeps its own.
    public static func title(of id: String) -> String {
        switch CodingAgent(rawValue: id) {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini CLI"
        case .cursor: "Cursor"
        case .openCode: "OpenCode"
        case .copilot: "Copilot"
        case .droid: "Droid"
        case .aider: "Aider"
        case nil: id
        }
    }
}

/// What a lease is about: `simulator:UDID`, `port:3000`, `build`. Any name works, and names that
/// differ only in case are the same. A known kind is joined with what is measured about it.
public struct ResourceName: Hashable, Sendable {
    public enum Kind: String, Sendable { case simulator, emulator, device, port, build, desktop }

    public static let maximumLength = 200
    /// As it was typed.
    public let text: String
    public let key: String

    /// Nil when the name could confuse a reader, a terminal or a shell.
    public init?(_ text: String) {
        func isPlain(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
        guard let first = text.utf8.first, isPlain(first), text.utf8.count <= Self.maximumLength,
              text.utf8.allSatisfy({ isPlain($0) || "._:/@+-".utf8.contains($0) }) else { return nil }
        self.text = text
        key = text.lowercased()
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }

    private var parts: [Substring] { text.split(separator: ":", maxSplits: 1) }
    public var kind: Kind? { parts.first.flatMap { Kind(rawValue: $0.lowercased()) } }
    /// What comes after the kind.
    public var detail: String? { parts.count > 1 ? String(parts[1]) : nil }
    public var port: UInt16? { kind == .port ? detail.flatMap { UInt16($0) } : nil }
}

/// One process, told from a later one with the same number by the time it started.
public struct ProcessKey: Hashable, Sendable {
    public var pid: Int32
    /// In the units of the system it comes from. Only good for comparing.
    public var started: UInt64

    public init(pid: Int32, started: UInt64) {
        self.pid = pid
        self.started = started
    }
}

/// A lease, a place in the queue for one, or just the name of a task.
public struct Claim: Equatable, Sendable {
    public enum State: UInt8, Sendable {
        case held = 0, waiting = 1
        /// Taken away by force. It is kept until its owner has read about it.
        case revoked = 2
    }

    public var id: UInt64
    public var state = State.held
    /// Empty when an agent only says what it is working on.
    public var resources: [ResourceName]
    /// Why the agent needs it.
    public var task: String
    /// How many may hold the resources at once, as this holder sees it.
    public var limit: UInt64
    /// The claim is void as soon as this process is gone.
    public var owner: ProcessKey
    /// The owner is the command that needs the resource, not the agent that asked.
    public var isCommand: Bool
    /// The coding agent behind it, if one was found.
    public var agent: ProcessKey?
    /// `CodingAgent` or the name an unknown agent gave itself. Empty for a person or a script.
    public var agentKind: String
    public var folder: String
    /// Unix seconds.
    public var since: UInt64
    public var expiresAt: UInt64
    /// Who took it away.
    public var revokedBy: String
    /// What the agent says belongs to this task: processes, with everything they start, and folders.
    public var processes: [ProcessKey] = []
    public var folders: [String] = []
    /// What the folders took on the disk when they were marked. Zero when that is unknown.
    public var folderBytes: UInt64 = 0
    /// Unix seconds.
    public var measuredAt: UInt64 = 0

    /// A task named after the request of the person, not by the agent.
    public var isSuggested = false

    /// It marks work and takes nothing.
    public var isMark: Bool { resources.isEmpty && !(processes.isEmpty && folders.isEmpty) }

    public init(id: UInt64, state: State = .held, resources: [ResourceName], task: String, limit: UInt64 = 1, owner: ProcessKey, isCommand: Bool = false,
                agent: ProcessKey? = nil, agentKind: String = "", folder: String = "", since: UInt64, expiresAt: UInt64, revokedBy: String = "") {
        self.id = id
        self.state = state
        self.resources = resources
        self.task = task
        self.limit = limit
        self.owner = owner
        self.isCommand = isCommand
        self.agent = agent
        self.agentKind = agentKind
        self.folder = folder
        self.since = since
        self.expiresAt = expiresAt
        self.revokedBy = revokedBy
    }

    /// Anybody may hold it together with others.
    public static let shared = UInt64(UInt32.max)

    /// Every claim carries its length, so a reader can pass over fields it does not know.
    public func write(to writer: inout WireWriter) {
        var record = WireWriter()
        record.varint(id)
        record.byte(state.rawValue)
        record.varint(resources.count)
        resources.forEach { record.string($0.text) }
        record.string(task)
        record.varint(limit)
        record.varint(UInt64(UInt32(bitPattern: owner.pid)))
        record.varint(owner.started)
        record.byte((isCommand ? 1 : 0) | (isSuggested ? 2 : 0))
        record.varint(UInt64(UInt32(bitPattern: agent?.pid ?? 0)))
        record.varint(agent?.started ?? 0)
        record.string(agentKind)
        record.string(folder)
        record.varint(since)
        record.varint(expiresAt)
        record.string(revokedBy)
        record.varint(processes.count)
        for process in processes {
            record.varint(UInt64(UInt32(bitPattern: process.pid)))
            record.varint(process.started)
        }
        record.varint(folders.count)
        folders.forEach { record.string($0) }
        record.varint(folderBytes)
        record.varint(measuredAt)
        writer.data(record.bytes)
    }

    /// Nil for a claim in a state this version knows nothing about.
    public static func read(from reader: inout WireReader) throws -> Claim? {
        var record = WireReader(try reader.data(limit: 64 * 1024))
        let id = try record.varint(), state = State(rawValue: try record.byte())
        var resources: [ResourceName] = []
        for _ in 0..<(try record.count()) { if let name = ResourceName(try record.string()) { resources.append(name) } }
        let task = try record.string().singleLine(limit: 200), limit = try record.varint()
        func process(_ record: inout WireReader) throws -> ProcessKey {
            ProcessKey(pid: Int32(bitPattern: try record.integer(UInt32.self)), started: try record.varint())
        }
        let owner = try process(&record), flags = try record.byte(), agent = try process(&record)
        let kind = try record.string().singleLine(limit: 64), folder = try record.string(limit: 16_384).singleLine(limit: 4096)
        let since = try record.varint(), expiresAt = try record.varint(), revokedBy = try record.string().singleLine(limit: 300)
        var processes: [ProcessKey] = [], folders: [String] = [], folderBytes: UInt64 = 0, measuredAt: UInt64 = 0
        if record.remaining > 0 {
            for _ in 0..<(try record.count(minimumSize: 2)) { processes.append(try process(&record)) }
            for _ in 0..<(try record.count()) { folders.append(try record.string(limit: 16_384).singleLine(limit: 4096)) }
            (folderBytes, measuredAt) = (try record.varint(), try record.varint())
        }
        guard let state else { return nil }
        var claim = Claim(id: id, state: state, resources: resources, task: task, limit: limit, owner: owner, isCommand: flags & 1 != 0,
                     agent: agent.pid > 0 ? agent : nil, agentKind: kind, folder: folder, since: since, expiresAt: expiresAt, revokedBy: revokedBy)
        (claim.processes, claim.folders, claim.folderBytes, claim.measuredAt) = (processes, folders, folderBytes, measuredAt)
        claim.isSuggested = flags & 2 != 0
        return claim
    }
}
