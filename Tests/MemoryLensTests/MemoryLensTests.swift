import Darwin
import Foundation
import Testing
@testable import MemoryLensCore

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

private func sampleSnapshot() throws -> ProcessSnapshot {
    try ProcessSnapshot.build([
        record(10, 1, "/Applications/Safari.app/Contents/MacOS/Safari", footprint: 300 * mib, compressed: 50 * mib),
        record(11, 10, "/System/Library/Frameworks/WebKit.framework/XPCServices/WebContent", footprint: 900 * mib, compressed: 10 * mib),
        record(20, 1, "/Applications/Safari Technology Preview.app/Contents/MacOS/STP", footprint: 100 * mib, compressed: 200 * mib),
        record(30, 1, "/usr/local/bin/python3", footprint: 40 * mib, compressed: nil),
    ])
}

@Test func ranksAndFiltersGroupsLikeTheApp() throws {
    let snapshot = try sampleSnapshot()
    #expect(MemoryQuery.groups(in: snapshot, metric: .compressed).map(\.name)
            == ["Safari Technology Preview", "Safari", "python3"])
    #expect(MemoryQuery.groups(in: snapshot, metric: .footprint).first?.name == "Safari")
    // Search matches group names, process names and PIDs.
    #expect(MemoryQuery.groups(in: snapshot, metric: .compressed, search: "WebContent").map(\.name) == ["Safari"])
    #expect(MemoryQuery.groups(in: snapshot, metric: .compressed, search: "30").map(\.name) == ["python3"])

    let safari = try #require(snapshot.groups.first { $0.name == "Safari" })
    #expect(MemoryQuery.processes(in: safari, sort: .footprint).map(\.id) == [11, 10])
    #expect(MemoryQuery.processes(in: safari, sort: .name).map(\.name) == ["Safari", "WebContent"])
    #expect(MemoryQuery.processes(in: safari, search: "Web", sort: .pid).map(\.id) == [11])
    let rows = MemoryQuery.processes(in: safari, sort: .parent)
    #expect(rows.map(\.id) == [10, 11])
    #expect(rows.map(\.parentPID) == [1, 10])
    #expect(rows.map(\.parentName) == [nil, "Safari"])
}

@Test func processBreakdownReconcilesTotalsAtSizeBoundaries() throws {
    let sizes: [UInt64?] = [0, 10 * mib - 1, 10 * mib, 100 * mib - 1, 100 * mib, 250 * mib, nil]
    let snapshot = try ProcessSnapshot.build(sizes.enumerated().map { index, size in
        record(Int32(index + 10), 1, "/usr/local/bin/worker", footprint: size, compressed: nil)
    })
    let group = try #require(snapshot.groups.first)
    let breakdown = ProcessBreakdown(group.processes, metric: .footprint)
    #expect(breakdown[.underTen].count == 2)
    #expect(breakdown[.tenToHundred].count == 2)
    #expect(breakdown[.hundredToTwoFifty].count == 1)
    #expect(breakdown[.twoFiftyAndUp].count == 1)
    #expect(breakdown[.twoFiftyAndUp].bytes == 250 * mib)
    #expect(breakdown.missingCount == 1)
    #expect(breakdown.processCount == group.processes.count)
    #expect(breakdown.totalBytes == group.footprint)
    #expect(breakdown.totalBytes == snapshot.footprintTotal)
    #expect(ProcessTotals(group.processes).compressed == nil)
}

@Test func looksUpGroupsByNamePathAndPID() throws {
    let groups = try sampleSnapshot().groups
    func name(_ query: String) -> String? {
        if case let .found(group) = MemoryQuery.lookup(query, in: groups) { return group.name }
        return nil
    }
    #expect(name("safari") == "Safari")  // exact name wins over partial matches
    #expect(name("/Applications/Safari Technology Preview.app") == "Safari Technology Preview")
    #expect(name("11") == "Safari")  // a PID inside the group
    #expect(name("pyth") == "python3")
    if case .ambiguous = MemoryQuery.lookup("Saf", in: groups) {} else { Issue.record("expected ambiguity") }
    if case .notFound = MemoryQuery.lookup("nothing", in: groups) {} else { Issue.record("expected no match") }
}

@Test func compactGroupListKeepsSelectionAndReconcilesItsRemainder() throws {
    let records = (1...15).map { index in
        record(Int32(index + 20), 1, "/usr/local/bin/worker-\(index)",
               footprint: UInt64(index) * mib, compressed: nil)
    }
    let snapshot = try ProcessSnapshot.build(records)
    let groups = MemoryQuery.groups(in: snapshot, metric: .footprint)
    let selected = try #require(groups.last)
    let sections = GroupListSections(ranked: groups, metric: .footprint, compact: true, pinnedID: selected.id)

    #expect(sections.leaders.count == 13)
    #expect(sections.leaders.last?.id == selected.id)
    #expect(sections.remainder.count == 2)
    #expect(sections.remainderProcessCount == 2)
    #expect(sections.remainderBytes == 5 * mib)
    let leaderBytes = sections.leaders.compactMap(\.footprint).reduce(0, +)
    #expect(leaderBytes + (sections.remainderBytes ?? 0) == snapshot.footprintTotal)

    let search = GroupListSections(ranked: groups, metric: .footprint, compact: false, pinnedID: selected.id)
    #expect(search.leaders.map(\.id) == groups.map(\.id))
    #expect(search.remainder.isEmpty)
}

@Test func appCommandsRoundTrip() {
    let request = AppCommand.Request(metric: .footprint, search: "py", group: "Xcode", refresh: true)
    #expect(AppCommand.Request(userInfo: request.userInfo) == request)
    var launched = request
    launched.refresh = false
    #expect(AppCommand.Request(arguments: ["/x/MemoryLens", "-NSFoo", "YES"] + request.arguments) == launched)
}

@Test func terminatesAndEscalates() throws {
    let polite = Process()
    polite.executableURL = URL(fileURLWithPath: "/bin/sleep")
    polite.arguments = ["30"]
    let stubborn = Process()
    stubborn.executableURL = URL(fileURLWithPath: "/bin/bash")
    stubborn.arguments = ["-c", "trap '' TERM; while :; do sleep 0.1; done"]
    try polite.run()
    try stubborn.run()
    Thread.sleep(forTimeInterval: 0.3)

    let results = ProcessTerminator.terminate(
        [polite.processIdentifier, stubborn.processIdentifier], force: false, escalateAfter: 0.5
    )
    let byPID = Dictionary(uniqueKeysWithValues: results.map { ($0.pid, $0) })
    #expect(byPID[polite.processIdentifier]?.outcome == .exited)
    #expect(byPID[polite.processIdentifier]?.forced == false)
    #expect(byPID[stubborn.processIdentifier]?.outcome == .exited)
    #expect(byPID[stubborn.processIdentifier]?.forced == true)
    #expect(ProcessTerminator.protectionReason(1) != nil)
}
