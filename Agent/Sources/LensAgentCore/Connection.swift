import LensSampling
import LensWire

/// One client. Holds buffers and schedule; `AgentServer` decides what to send.
final class Connection {
    enum Phase {
        /// Nothing is known about the peer yet, and it has been told nothing.
        case greeting
        /// A paired device was answered but has sent nothing since. The greeting could be a
        /// recording, so the connection gets nothing else and counts as a stranger's.
        case unconfirmed
        /// Asked to be introduced; Tailscale is being asked who it is.
        case introducing
        case open
        /// Send what is queued, then close.
        case closing
    }

    /// An unproven peer gets this long to finish the handshake and send a first message.
    static let handshakeTimeout: UInt64 = 5_000
    /// Tailscale's command line can take seconds on a busy machine.
    static let introductionTimeout: UInt64 = 15_000
    /// A client that accepts no data for this long is gone or stuck.
    static let stallTimeout: UInt64 = 30_000

    let descriptor: Int32
    let openedAt: UInt64
    var phase = Phase.greeting
    var channel: SecureChannel?
    var client: [UInt8] = []

    var subscription = Subscription()
    /// When each subscribed topic is due.
    var due: [Topic: UInt64] = [:]
    /// A new subscription can wait briefly for a helper without blocking other clients.
    var awaitingHelperUntil: UInt64?
    var needsCapacityRefresh = false
    var system = SystemFrameEncoder()
    var processes = ProcessFrameEncoder()
    var controlStatus: ControlStatus?
    #if os(macOS)
    var supportsControl = false
    var deletion: PendingDeletion?
    #endif
    /// The next process list must be complete, sleeping processes included.
    var needsEverything = true
    var lastSent: UInt64 = 0
    var rosterSeen: Roster?
    var ownerCheck: OwnerCheck?
    /// Sent last, so that only changes travel.
    var workSeen: WorkReport?

    private var greeting: [UInt8] = []
    /// Messages of this moment. They leave in one record.
    private var pending: [[UInt8]] = []
    private var output: [UInt8] = []
    private var sent = 0
    private var progressAt: UInt64

    init(descriptor: Int32, now: UInt64) {
        self.descriptor = descriptor
        openedAt = now
        progressAt = now
    }

    deinit { close(descriptor) }

    var hasOutput: Bool { sent < output.count || !pending.isEmpty }

    /// The next moment this connection needs attention without any network activity.
    var deadline: UInt64? {
        let limits = [
            phase == .open ? nil : openedAt + patience,
            hasOutput ? progressAt + Self.stallTimeout : nil,
        ]
        // A client that still has unread data gets no new samples, so its topics do not wake us.
        let readings = awaitingHelperUntil.map { [$0] } ?? Array(due.values)
        return (limits.compactMap { $0 } + (hasOutput ? [] : readings)).min()
    }

    private var patience: UInt64 { ownerCheck == nil ? Self.handshakeTimeout : Self.introductionTimeout }

    func hasExpired(now: UInt64) -> Bool {
        (phase != .open && now >= openedAt + patience) || (hasOutput && now >= progressAt + Self.stallTimeout)
    }

    // MARK: Input

    /// Reads what has arrived. Nil means the peer closed the connection or it failed.
    func receive() -> [UInt8]? {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(descriptor, &chunk, chunk.count, 0)
            if count > 0 { return Array(chunk[..<count]) }
            if count == 0 { return nil }
            if errno == EINTR { continue }
            return errno == EAGAIN || errno == EWOULDBLOCK ? [] : nil
        }
    }

    /// Collects the first message: a two-byte length and that many bytes. A client cannot know
    /// the channel keys before the answer, so anything after it is an error.
    func takeGreeting(_ bytes: [UInt8]) throws -> [UInt8]? {
        greeting.append(contentsOf: bytes)
        if greeting == Introduction.request { return greeting }
        if greeting.count < Introduction.request.count, Introduction.request.starts(with: greeting) { return nil }
        guard greeting.count >= 2 else { return nil }
        let length = Int(greeting[0]) << 8 | Int(greeting[1])
        guard (Wire.greetingLength...Wire.greetingLimit).contains(length), greeting.count <= length + 2 else {
            throw WireError.malformed
        }
        defer { if greeting.count == length + 2 { greeting = [] } }
        return greeting.count == length + 2 ? Array(greeting[2...]) : nil
    }

    // MARK: Output

    func answer(_ bytes: [UInt8], now: UInt64) {
        progressAt = now
        output = [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
    }

    func introduce(_ link: PairingLink, now: UInt64) {
        progressAt = now
        output = Introduction.answer(link)
    }

    func subscribe(_ subscription: Subscription, now: UInt64) {
        awaitingHelperUntil = nil
        needsCapacityRefresh = subscription[.system] != nil
        self.subscription = subscription
        due = subscription.intervals.mapValues { _ in now }
        system.reset()
        processes.reset()
        needsEverything = true
        workSeen = nil
    }

    func send(_ message: AgentMessage, now: UInt64) {
        if !hasOutput { progressAt = now }
        lastSent = now
        pending.append(message.encoded())
    }

    /// Writes as much as the socket takes. False means the connection failed.
    func flush(now: UInt64) -> Bool {
        if !pending.isEmpty {
            guard let sealed = try? channel?.seal(Envelope.seal(pending)) else { return false }
            pending = []
            output.append(contentsOf: sealed)
        }
        while sent < output.count {
            #if canImport(Darwin)
            let flags: Int32 = 0
            #else
            let flags = Int32(MSG_NOSIGNAL)
            #endif
            let count = output.withUnsafeBytes { systemSend(descriptor, $0.baseAddress! + sent, $0.count - sent, flags) }
            if count < 0 {
                if errno == EINTR { continue }
                return errno == EAGAIN || errno == EWOULDBLOCK
            }
            sent += count
            progressAt = now
        }
        // A full process list is large and rare, so do not keep its buffer.
        output.removeAll(keepingCapacity: output.capacity <= 64 * 1024)
        sent = 0
        return true
    }
}

private func systemSend(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int, _ flags: Int32) -> Int {
    send(descriptor, bytes, count, flags)
}
