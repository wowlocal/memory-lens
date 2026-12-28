import Foundation
import Testing
@testable import LensSampling
@testable import LensWire

private func bytes(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }

@Test func readsLinuxMemoryCounters() {
    let memory = ProcText.memory(bytes("""
    MemTotal:       32768000 kB
    MemFree:         1000000 kB
    MemAvailable:   20000000 kB
    Buffers:          200000 kB
    Cached:         15000000 kB
    AnonPages:       9000000 kB
    Shmem:            500000 kB
    SReclaimable:     700000 kB
    SUnreclaim:       300000 kB
    KernelStack:       20000 kB
    PageTables:        80000 kB
    SwapTotal:       8000000 kB
    SwapFree:        7000000 kB
    Zswap:            100000 kB
    HugePages_Total:       2
    Hugepagesize:       2048 kB
    """))
    #expect(memory.total == 32_768_000 << 10)
    #expect(memory.anonymous == 9_000_000 << 10)
    #expect(memory.kernel == 400_000 << 10)
    #expect(memory.compressed == 100_000 << 10)
    #expect(memory.hugePages * memory.hugePageSize == 4 << 20)
}

@Test func readsProcessNamesWithParentheses() throws {
    let stat = try #require(ProcText.stat(bytes(
        "4123 (Web Content (x) ) S 77 4123 77 0 -1 4194304 9 0 0 0 250 50 0 0 20 0 31 0 8841 2500 640 18446744073709551615")))
    #expect(stat == ProcText.Stat(name: "Web Content (x) ", parent: 77, cpu: 300, threads: 31, started: 8841))
    #expect(ProcText.stat(bytes("1 (broken")) == nil)
}

@Test func readsProcessStatusAndPressure() {
    let status = ProcText.status(bytes("Name:\tx\nUid:\t1000\t1000\nVmRSS:\t  900 kB\nRssAnon:\t  600 kB\nRssShmem:\t  50 kB\nVmSwap:\t  70 kB\n"))
    #expect(status == ProcText.Status(anonymous: 600 << 10, shared: 50 << 10, resident: 900 << 10, swap: 70 << 10, user: 1000))
    #expect(ProcText.status(bytes("Name:\tkthreadd\n")).anonymous == nil)
    let stalls = ProcText.pressure(bytes("some avg10=12.34 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.05 avg60=0.00 avg300=0.00 total=1\n"))
    #expect(stalls?.some == 1234)
    #expect(stalls?.full == 5)
    #expect(ProcText.pressureLevel(stalls: (0, 0), available: 50, total: 100) == 1)
    #expect(ProcText.pressureLevel(stalls: (1234, 5), available: 50, total: 100) == 2)
    #expect(ProcText.pressureLevel(stalls: (0, 0), available: 1, total: 100) == 4)
}

@Test func cpuRatesNeedARecentBaseline() {
    var rates = CPURates()
    let first = ProcText.cpu(bytes("cpu  100 0 100 800 0 0 0 0 0 0\ncpu0 100 0 100 800 0 0 0 0 0 0\nintr 5\n"))
    let second = ProcText.cpu(bytes("cpu  150 0 100 850 0 0 0 0 0 0\ncpu0 150 0 100 850 0 0 0 0 0 0\nintr 5\n"))
    #expect(rates.update(first, now: 1_000) == nil)
    let load = rates.update(second, now: 2_000)
    #expect(load?.total == 500)
    #expect(load?.cores == [50])
    #expect(rates.update(second, now: 100_000) == nil)

    var processes = ProcessCPURates()
    _ = processes.update([1: 0, 2: 9_000_000_000], now: 1_000)
    // PID 2 went backwards: another process has the number now.
    #expect(processes.update([1: 500_000_000, 2: 5, 3: 7], now: 2_000) == [1: 500])
}

@Test func readsNvidiaRows() {
    let gpus = ProcText.nvidia(bytes("NVIDIA GeForce RTX 4090, 35, 2048, 24564, 51, 88.52\nTesla K80, [N/A], 10, 11441, 40, [N/A]\n\n"))
    #expect(gpus.count == 2)
    #expect(gpus[0] == GPUSample(name: "NVIDIA GeForce RTX 4090", utilization: 35, memoryUsed: 2048 << 20,
                                 memoryTotal: 24564 << 20, temperature: 51, watts: 88))
    #expect(gpus[1].utilization == nil)
    #expect(gpus[1].watts == nil)
}

@Test func readsTopColumns() {
    let values = TopText.parse("PID MEM CMPRS\n1  24M+ 512K-\n0 1.5G 0B\n")
    #expect(values[1] == TopText.Memory(footprint: 24 << 20, compressed: 512 << 10))
    #expect(values[0]?.footprint == 1_610_612_736)
}

@Test func choosesReachableAddresses() {
    #expect(Machine.reach(of: "192.168.1.4") == .local)
    #expect(Machine.reach(of: "100.101.102.103") == .overlay)
    #expect(Machine.reach(of: "100.20.1.1") == .local)
    #expect(Machine.reach(of: "169.254.10.1") == .none)
    #expect(Machine.reach(of: "127.0.0.1") == .none)
    #expect(Machine.reach(of: "fe80::1%en0") == .none)
    #expect(Machine.isVirtual("docker0") && Machine.isVirtual("bridge100") && !Machine.isVirtual("bridge0"))
}

@Test func samplesThisMachine() throws {
    let sampler = HostSampler()
    let sample = try #require(sampler.system())
    #expect(sample.total > 0)
    #expect(sample.anonymous + sample.compressed + sample.wired + sample.files + sample.free <= sample.total)
    let processes = sampler.processes(everything: true)
    #expect(Set(processes.map(\.pid)).count == processes.count)
    let own = try #require(processes.first { $0.pid == getpid() })
    #expect((own.footprint ?? 0) > 1 << 20)
    // A later sample skips sleeping processes but lists the same ones.
    let later = sampler.processes(everything: false)
    let before = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
    let both = later.filter { before[$0.pid]?.identity == $0.identity }
    #expect(both.count * 10 > processes.count * 9)
    #expect(both.allSatisfy { ($0.footprint == nil) == (before[$0.pid]?.footprint == nil) })
    let details = try #require(sampler.details(of: getpid()))
    #expect(details.path?.isEmpty == false)
    #expect(abs(Int64(details.startedAt ?? 0) / 1000 - Int64(Clock.now())) < 3600)
    #expect(sampler.details(of: 99_999_999) == nil)
    let info = sampler.describe(name: "x", version: "1", port: 1)
    #expect(info.cores > 0 && info.memory > 0 && !info.systemVersion.isEmpty)
}

@Test func sleepingProcessesAreReadInTurn() {
    var tracker = IdleTracker<Int>()
    var reads: [Int32: Int] = [:]
    func sample(everything: Bool = false, cpu: (Int32) -> UInt64 = { _ in 5 }) {
        tracker.begin(everything: everything)
        for pid in Int32(1)...100 {
            _ = tracker.reading(for: pid, started: 1, cpu: cpu(pid)) {
                reads[pid, default: 0] += 1
                return 0
            }
        }
        tracker.end()
    }
    sample(everything: true)
    #expect(reads.values.reduce(0, +) == 100)
    for _ in 0..<IdleTracker<Int>.rounds { sample() }
    #expect(reads.values.allSatisfy { $0 == 2 })
    // One that ran is read at once.
    let before = reads[7]!
    sample { $0 == 7 ? 6 : 5 }
    #expect(reads[7]! == before + 1)
}

@Test func collectingHistoryDoesNotStartTheLiveCPUInterval() throws {
    let sampler = HostSampler()
    #expect(sampler.averages() == nil)
    usleep(100_000)
    let first = try #require(sampler.system())
    #expect(first.cpu == nil)
    #expect(sampler.cores.isEmpty)
    #expect(sampler.averages()?.cpu != nil)
    #expect(sampler.cores.isEmpty)
    #expect(sampler.system()?.cpu != nil)
}

@Test func psTellsTheTimeOfEveryProcess() {
    let times = PsText.parse("    1  45:07.12\n  420 8196:55.93\n 99999   0:00.00\n7 1:02:03\nnonsense\n8 1:xx.00\n9 1:00.5\n")
    #expect(times == [1: 2_707_120_000_000, 420: 491_815_930_000_000, 99999: 0, 7: 3_723_000_000_000])
    let columns = PsText.split("  123  1:05.30 0:08.23\n")
    #expect(columns.times[123] == 65_300_000_000 && columns.system[123] == 8_230_000_000)
}

@Test func cpuAccountingIsOptionalAndTravelsOnAnUnchangedList() throws {
    var encoder = ProcessFrameEncoder(), decoder = ProcessFrameDecoder()
    let rows = [WireProcess(pid: 8, parent: 1, identity: "worker", footprint: nil, compressed: nil, cpu: 1)]
    let baseline = encoder.encode(rows)
    let initial = try #require(baseline)
    try decoder.apply(initial)
    #expect(decoder.attribution == nil && decoder.processes.first?.cpu == 0)
    var detail = CPUAttribution(busy: 700, exited: 200, kernel: 300, parents: [.init(name: "make", load: 100)])
    let full = encoder.encode(rows, attribution: detail)
    let first = try #require(full)
    try decoder.apply(first)
    #expect(decoder.attribution == detail && decoder.processes.first?.cpu == 1)
    #expect(encoder.encode(rows, attribution: detail) == nil)
    detail.kernel = 200
    let changed = encoder.encode(rows, attribution: detail)
    let next = try #require(changed)
    try decoder.apply(next)
    #expect(decoder.attribution == detail)
    let reset = encoder.encode(rows)
    try decoder.apply(try #require(reset))
    #expect(decoder.attribution == nil)
    var invalid = ProcessFrameDecoder()
    #expect(throws: WireError.self) { try invalid.apply(.init(bytes: [3,0,0,0,0])) }
}

#if os(macOS)
@Test func exitedCPUCountsOnlyThisIntervalAndKeepsTheParent() throws {
    var tracker = DarwinCPU()
    func task(_ parent: Int32, _ total: UInt64, _ system: UInt64, _ children: UInt64, _ birth: UInt64) -> DarwinCPU.Task {
        .init(name: "builder", parent: parent, birth: birth, time: .init(total: total, system: system), children: children)
    }
    let first = DarwinCPU.Sample(time: 1000, wall: 1_000_000, ticks: .init(busy: 10, total: 100, system: 5), cores: 1,
                                 expired: .init(total: 0, system: 0),
                                 tasks: [10: task(1, 0, 0, 0, 3), 11: task(10, 4_000_000_000, 1_000_000_000, 0, 4)])
    #expect(tracker.update(first) == nil)
    let next = DarwinCPU.Sample(time: 2000, wall: 2_000_000, ticks: .init(busy: 90, total: 200, system: 35), cores: 1,
                                expired: .init(total: 4_300_000_000, system: 1_100_000_000),
                                tasks: [10: task(1, 200_000_000, 50_000_000, 4_300_000_000, 3),
                                        12: task(10, 100_000_000, 0, 0, 1_500_000)])
    let measured = tracker.update(next)
    let result = try #require(measured)
    #expect(result.rates == [10: 200, 12: 100])
    #expect(result.attribution.busy == 800 && result.attribution.kernel == 150)
    #expect(result.attribution.exited == 300)
    #expect(result.attribution.parents == [.init(name: "builder", load: 300)])
    #expect(tracker.update(first) == nil)
}

@Test func historyRetainsTheWholeMinuteOfGPUTime() {
    var history = GraphicsResidency.Interval(maximumAge: AverageBaselines.maximumAge)
    var live = GraphicsResidency.Interval(maximumAge: CPURates.maximumAge)
    #expect(history.update(busy: 0, total: 0, now: 0) == nil)
    #expect(live.update(busy: 250, total: 950, now: 57_000) == nil)
    #expect(history.update(busy: 250, total: 1000, now: 60_100) == 0.25)
    #expect(live.update(busy: 250, total: 1000, now: 60_100) == 0)
    #expect(history.update(busy: 100, total: 1500, now: 120_100) == nil)
    #expect(history.update(busy: 200, total: 2000, now: 320_100) == nil)
}

@Test func rootProcessesShowTheirLoad() throws {
    let sampler = HostSampler()
    func ps() throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: PsText.path)
        process.arguments = PsText.arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    sampler.updateOthers(try ps())
    #expect(sampler.otherLoads.isEmpty)
    usleep(300_000)
    sampler.updateOthers(try ps())
    let list = sampler.processes(everything: false)
    #expect(list.first { $0.pid == 1 }?.cpu != nil)
    // Nearly everybody has a number now, and the sum fits into the machine.
    #expect(list.count { $0.pid > 0 && sampler.otherLoads[$0.pid] != nil } * 10 >= list.count * 9)
    #expect(sampler.otherLoads.values.reduce(0, +) <= UInt64(ProcessInfo.processInfo.activeProcessorCount) * 1100)
    sampler.forgetOthers()
    #expect(sampler.otherLoads.isEmpty)
}

@Test func theGPUIsBusyForPartOfTheTime() {
    #expect(GraphicsResidency.share(1, of: 4) == 0.25 && GraphicsResidency.share(5, of: 4) == 1)
    #expect(GraphicsResidency.share(0, of: 0) == nil && GraphicsResidency.share(-1, of: 4) == nil)
    // Virtual machines and Intel have no such counters.
    guard let residency = GraphicsResidency() else { return }
    #expect(residency.busy(now: 1000) == nil)
    usleep(200_000)
    let busy = residency.busy(now: 1200)
    #expect(busy.map { (0...1).contains($0) } == true)
    #expect(residency.busy(now: 1200 + CPURates.maximumAge + 1) == nil)
}
#endif
