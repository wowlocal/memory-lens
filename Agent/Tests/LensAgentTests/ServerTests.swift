import Foundation
import Testing
@testable import LensAgentCore
@testable import LensDisk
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

    init(diskProgram: String? = nil) throws {
        store = try temporaryStore()
        nonisolated(unsafe) let server = try AgentServer(store: store, port: 0, addresses: ["127.0.0.1"], name: "test")
        server.diskProgram = diskProgram
        #if os(macOS)
        // A test must never present the real user's app.
        server.requestSnapshotReview = { true }
        #endif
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
    func hangUp() { shutdown(descriptor, SHUT_RDWR) }

    func write(_ bytes: [UInt8]) { #expect(Darwin.send(descriptor, bytes, bytes.count, 0) == bytes.count) }

    /// Nil when the agent closed the connection.
    func read() -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? Array(buffer[..<count]) : nil
    }

    private var waiting: [AgentMessage] = []

    /// Greets the agent. Its answer waits in `next`.
    func handshake(agent: [UInt8], identity: IdentityKey, token: [UInt8]? = nil, known: [UInt8] = [], revision: UInt64 = 1) throws {
        var initiator = NoiseInitiator(identity: identity, remote: agent)
        let hello = ClientMessage.hello(revision: revision, name: "tester", token: token, known: known)
        let greeting = try initiator.start(payload: hello.encoded())
        write([UInt8(greeting.count >> 8), UInt8(greeting.count & 255)] + greeting)
        var answer: [UInt8] = []
        while answer.count < 2 || answer.count < 2 + (Int(answer[0]) << 8 | Int(answer[1])) {
            guard let bytes = read() else { throw AgentError("closed during the handshake") }
            answer += bytes
        }
        let opened = try initiator.finish(Array(answer[2...]))
        channel = opened.channel
        try accept(opened.payload)
    }

    private func accept(_ record: [UInt8]) throws {
        waiting += try Envelope.open(record, limit: Wire.agentMessageLimit).map { try AgentMessage($0) }
    }

    func send(_ message: ClientMessage) throws { write(try channel!.seal(Envelope.seal([message.encoded()]))) }

    func next() throws -> AgentMessage? {
        while waiting.isEmpty {
            if let record = try channel!.next(limit: Wire.agentMessageLimit) {
                try accept(record)
            } else {
                guard let bytes = read() else { return nil }
                channel!.receive(bytes)
            }
        }
        return waiting.removeFirst()
    }

    /// Skips messages until one matches.
    func first<T>(_ match: (AgentMessage) -> T?) throws -> T? {
        while let message = try next() { if let value = match(message) { return value } }
        return nil
    }
}

extension Client {
    static func paired(with agent: RunningAgent, identity: IdentityKey = IdentityKey(), token: [UInt8]? = nil,
                       revision: UInt64 = 1) throws -> Client {
        let client = try Client(port: agent.port)
        try client.handshake(agent: agent.key, identity: identity, token: try token ?? agent.store.invite().token, revision: revision)
        guard case let .welcome(info)? = try client.next() else { throw AgentError("not welcomed") }
        #expect(info.name == "test" && info.port == agent.port)
        return client
    }

    func action(_ id: UInt64, _ command: ControlCommand) throws -> ControlReply {
        try send(.control(request: id, command))
        let reply: ControlReply? = try first { message in
            guard case let .control(request, result) = message, request == id else { return nil }
            return result
        }
        return try #require(reply, "No reply to control request \(id)")
    }
}

@Suite(.serialized) struct ServerTests {
    #if os(macOS)
    @Test func processRightsAreExplicitLocalAndSpecificToOneDevice() throws {
        let server = try RunningAgent()
        defer { server.stop() }
        let identity = IdentityKey()
        let client = try Client.paired(with: server, identity: identity, revision: Wire.revision)
        let observer = try Client.paired(with: server, revision: Wire.revision)
        try observer.send(.subscribe(.init()))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["120"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let pid = child.processIdentifier
        let start = try #require(KernelProcesses.read().first(where: { $0.pid == pid })?.started)
        let action = ControlCommand.terminate([ProcessTarget(pid: pid, startID: start)], force: false)
        #expect(try client.action(1, action) == .failure(.denied))
        #expect(try client.action(2, .ask(.processes)) == .done)
        #expect(try client.action(3, action) == .failure(.denied))
        let entry = try #require(try server.store.controlEntries().first)
        #expect(entry.client == identity.publicKey)
        try server.store.decideControl(id: entry.id, allow: true)
        // The permission is pushed even when the viewer has no active streams.
        let status: ControlStatus? = try client.first { if case let .controlStatus(value) = $0 { value } else { nil } }
        #expect(status?.processes.granted == true)
        #expect(try observer.action(4, action) == .failure(.denied))
        #expect(try client.action(5, .preview("/Users/test/file")) == .failure(.denied))
        #expect(child.isRunning)
        try client.send(.subscribe(.init([.processes: 3000])))
        let frame: ProcessFrame? = try client.first { if case let .processes(value) = $0 { value } else { nil } }
        var decoder = ProcessFrameDecoder()
        try decoder.apply(#require(frame))
        #expect(decoder.processes.first { $0.pid == pid }?.startID == start)
        #expect(try client.action(6, action) == .processes([pid: .exited]))
        try server.store.decideControl(id: entry.id, allow: false)
        #expect(try client.action(7, action) == .failure(.denied))
    }

    @Test func deletionRightsNeedAnUnexpiredOneUsePreviewOnTheSameConnection() throws {
        let server = try RunningAgent()
        defer { server.stop() }
        let identity = IdentityKey()
        let client = try Client.paired(with: server, identity: identity, revision: Wire.revision)
        let other = try Client.paired(with: server, identity: identity, revision: Wire.revision)
        try other.send(.subscribe(.init()))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folder = home.appendingPathComponent("TytoTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("remove-me")
        try Data([1]).write(to: file)
        let preview = ControlCommand.preview(file.path)
        #expect(try client.action(1, preview) == .failure(.denied))
        #expect(try client.action(2, .ask(.files)) == .done)
        let entry = try #require(try server.store.controlEntries().first)
        try server.store.decideControl(id: entry.id, allow: true, root: DeletionRoot(path: folder.path, home: home.path))
        guard case let .preview(first) = try client.action(3, preview) else { Issue.record("missing preview"); return }
        #expect(try client.action(4, .delete(ticket: first.ticket)) == .failure(.expired))
        #expect(FileManager.default.fileExists(atPath: file.path))
        guard case let .preview(final) = try client.action(5, preview) else { Issue.record("missing preview"); return }
        Thread.sleep(forTimeInterval: 4.1)
        #expect(try other.action(6, .delete(ticket: final.ticket)) == .failure(.expired))
        // Extending a grant changes its instance even though its visible code stays the same.
        try server.store.decideControl(id: entry.id, allow: true, permanent: true)
        #expect(try client.action(7, .delete(ticket: final.ticket)) == .failure(.expired))
        #expect(FileManager.default.fileExists(atPath: file.path))
        guard case let .preview(fresh) = try client.action(11, preview) else { Issue.record("missing preview"); return }
        Thread.sleep(forTimeInterval: 4.1)
        #expect(try client.action(12, .delete(ticket: fresh.ticket)) == .done)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try Data([2]).write(to: file)
        #expect(try client.action(8, .delete(ticket: fresh.ticket)) == .failure(.expired))
        guard case let .preview(last) = try client.action(9, preview) else { Issue.record("missing preview"); return }
        try server.store.decideControl(id: entry.id, allow: false)
        #expect(try client.action(10, .delete(ticket: last.ticket)) == .failure(.denied))
        #expect(try Data(contentsOf: file) == Data([2]))
    }

    @Test func snapshotReviewIsRateLimitedAcrossClients() throws {
        let server = try RunningAgent()
        defer { server.stop() }
        let a = try Client.paired(with: server), b = try Client.paired(with: server)
        try a.send(.showSnapshotReview(request: 1))
        #expect(try a.first { if case .result(1, true, []) = $0 { true } else { nil } } == true)
        try b.send(.showSnapshotReview(request: 2))
        #expect(try b.first { if case .result(2, false, []) = $0 { true } else { nil } } == true)
    }

    @Test func cpuDetailIsSentOnlyToTheSubscriberLookingAtCPU() throws {
        let server = try RunningAgent()
        defer { server.stop() }
        let cpu = try Client.paired(with: server), memory = try Client.paired(with: server)
        try cpu.send(.subscribe(Subscription([.cores: 1000, .processes: 1000, .system: 1000])))
        try memory.send(.subscribe(Subscription([.processes: 1000])))
        var decoder = ProcessFrameDecoder(), other = ProcessFrameDecoder()
        let end = Clock.monotonic() + 16_000
        while Clock.monotonic() < end, decoder.attribution == nil, let message = try cpu.next() {
            if case let .processes(frame) = message { try decoder.apply(frame) }
        }
        let report = try #require(decoder.attribution)
        #expect(report.exited + (report.kernel ?? 0) <= report.busy)
        #expect(decoder.processes.first { $0.pid == 1 }?.cpu != nil)
        for _ in 0..<3 {
            if case let .processes(frame)? = try memory.next() {
                try other.apply(frame)
                #expect(other.attribution == nil)
            }
        }
    }
    #endif

    @Test func pairsAndStreams() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let client = try Client.paired(with: agent)
        try client.send(.subscribe(Subscription([.system: 500, .processes: 500])))
        var loads: [UInt64?] = []
        var decoder = ProcessFrameDecoder(), system = SystemFrameDecoder()
        var sizes: [Int] = []
        while loads.count < 3 || sizes.count < 3 {
            switch try #require(try client.next()) {
            case let .system(frame): loads.append(try system.apply(frame).cpu)
            case let .processes(frame):
                try decoder.apply(frame)
                sizes.append(frame.bytes.count)
            default: break
            }
        }
        #expect(loads.last! != nil)
        let own = decoder.processes.first { $0.pid == getpid() }
        #expect(own?.footprint != nil)
        #expect(own?.cpu != nil)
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
            try client.handshake(agent: agent.key, identity: IdentityKey(), token: token)
            guard case let .rejected(actual)? = try client.next() else { Issue.record("not rejected"); return }
            #expect(actual == reason)
            #expect(try client.next() == nil)
        }
        // Ignoring the refusal does not help.
        let client = try Client(port: agent.port)
        try client.handshake(agent: agent.key, identity: IdentityKey())
        try client.send(.subscribe(Subscription([.system: 500])))
        while let message = try client.next() { if case .system = message { Issue.record("got readings") } }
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

    @Test func aKnownGreetingIsNotRepeated() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let identity = IdentityKey()
        _ = try Client.paired(with: agent, identity: identity)
        let second = try Client(port: agent.port)
        try second.handshake(agent: agent.key, identity: identity)
        let first = try [#require(try second.next()), #require(try second.next())]
        let third = try Client(port: agent.port)
        try third.handshake(agent: agent.key, identity: identity, known: Envelope.digest(first.map { $0.encoded() }))
        guard case .unchanged? = try third.next() else { Issue.record("sent again"); return }
    }

    @Test func answersHistoryAndDetailTopics() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let client = try Client.paired(with: agent)
        try client.send(.history(request: 4, isLong: true, after: 0))
        let history = try client.first { if case let .history(4, history) = $0 { history } else { nil } }
        #expect(history?.minutesPerPoint == 15)
        try client.send(.subscribe(Subscription([.cores: 500, .graphics: 500])))
        let cores = try client.first { if case let .cores(loads) = $0 { loads } else { nil } }
        #expect((cores?.count ?? 0) > 0)
        #expect(try client.first { if case .graphics = $0 { true } else { nil } } == true)
    }

    @Test func aScanOutlivesTheConnection() throws {
        // Stands in for the disk worker: tells of some progress and then waits for `go`.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("job-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func frame(_ reply: DiskReply) -> String {
            var writer = WireWriter()
            reply.write(to: &writer)
            return ([0, 0, 0, UInt8(writer.bytes.count)] + writer.bytes).map { "\\" + String(repeating: "0", count: 3 - String($0, radix: 8).count) + String($0, radix: 8) }.joined()
        }
        let progress = DiskReply.scanning(files: 7, allocated: 8192, soFar: [.init(name: "a", isFolder: true, allocated: 8192, files: 7)])
        let answer = DiskReply.folder(.init(path: "/x", scannedAt: 1, allocated: 4096, files: 1, unreadable: 0, isPartial: false, items: [], omitted: 0, omittedBytes: 0))
        let program = folder.appendingPathComponent("worker"), starts = folder.appendingPathComponent("starts"), go = folder.appendingPathComponent("go")
        try """
        #!/bin/sh
        echo "$2 $4" >> '\(starts.path)'
        printf '\(frame(progress))'
        while [ ! -e '\(go.path)' ]; do sleep 0.05; done
        printf '\(frame(answer))'
        touch '\(folder.path)/ended'
        """.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        func started() throws -> [String] { try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").map(String.init) }

        let agent = try RunningAgent(diskProgram: program.path)
        defer { agent.stop() }
        let identity = IdentityKey(), token = try agent.store.invite().token
        func reply(_ client: Client, _ request: UInt64) throws -> DiskReply? {
            try client.first { if case .disk(request, let reply) = $0 { reply } else { nil } }
        }
        do {
            let phone = try Client.paired(with: agent, identity: identity, token: token)
            try phone.send(.disk(request: 1, path: "/x", limit: 9, refresh: true))
            #expect(try reply(phone, 1) == progress)
            phone.hangUp()
        }
        // Back again, it joins the scan and sees at once how far that got.
        do {
            let phone = try Client.paired(with: agent, identity: identity)
            try phone.send(.disk(request: 5, path: "/x", limit: 9, refresh: true))
            #expect(try reply(phone, 5) == progress)
            #expect(try started() == ["/x 1"])
            phone.hangUp()
        }
        // It ends with nobody listening. Asking for new sizes afterwards takes the ones just counted.
        Thread.sleep(forTimeInterval: 0.2)
        try Data().write(to: go)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: folder.appendingPathComponent("ended").path) { Thread.sleep(forTimeInterval: 0.05) }
        Thread.sleep(forTimeInterval: 0.2)
        let phone = try Client.paired(with: agent, identity: identity)
        try phone.send(.disk(request: 6, path: "/x", limit: 9, refresh: true))
        #expect(try reply(phone, 6) == progress)
        #expect(try reply(phone, 6) == answer)
        let runs = try started()
        #expect(runs == ["/x 1", "/x 0"])
        // An explicit stop ends the scan, so that the next request starts another.
        try FileManager.default.removeItem(at: go)
        try phone.send(.disk(request: 7, path: "/x", limit: 9, refresh: true))
        #expect(try reply(phone, 7) == progress)
        try phone.send(.disk(request: 8, path: "", limit: 0, refresh: true))
        try phone.send(.disk(request: 9, path: "/x", limit: 9, refresh: true))
        #expect(try reply(phone, 9) == progress)
        #expect(try started().count == 4)
    }

    @Test func workIsSentOnlyWhenAskedAndWhenItChanges() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        let client = try Client.paired(with: agent)
        try client.send(.subscribe(Subscription([.system: 500, .processes: 500])))
        for _ in 0..<4 { if case .work? = try client.next() { Issue.record("sent unasked") } }
        try client.send(.subscribe(Subscription([.system: 500, .work: 500])))
        var reports: [WorkReport] = [], samples = 0
        while samples < 5, let message = try client.next() {
            if case let .work(report) = message { reports.append(report) }
            if case .system = message { samples += 1 }
        }
        #expect(!reports.isEmpty)
        #expect(zip(reports, reports.dropFirst()).allSatisfy { $0 != $1 })
    }

    @Test func onlyTheTailnetIsIntroduced() throws {
        let agent = try RunningAgent()
        defer { agent.stop() }
        // Loopback is not a tailnet, whoever asks.
        let client = try Client(port: agent.port)
        client.write(Introduction.request)
        #expect(client.read() == nil)
        #expect(try agent.store.devices().isEmpty)
    }
}

@Test func tailnetOwnersAreReadStrictly() {
    func owner(_ text: String) -> Int64? { TailnetOwner.parse(Array(text.utf8))?.user }
    #expect(owner(#"{"Node":{"User":7,"Name":"a"},"UserProfile":{"ID":7,"LoginName":"x"},"CapMap":null}"#) == 7)
    #expect(owner(#"{"Node":{"User":7,"Tags":["tag:server"]},"UserProfile":{"ID":7}}"#) == nil)
    #expect(owner(#"{"Node":{"User":7},"UserProfile":{"ID":8}}"#) == nil)
    #expect(owner("peer not found") == nil)
    #expect(owner("") == nil)
}
