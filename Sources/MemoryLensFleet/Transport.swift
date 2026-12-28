import Foundation
import Network

enum TransportEvent: Sendable {
    case ready
    case data([UInt8])
    /// The other side closed the connection in good order.
    case ended
    case failed(LinkError)
}

/// Carries the bytes of one connection. Everything happens on the queue given to `start`.
protocol Transport: AnyObject, Sendable {
    func start(on queue: DispatchQueue, handler: @escaping @Sendable (TransportEvent) -> Void)
    func send(_ bytes: [UInt8])
    func cancel()
}

final class TCPTransport: Transport, @unchecked Sendable {
    private let connection: NWConnection
    private var handler: (@Sendable (TransportEvent) -> Void)?

    init(address: String, port: UInt16) { connection = AgentLink.connection(to: address, port: port) }

    func start(on queue: DispatchQueue, handler: @escaping @Sendable (TransportEvent) -> Void) {
        self.handler = handler
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                handler(.ready)
                self?.receive()
            // `waiting` means there is no route now. The caller retries on its own schedule and when
            // the network changes, so do not hold a dead connection open.
            case let .waiting(error), let .failed(error):
                handler(.failed(.network(error, reason: self?.connection.currentPath?.unsatisfiedReason)))
            case .cancelled: handler(.failed(.closed))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, let handler else { return }
            if let data, !data.isEmpty { handler(.data([UInt8](data))) }
            if let error { return handler(.failed(.unreachable(error.localizedDescription))) }
            if isComplete { return handler(.ended) }
            receive()
        }
    }

    func send(_ bytes: [UInt8]) { connection.send(content: bytes, completion: .contentProcessed { _ in }) }

    func cancel() {
        handler = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

#if os(macOS)
/// `ssh` with `memory-lens-agent connect` at the other end.
final class SSHTransport: Transport, @unchecked Sendable {
    /// Replaced in tests.
    static var program: String {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["MEMORY_LENS_SSH"] { return path }
        #endif
        return "/usr/bin/ssh"
    }

    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var problem: [UInt8] = []
    private let address: SSHAddress
    private var hasAnswered = false

    init(_ address: SSHAddress) {
        self.address = address
        process.executableURL = URL(fileURLWithPath: Self.program)
        process.arguments = address.arguments(running: "connect")
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Writing to an ssh that is gone must be an error, not the end of the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func start(on queue: DispatchQueue, handler: @escaping @Sendable (TransportEvent) -> Void) {
        errors.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = [UInt8](file.availableData)
            if data.isEmpty { file.readabilityHandler = nil }
            queue.async { [weak self] in if let self, self.problem.count < 4096 { self.problem += data } }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = [UInt8](file.availableData)
            guard data.isEmpty else {
                return queue.async { [weak self] in
                    self?.hasAnswered = true
                    handler(.data(data))
                }
            }
            file.readabilityHandler = nil
            // What ssh complained about may arrive a moment later.
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                let text = String(decoding: self.problem, as: UTF8.self)
                handler(text.isEmpty ? .ended : .failed(.ssh(text)))
            }
        }
        do {
            try process.run()
            handler(.ready)
        } catch {
            handler(.failed(.ssh(error.localizedDescription)))
        }
    }

    func send(_ bytes: [UInt8]) { try? input.fileHandleForWriting.write(contentsOf: bytes) }

    func cancel() {
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        guard !hasAnswered else { return }
        // Silence may mean that the shared login died, for example while the Mac slept. The next
        // attempt starts with a new one.
        let closing = Process()
        closing.executableURL = URL(fileURLWithPath: Self.program)
        closing.arguments = address.closingArguments
        closing.standardError = FileHandle.nullDevice
        closing.standardOutput = FileHandle.nullDevice
        try? closing.run()
    }

    /// Runs one command of the agent and returns what it printed.
    static func output(of command: String, at address: SSHAddress) async throws -> String {
        try await Task.detached {
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = address.arguments(running: command)
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            do { try process.run() } catch { throw LinkError.ssh(error.localizedDescription) }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let problem = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw LinkError.ssh(problem) }
            return text
        }.value
    }
}
#endif
