#if os(macOS)
import Darwin
import LensWire

/// Reads macOS counters. No root needed. Confined to one thread.
public final class HostSampler {
    public var helpers = HelperReadings()

    private var cpu = CPURates()
    private var processCPU = ProcessCPURates()
    private let reader = KernelProcessReader()

    public init() {}

    public func system() -> SystemSample? {
        guard let memory = DarwinCounters.memory() else { return nil }
        let now = Clock.monotonic()
        let rates = cpu.update(DarwinCounters.cpu(), now: now)
        let disk = Volume.root()
        return SystemSample(
            uptimeMilliseconds: now, total: memory.total, anonymous: memory.anonymous, compressed: memory.compressed,
            wired: memory.wired, files: memory.files, free: memory.free, pressure: DarwinCounters.pressure(),
            swapUsed: memory.swapUsed, swapTotal: memory.swapTotal, swapIns: memory.swapIns, swapOuts: memory.swapOuts,
            cpu: rates?.total, load: loadAverage(),
            diskTotal: disk?.total, diskFree: disk?.free, gpus: DarwinGraphics.read()
        )
    }

    /// With `everything`, sleeping processes are read again too.
    public func processes(everything: Bool) -> [WireProcess] {
        let records = reader.read(everything: everything)
        let used = records.reduce(into: [Int32: UInt64]()) { $0[$1.pid] = $1.cpuNanoseconds }
        let rates = processCPU.update(used, now: Clock.monotonic())
        return records.map { record in
            let other = record.compressed == nil ? helpers.otherUsers[record.pid] : nil
            return WireProcess(
                pid: record.pid, parent: record.parent, identity: record.path ?? record.name,
                footprint: record.footprint ?? other?.footprint, compressed: record.compressed ?? other?.compressed,
                cpu: rates[record.pid]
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
