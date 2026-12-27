import LensSampling
import LensWire

/// Serves paired devices from one thread and one `poll` call.
///
/// The agent does work only for somebody: it samples a topic when a subscribed client is due an
/// update, and runs helper programs only while their readings are being watched. With no client
/// connected it blocks in `poll` without a timeout and uses no CPU at all.
public final class AgentServer {
    public static let version = "2.0.2"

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
    /// The Tailscale program, unless introductions are turned off.
    let tailscale: String?
    var connections: [Connection] = []
    var roster: Roster
    var fingerprint: [Int64]
    var systemCache: (time: UInt64, sample: SystemSample)?
    var processCache: (time: UInt64, isComplete: Bool, list: [WireProcess])?

    private let listeners: [Int32]
    private var acceptAgainAt: UInt64?
    private var handshakes = TokenBucket(capacity: 40, perSecond: 20)

    public init(store: StateStore, port: UInt16, addresses: [String] = [], name: String? = nil, trustsTailnet: Bool = true) throws {
        self.store = store
        self.name = name ?? Machine.hostName()
        tailscale = trustsTailnet ? TailnetOwner.tool() : nil
        identity = try store.identity()
        fingerprint = store.fingerprint()
        roster = try store.roster()
        listeners = try Sockets.listen(on: addresses, port: port)
        self.port = port == 0 ? Sockets.port(of: listeners[0]) : port
        store.port = self.port
        #if os(Linux)
        let tools = ["/usr/bin/nvidia-smi", "/usr/local/bin/nvidia-smi", "/usr/lib/wsl/lib/nvidia-smi"]
        nvidia = tools.first { access($0, X_OK) == 0 }.map { Helper(path: $0, arguments: HelperReadings.nvidiaArguments) }
        top = nil
        #else
        nvidia = nil
        // Root can read every process itself.
        top = geteuid() == 0 ? nil : Helper(path: "/usr/bin/top", arguments: TopText.arguments)
        #endif
        signal(SIGPIPE, SIG_IGN)
    }

    deinit { listeners.forEach { close($0) } }

    public var publicKey: [UInt8] { identity.publicKey }

    public func run() -> Never {
        while true { step() }
    }

    /// Waits for the next event, or at most `limit` milliseconds, and handles everything due.
    public func step(limit: UInt64? = nil) {
        var now = Clock.monotonic()
        let checks = connections.flatMap { connection in (connection.ownerCheck?.helpers ?? []).map { ($0, connection) } }.filter { $0.0.isRunning }
        let helpers = [nvidia, top].compactMap { $0 }.filter(\.isRunning) + checks.map(\.0)
        let accepting = acceptAgainAt.map { now >= $0 } ?? true
        if accepting { acceptAgainAt = nil }

        var entries = helpers.map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
        entries += connections.map {
            pollfd(fd: $0.descriptor, events: Int16($0.hasOutput ? POLLIN | POLLOUT : POLLIN), revents: 0)
        }
        if accepting { entries += listeners.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) } }

        let deadlines = connections.compactMap(\.deadline) + helpers.compactMap(\.deadline) + [acceptAgainAt].compactMap { $0 }
        var wait: Int32 = -1
        if let next = (deadlines + [limit.map { now + $0 }].compactMap { $0 }).min() {
            wait = Int32(clamping: next > now ? next - now : 0)
        }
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
            for (connection, entry) in zip(current, entries.dropFirst(helpers.count)) {
                if entry.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 { read(connection, now: now) }
            }
            for entry in entries.dropFirst(helpers.count + current.count) where entry.revents != 0 {
                accept(on: entry.fd, now: now)
            }
        }
        for helper in helpers where helper.deadline.map({ now >= $0 }) == true { helper.stop() }
        connections.filter { $0.hasExpired(now: now) }.forEach(drop)
        serve(now: now)
        for connection in connections where connection.hasOutput {
            if !connection.flush(now: now) { drop(connection) }
        }
        connections.filter { $0.phase == .closing && !$0.hasOutput }.forEach(drop)
    }

    func pauseAccepting(until time: UInt64) { acceptAgainAt = time }
    func allowHandshake(now: UInt64) -> Bool { handshakes.take(now: now) }
    func drop(_ connection: Connection) { connections.removeAll { $0 === connection } }
}
