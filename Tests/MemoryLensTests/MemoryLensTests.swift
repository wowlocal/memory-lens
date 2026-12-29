import Darwin
import Foundation
import Testing
import LensWire
@testable import MemoryLensCore

@Test func physicalMemoryRemovesSpeculativeOverlap() throws {
    let physical = try #require(PhysicalMemory(
        total: 128, pageSize: 1, anonymousPages: 40, compressorPages: 45,
        wiredPages: 12, filePages: 26, freePages: 6, speculativePages: 2
    ))
    #expect(physical.free == 4)
    #expect(physical.files == 26)
    #expect(physical.other == 1)
    #expect(physical.used == 98)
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

    let process = try #require(ProcessInspection.read(pid: getpid()))
    #expect(process.executablePath?.isEmpty == false)
    #expect(process.startedAt != nil)
}

@Test func processInspectionExtractsLaunchOptionsWithoutReadingEnvironmentEntries() {
    let arguments = [
        "Chrome Helper", "--type=gpu-process", "--user-data-dir=/tmp/browser profile",
        "--remote-debugging-port=9238", ""
    ]
    var argc = Int32(arguments.count)
    var data = withUnsafeBytes(of: &argc) { Array($0) }
    data += Array("/Applications/Chrome Helper".utf8) + [0, 0, 0]
    for argument in arguments + ["--type=renderer", "--remote-debugging-port=42"] {
        data += Array(argument.utf8) + [0]
    }

    let options = ProcessInspection.LaunchOptions.parse(data)
    #expect(options.role == .gpu)
    #expect(options.browserProfile == "/tmp/browser profile")
    #expect(options.debuggingPort == 9238)
    #expect(ProcessInspection.LaunchOptions.parse([0, 1]).role == nil)
}

private func sampleSnapshot() throws -> ProcessSnapshot {
    try ProcessSnapshot.build([
        record(10, 1, "/Applications/Safari.app/Contents/MacOS/Safari", footprint: 300 * mib, compressed: 50 * mib),
        record(11, 10, "/System/Library/Frameworks/WebKit.framework/XPCServices/WebContent", footprint: 900 * mib, compressed: 10 * mib),
        record(20, 1, "/Applications/Safari Technology Preview.app/Contents/MacOS/STP", footprint: 100 * mib, compressed: 200 * mib),
        record(30, 1, "/usr/local/bin/python3", footprint: 40 * mib, compressed: nil),
    ])
}

@Test func theOverviewNamesOnlyProgramsThatMatter() throws {
    let snapshot = try sampleSnapshot()
    #expect(MemoryQuery.leaders(in: snapshot, metric: .footprint, count: 2).map(\.name) == ["Safari", "Safari Technology Preview"])
    // Unknown is not a place in the ranking, and nobody loads the processor here.
    #expect(MemoryQuery.leaders(in: snapshot, metric: .compressed, count: 9).count == 2)
    #expect(MemoryQuery.leaders(in: snapshot, metric: .cpu, count: 9).isEmpty)
}

@Test func limitedLeadersKeepTheSameOrderAndCutoffAsTheFullRanking() throws {
    let records = (1...240).map { n in
        let process = WireProcess(pid: Int32(200 + n), parent: 1, identity: "/usr/bin/worker\(n)",
                                  footprint: UInt64(n % 17) * mib, compressed: UInt64(n % 7) * mib, cpu: UInt64(n % 19))
        return ProcessRecord(process, graphics: UInt64(n % 23))
    }
    let snapshot = try ProcessSnapshot.build(records)
    for metric in [Metric.footprint, .compressed, .cpu, .gpu] {
        let sorted = MemoryQuery.groups(in: snapshot, metric: metric, least: metric.isMemory ? 1 : 10)
        for limit in [0, 1, 3, 10, 64, 300] {
            let actual = MemoryQuery.leaders(in: snapshot, metric: metric, count: limit)
            #expect(actual.map(\.id) == sorted.prefix(limit).map(\.id))
        }
    }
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

@Test func groupSizeBandsReconcileTotalsAtSizeBoundaries() throws {
    let gib = 1024 * mib
    let sizes: [UInt64?] = [nil, 0, 200 * mib - 1, 200 * mib, gib - 1, gib, 2 * gib]
    var records = sizes.enumerated().map { index, size in
        record(Int32(index + 20), 1, "/usr/local/bin/worker-\(index)", footprint: size, compressed: nil)
    }
    records.append(record(30, 20, "/usr/local/bin/worker-0", footprint: nil, compressed: 0))
    let snapshot = try ProcessSnapshot.build(records)
    let ranked = MemoryQuery.groups(in: snapshot, metric: .footprint)
    let sections = GroupListSections.partition(ranked, metric: .footprint)

    #expect(sections.map(\.band) == [.gigabyteAndUp, .twoHundredToGigabyte, .belowTwoHundred, .unavailable])
    #expect(sections.map { $0.groups.map(\.footprint) } ==
            [[2 * gib, gib], [gib - 1, 200 * mib], [200 * mib - 1, 0], [nil]])
    #expect(sections.last?.bytes == nil)
    #expect(sections.last?.processCount == 2)
    #expect(sections.flatMap(\.groups).map(\.id).sorted() == ranked.map(\.id).sorted())
    #expect(sections.map(\.processCount).reduce(0, +) == snapshot.processCount)
    #expect(sections.compactMap(\.bytes).reduce(0, +) == snapshot.footprintTotal)

    let compressed = GroupListSections.partition(MemoryQuery.groups(in: snapshot, metric: .compressed), metric: .compressed)
    #expect(compressed.map(\.band) == [.belowTwoHundred, .unavailable])
    #expect(compressed.first?.bytes == 0)
}

@Test func processChainCrossesAppGroupsAndStopsAtMissingOrRepeatedParents() throws {
    let snapshot = try ProcessSnapshot.build([
        record(10, 1, "/usr/local/bin/launcher", footprint: nil, compressed: nil),
        record(20, 10, "/Applications/Browser.app/Contents/MacOS/Browser", footprint: nil, compressed: nil),
        record(30, 20, "/Applications/Browser.app/Contents/Frameworks/Browser Helper", footprint: nil, compressed: nil),
        record(40, 41, "/usr/local/bin/loop-a", footprint: nil, compressed: nil),
        record(41, 40, "/usr/local/bin/loop-b", footprint: nil, compressed: nil),
    ])
    let chain = snapshot.processChain(for: 30)
    #expect(chain.map(\.pid) == [1, 10, 20, 30])
    #expect(chain.map(\.name) == [nil, "launcher", "Browser", "Browser Helper"])
    #expect(snapshot.groupID(containing: 20) == snapshot.groupID(containing: 30))
    #expect(snapshot.groupID(containing: 10) != snapshot.groupID(containing: 30))
    #expect(snapshot.groupID(containing: 1) == nil)
    #expect(snapshot.processChain(for: 40).map(\.pid) == [41, 40])
    #expect(snapshot.processChain(for: 99).isEmpty)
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

@Test func linuxKernelThreadsShareOneGroup() throws {
    func thread(_ pid: Int32, _ parent: Int32, _ name: String) -> ProcessRecord {
        ProcessRecord(pid: pid, parent: parent, path: nil, name: name, footprint: nil, compressed: nil)
    }
    let snapshot = try ProcessSnapshot.build([
        thread(1, 0, "systemd"), thread(2, 0, "kthreadd"), thread(3, 2, "kworker/0:0"), thread(4, 2, "ksoftirqd/0"),
    ])
    #expect(snapshot.groups.first { $0.id == "kernel" }?.processes.count == 3)
    #expect(snapshot.groups.count == 2)
    // Without `kthreadd` PID 2 is an ordinary process.
    #expect(try ProcessSnapshot.build([thread(2, 0, "sh"), thread(3, 2, "cat")]).groups.count == 2)
}

@MainActor @Test func sizesUseTheLargestFittingUnit() {
    #expect(Format.bytes(2_906_000_000_000) == "2,6 ТиБ")
    #expect(Format.bytes(1_073_741_824) == "1,0 ГиБ")
}

@Test func systemMemoryAndProcessFootprintsAreIndependent() throws {
    // The reported 128 GiB Mac, in thousandths of a GiB.
    let memory = try #require(PhysicalMemory(total: 128_000, anonymous: 44_200, compressed: 0,
                                             wired: 7_200, files: 47_700, free: 27_700))
    #expect(memory.used == 52_600)
    #expect(memory.used == memory.anonymous + memory.compressed + memory.wired + memory.other)
    let raw = try ProcessSnapshot.build([
        record(10, 1, "/bin/a", footprint: 13_400, compressed: 0),
        record(11, 1, "/bin/b", footprint: 10_000, compressed: 0)
    ])
    let snapshot = raw.reconciled(with: memory)
    let programs = MemoryQuery.groups(in: snapshot, metric: .physical)
    #expect(programs.map(\.physical) == [13_400, 10_000])
    #expect(programs.allSatisfy { !$0.processes.isEmpty })
    #expect(snapshot.processGroupCount == 2)
    #expect(snapshot.memory?.used == 52_600)

    // A smaller VM reading must not scale down the same process measurements.
    let next = try #require(PhysicalMemory(total: 128_000, anonymous: 14_000, compressed: 0,
                                           wired: 7_200, files: 77_900, free: 27_700))
    let again = snapshot.reconciled(with: next)
    #expect(again.memory?.used == 22_400)
    #expect(MemoryQuery.groups(in: again, metric: .physical).map(\.physical) == programs.map(\.physical))
}

@MainActor @Test func activityMonitorFiguresDoNotChangeThePhysicalBreakdown() throws {
    // 16 KiB pages. File-backed and purgeable pages both contribute to Cached Files.
    let page: UInt64 = 16_384
    let sample = SystemSample(uptimeMilliseconds: 1, total: 128 << 30, anonymous: 2_838_114 * page, compressed: 0,
                              wired: 428_723 * page, files: 3_553_401 * page, free: 1_488_396 * page,
                              purgeable: 209_357 * page, reusable: 1_313_983 * page)
    let memory = try #require(SystemMemory(sample)?.physical)
    #expect(memory.used == sample.memoryUsed)
    #expect(Format.bytes(memory.used, precise: true) == "51,07 ГиБ")
    #expect(Format.bytes(memory.appMemory, precise: true) == "40,11 ГиБ")
    #expect(Format.bytes(memory.cachedFiles, precise: true) == "57,42 ГиБ")
    #expect(memory.reusable == sample.reusable)
    #expect(RAMCategory.all.reduce(0) { $0 + $1.bytes(memory) } == sample.total)
    #expect(MemoryTerms.mac.filesNote(memory).contains("57,42 ГиБ"))
    #expect(MemoryTerms.mac.dataNote(memory)?.contains("40,11 ГиБ") == true)

    var older = sample
    older.purgeable = nil
    older.reusable = nil
    let plain = try #require(SystemMemory(older)?.physical)
    #expect(plain.used == memory.used)
    #expect(plain.cachedFiles == nil && plain.appMemory == nil)
    #expect(MemoryTerms.mac.dataNote(plain) == nil)
    older.purgeable = .max
    older.reusable = .max
    #expect(SystemMemory(older)?.physical == plain)
}

@Test func physicalEstimatesKeepCompressionAndMissingReadingsSeparate() throws {
    let gib: UInt64 = 1 << 30
    let memory = try #require(PhysicalMemory(total: 16 * gib, anonymous: 6 * gib, compressed: 2 * gib, wired: 2 * gib, files: 4 * gib, free: gib))
    let snapshot = try ProcessSnapshot.build([
        // 6 GiB compressed before compression take 2 GiB in the compressor.
        record(10, 1, "/bin/a", footprint: 7 * gib, compressed: 4 * gib), record(11, 1, "/bin/b", footprint: 3 * gib, compressed: 2 * gib),
        record(12, 1, "/bin/unknown", footprint: nil, compressed: nil),
    ]).reconciled(with: memory)
    #expect(memory.used == 11 * gib)
    #expect(snapshot.groups.count == 3)
    let a = try #require(snapshot.groups.first { $0.name == "a" })
    #expect(a.packed == 4 * gib / 3)
    #expect(a.physical == 3 * gib + 4 * gib / 3)
    let b = try #require(snapshot.groups.first { $0.name == "b" })
    #expect(b.physical == gib + 2 * gib / 3)
    let unknown = try #require(snapshot.groups.first { $0.name == "unknown" })
    #expect(unknown.physical == nil && unknown.packed == nil)
}

@Test func thisMacReportsUsedMemorySeparatelyFromPrograms() throws {
    let memory = try #require(SystemMemory.read()).physical
    let snapshot = try ProcessSampler().sample().reconciled(with: memory)
    #expect(memory.used + memory.files + memory.free == memory.total)
    let groups = MemoryQuery.groups(in: snapshot, metric: .physical)
    #expect(groups.count == snapshot.processGroupCount)
    #expect(groups.flatMap(\.processes).count == snapshot.processCount)
    #expect(groups.allSatisfy { !$0.processes.isEmpty })
}

@Test func mapCopiesOnlyRealPathsIncludingNestedBuildItems() throws {
    let child = DiskReply.Item(name: "Debug", isFolder: true, allocated: 500, files: 14)
    let item = DiskReply.Item(name: "My App/.build", isFolder: true, allocated: 800, files: 23, inside: [child])
    let folder = DiskReply.Folder(path: "builds:/Users/sam", scannedAt: 1, allocated: 1000, files: 26,
                                  unreadable: 0, isPartial: false, items: [item], omitted: 3, omittedBytes: 200)
    let tiles = TreemapTile.tiles(of: folder, kinds: [.code], in: CGRect(x: 0, y: 0, width: 900, height: 600))
    #expect(Set(tiles.compactMap(\.copyPath)) == ["/Users/sam/My App/.build", "/Users/sam/My App/.build/Debug"])
    let rest = tiles.filter { $0.title == "Остальное" }
    #expect(rest.count == 2 && rest.allSatisfy { $0.copyPath == nil })
}

@Test func diskKindsFollowTheNearestHint() {
    #expect(DiskKind.of("/Users/x/Developer/app/node_modules", isFolder: true) == .caches)
    #expect(DiskKind.of("/Users/x/Library/Caches/com.x", isFolder: true) == .caches)
    #expect(DiskKind.of("/Applications/Xcode.app/Contents", isFolder: true) == .apps)
    #expect(DiskKind.of("/Users/x/Movies/a.mov", isFolder: false) == .media)
    #expect(DiskKind.of("/Users/x/Downloads/big.dmg", isFolder: false) == .archives)
    #expect(DiskKind.of("/usr/share/misc", isFolder: true) == .system)
    #expect(DiskKind.of("/Users/x/stuff", isFolder: true) == .other)
    func item(_ name: String, _ origin: DiskReply.Origin?) -> DiskReply.Item { .init(name: name, isFolder: true, allocated: 1, files: 1, origin: origin) }
    #expect(DiskKind.of(item("out", .rebuildable), at: "/Users/x/Developer/app/out") == .caches)
    #expect(DiskKind.of(item("data", .untracked), at: "/Users/x/Developer/app/data") == .other)
    let list = DiskReply.Folder(path: DiskReply.Origin.rebuildable.prefix + "/Users/x", scannedAt: 0, allocated: 1, files: 1, unreadable: 0, isPartial: false,
                                items: [item("Developer/app/target", .rebuildable)], omitted: 0, omittedBytes: 0)
    #expect(list.path(of: list.items[0]) == "/Users/x/Developer/app/target" && list.shortName(of: list.items[0]) == "app/target")
}

@Test func loadNobodyOwnsGetsARow() throws {
    func process(_ pid: Int32, _ parent: Int32, _ path: String, _ cpu: Double?) -> ProcessRecord {
        ProcessRecord(pid: pid, parent: parent, path: path, name: (path as NSString).lastPathComponent, footprint: 1 << 20, compressed: 0, cpu: cpu)
    }
    let python = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
    let raw = try ProcessSnapshot.build([process(10, 1, python, 0.4), process(11, 10, "/bin/child", 0.1), process(12, 1, "/usr/sbin/daemon", nil)])
    // Python inside Xcode is not Xcode.
    #expect(!raw.groups.contains { $0.name == "Xcode" })
    let memory = try #require(SystemMemory.read()).physical
    let snapshot = raw.reconciled(with: memory, load: 2)
    #expect(snapshot.processGroupCount == raw.groups.count)
    let rest = try #require(snapshot.groups.first { $0.id == "cpu.rest" }?.cpu)
    #expect(abs(rest - 1.5) < 0.001)
    #expect(MemoryQuery.groups(in: snapshot, metric: .cpu, search: "").first?.id == "cpu.rest")
    #expect(!MemoryQuery.groups(in: snapshot, metric: .physical, search: "").contains { $0.id == "cpu.rest" })
    // Reconciling again replaces the row, and a load below the sum leaves nothing over.
    let again = snapshot.reconciled(with: memory, load: 0.1).groups.filter { $0.id == "cpu.rest" }
    #expect(again.count == 1 && again[0].cpu == 0)
}

@Test func cpuRowsExplainKnownParentsAndNeverDoubleCountTheirChildren() throws {
    var source = try ProcessSnapshot.build([
        ProcessRecord(pid: 8, parent: 1, path: "/bin/build", name: "build", footprint: 100, compressed: 0, cpu: 0.3)
    ])
    let memory = try #require(SystemMemory.read()).physical
    source.attribution = .init(busy: 1100, exited: 400, kernel: 300, parents: [.init(name: "make", load: 150)])
    let result = source.reconciled(with: memory, load: 9)
    let rows = result.groups.compactMap { group in group.cpu.map { (group.id, Int(($0 * 1000).rounded())) } }
    let values = Dictionary(uniqueKeysWithValues: rows)
    #expect(values["cpu.children.0.make"] == 150 && values["cpu.exited"] == 250)
    #expect(values["cpu.kernel"] == 300 && values["cpu.rest"] == 100)
    #expect(values.values.reduce(0,+) == 1100)
    #expect(result.reconciled(with: memory).groups.count == result.groups.count)
}
