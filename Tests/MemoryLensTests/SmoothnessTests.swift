import Foundation
@testable import MemoryLensCore
import Testing

/// What keeps lists smooth: less work, and none of it under a finger.
@MainActor struct SmoothnessTests {
    @Test func readingsWaitForAStillList() {
        let gate = StillGate(patience: 10)
        var seen: [Int] = []
        gate.perform(now: 0) { seen.append(0) }
        gate.isMoving = true
        gate.perform(key: "list", now: 1) { seen.append(1) }
        gate.perform(now: 2) { seen.append(2) }
        gate.perform(key: "list", now: 3) { seen.append(3) }
        #expect(seen == [0])
        gate.isMoving = false
        // Only the newest list, and every point of the history.
        #expect(seen == [0, 2, 3])
    }

    @Test func theLoopOpensTheGate() async throws {
        let gate = StillGate(patience: 10)
        var isTracking = true, seen = 0
        gate.isTracking = { isTracking }
        gate.perform { seen += 1 }
        #expect(seen == 0 && gate.isHolding)
        isTracking = false
        for _ in 0..<100 where gate.isHolding { try await Task.sleep(for: .milliseconds(10)) }
        #expect(seen == 1)
    }

    @Test func aLongScrollStillGetsReadings() {
        let gate = StillGate(patience: 10)
        var seen: [Int] = []
        gate.isMoving = true
        for second in 1...12 { gate.perform(key: "list", now: Double(second)) { seen.append(second) } }
        #expect(seen == [11])
        gate.isMoving = false
        #expect(seen == [11, 12])
    }

    private func snapshot() throws -> ProcessSnapshot {
        let records = (1...600).map { (number: Int) -> ProcessRecord in
            let name = "Program \(number)", cpu: Double = number % 100 == 0 ? Double(number) / 1000 : 0
            return ProcessRecord(pid: Int32(number + 100), parent: 1, path: "/Applications/\(name).app/Contents/MacOS/Program", name: name,
                                 footprint: UInt64(number) << 20, compressed: 0, cpu: cpu)
        }
        return try ProcessSnapshot.build(records)
    }

    @Test func idleProgramsAreLeftOutBeforeSorting() throws {
        let snapshot = try snapshot()
        let all = MemoryQuery.groups(in: snapshot, metric: .cpu).filter { (Metric.cpu.value($0) ?? 0) >= 1 }
        #expect(MemoryQuery.groups(in: snapshot, metric: .cpu, least: 1).map(\.id) == all.map(\.id))
        #expect(all.count == 6)
        let idle = try #require(snapshot.groups.first { $0.name == "Program 7" })
        #expect(MemoryQuery.groups(in: snapshot, metric: .cpu, least: 1, keeping: idle.id).count == 7)
        // A search finds idle programs too.
        #expect(MemoryQuery.groups(in: snapshot, metric: .cpu, search: "Program 7", least: 1).contains { $0.id == idle.id })
    }

    @Test func aGroupCanBeCopied() throws {
        let group = try #require(try snapshot().groups.first { $0.name == "Program 300" })
        let lines = group.listing.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0] == "Program 300 · /Applications/Program 300.app")
        #expect(lines[1].hasPrefix("Program 300\tPID 400\t300,0 МиБ\tCPU 30"))
    }
}
