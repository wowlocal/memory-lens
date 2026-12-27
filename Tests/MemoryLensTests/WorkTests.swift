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

    @Test func placesHoldStillWhileSizesChangeALittle() throws {
        let report = WorkReport(sessions: [.init(kind: "codex", pid: 10, startedAt: 1, folder: "~/a"), .init(kind: "codex", pid: 20, startedAt: 2, folder: "~/b")])
        #expect(try board(report, [(10, 1, "codex", 100), (20, 1, "codex", 120)]).agents.map(\.title) == ["a", "b"])
        #expect(try board(report, [(10, 1, "codex", 100), (20, 1, "codex", 900)]).agents.map(\.title) == ["b", "a"])
    }

    @Test func aQuietMachineIsEmpty() throws {
        #expect(try board(WorkReport(), [(1, 0, "launchd", 1)]).isEmpty)
    }
}
