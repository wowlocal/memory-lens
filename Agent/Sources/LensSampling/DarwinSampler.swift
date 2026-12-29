#if os(macOS)
import Darwin
import LensWire

/// Reads macOS counters. No root needed. Confined to one thread.
public final class HostSampler {
    public var helpers = HelperReadings()

    private var cpu = CPURates()
    private var processCPU = ProcessCPURates()
    private var processGPU = ProcessCPURates()
    private var otherCPU = ProcessCPURates()
    private var cpuDetail = DarwinCPU()
    private var otherSystem: [Int32: UInt64] = [:]
    public private(set) var attribution: CPUAttribution?
    private lazy var residency = GraphicsResidency()
    private let reader = KernelProcessReader()

    var baselines = AverageBaselines()
    var graphicsTimes: [Int32: UInt64] = [:]
    /// The last output of `ps` and when it came.
    var otherTimes: (time: UInt64, values: [Int32: UInt64])?
    /// CPU use of other users' processes, which the kernel tells only to `ps`.
    public private(set) var otherLoads: [Int32: UInt64] = [:]

    func readGraphicsTimes() -> [Int32: UInt64] { DarwinGraphics.processTimes() }

    /// CPU time in nanoseconds and the path or name of every process within reach.
    func processTimes() -> (times: [Int32: UInt64], identities: [Int32: String]) {
        reader.read(everything: false).reduce(into: ([:], [:])) { result, record in
            result.0[record.pid] = record.cpuNanoseconds
            result.1[record.pid] = record.path ?? record.name
        }
    }

    /// Percent by core, from the last system sample.
    public private(set) var cores: [UInt8] = []

    public init() {}

    public func updateOthers(_ output: String) {
        let now = Clock.monotonic(), (times, system) = PsText.split(output)
        otherTimes = (now, times)
        otherSystem = system
        otherLoads = otherCPU.update(times, now: now)
    }

    public func forgetOthers() { otherLoads = [:] }

    /// An empty sparse list can mean either an idle GPU or no usable counters yet.
    public private(set) var hasGraphicsRates = false

    /// Thousandths of the GPU by process. Empty until two samples exist.
    public func graphicsLoads() -> [Int32: UInt64] {
        let rates = processGPU.update(DarwinGraphics.processTimes(), now: Clock.monotonic())
        hasGraphicsRates = !rates.isEmpty
        return rates.filter { $0.value > 0 }
    }

    public func system() -> SystemSample? { system(forHistory: false) }

    func system(forHistory: Bool) -> SystemSample? {
        guard let memory = DarwinCounters.memory() else { return nil }
        let now = Clock.monotonic()
        let ticks = DarwinCounters.cpu()
        let rates = forHistory ? baselines.cpu.update(ticks, now: now) : cpu.update(ticks, now: now)
        if !forHistory, let rates { cores = rates.cores }
        let disk = Volume.root()
        var gpus = DarwinGraphics.read()
        // With a second card nobody knows which one the counters mean.
        let busy = gpus.count == 1 ? residency?.busy(now: now, forHistory: forHistory) : nil
        if forHistory { baselines.gpu = busy.map { UInt16(($0 * 1000).rounded()) } }
        if let busy { gpus[0].utilization = UInt64((busy * 100).rounded()) }
        return SystemSample(
            uptimeMilliseconds: now, total: memory.total, anonymous: memory.anonymous, compressed: memory.compressed,
            wired: memory.wired, files: memory.files, free: memory.free,
            purgeable: memory.purgeable, reusable: memory.reusable, pressure: DarwinCounters.pressure(),
            swapUsed: memory.swapUsed, swapTotal: memory.swapTotal, swapIns: memory.swapIns, swapOuts: memory.swapOuts,
            cpu: rates?.total, load: loadAverage(),
            diskTotal: disk?.total, diskFree: disk?.free, gpus: gpus
        )
    }

    /// With `everything`, sleeping processes are read again too.
    public func processes(everything: Bool, accountCPU: Bool = false) -> [WireProcess] {
        let records = reader.read(everything: everything)
        let used = records.reduce(into: [Int32: UInt64]()) { $0[$1.pid] = $1.cpuNanoseconds }
        let rates = processCPU.update(used, now: Clock.monotonic())
        var detailed: DarwinCPU.Result?
        if accountCPU {
            if geteuid() == 0 || otherTimes.map({ Clock.monotonic() - $0.time < 600 }) == true {
                detailed = cpuDetail.read(records, foreign: otherTimes?.values ?? [:], system: otherSystem)
            }
        } else {
            cpuDetail = DarwinCPU()
        }
        attribution = detailed?.attribution
        return records.map { record in
            let other = record.compressed == nil ? helpers.otherUsers[record.pid] : nil
            return WireProcess(
                pid: record.pid, parent: record.parent, identity: record.path ?? record.name,
                footprint: record.footprint ?? other?.footprint, compressed: record.compressed ?? other?.compressed,
                cpu: detailed?.rates[record.pid] ?? (record.cpuNanoseconds == nil ? otherLoads[record.pid] : rates[record.pid]),
                startID: record.pid > 1 && record.pid != getpid() ? record.started : nil
            )
        }
    }

    public func details(of pid: Int32) -> ProcessDetails? {
        guard pid > 0 else { return nil }
        let started = DarwinCounters.startTime(of: pid)
        let path = KernelProcesses.executablePath(for: pid)
        guard started != nil || path != nil else { return nil }
        let task = KernelProcesses.taskInfo(of: pid)
        let details = ProcessDetails(
            pid: pid, path: path, startedAt: started?.milliseconds, options: DarwinCounters.launchOptions(of: pid),
            threads: task.map { UInt64(max(0, $0.pti_threadnum)) }, user: started.map { UInt64($0.user) },
            resident: task?.pti_resident_size
        )
        // The PID may have been reused between the calls.
        return DarwinCounters.startTime(of: pid)?.milliseconds == started?.milliseconds ? details : nil
    }

    public func describe(name: String, version: String, port: UInt16) -> MachineInfo {
        let memory: UInt64 = DarwinCounters.number("hw.memsize") ?? 0
        let cores: Int32 = DarwinCounters.number("hw.ncpu") ?? 1
        var architecture = "x86_64"
        #if arch(arm64)
        architecture = "arm64"
        #endif
        return MachineInfo(
            agentVersion: version, name: name, system: .macOS,
            systemVersion: "macOS " + (DarwinCounters.text("kern.osproductversion") ?? ""), architecture: architecture,
            processor: DarwinCounters.text("machdep.cpu.brand_string") ?? architecture, cores: Int(cores), memory: memory,
            port: port, addresses: Machine.addresses()
        )
    }
}
#endif
