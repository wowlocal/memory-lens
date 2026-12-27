#if os(Linux)
import LensWire

/// Reads Linux counters from `/proc` and `/sys`. No root needed. Confined to one thread.
public final class HostSampler {
    public var helpers = HelperReadings()

    let files = FileReader()
    var cpu = CPURates()
    var processCPU = ProcessCPURates()
    var idle = IdleTracker<ProcText.Status>()
    var identities: [Int32: (started: UInt64, name: String, identity: String)] = [:]
    let ticksPerSecond = UInt64(max(1, sysconf(Int32(_SC_CLK_TCK))))
    private lazy var compressedSwaps = directory("/sys/block").filter { $0.hasPrefix("zram") }
    private lazy var hasZFS = files.read("/proc/spl/kstat/zfs/arcstats") != nil
    lazy var cards = Self.findCards(files)

    public init() {}

    // MARK: System

    public func system() -> SystemSample? {
        guard let text = files.read("/proc/meminfo") else { return nil }
        let memory = ProcText.memory(text)
        guard memory.total > 0 else { return nil }

        // Cached counts shared memory, which has no file behind it and cannot be dropped.
        var cache = memory.cached - min(memory.cached, memory.shared) + memory.buffers + memory.reclaimable
        if hasZFS { cache += arcSize() }
        let compressed = memory.compressed + compressedSwaps.reduce(0) { $0 + zramMemory($1) }
        let kernel = memory.kernel + memory.hugePages * memory.hugePageSize

        // The counters are read a moment apart, so trim them if they overshoot what is installed.
        var left = memory.total
        func take(_ value: UInt64) -> UInt64 {
            let taken = min(value, left)
            left -= taken
            return taken
        }
        let free = take(memory.free)
        let anonymous = take(memory.anonymous + memory.shared)
        let zipped = take(compressed)
        let wired = take(kernel)
        let cached = take(cache)

        let now = Clock.monotonic()
        let rates = files.read("/proc/stat").flatMap { cpu.update(ProcText.cpu($0), now: now) }
        let paging = pagingCounters()
        let disk = Volume.root()
        return SystemSample(
            uptimeMilliseconds: now, total: memory.total, anonymous: anonymous, compressed: zipped, wired: wired,
            files: cached, free: free, pressure: pressure(memory),
            swapUsed: memory.swapTotal - min(memory.swapTotal, memory.swapFree), swapTotal: memory.swapTotal,
            swapIns: paging.read, swapOuts: paging.written, cpu: rates?.total, load: loadAverage(),
            diskTotal: disk?.total, diskFree: disk?.free, gpus: graphics()
        )
    }
}
#endif
