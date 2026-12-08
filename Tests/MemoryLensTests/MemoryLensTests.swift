import Darwin
import Testing
@testable import MemoryLens

@Test func physicalMemoryRemovesSpeculativeOverlap() throws {
    let physical = try #require(PhysicalMemory(
        total: 128, pageSize: 1, anonymousPages: 40, compressorPages: 45,
        wiredPages: 12, filePages: 26, freePages: 6, speculativePages: 2
    ))
    #expect(physical.free == 4)
    #expect(physical.files == 26)
    #expect(physical.other == 1)
    #expect(physical.anonymous + physical.compressed + physical.wired
            + physical.files + physical.other + physical.free == physical.total)
}

private let mib: UInt64 = 1_048_576

private func record(_ pid: Int32, _ parent: Int32, _ path: String?, footprint: UInt64?, compressed: UInt64?) -> ProcessRecord {
    let name = path.map { String($0.split(separator: "/").last!) } ?? "PID \(pid)"
    return ProcessRecord(pid: pid, parent: parent, path: path, name: name, footprint: footprint, compressed: compressed)
}

@Test func groupsSimulatorDescendantsAndChromeHelpers() throws {
    let snapshot = try ProcessSnapshot.build([
        record(123, 120, "/usr/libexec/webbookmarksd", footprint: 200 * mib, compressed: 100 * mib),
        record(120, 1, "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/sbin/launchd_sim",
               footprint: 2 * mib, compressed: 0),
        record(124, 123, "/usr/local/bin/child", footprint: 6 * mib, compressed: 3 * mib),
        record(200, 1, "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
               footprint: 1536 * mib, compressed: 120 * mib),
        record(250, 1, "/usr/local/bin/unrelated", footprint: mib, compressed: nil),
    ])
    let simulator = try #require(snapshot.groups.first { $0.name == "iOS Simulator" })
    let chrome = try #require(snapshot.groups.first { $0.name == "Google Chrome" })
    let other = try #require(snapshot.groups.first { $0.name == "unrelated" })
    #expect(simulator.compressed == 103 * mib)
    #expect(simulator.processes.count == 3)
    #expect(chrome.footprint == 1_610_612_736)
    if case let .app(path) = chrome.kind {
        #expect(path == "/Applications/Google Chrome.app")
    } else {
        Issue.record("Chrome should be grouped as an app bundle")
    }
    #expect(other.compressed == nil)
    #expect(snapshot.compressedTotal == 223 * mib)
    #expect(snapshot.missingCompressedCount == 1)
    #expect(snapshot.processCount == 5)
}

@Test func groupsAndroidEmulatorAndPathlessProcesses() throws {
    let snapshot = try ProcessSnapshot.build([
        record(300, 1, "/Users/me/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64",
               footprint: 4096 * mib, compressed: 10 * mib),
        ProcessRecord(pid: 0, parent: 0, path: nil, name: "kernel_task", footprint: 64 * mib, compressed: 0),
    ])
    #expect(snapshot.groups.contains { $0.id == "android-emulator" })
    #expect(snapshot.groups.contains { $0.id == "name:kernel_task" })
}

@Test func privilegedValuesFillOnlyMissingProcesses() {
    let native = [
        record(10, 1, "/usr/sbin/rootd", footprint: 5 * mib, compressed: nil),
        record(11, 1, "/usr/bin/mine", footprint: 7 * mib, compressed: 2 * mib),
        record(12, 1, "/usr/sbin/hidden", footprint: nil, compressed: nil),
    ]
    let top = PrivilegedReader.parse("""
        PID   MEM   CMPRS
        10    6M+   4M
        11    9M    9M
        12    1.5G  512K-
        """)
    let merged = ProcessSampler.merge(native, privileged: top)
    #expect(merged[0].compressed == 4 * mib)
    #expect(merged[0].footprint == 5 * mib)
    #expect(merged[1].compressed == 2 * mib)
    #expect(merged[2].footprint == 1536 * mib)
    #expect(merged[2].compressed == 512 * 1024)
}

@Test func readsLiveMacMemory() throws {
    let system = try #require(SystemMemory.read())
    #expect(system.physical.total > 0)
    #expect(system.physical.compressed <= system.physical.total)

    let records = NativeProcessReader.read()
    #expect(records.count > 50)
    #expect(records.contains { $0.pid == getpid() && $0.compressed != nil && $0.footprint != nil })
    #expect(records.filter { $0.path != nil }.count > records.count / 2)
}
