import Foundation
import LensWire
import Network

package enum LinkError: Error, Equatable {
    case unreachable(String)
    case timedOut
    /// Something answered, but it is not the agent the pairing link described.
    case wrongAgent
    case closed
    case rejected(AgentMessage.Rejection)
    case protocolViolation
}

/// One encrypted connection to an agent. All state lives on `queue`.
final class AgentLink: @unchecked Sendable {
    let address: String
    let messages: AsyncThrowingStream<AgentMessage, any Error>

    private let queue = DispatchQueue(label: "memory-lens.link", qos: .userInitiated)
    private let connection: NWConnection
    private let output: AsyncThrowingStream<AgentMessage, any Error>.Continuation
    private var initiator: NoiseInitiator
    /// Sent inside the handshake, so that the answer already is the agent's greeting.
    private let hello: [UInt8]
    private var answer: [UInt8] = []
    private var channel: SecureChannel?
    private var ready: CheckedContinuation<Void, any Error>?
    private var isClosed = false

    private init(address: String, port: UInt16, agent: [UInt8], identity: IdentityKey, hello: ClientMessage) {
        self.address = address
        self.hello = hello.encoded()
        initiator = NoiseInitiator(identity: identity, remote: agent)
        (messages, output) = AsyncThrowingStream.makeStream()
        connection = Self.connection(to: address, port: port)
    }

    private static func connection(to address: String, port: UInt16) -> NWConnection {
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
    static func open(_ host: HostRecord, preferring last: String?, identity: IdentityKey, hello: ClientMessage) async throws -> AgentLink {
        var addresses = host.addresses
        if let last, let index = addresses.firstIndex(of: last) { addresses.insert(addresses.remove(at: index), at: 0) }
        guard !addresses.isEmpty else { throw LinkError.unreachable("") }
        return try await withThrowingTaskGroup(of: AgentLink?.self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(300 * index))
                    let link = AgentLink(address: address, port: host.port, agent: host.key, identity: identity, hello: hello)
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
                    // "Wrong agent" explains more than "unreachable".
                    if failure == nil || error as? LinkError == .wrongAgent { failure = error }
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
                    connection.stateUpdateHandler = { [weak self] in self?.update($0) }
                    connection.start(queue: queue)
                }
            }
        } onCancel: { close(CancellationError()) }
    }

    // MARK: Traffic

    func send(_ message: ClientMessage) {
        queue.async { [self] in
            guard !isClosed, channel != nil, let bytes = try? channel!.seal(Envelope.seal([message.encoded()])) else { return }
            connection.send(content: bytes, completion: .contentProcessed { _ in })
        }
    }

    func close(_ error: any Error = LinkError.closed) { queue.async { [self] in finish(error) } }

    private func update(_ state: NWConnection.State) {
        switch state {
        case .ready:
            do {
                let greeting = try initiator.start(payload: hello)
                connection.send(content: [UInt8(greeting.count >> 8), UInt8(greeting.count & 0xFF)] + greeting,
                                completion: .contentProcessed { _ in })
                receive()
            } catch {
                finish(LinkError.wrongAgent)
            }
        // `waiting` means there is no route now. The caller retries on its own schedule and when
        // the network changes, so do not hold a dead connection open.
        case let .waiting(error), let .failed(error): finish(LinkError.unreachable(error.localizedDescription))
        case .cancelled: finish(LinkError.closed)
        default: break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !isClosed else { return }
            do {
                if let data, !data.isEmpty { try handle([UInt8](data)) }
            } catch {
                return finish(error)
            }
            if let error { return finish(LinkError.unreachable(error.localizedDescription)) }
            // An agent hangs up in the middle of a handshake when the key is not its own.
            if isComplete { return finish(channel == nil ? LinkError.wrongAgent : LinkError.closed) }
            receive()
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
        connection.stateUpdateHandler = nil
        connection.cancel()
        ready?.resume(throwing: error)
        ready = nil
        output.finish(throwing: error)
    }

    // MARK: Introductions

    /// Asks an agent on the same tailnet for a pairing link. Fails, usually by silence, when
    /// there is no agent or it belongs to another account.
    static func introduce(to address: String, port: UInt16) async throws -> PairingLink {
        let connection = connection(to: address, port: port)
        let queue = DispatchQueue(label: "memory-lens.introduction", qos: .utility)
        defer { connection.cancel() }
        return try await withThrowingTaskGroup(of: PairingLink.self) { group in
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw LinkError.timedOut
            }
            group.addTask {
                try await withTaskCancellationHandler {
                    try await connect(connection, on: queue)
                    connection.send(content: Introduction.request, completion: .contentProcessed { _ in })
                    var answer: [UInt8] = []
                    while true {
                        answer += try await read(connection)
                        if let link = try Introduction.link(from: answer) { return link }
                    }
                } onCancel: { connection.cancel() }
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func connect(_ connection: NWConnection, on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            // States come one after another on `queue`, and a refusal can be followed by a
            // cancellation before the handler is replaced. Only the first one counts.
            nonisolated(unsafe) var isDone = false
            connection.stateUpdateHandler = { state in
                let result: Result<Void, any Error>
                switch state {
                case .ready: result = .success(())
                case let .waiting(error), let .failed(error):
                    result = .failure(LinkError.unreachable(error.localizedDescription))
                case .cancelled: result = .failure(CancellationError())
                default: return
                }
                guard !isDone else { return }
                isDone = true
                continuation.resume(with: result)
            }
            connection.start(queue: queue)
        }
    }

    private static func read(_ connection: NWConnection) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Introduction.answerLimit) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error.map { LinkError.unreachable($0.localizedDescription) } ?? .closed)
                }
            }
        }
    }
}
