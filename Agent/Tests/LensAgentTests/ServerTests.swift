import Foundation
import Testing
@testable import LensAgentCore
@testable import LensSampling
@testable import LensWire

/// Runs an agent on a free loopback port until the test ends.
private final class RunningAgent: @unchecked Sendable {
    let store: StateStore
    let port: UInt16
    let key: [UInt8]
    private let stopped = NSLock()
    private var isStopped = false
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        store = try temporaryStore()
        nonisolated(unsafe) let server = try AgentServer(store: store, port: 0, addresses: ["127.0.0.1"], name: "test")
        port = server.port
        key = server.publicKey
        Thread.detachNewThread { [self] in
            while !stopped.withLock({ isStopped }) { server.step(limit: 20) }
            done.signal()
        }
    }

    func stop() {
        stopped.withLock { isStopped = true }
        done.wait()
    }
}

/// A blocking client, so that the tests exercise the agent and nothing else.
private final class Client {
    let descriptor: Int32
    var channel: SecureChannel?

    init(port: UInt16) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else { throw AgentError("connect failed") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(descriptor) }

    func write(_ bytes: [UInt8]) { #expect(Darwin.send(descriptor, bytes, bytes.count, 0) == bytes.count) }

    /// Nil when the agent closed the connection.
    func read() -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? Array(buffer[..<count]) : nil
    }

    func handshake(agent: [UInt8], identity: IdentityKey) throws {
        var initiator = NoiseInitiator(identity: identity, remote: agent)
        write(try initiator.start())
        var answer: [UInt8] = []
        while answer.count < Wire.answerLength {
            guard let bytes = read() else { throw AgentError("closed during the handshake") }
            answer += bytes
        }
        channel = try initiator.finish(answer).channel
    }

    func send(_ message: ClientMessage) throws { write(try channel!.seal(message.encoded())) }

    func next() throws -> AgentMessage? {
        while true {
            if let message = try channel!.next(limit: Wire.agentMessageLimit) { return try AgentMessage(message) }
            guard let bytes = read() else { return nil }
            channel!.receive(bytes)
        }
    }

    /// Skips messages until one matches.
    func first<T>(_ match: (AgentMessage) -> T?) throws -> T? {
        while let message = try next() { if let value = match(message) { return value } }
        return nil
    }
}

extension Client {
    static func paired(with agent: RunningAgent, identity: IdentityKey = IdentityKey(), token: [UInt8]? = nil) throws -> Client {
        let client = try Client(port: agent.port)
        try client.handshake(agent: agent.key, identity: identity)
        try client.send(.hello(revision: 1, name: "tester", token: try token ?? agent.store.invite().token))
        guard case let .welcome(info)? = try client.next() else { throw AgentError("not welcomed") }
        #expect(info.name == "test" && info.port == agent.port)
        return client
    }
}

@Suite(.serialized) struct ServerTests {
    @Test func pairsAndStreams() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let client = try Client.paired(with: agent)
        try client.send(.subscribe(Subscription([.system: 500, .processes: 500])))
        var loads: [UInt64?] = []
        var decoder = ProcessFrameDecoder()
        var sizes: [Int] = []
        while loads.count < 3 || sizes.count < 3 {
            switch try #require(try client.next()) {
            case let .system(sample): loads.append(sample.cpu)
            case let .processes(frame):
                try decoder.apply(frame)
                sizes.append(frame.bytes.count)
            default: break
            }
        }
        #expect(loads.last! != nil)
        #expect(decoder.processes[getpid()]?.footprint != nil)
        #expect(decoder.processes[getpid()]?.cpu != nil)
        // Later frames carry only what changed.
        #expect(sizes[1] * 2 < sizes[0])

        try client.send(.inspect(request: 5, pid: getpid()))
        let details = try client.first { if case let .details(5, details) = $0 { details } else { nil } }
        #expect(details?.pid == getpid())
    }

    @Test func strangersLearnNothing() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        // Not even an error for noise, or for somebody who does not know the agent's key.
        let scanner = try Client(port: agent.port)
        scanner.write([UInt8]("GET / HTTP/1.1\r\n\r\n".utf8) + [UInt8](repeating: 1, count: 200))
        #expect(scanner.read() == nil)
        #expect(throws: AgentError.self) {
            try Client(port: agent.port).handshake(agent: IdentityKey().publicKey, identity: IdentityKey())
        }
    }

    @Test func unpairedDevicesAreRejected() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        for (token, reason) in [(nil, AgentMessage.Rejection.notPaired), ([UInt8](repeating: 9, count: 16), .badToken)] {
            let client = try Client(port: agent.port)
            try client.handshake(agent: agent.key, identity: IdentityKey())
            try client.send(.hello(revision: 1, name: "x", token: token))
            guard case let .rejected(actual)? = try client.next() else { Issue.record("not rejected"); return }
            #expect(actual == reason)
            #expect(try client.next() == nil)
        }
        // Skipping hello does not help.
        let client = try Client(port: agent.port)
        try client.handshake(agent: agent.key, identity: IdentityKey())
        try client.send(.subscribe(Subscription([.system: 500])))
        #expect(try client.next() == nil)
        #expect(try agent.store.devices().isEmpty)
    }

    @Test func deviceLetsInAnotherAndRevokesIt() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let mac = try Client.paired(with: agent)
        try mac.send(.invite(request: 1))
        let token = try #require(try mac.first { if case let .result(1, true, payload) = $0 { payload } else { nil } })
        let phoneKey = IdentityKey()
        let phone = try Client.paired(with: agent, identity: phoneKey, token: token)
        try phone.send(.subscribe(Subscription([.system: 500])))
        #expect(try phone.first { if case .system = $0 { true } else { nil } } == true)

        try mac.send(.revoke(request: 2, key: phoneKey.publicKey))
        #expect(try mac.first { if case .result(2, true, _) = $0 { true } else { nil } } == true)
        while try phone.next() != nil {}  // the agent hangs up
        let again = try Client(port: agent.port)
        try again.handshake(agent: agent.key, identity: phoneKey)
        try again.send(.hello(revision: 1, name: "x", token: nil))
        guard case .rejected(.notPaired)? = try again.next() else { Issue.record("still let in"); return }
    }

    @Test func hostListReachesOtherDevices() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let mac = try Client.paired(with: agent), phone = try Client.paired(with: agent)
        let host = HostRecord(key: IdentityKey().publicKey, name: "box", port: 7717, addresses: ["10.0.0.9"])
        try mac.send(.putHost(request: 1, host))
        try phone.send(.subscribe(Subscription([.system: 500])))
        #expect(try phone.first { if case let .roster(roster) = $0, roster.hosts == [host] { true } else { nil } } == true)
    }

    @Test func manyConnectionsNeverLockOutADevice() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        // Idle strangers fill every free place, and one device reconnects again and again.
        let strangers = try (0..<20).map { _ in try Client(port: agent.port) }
        let identity = IdentityKey()
        var clients: [Client] = []
        for _ in 0..<8 { clients.append(try Client.paired(with: agent, identity: identity)) }
        try clients.last!.send(.subscribe(Subscription([.system: 500])))
        #expect(try clients.last!.first { if case .system = $0 { true } else { nil } } == true)
        _ = strangers
    }
}
