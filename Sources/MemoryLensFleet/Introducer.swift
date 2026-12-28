import Foundation
import LensWire
import Network

/// Asks an agent on the same tailnet for a pairing link. Fails, usually by silence, when there is
/// no agent or it belongs to another account.
///
/// Everything happens on `queue`, and `finish` is the only way out: an answer, a refusal, the
/// timeout and a cancellation at any moment all end there, and only the first one counts.
final class Introducer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "memory-lens.introduction", qos: .utility)
    private let connection: NWConnection
    private var continuation: CheckedContinuation<PairingLink, any Error>?
    private var answer: [UInt8] = []
    private var isConnected = false
    private var isFinished = false

    /// A computer that is on accepts within this time. Its Tailscale may then take longer.
    private static let connectionTimeout: TimeInterval = 5

    private init(address: String, port: UInt16) { connection = AgentLink.connection(to: address, port: port) }

    static func introduce(to address: String, port: UInt16, timeout: TimeInterval = 15) async throws -> PairingLink {
        let introducer = Introducer(address: address, port: port)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { introducer.start($0, timeout: timeout) }
        } onCancel: { introducer.queue.async { introducer.finish(.failure(CancellationError())) } }
    }

    private func start(_ continuation: CheckedContinuation<PairingLink, any Error>, timeout: TimeInterval) {
        queue.async { [self] in
            // The task may have been cancelled before it got here.
            guard !isFinished else { return continuation.resume(throwing: CancellationError()) }
            self.continuation = continuation
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(.failure(LinkError.timedOut)) }
            queue.asyncAfter(deadline: .now() + Self.connectionTimeout) { [weak self] in
                if let self, !isConnected { finish(.failure(LinkError.timedOut)) }
            }
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    isConnected = true
                    connection.send(content: Introduction.request, completion: .contentProcessed { _ in })
                    receive()
                case let .waiting(error), let .failed(error):
                    finish(.failure(LinkError.network(error, reason: connection.currentPath?.unsatisfiedReason)))
                case .cancelled: finish(.failure(LinkError.closed))
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Introduction.answerLimit) { [weak self] data, _, _, _ in
            guard let self, !isFinished else { return }
            guard let data, !data.isEmpty else { return finish(.failure(LinkError.closed)) }
            answer += [UInt8](data)
            do {
                if let link = try Introduction.link(from: answer) { finish(.success(link)) } else { receive() }
            } catch {
                finish(.failure(LinkError.protocolViolation))
            }
        }
    }

    private func finish(_ result: Result<PairingLink, any Error>) {
        guard !isFinished else { return }
        isFinished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }
}
