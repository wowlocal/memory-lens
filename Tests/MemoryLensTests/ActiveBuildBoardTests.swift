import LensWire
import Testing
@testable import MemoryLensCore
@testable import MemoryLensFleet

@MainActor @Suite struct ActiveBuildBoardTests {
    private let driver = ProcessKey(pid: 30, started: 100)

    private func board(_ report: WorkReport) throws -> WorkBoard {
        let rows: [(Int32, Int32, String)] = [(10, 1, "codex"), (20, 10, "sh"), (30, 20, "swift-test"),
                                             (31, 30, "swift-build"), (32, 31, "swift-frontend")]
        let snapshot = try ProcessSnapshot.build(rows.map { pid, parent, name in
            ProcessRecord(pid: pid, parent: parent, path: "/bin/\(name)", name: name,
                          footprint: 1 << 20, compressed: 0, cpu: 0.125)
        })
        return WorkBoard(report, processes: snapshot.groups.flatMap(\.processes))
    }

    @Test func aBuildWithoutALocalSessionHasNoInventedOwnerOrReleaseAction() throws {
        var report = WorkReport()
        report.activeBuilds = [.init(root: driver, tool: "swift test", launcher: "Mojo")]
        report.activeBuilds[0].traffic = .init(read: 1024, written: 2048)
        let view = try board(report)
        #expect(!view.isEmpty && view.agents.isEmpty && view.agentMemory == 0 && view.deviceMemory == 0)
        let row = try #require(view.resources.first)
        #expect(!row.isDim && row.users.isEmpty && row.waiting.isEmpty)
        #expect(row.title == "Сборка · swift test" && row.name == "PID 30 · Mojo")
        #expect(row.memory == 3 << 20 && row.cpu == 0.375 && row.disk == 3072)
        #expect(row.copyActions.first(where: { $0.title == "Скопировать PID" })?.text() == "30")
        let summary = view.summary(machine: "worker")
        #expect(summary.contains("Mojo") && summary.contains("без аренды"))
    }

    @Test func aBuildOfACodingAgentDoesNotDuplicateItsMemoryOrBorrowAnUnrelatedTask() throws {
        let agent = ProcessKey(pid: 10, started: 1)
        var report = WorkReport(sessions: [.init(kind: "codex", pid: 10, folder: "~/app")], claims: [
            Claim(id: 1, resources: [ResourceName("port:3000")!], task: "Server", owner: agent, agent: agent, since: 2, expiresAt: .max)
        ])
        report.activeBuilds = [.init(root: driver, tool: "swift test", project: "Shop", session: 0)]
        let view = try board(report)
        let row = try #require(view.resources.first { $0.buildPID == 30 })
        #expect(row.title == "Сборка · Shop" && row.name.contains("swift test"))
        #expect(row.users.first?.who == "Codex" && row.users.first?.claim == nil && row.users.first?.task == nil)
        #expect(view.agentMemory == 5 << 20 && row.memory == 3 << 20)
        report.claims.append(.init(id: 2, resources: [], task: "Login", owner: agent, agent: agent, since: 3, expiresAt: .max))
        #expect(try board(report).resources.first { $0.buildPID == 30 }?.users.first?.task == "Login")
    }

    @Test func aBuildOnlyWorkerKeepsAgentAndQueueCountsHonest() {
        let sample = SystemSample(uptimeMilliseconds: 10, total: 128, anonymous: 30, compressed: 6, wired: 4, files: 68, free: 20)
        func status(_ report: WorkReport) -> String {
            MachineStatus.reading(.agents, sample: sample, memory: nil, terms: .mac, work: report).title
        }
        var report = WorkReport()
        #expect(status(report) == "Нет активных агентов")
        report.activeBuilds = [.init(root: driver, tool: "swift build")]
        #expect(status(report) == "1 сборка")
        report.sessions.append(.init(kind: "codex", pid: 10))
        #expect(status(report) == "1 агент")
        report.claims.append(.init(id: 1, state: .waiting, resources: [ResourceName("build")!], task: "Test", owner: driver, since: 0, expiresAt: .max))
        #expect(status(report) == "В очереди 1")
    }
}
