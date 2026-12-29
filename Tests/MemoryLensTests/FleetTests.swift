import Foundation
@testable import LensAgentCore
import LensWire
import Network
import Testing
@testable import MemoryLensCore
@testable import MemoryLensFleet


// Tests never ask for system credentials or write to the system approval store.
private final class FleetTestApprovals: OwnerApprovals, @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [String: String] = [:]
    func matches(_ receipt: ApprovalReceipt) -> Bool {
        lock.withLock { digests[receipt.key] == receipt.digest }
    }
    func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws {
        lock.withLock { digests[receipt.key] = entry.decision == .allowed ? receipt.digest : nil }
    }
}

/// An agent on a loopback port, stepping on its own thread.
private final class TestAgent: @unchecked Sendable {
    let store: StateStore
    let host: HostRecord
    private let lock = NSLock()
    private var stopping = false
    private let done = DispatchSemaphore(value: 0)

    init(_ name: String, port: UInt16 = 0, directory: String? = nil) throws {
        store = try StateStore(directory: directory ?? temporaryDirectory().path, approvals: FleetTestApprovals())
        nonisolated(unsafe) let server = try AgentServer(store: store, port: port, addresses: ["127.0.0.1"], name: name)
        host = HostRecord(key: server.publicKey, name: name, port: server.port, addresses: ["127.0.0.1"])
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopping }) { server.step(limit: 20) }
            done.signal()
        }
    }

    func link() throws -> PairingLink {
        let invitation = try store.invite()
        return PairingLink(host: host, token: invitation.token, expiresAt: invitation.expiresAt)
    }

    func stop() {
        lock.withLock { stopping = true }
        done.wait()
    }
}

private func temporaryDirectory() -> URL { FileManager.default.temporaryDirectory.appending(path: "lens-\(UUID().uuidString)") }

@MainActor private func makeFleet(_ name: String, at directory: URL = temporaryDirectory()) throws -> Fleet {
    let fleet = try Fleet(storage: FleetStorage(directory: directory), deviceName: name)
    fleet.discoversMachines = false  // tests must not reach out to real machines
    fleet.isActive = true
    return fleet
}

@MainActor private func eventually(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out: \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct FleetTests {
    @Test func aWarmLinkWaitsForFreshDiskDataBeforeAddingItToTotals() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fleet = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Local")
        fleet.discoversMachines = false
        fleet.add(HostRecord(key: Array(repeating: 3, count: 32), name: "Remote", port: 1, addresses: []), isShared: false)
        let machine = try #require(fleet.machines.first)
        let gib: UInt64 = 1 << 30
        var sample = SystemSample(uptimeMilliseconds: 10, total: gib, anonymous: 0, compressed: 0, wired: 0,
                                  files: 0, free: gib, diskTotal: 100 * gib, diskFree: gib)
        machine.change(to: .online)
        machine.demand = .opened(.disk)
        machine.record(sample)
        #expect(fleet.totals.disk.used == 99 * gib)
        machine.demand = Demand()
        machine.demand = .opened(.disk)
        #expect(!machine.hasLiveReading && machine.sample != nil && fleet.totals.disk.machines == 0)
        sample.diskReclaimable = 40 * gib
        machine.record(sample)
        #expect(machine.hasLiveReading && fleet.totals.disk.used == 59 * gib)
        machine.invalidatePendingReadings()
        #expect(fleet.totals.disk.machines == 0)
    }

    @Test func aLocalNetworkDenialIsDifferentFromRefusalByTheAgent() {
        let error = LinkError.network(.posix(.ENETDOWN), reason: .localNetworkDenied)
        #expect(error == .localNetworkDenied)
        #expect(error.explanation.contains("Локальная сеть"))
        #expect(LinkError.network(.posix(.ENETDOWN), reason: .notAvailable) != error)
        #expect(LinkError.network(.posix(.EPERM), reason: nil) != error)
        #expect(LinkError.wrongAgent.priority > error.priority && error.priority > LinkError.timedOut.priority)
    }

    #if os(macOS)
    @Test func controlStartsOffAndTerminalDecisionsReachAnOpenWindow() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try TestAgent("Control", directory: directory.path)
        defer { agent.stop() }
        let fleet = try makeFleet("Requesting Mac")
        defer { fleet.isActive = false }
        let machine = try await fleet.pair(try agent.link())
        fleet.opened = [machine.id: .memory]
        try await eventually("viewer has a process list") { machine.control != nil && machine.snapshot != nil }
        let connection = try #require(machine.link)
        #expect(machine.control == ControlStatus())
        #expect(machine.snapshot?.groups.flatMap(\.processes).allSatisfy { $0.controlTarget == nil } == true)
        try await machine.askForControl(.processes)
        guard case let .pending(code) = machine.control?.processes else { Issue.record("missing local request"); return }
        #expect(machine.control?.files == .off)
        let temporaryState = ["--state", directory.path]
        try AgentCommand.control(.init(["control", "allow", code, "--non-interactive"] + temporaryState), using: agent.store)
        let staged = try #require(try agent.store.controlEntries().first { $0.id == code })
        let grant = try #require(staged.candidate(now: UInt64(Date().timeIntervalSince1970)))
        #expect(machine.control?.processes.granted == false)
        try agent.store.approvals.confirm(ApprovalReceipt(grant, directory: agent.store.directory), entry: grant, channel: .terminal)
        try await eventually("grant and refreshed identities") {
            machine.control?.processes.granted == true && machine.snapshot?.groups.flatMap(\.processes).contains { $0.controlTarget != nil } == true
        }
        #expect(machine.link === connection)
        try await machine.askForControl(.files)
        guard case let .pending(files) = machine.control?.files else { Issue.record("missing file request"); return }
        #expect(files != code)
        try AgentCommand.control(.init(["control", "deny", files] + temporaryState), using: agent.store)
        try AgentCommand.control(.init(["control", "revoke", code] + temporaryState), using: agent.store)
        machine.refresh()
        try await eventually("both rights closed") {
            machine.control?.files == .denied && machine.control?.processes == .denied
                && machine.snapshot?.groups.flatMap(\.processes).allSatisfy { $0.controlTarget == nil } == true
        }
        try await machine.askForControl(.files)
        guard case let .pending(newCode) = machine.control?.files else { Issue.record("Missing silent retry"); return }
        #expect(newCode != files)
        let queued = try agent.store.controlEntries().filter { $0.scope == .files }
        #expect(queued.count == 1 && queued.first?.id == newCode)
        #expect(machine.link === connection)
        fleet.isActive = false
        #expect(machine.control == nil)
    }

    @Test func aHiddenComputerListDoesNotConnectOrDisturbAnOpenMachine() async throws {
        let a = try TestAgent("A"), b = try TestAgent("B")
        defer { a.stop(); b.stop() }
        let folder = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Pair in a separate session, then simulate launching with a saved list.
        let setup = try makeFleet("Setup", at: folder)
        try await setup.pair(try a.link())
        try await setup.pair(try b.link())
        setup.isActive = false
        let fleet = try Fleet(storage: FleetStorage(directory: folder), deviceName: "Mac")
        fleet.discoversMachines = false
        fleet.showsOverview = false
        let first = try #require(fleet.machines.first { $0.name == "A" })
        let second = try #require(fleet.machines.first { $0.name == "B" })
        #expect(fleet.machines.allSatisfy { $0.worker == nil })
        fleet.opened = [first.id: .memory]
        fleet.isActive = true
        defer { fleet.isActive = false }
        try await eventually("an open detail window") { first.snapshot != nil }
        #expect(second.worker == nil && second.link == nil)
        let firstConnection = try #require(first.link)
        fleet.showsOverview = true
        try await eventually("a summary without process details") { second.memory != nil }
        #expect(second.demand == .overview(every: .seconds(5)))
        #expect(!second.fillsGaps && second.snapshot == nil)
        let connection = try #require(second.link)
        fleet.showsOverview = false
        #expect(second.demand == Demand())
        #expect(first.demand == .opened(.memory) && first.link === firstConnection)
        fleet.showsOverview = true
        #expect(second.link === connection)
        fleet.showsOverview = false
        fleet.closeIdleConnections()
        #expect(second.link == nil && second.worker == nil)
        fleet.reconnect()
        #expect(second.worker == nil && first.link === firstConnection)
        fleet.opened = [:]
        #expect(first.demand == Demand())
        fleet.closeIdleConnections()
        #expect(fleet.machines.allSatisfy { $0.link == nil && $0.worker == nil })
    }
    #endif

    @Test func chartsShareARecentHistoryRequestUntilTheNextMinute() async throws {
        let agent = try TestAgent("charts")
        defer { agent.stop() }
        let fleet = try makeFleet("Client")
        defer { fleet.isActive = false }
        let machine = try await fleet.pair(try agent.link())
        try await eventually("overview") { machine.memory != nil }
        let start = machine.nextRequest
        async let cpu: Void = machine.updateRecent()
        async let gpu: Void = machine.updateRecent()
        _ = await (cpu, gpu)
        #expect(machine.nextRequest == start + 1)
        #expect(machine.recentCheckedMinute != nil && machine.recentRead == nil)
        machine.recentCheckedMinute = 0
        await machine.updateRecent()
        #expect(machine.nextRequest == start + 2)
        fleet.isActive = false
        #expect(machine.recentCheckedMinute == nil)
    }

    @Test func refreshTargetsOnlyTheRequestedDiskAndReconnectsAfterResume() async throws {
        let a = try TestAgent("A"), b = try TestAgent("B")
        defer { a.stop(); b.stop() }
        let fleet = try makeFleet("Client")
        defer { fleet.isActive = false }
        let first = try await fleet.pair(try a.link())
        let second = try await fleet.pair(try b.link())
        fleet.opened = [first.id: .disk]
        try await eventually("both capacities") { first.sample?.diskFree != nil && second.sample?.diskFree != nil }
        #expect(!first.demand.isCoarse && first.demand.intervals == [.system: .seconds(5)])
        #expect(first.snapshot == nil)
        let other = second.refreshID
        let before = first.refreshID
        let previous = first.sampledAt
        await fleet.refreshAndWait(first)
        #expect(first.refreshID == before + 1 && second.refreshID == other)
        #expect(first.sampledAt != previous)
        #expect(first.snapshot == nil)
        let next = first.refreshID
        await fleet.refreshAndWait()
        #expect(first.refreshID == next + 1 && second.refreshID == other + 1)
        fleet.isActive = false
        let paused = first.refreshID
        fleet.refresh()
        #expect(first.refreshID == paused && !first.isOnline)
        fleet.isActive = true
        try await eventually("new session invalidates disk list") { first.isOnline && first.refreshID > paused }
    }

    @Test func streamsMemoryAndProcessesOfAPairedMachine() async throws {
        let agent = try TestAgent("mini")
        defer { agent.stop() }
        let fleet = try makeFleet("Mac")
        defer { fleet.isActive = false }
        let machine = try await fleet.pair(try agent.link())
        #expect(fleet.home == machine.id)
        try await eventually("overview") { machine.memory != nil }
        #expect(machine.snapshot == nil)  // nobody asked for processes yet
        #expect(fleet.totals.memory.total == machine.memory?.physical.total)
        // Bars ask for the record once and leave the stream alone.
        let demand = machine.demand
        fleet.overviewShowsLoad = true
        #expect(machine.fillsGaps && machine.demand == demand)
        fleet.showsOverview = false
        #expect(!machine.fillsGaps)
        fleet.showsOverview = true

        fleet.opened = [machine.id: .overview]
        #expect(machine.fillsGaps)  // its bars need the last minutes too
        try await eventually("processes") { machine.snapshot != nil }
        #expect(machine.snapshot?.groupID(containing: getpid()) != nil)
        fleet.opened = [machine.id: .cpu]
        try await eventually("cores") { machine.cores.count == machine.info?.cores }
        #expect(machine.work == nil)  // only its own section asks for it
        fleet.opened = [machine.id: .agents]
        try await eventually("coding agents") { machine.work != nil }
        #expect(machine.knowsWork == true && machine.workProblem == nil)
        var replies: [DiskReply] = []
        machine.browse("") { replies.append($0) }
        // The agent runs inside this test, which is not a program that can list disks.
        try await eventually("an answer about disks") { !replies.isEmpty }
        await machine.updateHistory(isLong: false)
        await machine.updateRecent()
        #expect(machine.recent.points.count == machine.day.points.count)
        #expect(machine.day.minutesPerPoint == 1)
        let details = await machine.inspect(getpid())
        #expect(details?.pid == getpid())
    }

    @Test func aPhonePairedWithTheHomeSeesEveryMachine() async throws {
        let home = try TestAgent("home"), box = try TestAgent("box")
        defer { home.stop(); box.stop() }
        let mac = try makeFleet("Mac"), phone = try makeFleet("iPhone")
        defer { mac.isActive = false; phone.isActive = false }
        try await mac.pair(try home.link())
        try await mac.pair(try box.link())
        try await eventually("the home learns both machines") { (try? home.store.hosts().count) == 2 }

        try await phone.pair(try await mac.invitation())
        try await eventually("the phone reads both machines") {
            phone.machines.count == 2 && phone.machines.allSatisfy { $0.memory != nil }
        }

        // Removing a machine on one device removes it on the other.
        let boxID = Hex.encode(box.host.key)
        mac.remove(boxID)
        try await eventually("the phone forgets the box") { phone.machine(boxID) == nil }
        #expect(phone.machines.count == 1)

        // A device shut out of the home is shut out for good.
        let device = try #require(mac.devices.first { $0.name == "iPhone" })
        mac.revoke(device)
        try await eventually("the phone is turned away") { phone.machines.first?.state == .offline(.rejected(.notPaired)) }
    }

    @Test func anUnconfirmedDeviceIsNotAddedToTheReportedRoster() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fleet = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Local")
        fleet.discoversMachines = false
        let home = HostRecord(key: Array(repeating: 1, count: 32), name: "A", port: 1, addresses: [])
        let other = HostRecord(key: Array(repeating: 2, count: 32), name: "B", port: 1, addresses: [])
        fleet.add(home, isShared: false)
        fleet.add(other, isShared: true)
        let primary = try #require(fleet.machines.first)
        let secondary = try #require(fleet.machines.last)
        fleet.home = primary.id
        primary.roster = Roster(hosts: [], devices: [
            DeviceRecord(key: Array(repeating: 3, count: 32), name: "Phone", pairedAt: 1),
        ])
        let empty = Roster(hosts: [], devices: [])
        secondary.roster = empty
        secondary.change(to: .online)
        fleet.synchronize(secondary, empty)
        fleet.synchronize(secondary, empty)
        #expect(secondary.roster == empty)
        #expect(fleet.pendingDeviceUpdates[secondary.id]?.count == 1)
        try await eventually("pending change cleared on disconnection") { fleet.pendingDeviceUpdates.isEmpty }
        #expect(secondary.roster == empty)
    }

    @Test func aNewDeviceWaitsForTheHomeOfTheOthers() async throws {
        let home = try TestAgent("home"), other = try TestAgent("other")
        defer { home.stop(); other.stop() }
        let phone = try makeFleet("iPhone"), tablet = try makeFleet("iPad")
        defer { phone.isActive = false; tablet.isActive = false }
        let id = try await phone.pair(try home.link()).id
        #expect(phone.home == id && phone.isSettled)

        tablet.readShared = { SharedFleet(home: id, hosts: []) }
        let first = try await tablet.pair(try other.link()).id
        #expect(tablet.home == nil && !tablet.isSettled)
        // The list is read as soon as the search ends, not the next time the app opens.
        try home.store.put(HostRecord(key: [UInt8](repeating: 7, count: 32), name: "pi", port: 7717, addresses: ["127.0.0.1"]))
        tablet.isChoosingHome = true
        try await tablet.pair(try home.link())
        #expect(tablet.home == id && tablet.isSettled)
        try await eventually("the list arrives") { tablet.machine(id)?.roster != nil }
        #expect(tablet.machines.count == 2)
        tablet.isChoosingHome = false
        tablet.settleHome()
        #expect(tablet.machines.count == 3)

        // A device that already started a list of its own comes back.
        tablet.readShared = { nil }
        tablet.setHome(first)
        tablet.readShared = { SharedFleet(home: id, hosts: []) }
        #expect(!tablet.isSettled)
        tablet.followSharedHome()
        #expect(tablet.home == id)
        try await eventually("the home knows both machines") { Set(phone.machines.map(\.id)).isSuperset(of: [id, first]) }
    }

    @Test func reconnectsAfterAnAgentRestarts() async throws {
        let directory = temporaryDirectory()
        let first = try TestAgent("mini", directory: directory.path)
        let fleet = try makeFleet("Mac")
        defer { fleet.isActive = false }
        let machine = try await fleet.pair(try first.link())
        try await eventually("online") { machine.memory != nil }
        first.stop()
        try await eventually("offline") { !machine.isOnline }
        let second = try TestAgent("mini", port: first.host.port, directory: directory.path)
        defer { second.stop() }
        try await eventually("online again") { machine.isOnline }
    }

    @Test func listSurvivesARelaunchAndADamagedFileIsKept() async throws {
        let agent = try TestAgent("mini")
        defer { agent.stop() }
        let directory = temporaryDirectory()
        let fleet = try makeFleet("Mac", at: directory)
        let id = try await fleet.pair(try agent.link()).id
        fleet.isActive = false
        let again = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Mac")
        #expect(again.machines.map(\.id) == [id] && again.home == id && again.publicKey == fleet.publicKey)

        let file = directory.appending(path: "machines.json")
        try Data("{ damaged".utf8).write(to: file)
        let damaged = try Fleet(storage: FleetStorage(directory: directory), deviceName: "Mac")
        damaged.save()
        #expect(damaged.storageError != nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ damaged")
    }

    @Test func aSpentLinkAndAStrangerAreExplained() async throws {
        let agent = try TestAgent("mini"), other = try TestAgent("other")
        defer { agent.stop(); other.stop() }
        let link = try agent.link()
        try await makeFleet("A").pair(link)
        await #expect(throws: LinkError.rejected(.badToken)) { try await makeFleet("B").pair(link) }
        // The address now belongs to another machine.
        var moved = try agent.link()
        moved.host.port = other.host.port
        await #expect(throws: LinkError.wrongAgent) { try await makeFleet("C").pair(moved) }
    }
}

@Test(.timeLimit(.minutes(1))) func introductionsToNobodyFailQuietly() async throws {
    let agent = try TestAgent("mini")
    defer { agent.stop() }
    await withTaskGroup(of: Bool.self) { group in
        for index in 0..<400 {
            // Closed ports, an agent that refuses loopback, and tasks cancelled half way.
            let port = index % 3 == 0 ? agent.host.port : UInt16(1 + index % 60)
            group.addTask {
                let attempt = Task { try await Introducer.introduce(to: "127.0.0.1", port: port) }
                if index % 4 == 0 { attempt.cancel() }
                return (try? await attempt.value) == nil
            }
        }
        for await failed in group { #expect(failed) }
    }
}

@MainActor @Test func aNewMacJoinsTheExistingList() {
    #expect(Fleet.preferredHome("a", [("a", 0), ("b", 5), ("c", 4)]) == "b")
    #expect(Fleet.preferredHome("a", [("a", 0), ("b", 0)]) == "a")
    #expect(Fleet.preferredHome("a", [("a", 3), ("b", 3)]) == "a")
    #expect(Fleet.preferredHome(nil, []) == nil)
}

@Test func discoveryLooksOnlyAtOwnComputers() {
    let status = """
    {"Self":{"HostName":"mini","OS":"macOS","UserID":7,"Online":true,"TailscaleIPs":["fd7a:115c:a1e0::1","100.64.0.1"]},
     "Peer":{
      "a":{"HostName":"box","OS":"linux","UserID":7,"Online":true,"TailscaleIPs":["100.64.0.2"]},
      "b":{"HostName":"phone","OS":"iOS","UserID":7,"Online":true,"TailscaleIPs":["100.64.0.3"]},
      "c":{"HostName":"off","OS":"linux","UserID":7,"Online":false,"TailscaleIPs":["100.64.0.4"]},
      "d":{"HostName":"friend","OS":"macOS","UserID":8,"Online":true,"TailscaleIPs":["100.64.0.5"]},
      "e":{"HostName":"server","OS":"linux","UserID":7,"Online":true,"Tags":["tag:x"],"TailscaleIPs":["100.64.0.6"]}}}
    """
    #expect(TailnetDirectory.parse(Data(status.utf8)) == [
        .init(name: "mini", addresses: ["100.64.0.1", "fd7a:115c:a1e0::1"]), .init(name: "box", addresses: ["100.64.0.2"]),
    ])
    #expect(TailnetDirectory.parse(Data("{}".utf8)).isEmpty)
}

@Test func totalsAddUpOnlyWhatMachinesReport() {
    let gib: UInt64 = 1 << 30
    let server = SystemSample(uptimeMilliseconds: 1, total: 64 * gib, anonymous: 20 * gib, compressed: 0, wired: 4 * gib,
                              files: 30 * gib, free: 10 * gib, cpu: 500, diskTotal: 100 * gib, diskFree: 25 * gib,
                              gpus: [GPUSample(name: "a", utilization: 80, memoryUsed: 6 * gib, memoryTotal: 24 * gib)])
    let mac = SystemSample(uptimeMilliseconds: 1, total: 16 * gib, anonymous: 8 * gib, compressed: 2 * gib, wired: 2 * gib,
                           files: 2 * gib, free: 2 * gib, gpus: [GPUSample(name: "m", utilization: 20, memoryUsed: gib)])
    let totals = FleetTotals([(server, 2), (mac, 0)])
    #expect(totals.memory.used == 36 * gib && totals.memory.total == 80 * gib && totals.memory.machines == 2)
    #expect(totals.cpu.used == 1000 && totals.cpu.total == 2000)
    #expect(totals.disk.used == 75 * gib && totals.disk.machines == 1)
    #expect(totals.gpu.fraction == 0.5 && totals.graphicsMemory.total == 24 * gib)
    #expect(FleetTotals([]).memory.fraction == nil)
}

/// Not a check: holds a real connection so that traffic can be measured from outside.
/// `MEMORY_LENS_PROBE="LINK overview|detail|paused SECONDS"`
@Test(.enabled(if: ProcessInfo.processInfo.environment["MEMORY_LENS_PROBE"] != nil))
@MainActor func probe() async throws {
    let fields = (ProcessInfo.processInfo.environment["MEMORY_LENS_PROBE"] ?? "").split(separator: " ").map(String.init)
    let fleet = try makeFleet("probe")
    defer { fleet.isActive = false }
    let machine = try await fleet.pair(try #require(PairingLink(fields[0])))
    try await eventually("online") { machine.memory != nil }
    if fields[1] == "detail" { fleet.opened = [machine.id: .memory] }
    if fields[1] == "paused" { fleet.showsOverview = false }
    try await Task.sleep(for: .seconds(Double(fields[2])!))
    #expect(machine.isOnline)
}

@MainActor @Test func anotherDeviceTellsWhereToKnock() {
    func host(_ key: String, _ addresses: [String]) -> FleetArchive.Host { .init(key: key, name: key, port: 7717, addresses: addresses) }
    let hosts = [host("a", ["192.168.0.5", "fd7a:115c:a1e0::1", "100.64.0.1"]), host("b", ["100.64.0.2"]), host("c", ["100.64.0.3"]), host("d", ["192.168.0.9"])]
    // Known and removed machines are left out, and so is one that is not on the tailnet.
    #expect(Fleet.candidates(hosts, known: ["b"], ignored: ["c"]) == [.init(address: "100.64.0.1", port: 7717)])
}

@Test func theAgentsRecordFillsGapsInTheLiveChart() {
    let record = History(minutesPerPoint: 1, points: (90...100).map { HistoryPoint(minute: $0, cpu: 500, gpu: nil, memory: 0, swap: 0) })
    // Watched until 94:00, then again from 98:10.
    let live = Array(stride(from: 5520.0, through: 5640, by: 3)) + Array(stride(from: 5890.0, through: 6000, by: 3))
    let missing = LiveHistory.missing(from: record, live: live, since: 5430)
    #expect(missing.map(\.point.minute) == [91, 96, 97, 98])
    let all = (live + missing.map(\.time)).sorted()
    #expect(zip(all, all.dropFirst()).allSatisfy { $1 - $0 <= LiveHistory.longestStep })
    // One minute at 50 % and one at 100 % make 75 %, however many readings each has.
    #expect(LiveHistory.average([(0, 0.5), (60, 0.5), (60, 1), (90, 1), (120, 1)]) == 0.75)
}

/// The computer that keeps the list was slow to answer a new iPad, which then started a second list.
@Test func devicesShareOneListWithoutLosingMachines() {
    func host(_ key: String, _ address: String) -> FleetArchive.Host { .init(key: key, name: key, port: 7717, addresses: ["192.168.0.5", address], lastAddress: "x", isShared: true) }
    let phone = SharedFleet(home: "a", hosts: [host("c", "100.64.0.3"), host("a", "100.64.0.1"), host("b", "192.168.0.7")])
    // Sorted, without what differs between devices or cannot be reached over the tailnet.
    #expect(phone.hosts.map(\.key) == ["a", "c"] && phone.hosts.allSatisfy { $0.lastAddress == nil && !$0.isShared && $0.addresses.count == 1 })
    let tablet = SharedFleet(home: "a", hosts: [host("d", "100.64.0.4")])
    #expect(tablet.adding(phone, except: ["c"]).hosts.map(\.key) == ["a", "d"])
    #expect(phone.adding(phone, except: []) == phone)
}

@Test func sshAddressesAreReadAndCannotSmuggleOptions() {
    #expect(SSHAddress("ssh://alice@build:2222")?.arguments(running: "connect").dropLast().suffix(6) == ["-p", "2222", "-l", "alice", "--", "build"])
    for text in ["ssh://build", "ssh://alice@build", "ssh://alice@[fd7a::1]:22", "ssh://build:2222"] { #expect(SSHAddress(text)?.text == text) }
    for text in ["build", "ssh://", "ssh://-oProxyCommand=x", "ssh://-x@build", "ssh://a b", "ssh://build:0", "ssh://build:x", "ssh://a;b@c", "ssh://build/$(x)"] {
        #expect(SSHAddress(text) == nil, "\(text)")
    }
}
