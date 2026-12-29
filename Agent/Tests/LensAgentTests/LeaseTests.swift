import Foundation
import Testing
@testable import LensSampling
@testable import LensWire
@testable import LensWork

private func names(_ text: String...) -> [ResourceName] { text.map { ResourceName($0)! } }
private func process(_ pid: Int32) -> ProcessKey { ProcessKey(pid: pid, started: 7) }
private func agent(_ pid: Int32) -> Claimant { Claimant(owner: process(pid), agent: process(pid), agentKind: "codex") }

private func temporaryFolder() -> String {
    let path = NSTemporaryDirectory() + "lens-work-\(UUID().uuidString)"
    try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return path
}

private extension LeaseTable {
    /// The macros cannot wrap a mutating call.
    mutating func isGranted(_ request: LeaseRequest, _ claimant: Claimant, id: UInt64 = .random(in: 1...1000), ticket: UInt64? = nil) -> Bool {
        if case .granted = take(request, for: claimant, now: 100, id: id, ticket: ticket) { true } else { false }
    }
}

// MARK: Rules

@Test func resourceNamesAreCheckedAndCompared() {
    #expect(ResourceName("simulator:ABC-1") == ResourceName("Simulator:abc-1"))
    #expect(ResourceName("port:3000")?.port == 3000)
    #expect(ResourceName("build:shop")?.kind == .build)
    #expect(ResourceName("anything")?.kind == nil)
    for bad in ["", "a b", ":x", "a;b", "a$(b)", "имя", String(repeating: "a", count: 201)] { #expect(ResourceName(bad) == nil) }
}

@Test func aLeaseIsTakenByOneAtATime() {
    var table = LeaseTable()
    let first = table.isGranted(LeaseRequest(names("build"), task: "a"), agent(1)), second = table.isGranted(LeaseRequest(names("BUILD"), task: "a"), agent(2))
    #expect(first && !second)
    // The same agent and task is let in again, another task of the same agent is not.
    let again = table.isGranted(LeaseRequest(names("build"), task: "a", duration: 5000), agent(1)), other = table.isGranted(LeaseRequest(names("build"), task: "b"), agent(1))
    #expect(again && !other)
    #expect(table.claims.count == 1 && table.claims[0].expiresAt == 5100)
    // Two commands of one task do not share, but one started under the other does.
    var run = LeaseTable()
    let command = LeaseRequest(names("build"), task: "a", isCommand: true)
    let outer = run.isGranted(command, agent(1), id: 5), parallel = run.isGranted(command, agent(1))
    var inner = agent(1)
    inner.inherited = [5]
    let nested = run.isGranted(command, inner)
    #expect(outer && !parallel && nested && run.claims.count == 1)
}

@Test func severalResourcesAreTakenTogetherOrNotAtAll() {
    var table = LeaseTable()
    let one = table.isGranted(LeaseRequest(names("b"), task: "x"), agent(1)), both = table.isGranted(LeaseRequest(names("a", "b"), task: "y"), agent(2))
    #expect(one && !both)
    #expect(table.claims.count == 1)
}

@Test func slotsNeedTheConsentOfEveryHolder() {
    var table = LeaseTable()
    let two = LeaseRequest(names("build"), task: "x", limit: 2)
    let results = [table.isGranted(two, agent(1)), table.isGranted(two, agent(2)), table.isGranted(two, agent(3))]
    #expect(results == [true, true, false])
    var shared = LeaseTable()
    let read = LeaseRequest(names("db"), task: "x", limit: Claim.shared)
    let readers = [shared.isGranted(read, agent(1)), shared.isGranted(read, agent(2)), shared.isGranted(LeaseRequest(names("db"), task: "x"), agent(3))]
    #expect(readers == [true, true, false])
}

@Test func theQueueIsFirstComeFirstServed() {
    var table = LeaseTable()
    let request = LeaseRequest(names("build"), task: "x")
    _ = table.isGranted(request, agent(1))
    table.wait(request, for: agent(2), process: process(22), now: 100, until: 200, id: 2000)
    table.wait(request, for: agent(3), process: process(33), now: 100, until: 200, id: 3000)
    _ = table.release([], task: nil, for: agent(1))
    let stranger = table.isGranted(request, agent(4)), last = table.isGranted(request, agent(3), ticket: 3000), first = table.isGranted(request, agent(2), ticket: 2000)
    #expect(!stranger && !last && first)
    #expect(table.claims.map(\.state) == [.waiting, .held])
}

@Test func claimsEndWithTheirOwnerAndTheirTime() {
    var table = LeaseTable()
    _ = table.isGranted(LeaseRequest(names("a"), task: "x", duration: 10), agent(1))
    _ = table.isGranted(LeaseRequest(names("b"), task: "x", duration: 1000), agent(2))
    _ = table.isGranted(LeaseRequest(names("c"), task: "x", duration: 1000), agent(3))
    table.prune(now: 110) { $0.pid != 2 }
    #expect(table.claims.map(\.owner.pid) == [3])
}

@Test func aLeaseTakenByForceIsReportedToItsOwner() {
    var table = LeaseTable()
    let request = LeaseRequest(names("a"), task: "x")
    _ = table.isGranted(request, agent(1))
    let left = table.release(names("a"), task: nil, for: agent(2))
    #expect(left.isEmpty && table.claims.count == 1)
    let taken = table.revoke(names("a"), by: "Codex")
    let granted = table.isGranted(request, agent(2))
    #expect(taken.count == 1 && granted)
    let notices = table.takeNotices(for: agent(1)), second = table.takeNotices(for: agent(1))
    #expect(notices.map(\.revokedBy) == ["Codex"] && second.isEmpty)
}

@Test func aNamedTaskReplacesTheOneBefore() {
    var table = LeaseTable()
    table.announce("one", for: agent(1), duration: 100, now: 1, id: 1)
    table.announce("two", for: agent(1), duration: 100, now: 1, id: 2)
    let report = WorkReport(sessions: [.init(kind: "codex", pid: 1)], claims: table.claims)
    #expect(report.task(of: 0) == "two" && table.claims.count == 1)
    table.announce("", for: agent(1), duration: 100, now: 1, id: 3)
    #expect(table.claims.isEmpty)
}

// MARK: Between processes

@Suite(.serialized) struct LeaseBookTests {
    let folder = temporaryFolder()
    var book: LeaseBook { LeaseBook(folder: folder) }

    /// The program built beside the tests. Swift Testing runs outside of the test bundle, so the
    /// place comes from the bundle that is loaded, or else from the folder of the package.
    private let program: String = {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../.build/debug").standardizedFileURL
        let folders = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() } + [package]
        return folders.map { $0.appendingPathComponent("memory-lens-agent").path }.first(where: FileManager.default.isExecutableFile) ?? ""
    }()

    private func start(_ arguments: [String], program: String? = nil) throws -> (process: Process, output: Pipe) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: program ?? self.program)
        process.arguments = arguments
        process.environment = ["MEMORY_LENS_LEASES": folder, "PATH": "/usr/bin:/bin", "HOME": folder]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        return (process, output)
    }

    private func run(_ arguments: [String]) throws -> (status: Int32, text: String) {
        let (process, output) = try start(arguments)
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    private func wait(for condition: () -> Bool) -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            usleep(10_000)
        }
        return false
    }

    /// Forty processes ask at the same moment. Each holds the lease for a moment, and never two at once.
    @Test func onlyOneProcessGetsIn() throws {
        let commands = try (0..<40).map { try start(["lease", "run", "build", "--task", "t\($0)", "--", "/bin/sleep", "3"]) }
        let statuses = commands.map { command in
            _ = command.output.fileHandleForReading.readDataToEndOfFile()
            command.process.waitUntilExit()
            return command.process.terminationStatus
        }
        #expect(statuses.filter { $0 == 0 }.count == 1)
        #expect(statuses.filter { $0 == 75 }.count == 39)
    }

    /// Everybody waits for a turn, and a counter without a lock of its own comes out right.
    @Test func turnsNeverOverlap() throws {
        let counter = folder + "/counter"
        try "0".write(toFile: counter, atomically: true, encoding: .utf8)
        let script = "n=$(cat '\(counter)'); sleep 0.02; echo $((n + 1)) > '\(counter)'"
        let commands = try (0..<15).map { try start(["lease", "run", "counter", "--task", "t\($0)", "--wait", "60", "--", "/bin/sh", "-c", script]) }
        for command in commands {
            command.process.waitUntilExit()
            #expect(command.process.terminationStatus == 0)
        }
        #expect(try String(contentsOfFile: counter, encoding: .utf8) == "15\n")
        #expect(book.read().isEmpty)
    }

    @Test func aCrashFreesTheLeaseAndWakesTheNext() throws {
        let holder = try start(["lease", "run", "build", "--task", "long", "--", "/bin/sleep", "60"])
        #expect(wait { !book.read().isEmpty })
        let next = try start(["lease", "run", "build", "--task", "next", "--wait", "30", "--", "/usr/bin/true"])
        #expect(wait { book.read().contains { $0.state == .waiting } })
        let before = Date()
        kill(holder.process.processIdentifier, SIGKILL)
        next.process.waitUntilExit()
        #expect(next.process.terminationStatus == 0)
        #expect(Date().timeIntervalSince(before) < 2)
    }

    /// The app can take a waiting agent out of the queue. It must not get in line again.
    @Test func thePersonCanEndAWait() throws {
        let holder = try start(["lease", "run", "build", "--task", "long", "--", "/bin/sleep", "60"])
        defer { holder.process.terminate() }
        #expect(wait { !book.read().isEmpty })
        let waiter = try start(["lease", "take", "build", "--task", "next", "--wait", "30"])
        #expect(wait { book.read().contains { $0.state == .waiting } })
        try book.free(try #require(book.read().first { $0.state == .waiting }).id, by: "the person")
        let text = String(decoding: waiter.output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        waiter.process.waitUntilExit()
        #expect(waiter.process.terminationStatus == 75 && text.contains("your wait for build was ended by the person"))
        #expect(book.read().count == 1)
    }

    @Test func waitingEndsInTimeAndCostsNothing() throws {
        let holder = try start(["lease", "run", "build", "--task", "long", "--", "/bin/sleep", "60"])
        defer { holder.process.terminate() }
        #expect(wait { !book.read().isEmpty })
        let before = Date(), waiter = try start(["lease", "run", "build", "--task", "next", "--wait", "2s", "--json", "--", "/usr/bin/true"])
        let text = String(decoding: waiter.output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        waiter.process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(before)
        #expect(waiter.process.terminationStatus == 75)
        #expect(elapsed > 1.9 && elapsed < 4)
        #expect(text.contains(#""granted":false"#) && text.contains(#""task":"long""#))
        #expect(book.read().allSatisfy { $0.state == .held })
    }

    @Test func aCommandKeepsItsStatusAndItsArguments() throws {
        #expect(try run(["lease", "run", "a", "-t", "x", "--", "/bin/sh", "-c", "echo \"$1|$MEMORY_LENS_TASK\"; exit 7", "sh", "two words"]) == (7, "two words|x\n"))
        #expect(try run(["lease", "run", "a", "-t", "x", "--", "/no/such/program"]).status == 2)
        #expect(try run(["lease", "take", "a"]).status == 2)
        #expect(try run(["lease", "take", "a b", "-t", "x"]).status == 2)
        #expect(book.read().isEmpty)
    }

    /// The test program stands in for an agent: leases belong to the process that runs the command.
    @Test func aLeaseBelongsToTheCallerNotToTheCommand() throws {
        #expect(try run(["lease", "take", "port:3000", "--task", "Server"]).status == 0)
        let claim = try #require(book.read().first)
        #expect(claim.owner == Processes.key(claim.owner.pid) && claim.task == "Server")
        #expect(Processes.chain(from: getpid()).contains { $0.key == claim.owner })
        #expect(try run(["who", "port:3000", "--json"]).text.contains(#""evidence":"lease""#))
        #expect(try run(["lease", "release", "port:3000"]).status == 0)
        #expect(book.read().isEmpty)
    }

    /// A whole machine in small: an agent, a program that left its process tree, and the end of the agent.
    @Test func detachedProgramsReturnToTheirAgent() throws {
        let holder = try start(["lease", "run", "build", "--task", "long", "--", "/bin/sleep", "60"])
        defer { holder.process.terminate() }
        #expect(wait { !book.read().isEmpty })
        // A shell with the name of an agent leaves a waiting program behind. Its parent is then launchd.
        let agent = folder + "/claude"
        try FileManager.default.createSymbolicLink(atPath: agent, withDestinationPath: "/bin/bash")
        let script = "export CLAUDECODE=1 CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=abc; ('\(program)' lease run build --task Mine --wait 60 -- /usr/bin/true &); sleep 60; exit"
        let session = try start(["-c", script], program: agent)
        defer { session.process.terminate() }
        #expect(wait { book.read().contains { $0.state == .waiting } })
        let claim = try #require(book.read().first { $0.state == .waiting })
        #expect(claim.agent?.pid == session.process.processIdentifier && claim.agentKind == "claude-code")

        let watch = WorkWatch(book: book)
        let running = try #require(watch.report().sessions.first { $0.pid == session.process.processIdentifier })
        #expect(running.kind == "claude-code" && running.state == .running && running.detached == [claim.owner.pid])
        // `terminate()` would end the programs below it too.
        kill(session.process.processIdentifier, SIGKILL)
        session.process.waitUntilExit()
        let left = try #require(watch.report().sessions.first { $0.detached.contains(claim.owner.pid) })
        #expect(left.state == .ended && left.pid == 0 && left.kind == "claude-code")
        kill(claim.owner.pid, SIGTERM)
    }

    /// A program started by nobody we know becomes the work of the agent that marks it.
    @Test func anAgentMarksWhatItDidNotStart() throws {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/bin/sleep")
        server.arguments = ["60"]
        try server.run()
        defer { server.terminate() }
        let base = try #require(realpath(folder, nil).map { String(cString: $0) })
        let pid = server.processIdentifier, work = base + "/work", agent = folder + "/codex"
        try FileManager.default.createDirectory(atPath: work + "/inside", withIntermediateDirectories: true)
        try Data(repeating: 7, count: 3 << 20).write(to: URL(fileURLWithPath: work + "/inside/data"))
        try FileManager.default.createSymbolicLink(atPath: agent, withDestinationPath: "/bin/bash")
        let session = try start(["-c", "'\(program)' lease mark \(pid) --task Search --folder '\(work)'; '\(program)' lease mark $$ --task Self; '\(program)' lease mark --task Home --folder ~; sleep 60; exit"], program: agent)
        defer { session.process.terminate() }
        #expect(wait { book.read().contains(where: \.isMark) })
        usleep(500_000)
        let marks = book.read().filter(\.isMark)
        #expect(marks.map(\.task) == ["Search"] && marks[0].processes.map(\.pid) == [pid])
        #expect((3 << 20...4 << 20).contains(marks[0].folderBytes) && marks[0].measuredAt > 0)

        let watch = WorkWatch(book: book), report = watch.report()
        let index = try #require(report.sessions.firstIndex { $0.pid == session.process.processIdentifier })
        #expect(report.sessions[index].detached == [pid])
        #expect(report.task(of: index) == "Search")
        #expect(watch.sessions(workingOn: work + "/inside").contains(index) && watch.sessions(workingOn: work).contains(index))
        // The hook of an agent names its task, unless the agent did.
        let hook = try start(["-c", "echo '{\"prompt\":\"Make the search faster please\"}' | '\(program)' hook prompt; sleep 60; exit"], program: agent)
        defer { hook.process.terminate() }
        #expect(wait { book.read().contains { $0.isSuggested && $0.task == "Make the search faster please" && $0.agent?.pid == hook.process.processIdentifier } })

        // Nobody else may have it, and without an agent there is nobody to mark it for.
        let other = Claimant(owner: process(5), agent: process(5), agentKind: "codex")
        let refused = try book.change { table, now in table.mark(marks[0].processes, [], task: "x", for: other, duration: 60, now: now, id: 9) }
        #expect(refused.map(\.task) == ["Search"])
    }

    @Test func leasesRunOut() throws {
        #expect(try run(["lease", "take", "a", "--task", "x", "--for", "1s"]).status == 0)
        #expect(book.read().count == 1)
        usleep(2_100_000)
        #expect(book.read().isEmpty)
    }

    @Test func aFolderOfSomebodyElseIsNotTrusted() throws {
        chmod(folder, 0o755)
        #expect(throws: WorkError.self) { try book.change { table, _ in table.claims.removeAll() } }
        #expect(book.read().isEmpty)
    }

    @Test func aDamagedFileIsAnEmptyOne() throws {
        try Data("MLW1 nonsense".utf8).write(to: URL(fileURLWithPath: folder + "/leases"))
        #expect(book.read().isEmpty)
        #expect(try run(["lease", "take", "a", "--task", "x"]).status == 0)
    }
}

// MARK: Attribution

private func facts(_ arguments: [String], program: String? = nil, marks: [String: String] = [:]) -> ProcessFacts {
    var facts = ProcessFacts()
    facts.arguments = arguments
    facts.program = program ?? arguments[0]
    facts.marks = marks
    return facts
}

@Test func codingAgentsAreRecognized() {
    func kind(_ arguments: String...) -> CodingAgent? { CodingAgent.recognize(name: "x", facts: facts(arguments)) }
    #expect(kind("claude") == .claude)
    #expect(kind("/Users/x/.local/share/claude/versions/2.1.358", "--continue") == .claude)
    #expect(kind("node", "--no-warnings", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js") == .claude)
    #expect(kind("/opt/homebrew/bin/codex", "app-server") == .codex)
    #expect(kind("node", "/usr/local/bin/gemini") == .gemini)
    #expect(kind("/usr/bin/python3", "/home/x/.local/bin/aider") == .aider)
    // Tools and other programs with similar names.
    #expect(CodingAgent.recognize(name: "claude", facts: facts(["ugrep", "-r", "x"], program: "claude")) == nil)
    #expect(kind("/Applications/Claude.app/Contents/MacOS/Claude") == nil)
    #expect(kind("node", "server.js", "codex") == nil)
    #expect(kind("codex-code-mode-host") == nil)
}

@Test func theEnvironmentNamesTheInnerAgent() {
    #expect(Origin(["CLAUDECODE": "1", "CLAUDE_PID": "42", "CLAUDE_CODE_SESSION_ID": "s", "AI_AGENT": "claude-code_2-1_agent"])?.pid == 42)
    #expect(Origin(["CLAUDECODE": "1", "CLAUDE_PID": "42", "CODEX_THREAD_ID": "t"])?.kind == "codex")
    #expect(Origin(["AI_AGENT": "newcomer_1-0"])?.kind == "newcomer")
    #expect(Origin([:]) == nil)
    var read = ProcessFacts()
    read.readMarks(ArraySlice("API_KEY=secret\0CLAUDE_PID=9\0AI_AGENT=x\0PATH=/bin\0".utf8))
    #expect(read.marks == ["CLAUDE_PID": "9", "AI_AGENT": "x"])
}

@Test func simulatorsAndPortsAreRead() {
    let udid = "1B0F1C3A-0000-4444-8888-ABCDEF012345"
    let simulator = WorkWatch.device("launchd_sim", facts(["launchd_sim", "/nowhere/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist"]))
    #expect(simulator?.0 == ResourceName("simulator:\(udid)"))
    #expect(WorkWatch.device("qemu-system-aarch64", facts(["qemu", "-port", "5554", "-avd", "Pixel_9"]))?.1 == "Pixel 9")
    #expect(WorkWatch.identifiers(["xcodebuild", "-destination", "platform=iOS Simulator,id=\(udid)"]) == [udid])
    #expect(WorkWatch.identifiers(["1B0F1C3A-0000-4444-8888", "x"]).isEmpty)
    let table = """
      sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
       0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5511 1 0 100 0 0 10 0
       1: 0100007F:1F91 0100007F:0050 01 00000000:00000000 00:00000000 00000000  1000        0 5512 1 0 100 0 0 10 0
    """
    let listeners = Processes.listeners(ArraySlice(table.utf8))
    #expect(listeners.map(\.port) == [8080] && listeners.map(\.socket) == ["5511"])
}

@Test func thisProcessIsReadLikeAnyOther() throws {
    let me = try #require(Processes.entry(getpid()))
    #expect(me.parent == getppid() && me.user == getuid())
    #expect(Processes.all().contains { $0.key == me.key })
    #expect(Processes.isAlive(me.key) && !Processes.isAlive(ProcessKey(pid: getpid(), started: 1)))
    let now = UInt64(Date.now.timeIntervalSince1970)
    #expect(Processes.startTime(me.key) <= now + 1 && Processes.startTime(me.key) + 3600 > now)
    #expect(Processes.folder(getpid()) == FileManager.default.currentDirectoryPath)
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    let port = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Bool in
            bind(descriptor, pointer, size) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, pointer, &size) == 0
        }
    } ? UInt16(bigEndian: address.sin_port) : 0
    #expect(port > 0 && Processes.ports(getpid()).contains(port))
}

@Test func usageCountsEveryProcessOnce() {
    let report = WorkReport(
        sessions: [.init(kind: "claude-code", pid: 10, detached: [50]), .init(kind: "codex", pid: 20)],
        devices: [.init(resource: ResourceName("simulator:X")!, name: "iPhone", pid: 70)],
        claims: [Claim(id: 1, resources: names("build"), task: "x", owner: process(12), isCommand: true, agent: process(10), since: 0, expiresAt: 9),
                 Claim(id: 2, resources: names("simulator:x"), task: "y", owner: process(20), agent: process(20), since: 0, expiresAt: 9)])
    func item(_ pid: Int32, _ parent: Int32, _ memory: UInt64) -> WorkUsage.Process { .init(pid: pid, parent: parent, name: "p\(pid)", memory: memory, cpu: 0.5, gpu: pid == 21 ? 0.25 : nil) }
    // Codex (20) runs under Claude Code (10), but its memory is its own.
    let usage = WorkUsage(report, processes: [item(1, 0, 1), item(10, 1, 100), item(11, 10, 10), item(12, 11, 1), item(13, 12, 1), item(20, 11, 1000),
                                              item(21, 20, 1), item(50, 1, 7), item(51, 50, 7), item(70, 1, 500), item(71, 70, 5), item(99, 1, 9999)])
    #expect(usage.sessions.map(\.memory) == [126, 1001] && usage.sessions.map(\.processes) == [6, 2])
    #expect(usage.devices.map(\.memory) == [505])
    #expect(usage.sessions.map(\.gpu) == [nil, 0.25])
    #expect(usage.claims[1]?.memory == 2 && usage.claims[2]?.memory == 505)
}

@Test func marksTellTasksApart() {
    var table = LeaseTable()
    func mark(_ pids: [Int32], _ task: String, _ folders: [String] = []) { _ = table.mark(pids.map(process), folders, task: task, for: agent(1), duration: 50, now: 100, id: .random(in: 1...1000)) }
    mark([10], "one", ["/a"])
    mark([11], "one", ["/a", "/b"])
    #expect(table.claims.count == 1 && table.claims[0].processes == [process(10), process(11)] && table.claims[0].folders == ["/a", "/b"])
    // Saying the task leaves marks alone. A process goes over to the task that named it last.
    table.announce("Both", for: agent(1), duration: 50, now: 100, id: 1)
    mark([12], "two")
    mark([12, 11], "three")
    #expect(table.claims.filter(\.isMark).map(\.task) == ["one", "three"] && table.claims[0].processes == [process(10)])
    let report = WorkReport(sessions: [.init(kind: "codex", pid: 1)], claims: table.claims)
    #expect(report.task(of: 0) == "Both")
    let who = AgentsCommand.users(ofProcess: [process(20), process(11), process(12), process(1)], in: report)
    #expect(who.map(\.task) == ["three"] && who.first?.evidence == "mark")
    // A marked process below another marked one counts once.
    let usage = WorkUsage(report, processes: [(1, 0), (10, 1), (12, 1), (11, 12), (20, 11)].map { .init(pid: $0.0, parent: $0.1, name: "p", memory: 5, cpu: nil) })
    #expect(table.claims.filter(\.isMark).map { usage.claims[$0.id]?.memory } == [5, 15])
    #expect(table.unmark(task: "one", for: agent(1)).count == 1 && table.unmark(task: nil, for: agent(2)).isEmpty)
    #expect(table.unmark(task: nil, for: agent(1)).map(\.task) == ["three"] && table.claims.count == 1)
}

@Test func exitedProcessesCannotReappearInAMarkWithAReusedPID() {
    var table = LeaseTable()
    _ = table.mark([process(10)], ["/work"], task: "project", for: agent(1), duration: 100, now: 1, id: 8)
    _ = table.mark([process(11)], [], task: "job", for: agent(1), duration: 100, now: 1, id: 9)
    table.prune(now: 2) { [process(1), ProcessKey(pid: 11, started: 12)].contains($0) }
    #expect(table.claims.map(\.task) == ["project"])
    #expect(table.claims.first?.processes.isEmpty == true && table.claims.first?.folders == ["/work"])
}

// MARK: Wire

private let builder: WorkReport.Session = {
    var session = WorkReport.Session(kind: "claude-code", pid: 4123, startedAt: 1_800_000_000, folder: "~/Проекты/shop", detached: [77, 5], ports: [3000, 8080])
    (session.diskRead, session.diskWritten, session.buildBytes) = (0, 5 << 20, 9 << 30)
    session.builds = [.init(path: "~/Проекты/shop/target", allocated: 7 << 30, scannedAt: 1_800_000_000)]
    return session
}()

private let marked: Claim = {
    var claim = Claim(id: 3, resources: [], task: "Поиск", owner: ProcessKey(pid: 4123, started: 1 << 60), agent: ProcessKey(pid: 4123, started: 1 << 60), since: 5, expiresAt: 10)
    (claim.processes, claim.folders) = ([ProcessKey(pid: 77, started: 9)], ["~/search"])
    (claim.folderBytes, claim.measuredAt) = (3 << 30, 1_800_000_000)
    return claim
}()

private let sample = WorkReport(
    sessions: [builder,
               .init(kind: "codex", state: .ended, detached: [9])],
    devices: [.init(resource: ResourceName("simulator:ABC")!, name: "iPhone 17 Pro · iOS 27.1", pid: 900, users: [0])],
    claims: [Claim(id: 1 << 62, resources: names("simulator:ABC", "build"), task: "Экран входа", limit: 2, owner: ProcessKey(pid: 4123, started: 1 << 60),
                   agent: ProcessKey(pid: 4123, started: 1 << 60), agentKind: "claude-code", folder: "~/shop", since: 5, expiresAt: 10),
             Claim(id: 2, state: .waiting, resources: names("build"), task: "", owner: ProcessKey(pid: 1, started: 1), since: 5, expiresAt: 10), marked],
    isLimited: true)

@Test func workReportsSurviveARoundTrip() throws {
    var sample = sample
    sample.hasGraphicsRates = true
    sample.sessions[0].listeners = [.init(port: 3000, pid: 77, project: "Магазин")]
    sample.traffic = [3: .init(read: 1 << 20, written: 0)]
    let bytes = AgentMessage.work(sample).encoded()
    guard case let .work(report) = try AgentMessage(bytes) else { Issue.record("not a report"); return }
    #expect(report == sample)
    var legacy = bytes
    legacy[1] &= 1
    guard case let .work(older) = try AgentMessage(legacy) else { Issue.record("not a report"); return }
    #expect(!older.hasGraphicsRates && older.isLimited == sample.isLimited)
    for length in 1..<bytes.count { #expect(throws: WireError.self) { try AgentMessage(Array(bytes[..<length])) } }
}

@Test func diskRatesKeepSmallTransfersAndCoalesceNoise() {
    #expect(WorkWatch.rate(0, milliseconds: 3000) == 0)
    #expect(WorkWatch.rate(1, milliseconds: 3000) == 1)
    #expect(WorkWatch.rate(8192, milliseconds: 2000) == 4096)
    #expect(WorkWatch.rate(8195, milliseconds: 2000) == 4096)
    #expect(WorkWatch.rate(3 << 20, milliseconds: 3000) == 1 << 20)
}

@Test func commandUsageIsReportedOutsideAnAgentSession() throws {
    let command = Claim(id: 5, resources: names("build"), task: "Compile", owner: process(10), isCommand: true, since: 1, expiresAt: .max)
    var report = WorkReport(claims: [command])
    report.traffic[5] = .init(read: 0, written: 1024)
    let usage = WorkUsage(report, processes: [.init(pid: 11, parent: 10, name: "swiftc", memory: 100, cpu: 0.003, gpu: 0)])
    let json = AgentsCommand.json(report, usage).encoded
    let who = AgentsCommand.users(ofProcess: [process(11), process(10)], in: report)
    #expect(who.map(\.task) == ["Compile"] && who.first?.evidence == "lease")
    #expect(AgentsCommand.users(ofProcess: [ProcessKey(pid: 10, started: 88)], in: report).isEmpty)
    #expect(json.contains(#""cpuCores":0.003"#) && json.contains(#""diskWrittenBytesPerSecond":1024"#))
    #expect(AgentsCommand.text(report, usage).contains("CPU 0.3%, GPU 0%"))
}

/// A later version may add fields to a claim and to the end of a report.
@Test func newerFieldsArePassedOver() throws {
    var plain = WireWriter()
    sample.claims[0].write(to: &plain)
    var reader = WireReader(plain.bytes)
    let record = try reader.data()
    var newer = WireWriter()
    newer.data(record + [1, 2, 3])
    sample.claims[1].write(to: &newer)
    var both = WireReader(newer.bytes)
    let first = try Claim.read(from: &both), second = try Claim.read(from: &both)
    #expect(first == sample.claims[0] && second == sample.claims[1])
    guard case let .work(report) = try AgentMessage(AgentMessage.work(sample).encoded() + [9, 9]) else { Issue.record("not a report"); return }
    #expect(report == sample)
    // A claim in a state from the future is left out, not misread.
    var strange = record
    strange[9] = 77
    var unknown = WireWriter()
    unknown.data(strange)
    var last = WireReader(unknown.bytes)
    #expect(try Claim.read(from: &last) == nil)
}

/// What versions up to 2.3 do with the new topic: they know topics 1 to 4 and skip the others.
@Test func anOlderAgentStillServesTheOtherTopics() throws {
    let bytes = ClientMessage.subscribe(Subscription([.system: 3000, .processes: 3000, .work: 3000])).encoded()
    var reader = WireReader(bytes)
    _ = try reader.byte()
    _ = try reader.byte()
    var topics: [UInt8] = []
    for _ in 0..<(try reader.count(minimumSize: 2)) {
        let topic: UInt8 = try reader.integer(), interval: UInt32 = try reader.integer()
        if (1...4).contains(topic), interval > 0 { topics.append(topic) }
    }
    #expect(topics == [1, 2] && reader.remaining == 0)
}

// MARK: Installer

@Suite struct SkillTests {
    let home = temporaryFolder()

    private func make(_ path: String) { try! FileManager.default.createDirectory(atPath: home + "/" + path, withIntermediateDirectories: true) }
    private func tree() -> [String: String] {
        (FileManager.default.enumerator(atPath: home)?.allObjects as? [String] ?? []).reduce(into: [:]) {
            $0[$1] = (try? String(contentsOfFile: home + "/" + $1, encoding: .utf8)) ?? "folder"
        }
    }

    @Test func theSkillInsideIsTheOneInTheRepository() throws {
        for skill in Skill.all(isApp: true) {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../skills/\(skill.name)/SKILL.md")
            #expect(try String(contentsOf: file, encoding: .utf8) == skill.source, "\(skill.name)")
        }
    }

    @Test func installingTwiceAndRemovingLeavesNoTrace() throws {
        make(".claude/skills/other")
        make(".codex")
        make(".agents/skills")
        try "mine".write(toFile: home + "/.claude/skills/other/SKILL.md", atomically: true, encoding: .utf8)
        try "model = 1".write(toFile: home + "/.codex/config.toml", atomically: true, encoding: .utf8)
        let before = tree(), installer = SkillInstaller(program: "/Applications/Memory Lens.app/x", home: home)
        #expect(installer.targets().map(\.state) == [.missing, .missing])
        #expect(installer.targets().map(\.agents) == [["Claude Code"], ["Codex"]])
        #expect(tree() == before)
        #expect(try installer.install().map(\.state) == [.current, .current])
        let installed = tree()
        #expect(try installer.install().map(\.state) == [.current, .current])
        #expect(tree() == installed)
        let text = try #require(installed[".claude/skills/memory-lens-leases/SKILL.md"])
        #expect(text.hasPrefix("---\nname: memory-lens-leases\n") && text.contains("`'/Applications/Memory Lens.app/x'`"))
        #expect(try installer.remove().count == 2)
        #expect(tree() == before)
        #expect(try installer.remove().isEmpty)
    }

    @Test func automaticUpdatesRespectMissingAndEditedCopies() throws {
        make(".codex")
        make(".claude")
        let previous = SkillInstaller(program: "/old", home: home)
        let current = SkillInstaller(program: "/new", home: home)
        #expect(try current.install(onlyUpdating: true).map(\.state) == [.missing, .missing])
        _ = try previous.install()
        let custom = home + "/.claude/skills/memory-lens-leases/SKILL.md"
        try "custom skill".write(toFile: custom, atomically: true, encoding: .utf8)
        #expect(try current.install(onlyUpdating: true).map(\.state) == [.foreign, .current])
        #expect(try String(contentsOfFile: custom, encoding: .utf8) == "custom skill")
        let shared = ".agents/skills/memory-lens-leases/SKILL.md"
        #expect(tree()[shared]?.hasPrefix(current.body) == true)
        #expect(current.body.contains("tyto lease run") && current.body.contains("mojo-run"))
        try FileManager.default.removeItem(atPath: home + "/" + shared)
        #expect(try current.install(onlyUpdating: true).map(\.state) == [.foreign, .missing])
        #expect(tree()[shared] == nil)
    }

    /// Folders that were made for the skill go with it, also after an update in between.
    @Test func foldersMadeForTheSkillAreRemovedToo() throws {
        make(".claude")
        make(".copilot")
        let before = tree()
        _ = try SkillInstaller(program: "/old", home: home).install()
        let installer = SkillInstaller(program: "/new", home: home)
        _ = try installer.install()
        #expect(tree()[".agents/skills/memory-lens-leases"] == "folder")
        _ = try installer.remove()
        #expect(tree() == before)
    }

    @Test func anOldCopyIsUpdatedAndAChangedOneIsKept() throws {
        make(".claude")
        _ = try SkillInstaller(program: "/old", home: home).install()
        let installer = SkillInstaller(program: "/new", home: home), file = home + "/.claude/skills/memory-lens-leases/SKILL.md"
        let legacy = try String(contentsOfFile: file, encoding: .utf8)
            .replacingOccurrences(of: "Installed by Tyto. `tyto skill remove`", with: "Installed by Memory Lens. `memory-lens skill remove`")
        try legacy.write(toFile: file, atomically: true, encoding: .utf8)
        #expect(installer.targets().map(\.state) == [.outdated])
        #expect(try installer.install().map(\.state) == [.current])
        let changed = try String(contentsOfFile: file, encoding: .utf8).replacingOccurrences(of: "# Leases between coding agents", with: "# My own local rules")
        try changed.write(toFile: file, atomically: true, encoding: .utf8)
        #expect(try installer.install().map(\.state) == [.foreign])
        #expect(try installer.remove().isEmpty)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == changed)
    }

    @Test func aLinkMadeByHandIsLeftAlone() throws {
        make(".claude/skills")
        make("work/skill")
        try FileManager.default.createSymbolicLink(atPath: home + "/.claude/skills/memory-lens-leases", withDestinationPath: home + "/work/skill")
        let installer = SkillInstaller(program: "/x", home: home)
        #expect(try installer.install().map(\.state) == [.foreign])
        #expect(tree()["work/skill/SKILL.md"] == nil)
    }

    @Test func automaticUpdatesUseStableCommandsAndRespectLinkedParents() throws {
        #expect(SkillInstaller.isInstalledProgram("/Applications/Tyto.app/Contents/Helpers/tyto", home: home))
        #expect(!SkillInstaller.isInstalledProgram("/Volumes/Tyto/Tyto.app/Contents/Helpers/tyto", home: home))
        #expect(!SkillInstaller.isInstalledProgram("/tmp/unpacked/tyto", home: home))
        let unsafe = SkillInstaller(program: "/tmp/example\nthird line", home: home)
        #expect(!unsafe.body.contains("third line"))
        make(".codex")
        make(".agents")
        make("external")
        try FileManager.default.createSymbolicLink(atPath: home + "/.agents/skills", withDestinationPath: home + "/external")
        let installer = SkillInstaller(program: "/new", home: home)
        #expect(try installer.install().map(\.state) == [.foreign])
        #expect(tree()["external/memory-lens-leases/SKILL.md"] == nil)
    }

    @Test func withoutAgentsNothingIsWritten() throws {
        let installer = SkillInstaller(program: "/x", home: home)
        #expect(try installer.install().isEmpty)
        #expect(tree().isEmpty)
    }
}
