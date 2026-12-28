import Foundation
import LensWire
@testable import MemoryLensCore
@testable import MemoryLensFleet
import Testing

/// What keeps lists smooth: less work, and none of it under a finger.
@MainActor struct SmoothnessTests {
    @Test func oldConnectionCannotOverwriteNewReadingsAfterScrolling() throws {
        let machine = RemoteMachine(host: HostRecord(key: [2], name: "test", port: 1, addresses: []))
        let gate = StillGate()
        gate.isMoving = true
        machine.publish(gate: gate) { $0.cores = [11] }
        machine.record(try snapshot(), gate: gate)
        machine.stop()
        machine.cores = [88]
        gate.isMoving = false
        #expect(machine.cores == [88] && machine.snapshot == nil)
        machine.publish(gate: gate) { $0.cores = [72] }
        #expect(machine.cores == [72])
    }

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

    @Test func aReadingCanArriveBeforeTheLoopResumes() {
        let gate = StillGate()
        var tracking = true, seen: [String] = []
        gate.isTracking = { tracking }
        gate.perform { seen.append("history 1") }
        gate.perform(key: "rows") { seen.append("old") }
        tracking = false
        gate.perform(key: "rows") { seen.append("new") }
        gate.perform { seen.append("history 2") }
        #expect(seen == ["history 1", "new", "history 2"] && !gate.isHolding)
    }

    @Test func peaksSurviveCoalescedReadings() throws {
        let machine = RemoteMachine(host: HostRecord(key: [1], name: "test", port: 1, addresses: []))
        let memory = try #require(PhysicalMemory(total: 1000, anonymous: 800, compressed: 0, wired: 100, files: 50, free: 50))
        let gate = StillGate()
        gate.isMoving = true
        for size in [UInt64(300), 700, 200] {
            let record = ProcessRecord(pid: 8, parent: 1, path: "/bin/tool", name: "tool", footprint: size, compressed: 0)
            machine.record(try ProcessSnapshot.build([record]).reconciled(with: memory), gate: gate)
        }
        #expect(machine.snapshot == nil)
        gate.isMoving = false
        #expect(machine.snapshot?.groups.first { $0.id == "/bin/tool" }?.physical == 200)
        #expect(machine.peaks["/bin/tool"] == 700)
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
        #expect(lines[1].hasSuffix("\t/Applications/Program 300.app/Contents/MacOS/Program"))
    }

    @Test func aHelperKeepsItsOwnPathWhenCopiedWithItsGroup() throws {
        let path = "/Applications/Example App.app/Contents/MacOS/Example"
        let snapshot = try ProcessSnapshot.build([
            ProcessRecord(pid: 8, parent: 1, path: path, name: "Example", footprint: 2000, compressed: 0),
            ProcessRecord(pid: 9, parent: 8, path: "/usr/bin/helper", name: "helper", footprint: 1024, compressed: 0, cpu: 0.1, gpu: 0.21)
        ])
        let group = try #require(snapshot.groups.first { $0.name == "Example App" })
        let helper = try #require(group.processes.first { $0.id == 9 })
        #expect(helper.executablePath == "/usr/bin/helper")
        #expect(helper.listing.contains("GPU 21"))
        #expect(group.listing.contains(helper.listing) && group.listing.contains(path))
    }
}
