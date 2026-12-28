import Foundation
import LensWire
import Network

package enum LinkError: Error, Equatable {
    case unreachable(String)
    case localNetworkDenied
    case timedOut
    /// Something answered, but it is not the agent the pairing link described.
    case wrongAgent
    case closed
    case rejected(AgentMessage.Rejection)
    case protocolViolation
    /// What `ssh` said before it gave up.
    case ssh(String)

    static func network(_ error: NWError, reason: NWPath.UnsatisfiedReason?) -> Self {
        if case .localNetworkDenied? = reason { return .localNetworkDenied }
        return .unreachable(error.localizedDescription)
    }

    /// Prefer an actionable diagnosis when several addresses failed.
    var priority: Int {
        switch self {
        case .wrongAgent: 2
        case .localNetworkDenied: 1
        default: 0
        }
    }
}

/// One encrypted connection to an agent. All state lives on `queue`.
final class AgentLink: @unchecked Sendable {
    let address: String
    let messages: AsyncThrowingStream<AgentMessage, any Error>

    private let queue = DispatchQueue(label: "memory-lens.link", qos: .userInitiated)
    private let transport: any Transport
    private let output: AsyncThrowingStream<AgentMessage, any Error>.Continuation
    private var initiator: NoiseInitiator
    /// Sent inside the handshake, so that the answer already is the agent's greeting.
    private let hello: [UInt8]
    private var answer: [UInt8] = []
    private var channel: SecureChannel?
    private var ready: CheckedContinuation<Void, any Error>?
    private var isClosed = false

    private init(address: String, transport: any Transport, agent: [UInt8], identity: IdentityKey, hello: ClientMessage) {
        self.address = address
        self.hello = hello.encoded()
        initiator = NoiseInitiator(identity: identity, remote: agent)
        (messages, output) = AsyncThrowingStream.makeStream()
        self.transport = transport
    }

    static func connection(to address: String, port: UInt16) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 15
        tcp.keepaliveCount = 4
        return NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port) ?? 1,
                            using: NWParameters(tls: nil, tcp: tcp))
    }

    // MARK: Opening

    /// Tries every address of a machine, a moment apart, and keeps the first that completes the
    /// handshake. On another network the same private address may belong to a different computer,
    /// so a mere TCP connection does not count.
    static func open(_ host: HostRecord, over ssh: SSHAddress? = nil, preferring last: String?, identity: IdentityKey, hello: ClientMessage) async throws -> AgentLink {
        #if os(macOS)
        if let ssh {
            let link = AgentLink(address: ssh.text, transport: SSHTransport(ssh), agent: host.key, identity: identity, hello: hello)
            try await link.start()
            return link
        }
        #endif
        var addresses = host.addresses
        if let last, let index = addresses.firstIndex(of: last) { addresses.insert(addresses.remove(at: index), at: 0) }
        guard !addresses.isEmpty else { throw LinkError.unreachable("") }
        return try await withThrowingTaskGroup(of: AgentLink?.self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(300 * index))
                    let link = AgentLink(address: address, transport: TCPTransport(address: address, port: host.port), agent: host.key, identity: identity, hello: hello)
                    try await link.start()
                    return link
                }
            }
            var failure: (any Error)?
            while let result = await group.nextResult() {
                switch result {
                case let .success(link?):
                    group.cancelAll()
                    // A second address may finish in the same instant.
                    while let extra = await group.nextResult() { if case let .success(link?) = extra { link.close() } }
                    return link
                case .success(nil): break
                case let .failure(error):
                    if failure == nil || ((error as? LinkError)?.priority ?? 0) > ((failure as? LinkError)?.priority ?? 0) {
                        failure = error
                    }
                }
            }
            try Task.checkCancellation()
            throw failure ?? LinkError.closed
        }
    }

    private func start() async throws {
        let timeout = DispatchWorkItem { [weak self] in self?.finish(LinkError.timedOut) }
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    guard !isClosed else { return continuation.resume(throwing: CancellationError()) }
                    ready = continuation
                    transport.start(on: queue) { [weak self] in self?.handle($0) }
                }
            }
        } onCancel: { close(CancellationError()) }
    }

    // MARK: Traffic

    func send(_ message: ClientMessage) {
        queue.async { [self] in
            guard !isClosed, channel != nil, let bytes = try? channel!.seal(Envelope.seal([message.encoded()])) else { return }
            transport.send(bytes)
        }
    }

    func close(_ error: any Error = LinkError.closed) { queue.async { [self] in finish(error) } }

    private func handle(_ event: TransportEvent) {
        guard !isClosed else { return }
        switch event {
        case .ready:
            do {
                let greeting = try initiator.start(payload: hello)
                transport.send([UInt8(greeting.count >> 8), UInt8(greeting.count & 0xFF)] + greeting)
            } catch {
                finish(LinkError.wrongAgent)
            }
        case let .data(bytes):
            do { try handle(bytes) } catch { finish(error) }
        // An agent hangs up in the middle of a handshake when the key is not its own.
        case .ended: finish(channel == nil ? LinkError.wrongAgent : LinkError.closed)
        // Once connected, what ssh printed was a warning and not the reason.
        case .failed(.ssh) where channel != nil: finish(LinkError.closed)
        case let .failed(error): finish(error)
        }
    }

    private func handle(_ bytes: [UInt8]) throws {
        if channel == nil {
            answer += bytes
            guard answer.count >= 2 else { return }
            let end = 2 + (Int(answer[0]) << 8 | Int(answer[1]))
            guard end >= 2 + Wire.answerLength else { throw LinkError.wrongAgent }
            guard answer.count >= end else { return }
            guard let opened = try? initiator.finish(Array(answer[2..<end])) else { throw LinkError.wrongAgent }
            channel = opened.channel
            channel!.receive(answer[end...])
            answer = []
            try deliver(opened.payload)
            ready?.resume()
            ready = nil
        } else {
            channel!.receive(bytes)
        }
        while let record = try next() { try deliver(record) }
    }

    private func next() throws -> [UInt8]? {
        do { return try channel!.next(limit: Wire.agentMessageLimit) } catch { throw LinkError.protocolViolation }
    }

    private func deliver(_ record: [UInt8]) throws {
        do {
            for message in try Envelope.open(record, limit: Wire.agentMessageLimit) { output.yield(try AgentMessage(message)) }
        } catch {
            throw LinkError.protocolViolation
        }
    }

    private func finish(_ error: any Error) {
        guard !isClosed else { return }
        isClosed = true
        transport.cancel()
        ready?.resume(throwing: error)
        ready = nil
        output.finish(throwing: error)
    }
}
