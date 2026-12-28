import Foundation
import LensWire
import Testing
@testable import MemoryLensCore

private let mib = UInt64(1 << 20)

@MainActor private func board(_ report: WorkReport, _ processes: [(pid: Int32, parent: Int32, name: String, size: UInt64)]) throws -> WorkBoard {
    let snapshot = try ProcessSnapshot.build(processes.map {
        ProcessRecord(pid: $0.pid, parent: $0.parent, path: "/usr/local/bin/\($0.name)", name: $0.name, footprint: $0.size * mib, compressed: 0)
    })
    return WorkBoard(report, processes: snapshot.groups.flatMap(\.processes))
}

@MainActor @Suite struct WorkBoardTests {
    private let key = ProcessKey(pid: 10, started: 1)
    private let simulator = ResourceName("simulator:AAAA")!

    @Test func aBoardTellsWhoUsesWhat() throws {
        let report = WorkReport(
            sessions: [.init(kind: "claude-code", pid: 10, startedAt: 1, folder: "~/shop", ports: [3000]), .init(kind: "codex", pid: 20, startedAt: 2, folder: "~"),
                       .init(kind: "codex", state: .ended, folder: "~/old", detached: [30])],
            devices: [.init(resource: simulator, name: "iPhone", pid: 40, users: [1]), .init(resource: ResourceName("emulator:Pixel")!, name: "Pixel", pid: 50)],
            claims: [Claim(id: 1, resources: [ResourceName("build")!], task: "Cart", owner: key, agent: key, agentKind: "claude-code", since: 1, expiresAt: .max),
                     Claim(id: 2, state: .waiting, resources: [ResourceName("build")!], task: "Search", owner: ProcessKey(pid: 21, started: 1),
                           agent: ProcessKey(pid: 20, started: 1), agentKind: "codex", since: 1, expiresAt: .max)])
        let board = try board(report, [(1, 0, "launchd", 1), (10, 1, "claude", 100), (11, 10, "node", 300), (20, 1, "codex", 50), (30, 1, "java", 700),
                                       (40, 1, "launchd_sim", 1), (41, 40, "SpringBoard", 900), (50, 1, "qemu", 2000)])
        #expect(board.agents.map(\.title) == ["Cart", "Codex"])  // the task, or for the home folder the agent
        #expect(board.agents.map(\.memory) == [400 * mib, 50 * mib])
        #expect(board.agents[0].programs.map(\.name) == ["node", "claude"] && board.agents[0].holds.map(\.title) == ["Сборка"])
        #expect(board.agents[1].task == nil)
        #expect(board.leftovers.map(\.memory) == [700 * mib])
        #expect(board.agentMemory == 1150 * mib && board.deviceMemory == 2901 * mib)

        let build = try #require(board.resources.first { $0.title == "Сборка" })
        #expect(build.users.map(\.task) == ["Cart"] && build.waiting.map(\.who) == ["Codex"])
        let phone = try #require(board.resources.first { $0.title == "iPhone" })
        #expect(phone.users.map(\.who) == ["Codex"] && phone.users[0].until == nil && phone.users[0].detail() == "задача не названа · без аренды")
        // Nobody is made up for a device that nobody is known to use. It goes last.
        #expect(board.resources.last?.title == "Pixel" && board.resources.last?.users.isEmpty == true)
    }

    @Test func aBoardShowsEachMarkedTask() throws {
        var mark = Claim(id: 5, resources: [], task: "Index", owner: key, agent: key, agentKind: "codex", since: 1, expiresAt: .max)
        (mark.processes, mark.folders) = ([ProcessKey(pid: 30, started: 1)], ["~/index"])
        let report = WorkReport(sessions: [.init(kind: "codex", pid: 10, startedAt: 1, folder: "~/shop", detached: [30])], claims: [mark])
        let agent = try #require(try board(report, [(10, 1, "codex", 100), (30, 1, "python3", 300), (31, 30, "node", 50)]).agents.first)
        #expect(agent.memory == 450 * mib && agent.parts.map(\.task) == ["Index"] && agent.parts[0].detail.hasPrefix("350,0 МиБ") && agent.parts[0].detail.hasSuffix("~/index"))
    }

    @Test func distinguishIdleFromUnknownAndShowSmallLoads() throws {
        var report = WorkReport(sessions: [.init(kind: "codex", pid: 10, folder: "~/app")])
        let rows: [(Int32, Int32, String, UInt64)] = [(10, 1, "codex", 10)]
        let first = try #require(try board(report, rows).agents.first)
        #expect(first.load == "CPU — · GPU — · диск —")
        #expect(first.subtitle.contains("PID 10"))
        report.hasGraphicsRates = true
        report.sessions[0].diskRead = 0
        report.sessions[0].diskWritten = 0
        let idle = try #require(try board(report, rows).agents.first)
        #expect(idle.gpu == 0 && idle.disk == 0 && idle.load.contains("GPU 0") && idle.load.contains("диск 0 Б/с"))

        let snapshot = try ProcessSnapshot.build([
            ProcessRecord(pid: 10, parent: 1, path: nil, name: "codex", footprint: mib, compressed: 0, cpu: 0.002, gpu: 0.003)
        ])
        let active = try #require(WorkBoard(report, processes: snapshot.groups.flatMap(\.processes)).agents.first)
        #expect(active.load.contains("CPU 0,2") && active.load.contains("GPU 0,3"))
    }

    @Test func observedPortsShowUpAndLeasesDoNotDuplicateTheirOwners() throws {
        let session = WorkReport.Session(kind: "codex", pid: 10, ports: [3000, 4000])
        let held = Claim(id: 1, resources: [ResourceName("port:3000")!], task: "Serve", owner: key,
                         agent: key, agentKind: "codex", since: 1, expiresAt: .max)
        let report = WorkReport(sessions: [session], claims: [held])
        let result = try board(report, [(10, 1, "codex", 1)])
        #expect(result.resources.map(\.id) == ["port:3000", "port:4000"])
        #expect(result.resources[0].users.map(\.claim) == [1])
        #expect(result.resources[1].users.map(\.who) == ["Codex"])
        #expect(result.resources[1].users.first?.claim == nil)
    }

    @Test func portsNameTheProjectOfTheListenerEvenForAnAgentAtHome() throws {
        var first = WorkReport.Session(kind: "codex", pid: 10, folder: "~/Developer", ports: [3000, 5432])
        first.listeners = [.init(port: 3000, pid: 11, project: "Shop"), .init(port: 5432, pid: 12, project: "")]
        let older = WorkReport.Session(kind: "claude-code", pid: 20, folder: "~/apps/Catalog", ports: [8080])
        let claim = Claim(id: 1, resources: [ResourceName("port:4000")!], task: "Search", owner: key, since: 1, expiresAt: .max)
        let result = try board(WorkReport(sessions: [first, older], claims: [claim]),
                               [(10, 1, "codex", 10), (11, 10, "node", 20), (12, 10, "postgres", 30), (20, 1, "claude", 50)])
        let ports = Dictionary(uniqueKeysWithValues: result.resources.map { ($0.id, $0) })
        let server = try #require(ports["port:3000"])
        #expect(server.title == "Shop" && server.name == "Порт 3000 · node · PID 11")
        #expect(server.copyActions.first { $0.title == "Скопировать порт" }?.text() == "3000")
        #expect(ports["port:5432"]?.title == "postgres")
        #expect(ports["port:8080"]?.title == "Catalog")
        #expect(ports["port:4000"]?.title == "Search")
    }

    @Test func aRemoteCommandDoesNotNeedALocalAgent() throws {
        let command = Claim(id: 1, resources: [ResourceName("build")!], task: "Compile", owner: key,
                            isCommand: true, since: 1, expiresAt: .max)
        var report = WorkReport(claims: [command])
        report.traffic[1] = .init(read: 1024, written: 2048)
        let result = try board(report, [(10, 1, "make", 1), (12, 10, "swiftc", 2)])
        let job = try #require(result.resources.first)
        #expect(result.agents.isEmpty && job.memory == 3 * mib && job.disk == 3072)
        #expect(job.load.contains("диск 3,0 КиБ/с") && job.users.first?.task == "Compile")
    }

    @Test func placesHoldStillWhileSizesChangeALittle() throws {
        let report = WorkReport(sessions: [.init(kind: "codex", pid: 10, startedAt: 1, folder: "~/a"), .init(kind: "codex", pid: 20, startedAt: 2, folder: "~/b")])
        #expect(try board(report, [(10, 1, "codex", 100), (20, 1, "codex", 120)]).agents.map(\.title) == ["a", "b"])
        #expect(try board(report, [(10, 1, "codex", 100), (20, 1, "codex", 900)]).agents.map(\.title) == ["b", "a"])
    }

    @Test func aQuietMachineIsEmpty() throws {
        #expect(try board(WorkReport(), [(1, 0, "launchd", 1)]).isEmpty)
    }

    @Test func copyUsesTheExactProcessesBehindTheRow() throws {
        let report = WorkReport(sessions: [
            .init(kind: "codex", pid: 10, folder: "~/my app", detached: [30], ports: [3000, 8080]),
            .init(kind: "claude-code", pid: 20)
        ], devices: [.init(resource: simulator, name: "Phone", pid: 40)])
        let state = try board(report, [(10, 1, "codex", 10), (11, 10, "build", 30), (12, 11, "tool", 20),
                                       (20, 10, "claude", 12), (21, 20, "other", 12), (30, 1, "index", 5),
                                       (31, 30, "python", 3), (40, 10, "device", 7), (41, 40, "app", 4)])
        let row = try #require(state.agents.first { $0.pid == 10 })
        let actions = Dictionary(uniqueKeysWithValues: row.copyActions.map { ($0.title, $0.text()) })
        #expect(actions["Скопировать путь"] == "~/my app")
        #expect(actions["Скопировать PID"] == "10")
        #expect(actions["Скопировать порты"] == "3000 8080")
        #expect(actions["Скопировать PID процессов"] == "11 12 10 30 31")
        let text = try #require(actions["Скопировать список процессов"])
        #expect(text.split(separator: "\n").count == 6 && row.processes == 5)
        #expect(text.contains("PID 31") && !text.contains("PID 21") && !text.contains("PID 41"))
        #expect(actions["Скопировать сведения"]?.contains("GPU —") == true)
        let summary = state.summary(machine: "Test Mac")
        #expect(summary.contains("Test Mac") && summary.contains("Claude Code") && summary.contains("Общие ресурсы"))
    }

    @Test func copyOmitsMissingValuesAndPreservesResourceCase() throws {
        let report = WorkReport(sessions: [.init(kind: "codex", state: .ended, detached: [30])],
                                devices: [.init(resource: simulator, name: "iPhone", pid: 40)])
        let state = try board(report, [(30, 1, "server", 1), (40, 1, "launchd_sim", 2)])
        let left = try #require(state.leftovers.first)
        #expect(!left.copyActions.contains { $0.title == "Скопировать PID" || $0.title == "Скопировать путь" })
        let device = try #require(state.resources.first)
        #expect(device.copyActions.first { $0.title == "Скопировать идентификатор" }?.text() == "simulator:AAAA")
        #expect(device.copyActions.first { $0.title == "Скопировать UDID" }?.text() == "AAAA")
        #expect(state.summary(machine: "Lab").contains("Осталось без агента"))
    }
}
