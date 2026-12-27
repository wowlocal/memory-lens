import LensSampling
import LensWire

public struct WorkError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }

    static func system(_ action: String) -> WorkError { WorkError("\(action): \(String(cString: strerror(errno)))") }
}

/// Who asks for a lease.
public struct Claimant: Sendable {
    public var owner: ProcessKey
    public var agent: ProcessKey?
    public var agentKind: String
    public var folder: String
    /// Leases this process already runs under, from `MEMORY_LENS_LEASE`.
    public var inherited: Set<UInt64> = []

    public init(owner: ProcessKey, agent: ProcessKey? = nil, agentKind: String = "", folder: String = "", inherited: Set<UInt64> = []) {
        self.owner = owner
        self.agent = agent
        self.agentKind = agentKind
        self.folder = folder
        self.inherited = inherited
    }

    func owns(_ claim: Claim) -> Bool { agent.map { claim.agent == $0 } ?? (claim.agent == nil && claim.owner == owner) }
}

public struct LeaseRequest: Sendable {
    public var resources: [ResourceName]
    public var task: String
    public var limit: UInt64
    /// Seconds.
    public var duration: UInt64
    /// The claimant turns into the command that needs the resource.
    public var isCommand: Bool

    public init(_ resources: [ResourceName], task: String, limit: UInt64 = 1, duration: UInt64 = 1800, isCommand: Bool = false) {
        self.resources = resources
        self.task = task
        self.limit = limit
        self.duration = duration
        self.isCommand = isCommand
    }
}

/// The rules, apart from files and clocks.
public struct LeaseTable: Sendable {
    public enum Answer: Equatable, Sendable {
        /// Yours. Nil when a lease held already covers everything.
        case granted(Claim?)
        /// Held by these, or these were first in the queue.
        case busy([Claim])
    }

    public var claims: [Claim]

    public init(_ claims: [Claim] = []) { self.claims = claims }

    /// Forgets claims that ran out or whose owner is gone.
    public mutating func prune(now: UInt64, isAlive: (ProcessKey) -> Bool) {
        var known: [ProcessKey: Bool] = [:]
        func alive(_ key: ProcessKey) -> Bool {
            if let value = known[key] { return value }
            let value = isAlive(key)
            known[key] = value
            return value
        }
        claims = claims.compactMap { claim in
            guard claim.expiresAt > now, alive(claim.owner) else { return nil }
            guard claim.isMark else { return claim }
            // A reused PID must not bring a new process into the task. Keep folder-only marks.
            var mark = claim
            mark.processes.removeAll { !alive($0) }
            return mark.isMark ? mark : nil
        }
    }

    /// Grants everything or nothing. `ticket` is the place in the queue of the one who asks.
    ///
    /// The same agent asking again for the same task renews its lease. For another task it waits
    /// like everybody else, because several helpers of one agent may work side by side.
    public mutating func take(_ request: LeaseRequest, for claimant: Claimant, now: UInt64, id: UInt64, ticket: UInt64? = nil) -> Answer {
        let until = now + request.duration
        func isMine(_ claim: Claim) -> Bool {
            claimant.inherited.contains(claim.id) || (claimant.owns(claim) && !claim.isCommand && claim.task == request.task)
        }
        let mine = claims.indices.filter { claims[$0].state == .held && isMine(claims[$0]) }
        let covered = Set(mine.flatMap { claims[$0].resources })
        let missing = request.resources.filter { !covered.contains($0) }

        let queue = ticket.flatMap { ticket in claims.firstIndex { $0.id == ticket } } ?? claims.endIndex
        var blockers: [Claim] = []
        for name in missing {
            let holders = claims.enumerated().filter { index, claim in
                claim.resources.contains(name) && (claim.state == .held || (claim.state == .waiting && index < queue))
            }.map(\.element)
            let limit = holders.reduce(request.limit) { min($0, $1.limit) }
            if UInt64(holders.count) >= limit { blockers += holders.filter { !blockers.contains($0) } }
        }
        guard blockers.isEmpty else { return .busy(blockers) }

        for index in mine where !claims[index].isCommand && !claims[index].resources.isEmpty && request.resources.contains(where: claims[index].resources.contains) {
            claims[index].expiresAt = max(claims[index].expiresAt, until)
        }
        if let ticket { claims.removeAll { $0.id == ticket } }
        guard !missing.isEmpty else { return .granted(nil) }
        let claim = Self.claim(request, missing, claimant, now: now, until: until, id: id)
        claims.append(claim)
        return .granted(claim)
    }

    public mutating func wait(_ request: LeaseRequest, for claimant: Claimant, process: ProcessKey, now: UInt64, until: UInt64, id: UInt64) {
        var claim = Self.claim(request, request.resources, claimant, now: now, until: until, id: id)
        claim.state = .waiting
        claim.owner = process
        claims.append(claim)
    }

    /// Says what the agent works on, without taking anything. An empty text takes it back.
    public mutating func announce(_ task: String, for claimant: Claimant, duration: UInt64, now: UInt64, id: UInt64) {
        claims.removeAll { $0.resources.isEmpty && !$0.isMark && claimant.owns($0) }
        guard !task.isEmpty else { return }
        claims.append(Self.claim(LeaseRequest([], task: task, duration: duration), [], claimant, now: now, until: now + duration, id: id))
    }

    /// Names the task after a request. What the agent said itself counts more, and a few words such
    /// as "go on" do not replace a name.
    public mutating func suggest(_ task: String, for claimant: Claimant, duration: UInt64, now: UInt64, id: UInt64) {
        let index = claims.firstIndex { $0.resources.isEmpty && !$0.isMark && claimant.owns($0) }
        if let index, !claims[index].isSuggested { return }
        if let index, task.count < 16 { return claims[index].expiresAt = now + duration }
        announce(task, for: claimant, duration: duration, now: now, id: id)
        claims[claims.endIndex - 1].isSuggested = true
    }

    /// Adds processes and folders to what the claimant works on for a task. Each process belongs to
    /// one task: what others marked is returned, and then nothing is changed.
    public mutating func mark(_ processes: [ProcessKey], _ folders: [String], task: String, for claimant: Claimant, duration: UInt64, now: UInt64, id: UInt64) -> [Claim] {
        let others = claims.filter { !claimant.owns($0) && $0.processes.contains(where: processes.contains) }
        guard others.isEmpty else { return others }
        // A process that goes over to another task leaves the first, and a mark of nothing goes away.
        claims = claims.compactMap { claim in
            guard claim.isMark, claimant.owns(claim), claim.task != task else { return claim }
            var rest = claim
            rest.processes.removeAll(where: processes.contains)
            return rest.isMark ? rest : nil
        }
        let index = claims.firstIndex { $0.isMark && $0.task == task && claimant.owns($0) } ?? {
            claims.append(Self.claim(LeaseRequest([], task: task, duration: duration), [], claimant, now: now, until: now + duration, id: id))
            return claims.endIndex - 1
        }()
        claims[index].processes += processes.filter { !claims[index].processes.contains($0) }
        claims[index].folders += folders.filter { !claims[index].folders.contains($0) }
        claims[index].expiresAt = max(claims[index].expiresAt, now + duration)
        return []
    }

    /// Takes marks back: those of one task, or all.
    public mutating func unmark(task: String?, for claimant: Claimant) -> [Claim] {
        let gone = claims.filter { $0.isMark && claimant.owns($0) && (task == nil || $0.task == task) }
        claims.removeAll(where: gone.contains)
        return gone
    }

    private static func claim(_ request: LeaseRequest, _ names: [ResourceName], _ claimant: Claimant, now: UInt64, until: UInt64, id: UInt64) -> Claim {
        Claim(id: id, resources: names, task: request.task, limit: request.limit, owner: claimant.owner, isCommand: request.isCommand,
              agent: claimant.agent, agentKind: claimant.agentKind, folder: claimant.folder, since: now, expiresAt: until)
    }

    /// Gives back leases of the claimant. With no names, all of them.
    public mutating func release(_ names: [ResourceName], task: String?, for claimant: Claimant) -> [Claim] {
        let released = claims.filter { claim in
            claim.state == .held && !claim.isCommand && !claim.resources.isEmpty && claimant.owns(claim) && (task == nil || claim.task == task)
                && (names.isEmpty || claim.resources.contains(where: names.contains))
        }
        for claim in released {
            guard let index = claims.firstIndex(of: claim) else { continue }
            // One of several resources taken together may be given back early.
            claims[index].resources.removeAll { names.isEmpty || names.contains($0) }
            if claims[index].resources.isEmpty { claims.remove(at: index) }
        }
        return released
    }

    /// Takes a resource away from whoever holds it. They will read who did it.
    public mutating func revoke(_ names: [ResourceName], by name: String) -> [Claim] {
        let taken = claims.filter { $0.state == .held && $0.resources.contains(where: names.contains) }
        for index in claims.indices where taken.contains(claims[index]) {
            claims[index].state = .revoked
            claims[index].revokedBy = name
        }
        return taken
    }

    /// Leases the claimant lost by force since it last asked.
    public mutating func takeNotices(for claimant: Claimant) -> [Claim] {
        let lost = claims.filter { $0.state == .revoked && claimant.owns($0) }
        claims.removeAll { lost.contains($0) }
        return lost
    }
}

/// The leases of one user of this machine: a file that is changed under a lock and replaced as a
/// whole, so that a reader needs no lock and a crash leaves the previous state.
///
/// It lies in `/tmp`. Leases mean nothing after a restart, and the sandboxes in which coding
/// agents run their commands allow writing there but not in the home folder.
public struct LeaseBook: Sendable {
    static let header = Array("MLW1".utf8)
    static let maximumClaims = 500

    public let folder: String

    public init(folder: String? = nil) {
        self.folder = folder ?? getenv("MEMORY_LENS_LEASES").map { String(cString: $0) } ?? "/tmp/memory-lens-\(getuid())"
    }

    private var file: String { folder + "/leases" }

    /// What is in force now. Creates nothing.
    public func read() -> [Claim] {
        guard LeaseFiles.isPrivate(folder) else { return [] }
        var table = LeaseTable(load())
        table.prune(now: Clock.now(), isAlive: Processes.isAlive)
        return table.claims
    }

    /// Runs `body` while no other process can change the leases.
    public func change<T>(_ body: (inout LeaseTable, UInt64) throws -> T) throws -> T {
        try prepare()
        let lock = open(folder + "/lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw WorkError.system("Cannot open \(folder)/lock") }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 { if errno != EINTR { throw WorkError.system("Cannot lock \(folder)/lock") } }
        let old = load(), now = Clock.now()
        var table = LeaseTable(old)
        table.prune(now: now, isAlive: Processes.isAlive)
        let result = try body(&table, now)
        guard table.claims.count <= Self.maximumClaims else { throw WorkError("Too many leases") }
        if table.claims != old { try save(table.claims) }
        return result
    }

    /// Takes one lease away, or somebody out of the queue, at the wish of the person.
    public func free(_ id: UInt64, by name: String) throws {
        try change { table, _ in
            for index in table.claims.indices where table.claims[index].id == id {
                table.claims[index].state = .revoked
                table.claims[index].revokedBy = name
            }
        }
    }

    static func newID() -> UInt64 { UInt64.random(in: 1...UInt64(Int64.max)) }

    /// Another user could have made a folder with this name first.
    private func prepare() throws {
        if mkdir(folder, 0o700) != 0, errno != EEXIST { throw WorkError.system("Cannot create \(folder)") }
        guard LeaseFiles.isPrivate(folder) else { throw WorkError("\(folder) belongs to another user or is open to others") }
    }

    private func load() -> [Claim] {
        guard let bytes = try? LeaseFiles.read(file), bytes.starts(with: Self.header) else { return [] }
        var reader = WireReader(Array(bytes.dropFirst(Self.header.count))), claims: [Claim] = []
        guard let boot = try? reader.string(), boot == LeaseFiles.bootID, let count = try? reader.count() else { return [] }
        for _ in 0..<count { if let claim = try? Claim.read(from: &reader) { claims.append(claim) } }
        return claims
    }

    private func save(_ claims: [Claim]) throws {
        var writer = WireWriter()
        writer.raw(Self.header)
        writer.string(LeaseFiles.bootID)
        writer.varint(claims.count)
        claims.forEach { $0.write(to: &writer) }
        try LeaseFiles.replace(file, with: writer.bytes, mode: 0o600)
    }
}

enum LeaseFiles {
    /// Linux counts the start of a process from the start of the system, so numbers of an earlier
    /// run could match by accident. macOS counts from 1970.
    static let bootID: String = {
        #if os(Linux)
        return FileReader().text("/proc/sys/kernel/random/boot_id") ?? ""
        #else
        return ""
        #endif
    }()

    /// A real folder of this user that nobody else can look into.
    static func isPrivate(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    static func read(_ path: String, limit: Int = 4 << 20) throws -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw WorkError.system("Cannot read \(path)")
        }
        defer { close(descriptor) }
        var result: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while result.count < limit {
            let count = readBytes(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw WorkError.system("Cannot read \(path)")
            }
            if count == 0 { break }
            result += chunk[..<count]
        }
        return result
    }

    /// The reader sees the old file or the new one, never a part.
    static func replace(_ path: String, with bytes: [UInt8], mode: mode_t) throws {
        let temporary = "\(path).\(getpid()).tmp"
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard descriptor >= 0 else { throw WorkError.system("Cannot create \(temporary)") }
        var offset = 0, succeeded = true
        while succeeded, offset < bytes.count {
            let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if count > 0 { offset += count } else { succeeded = errno == EINTR }
        }
        succeeded = close(descriptor) == 0 && succeeded
        guard succeeded, rename(temporary, path) == 0 else {
            let error = WorkError.system("Cannot write \(path)")
            unlink(temporary)
            throw error
        }
    }
}

func readBytes(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(descriptor, buffer, count) }
