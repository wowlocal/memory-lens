import LensSampling
import LensWire

/// One client. Holds buffers and schedule; `AgentServer` decides what to send.
final class Connection {
    enum Phase {
        /// Nothing is known about the peer yet, and it has been told nothing.
        case greeting
        /// It knows this agent's key and has proved its own, but has not said hello.
        case hello
        case open
        /// Send what is queued, then close.
        case closing
    }

    /// An unproven peer gets this long to finish the handshake and say hello.
    static let handshakeTimeout: UInt64 = 5_000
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
    var encoder = ProcessFrameEncoder()
    var rosterSeen: Roster?

    private var greeting: [UInt8] = []
    private var output: [UInt8] = []
    private var sent = 0
    private var progressAt: UInt64

    init(descriptor: Int32, now: UInt64) {
        self.descriptor = descriptor
        openedAt = now
        progressAt = now
    }

    deinit { close(descriptor) }

    var hasOutput: Bool { sent < output.count }

    /// The next moment this connection needs attention without any network activity.
    var deadline: UInt64? {
        let limits = [
            phase == .open ? nil : openedAt + Self.handshakeTimeout,
            hasOutput ? progressAt + Self.stallTimeout : nil,
        ]
        // A client that still has unread data gets no new samples, so its topics do not wake us.
        return (limits.compactMap { $0 } + (hasOutput ? [] : Array(due.values))).min()
    }

    func hasExpired(now: UInt64) -> Bool {
        (phase != .open && now >= openedAt + Self.handshakeTimeout) || (hasOutput && now >= progressAt + Self.stallTimeout)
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

    /// Collects the fixed-size first message. Whatever follows belongs to the channel, but a
    /// client cannot know the channel keys before the answer, so extra bytes are an error.
    func takeGreeting(_ bytes: [UInt8]) throws -> [UInt8]? {
        greeting.append(contentsOf: bytes)
        guard greeting.count <= Wire.greetingLength else { throw WireError.malformed }
        return greeting.count == Wire.greetingLength ? greeting : nil
    }

    // MARK: Output

    func queue(_ bytes: [UInt8], now: UInt64) {
        if !hasOutput { progressAt = now }
        output.append(contentsOf: bytes)
    }

    func send(_ message: AgentMessage, now: UInt64) throws {
        guard channel != nil else { return }
        queue(try channel!.seal(message.encoded()), now: now)
    }

    /// Writes as much as the socket takes. False means the connection failed.
    func flush(now: UInt64) -> Bool {
        while hasOutput {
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
