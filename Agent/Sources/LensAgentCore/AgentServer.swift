import LensDisk
import LensSampling
import LensWire
import LensWork

/// Set by the signal handler, which may do nothing else.
nonisolated(unsafe) private var isStopping: sig_atomic_t = 0
nonisolated(unsafe) private var checksAccess: sig_atomic_t = 0

/// Serves paired devices from one thread and one `poll` call.
///
/// The agent does work only for somebody: it samples a topic when a subscribed client is due an
/// update, and runs helper programs only while their readings are being watched. With no client
/// connected it wakes once a minute for the history, or never when that is turned off.
public final class AgentServer {
    public static let version = "2.9.1"

    static let maximumConnections = 32
    static let maximumStrangers = 8
    static let maximumPerDevice = 4
    /// A sample this fresh is shared between clients instead of being taken again.
    static let sampleLifetime: UInt64 = 400

    public let port: UInt16
    let name: String
    let store: StateStore
    let identity: IdentityKey
    let sampler = HostSampler()
    let nvidia: Helper?
    let top: Helper?
    /// `ps`, for the CPU time of other users' processes.
    let clock: Helper?
    /// Reads the OS estimate independently of directory scans and the network loop.
    var capacity: Helper?
    #if os(macOS)
    var space = DiskSpaceCache()
    var lastSnapshotReview: UInt64?
    var requestSnapshotReview: () -> Bool = Service.requestSnapshotReview
    var promptControl: ((String) -> Void)?
    var controlPrompts = TokenBucket(capacity: 3, perSecond: 1.0 / 30)
    var controlActions = TokenBucket(capacity: 6, perSecond: 1)
    var controlJob: (Connection, ControlJob)?
    var nextControlCheck: UInt64?
    let supportsControl: Bool
    #endif
    /// Nil when it was turned off.
    let history: HistoryKeeper?
    /// The history waits for this minute's CPU times without blocking other clients.
    private var historyWaitingForClock = false
    /// The Tailscale program, unless introductions are turned off.
    let tailscale: String?
    var connections: [Connection] = []
    var diskJobs: [DiskJob] = []
    /// Folders whose count ended with nobody listening, and when.
    var unheardDisks: [String: UInt64] = [:]
    /// Looks at disks. This program itself, except in tests.
    var diskProgram: String?
    var roster: Roster
    var fingerprint: [Int64]
    var systemCache: (time: UInt64, sample: SystemSample)?
    var graphicsCache: (time: UInt64, loads: [Int32: UInt64])?
    /// Made when somebody first asks, and dropped when nobody does.
    var work: WorkWatch?
    var workCache: (time: UInt64, report: WorkReport)?
    var processCache: (time: UInt64, isComplete: Bool, list: [WireProcess])?

    private let listeners: [Int32]
    private var acceptAgainAt: UInt64?
    private var handshakes = TokenBucket(capacity: 40, perSecond: 20)

    public init(store: StateStore, port: UInt16, addresses: [String] = [], name: String? = nil, trustsTailnet: Bool = true, keepsHistory: Bool = true, isTemporary: Bool = false) throws {
        self.store = store
        #if os(macOS)
        supportsControl = !isTemporary && geteuid() != 0
        #endif
        self.name = name ?? Machine.hostName()
        tailscale = trustsTailnet ? TailnetOwner.tool() : nil
        history = keepsHistory ? HistoryKeeper(store: store, now: Clock.monotonic()) : nil
        identity = try store.identity()
        fingerprint = store.fingerprint()
        roster = try store.roster()
        listeners = try Sockets.listen(on: addresses, port: port)
        self.port = port == 0 ? Sockets.port(of: listeners[0]) : port
        // `pair` and `connect` look for the installed agent there.
        if !isTemporary { store.port = self.port }
        #if os(Linux)
        let tools = ["/usr/bin/nvidia-smi", "/usr/local/bin/nvidia-smi", "/usr/lib/wsl/lib/nvidia-smi"]
        nvidia = tools.first { access($0, X_OK) == 0 }.map { Helper(path: $0, arguments: HelperReadings.nvidiaArguments) }
        (top, clock) = (nil, nil)
        #else
        nvidia = nil
        // Root can read every process itself.
        top = geteuid() == 0 ? nil : Helper(path: "/usr/bin/top", arguments: TopText.arguments)
        clock = geteuid() == 0 ? nil : Helper(path: PsText.path, arguments: PsText.arguments)
        #endif
        signal(SIGPIPE, SIG_IGN)
    }

    deinit { listeners.forEach { close($0) } }

    public var publicKey: [UInt8] { identity.publicKey }

    public func run() -> Never {
        #if os(macOS)
        if let program = try? Service.programPath() {
            capacity = Helper(path: program, arguments: ["disk-worker", "capacity"], timeout: 3_000)
        }
        #endif
        // The service manager asks politely before it kills. `poll` returns early on a signal.
        signal(SIGTERM) { _ in isStopping = 1 }
        // `memory-lens-agent access` asks this way. Only the agent itself can tell what macOS lets it read.
        signal(SIGUSR1) { _ in checksAccess = 1 }
        while isStopping == 0 {
            step()
            guard checksAccess != 0 else { continue }
            checksAccess = 0
            // A new process, as for a scan: one that runs already may not notice a changed setting.
            if let program = (try? Service.programPath()) ?? nil { store.access = Spawn.run(program, ["disk-worker", "access"], quiet: true) == 0 ? "full" : "limited" }
        }
        history?.save(now: Clock.monotonic())
        exit(0)
    }

    /// Waits for the next event, or at most `limit` milliseconds, and handles everything due.
    public func step(limit: UInt64? = nil) {
        var now = Clock.monotonic()
        let checks = connections.flatMap { connection in (connection.ownerCheck?.helpers ?? []).map { ($0, connection) } }.filter { $0.0.isRunning }
        let helpers = [nvidia, top, clock, capacity].compactMap { $0 }.filter(\.isRunning) + checks.map(\.0)
        let disks = diskJobs
        let accepting = acceptAgainAt.map { now >= $0 } ?? true
        if accepting { acceptAgainAt = nil }

        var entries = helpers.map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
        entries += disks.map { pollfd(fd: $0.worker.descriptor, events: Int16(POLLIN), revents: 0) }
        entries += connections.map {
            pollfd(fd: $0.descriptor, events: Int16($0.hasOutput ? POLLIN | POLLOUT : POLLIN), revents: 0)
        }
        if accepting { entries += listeners.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) } }

        let nextHistory = historyWaitingForClock ? nil : history?.due
        let deadlines = connections.compactMap(\.deadline) + helpers.compactMap(\.deadline) + disks.compactMap(\.worker.deadline) + [acceptAgainAt, nextHistory].compactMap { $0 }
        var wait: Int32 = -1
        if let next = (deadlines + [limit.map { now + $0 }].compactMap { $0 }).min() {
            wait = Int32(clamping: next > now ? next - now : 0)
        }
        #if os(macOS)
        if let nextControlCheck {
            let delay = Int32(clamping: nextControlCheck > now ? nextControlCheck - now : 0)
            wait = wait < 0 ? delay : min(wait, delay)
        }
        if controlJob != nil { wait = wait < 0 ? 50 : min(wait, 50) }
        #endif
        let ready = poll(&entries, nfds_t(entries.count), wait)
        now = Clock.monotonic()

        if ready > 0 {
            let current = connections
            for (helper, entry) in zip(helpers, entries) where entry.revents != 0 {
                if let check = checks.first(where: { $0.0 === helper }) {
                    if let output = helper.collect() { finishIntroduction(check.1, output, now: now) }
                } else {
                    finish(helper, now: now)
                }
            }
            for (job, entry) in zip(disks, entries.dropFirst(helpers.count)) where entry.revents != 0 {
                continueDisk(job, now: now)
            }
            for (connection, entry) in zip(current, entries.dropFirst(helpers.count + disks.count)) {
                if entry.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 { read(connection, now: now) }
            }
            for entry in entries.dropFirst(helpers.count + disks.count + current.count) where entry.revents != 0 {
                accept(on: entry.fd, now: now)
            }
        }
        for helper in helpers where helper.deadline.map({ now >= $0 }) == true { helper.stop() }
        for job in disks where job.worker.deadline.map({ now >= $0 }) == true { finish(job, with: .failed, now: now) }
        connections.filter { $0.hasExpired(now: now) }.forEach(drop)
        if let history, now >= history.due {
            if let clock, !historyWaitingForClock, !clock.isRunning,
               clock.lastStart.map({ now >= $0 + max(Self.clockInterval, clock.fairInterval) }) ?? true {
                clock.start(now: now)
            }
            // While ps runs, poll its pipe or its timeout instead of the expired history deadline.
            historyWaitingForClock = clock?.isRunning == true
            if !historyWaitingForClock { history.record(sampler.averages(), now: now) }
        }
        #if os(macOS)
        finishControl(now: now)
        #endif
        serve(now: now)
        for connection in connections where connection.hasOutput {
            if !connection.flush(now: now) { drop(connection) }
        }
        connections.filter { $0.phase == .closing && !$0.hasOutput }.forEach(drop)
    }

    func pauseAccepting(until time: UInt64) { acceptAgainAt = time }
    func allowHandshake(now: UInt64) -> Bool { handshakes.take(now: now) }
    func drop(_ connection: Connection) {
        #if os(macOS)
        if controlJob?.0 === connection { controlJob?.1.cancel() }
        #endif
        connections.removeAll { $0 === connection }
        leaveDisks(connection)
    }
}
