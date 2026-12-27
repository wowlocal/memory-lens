import LensWire

/// Turns running totals into percentages between two samples.
struct CPURates {
    /// Older baselines would average over a period nobody asked about.
    static let maximumAge: UInt64 = 60_000

    private let maximumAge: UInt64
    private var previous: [ProcText.CPUTicks] = []
    private var time: UInt64 = 0

    init(maximumAge: UInt64 = Self.maximumAge) { self.maximumAge = maximumAge }

    /// `ticks` holds all cores first, then each core. Nil until a recent baseline exists.
    mutating func update(_ ticks: [ProcText.CPUTicks], now: UInt64) -> (total: UInt64, cores: [UInt8])? {
        defer {
            previous = ticks
            time = now
        }
        guard !ticks.isEmpty, previous.count == ticks.count, now > time, now - time <= maximumAge else { return nil }
        let shares = zip(previous, ticks).map { old, new -> Double in
            guard new.total > old.total, new.busy >= old.busy else { return 0 }
            return min(1, Double(new.busy - old.busy) / Double(new.total - old.total))
        }
        return (UInt64((shares[0] * 1000).rounded()), shares.dropFirst().map { UInt8(($0 * 100).rounded()) })
    }
}

/// CPU use per process, in tenths of a percent of one core. Works for GPU time as well.
struct ProcessCPURates {
    private let maximumAge: UInt64
    private var previous: [Int32: UInt64] = [:]
    private var time: UInt64 = 0

    init(maximumAge: UInt64 = CPURates.maximumAge) { self.maximumAge = maximumAge }

    /// `nanoseconds` is the CPU time each process has used since it started.
    mutating func update(_ nanoseconds: [Int32: UInt64], now: UInt64) -> [Int32: UInt64] {
        defer {
            previous = nanoseconds
            time = now
        }
        guard now > time, now - time <= maximumAge else { return [:] }
        let elapsed = Double(now - time) * 1_000_000
        var rates: [Int32: UInt64] = [:]
        rates.reserveCapacity(nanoseconds.count)
        for (pid, used) in nanoseconds {
            // A smaller total means the PID now belongs to another process.
            guard let before = previous[pid], used >= before else { continue }
            rates[pid] = UInt64((Double(used - before) / elapsed * 1000).rounded())
        }
        return rates
    }
}

/// Readings the agent collects with helper programs, because the kernel does not offer them to
/// an ordinary process. The agent runs the helpers so that a slow one never delays a sample.
public struct HelperReadings: Sendable {
    /// `nvidia-smi`, on Linux.
    public var nvidia: [GPUSample] = []
    /// `top`, on macOS: memory of other users' processes.
    public var otherUsers: [Int32: TopText.Memory] = [:]
    public init() {}

    public static let nvidiaArguments = [
        "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw",
        "--format=csv,noheader,nounits",
    ]

    public static func parseNvidia(_ output: [UInt8]) -> [GPUSample] { ProcText.nvidia(output[...]) }
}
