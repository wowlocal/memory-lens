import LensWire

/// Parsers for Linux `/proc` and `nvidia-smi` text. They build on every platform, so the tests
/// run on a Mac too.
package enum ProcText {
    /// `Name:   123 kB` lines, in KiB. Lines without a number are skipped.
    static func fields(_ text: ArraySlice<UInt8>, _ body: (ArraySlice<UInt8>, UInt64) -> Void) {
        for line in text.split(separator: 10) {
            guard let colon = line.firstIndex(of: 58), let value = number(line[(colon + 1)...]) else { continue }
            body(line[..<colon], value)
        }
    }

    /// The first run of digits after any blanks.
    package static func number(_ text: ArraySlice<UInt8>) -> UInt64? {
        var result: UInt64?
        for byte in text {
            if (48...57).contains(byte) {
                let (scaled, overflow) = (result ?? 0).multipliedReportingOverflow(by: 10)
                let (sum, carry) = scaled.addingReportingOverflow(UInt64(byte - 48))
                guard !overflow, !carry else { return nil }
                result = sum
            } else if result != nil {
                return result
            } else if byte != 32, byte != 9 {
                return nil
            }
        }
        return result
    }

    struct Memory: Equatable {
        var total: UInt64 = 0, free: UInt64 = 0, available: UInt64 = 0
        var anonymous: UInt64 = 0, shared: UInt64 = 0, cached: UInt64 = 0, buffers: UInt64 = 0
        var reclaimable: UInt64 = 0, kernel: UInt64 = 0, compressed: UInt64 = 0
        var swapTotal: UInt64 = 0, swapFree: UInt64 = 0
        var hugePages: UInt64 = 0, hugePageSize: UInt64 = 0
    }

    /// `/proc/meminfo`, converted to bytes.
    static func memory(_ text: ArraySlice<UInt8>) -> Memory {
        var memory = Memory()
        fields(text) { name, value in
            let bytes = value << 10
            switch String(decoding: name, as: UTF8.self) {
            case "MemTotal": memory.total = bytes
            case "MemFree": memory.free = bytes
            case "MemAvailable": memory.available = bytes
            case "AnonPages": memory.anonymous = bytes
            case "Shmem": memory.shared = bytes
            case "Cached": memory.cached = bytes
            case "Buffers": memory.buffers = bytes
            case "SReclaimable": memory.reclaimable = bytes
            case "SUnreclaim", "KernelStack", "PageTables", "SecPageTables", "Percpu": memory.kernel += bytes
            case "Zswap": memory.compressed += bytes
            case "SwapTotal": memory.swapTotal = bytes
            case "SwapFree": memory.swapFree = bytes
            case "HugePages_Total": memory.hugePages = value
            case "Hugepagesize": memory.hugePageSize = bytes
            default: break
            }
        }
        return memory
    }

    struct CPUTicks: Equatable {
        var busy: UInt64
        var total: UInt64
        var system: UInt64 = 0
    }

    /// The `cpu` lines of `/proc/stat`: all cores first, then each core.
    static func cpu(_ text: ArraySlice<UInt8>) -> [CPUTicks] {
        var result: [CPUTicks] = []
        for line in text.split(separator: 10) {
            guard line.starts(with: "cpu".utf8) else { break }
            // user nice system idle iowait irq softirq steal; guest time is already part of user.
            let values = line.split(separator: 32).dropFirst().prefix(8).map { number($0) ?? 0 }
            guard values.count >= 4 else { continue }
            let total = values.reduce(0, &+)
            let idle = values[3] + (values.count > 4 ? values[4] : 0)
            result.append(CPUTicks(busy: total - min(total, idle), total: total))
        }
        return result
    }

    package struct Stat: Equatable {
        package var name: String
        package var parent: Int32
        /// Clock ticks.
        var cpu: UInt64
        var threads: UInt64
        /// Clock ticks after boot.
        package var started: UInt64
        /// It ended, and only its parent has not taken notice.
        package var isZombie = false
    }

    /// `/proc/PID/stat`. The name may contain spaces and parentheses, so it ends at the last one.
    package static func stat(_ text: ArraySlice<UInt8>) -> Stat? {
        guard let open = text.firstIndex(of: 40), let close = text.lastIndex(of: 41), open < close else { return nil }
        let fields = text[(close + 1)...].split(separator: 32)
        guard fields.count > 19, let parent = number(fields[1]), let user = number(fields[11]),
              let system = number(fields[12]), let threads = number(fields[17]), let started = number(fields[19])
        else { return nil }
        return Stat(name: String(decoding: text[(open + 1)..<close], as: UTF8.self),
                    parent: Int32(truncatingIfNeeded: parent), cpu: user &+ system, threads: threads, started: started, isZombie: fields[0].first == 90)
    }

    struct Status: Equatable {
        var anonymous: UInt64?, shared: UInt64?, resident: UInt64?, swap: UInt64?, user: UInt64?
    }

    /// `/proc/PID/status`, converted to bytes. Kernel threads have no memory lines.
    static func status(_ text: ArraySlice<UInt8>) -> Status {
        var status = Status()
        fields(text) { name, value in
            if name.elementsEqual("RssAnon".utf8) { status.anonymous = value << 10 }
            else if name.elementsEqual("RssShmem".utf8) { status.shared = value << 10 }
            else if name.elementsEqual("VmRSS".utf8) { status.resident = value << 10 }
            else if name.elementsEqual("VmSwap".utf8) { status.swap = value << 10 }
            else if name.elementsEqual("Uid".utf8) { status.user = value }
        }
        return status
    }

    /// `some avg10=1.23 …` of `/proc/pressure/memory`: hundredths of a percent for (some, full).
    static func pressure(_ text: ArraySlice<UInt8>) -> (some: UInt64, full: UInt64)? {
        var values: [UInt64] = []
        for line in text.split(separator: 10) {
            guard let field = line.split(separator: 32).dropFirst().first, field.starts(with: "avg10=".utf8) else { continue }
            let digits = field.dropFirst(6).filter { $0 != 46 }
            guard let value = number(digits[...]) else { continue }
            values.append(value)
        }
        return values.isEmpty ? nil : (values[0], values.count > 1 ? values[1] : 0)
    }

    /// 1 normal, 2 elevated, 4 critical. Stalls are hundredths of a percent of the last 10 s.
    static func pressureLevel(stalls: (some: UInt64, full: UInt64), available: UInt64, total: UInt64) -> UInt8 {
        if stalls.full >= 1000 || available < total / 33 { return 4 }
        if stalls.some >= 1000 || available < total / 10 { return 2 }
        return 1
    }

    /// `nvidia-smi --format=csv,noheader,nounits` rows: name, utilization, used and total MiB,
    /// temperature, power. Unsupported values read `[N/A]`.
    static func nvidia(_ text: ArraySlice<UInt8>) -> [GPUSample] {
        text.split(separator: 10).compactMap { line in
            let fields = line.split(separator: 44, omittingEmptySubsequences: false).map { $0.drop { $0 == 32 } }
            guard fields.count >= 6 else { return nil }
            return GPUSample(
                name: String(decoding: fields[0], as: UTF8.self).singleLine(), utilization: number(fields[1]),
                memoryUsed: number(fields[2]).map { $0 << 20 }, memoryTotal: number(fields[3]).map { $0 << 20 },
                temperature: number(fields[4]), watts: number(fields[5])
            )
        }
    }
}

/// The lightweight macOS helper for other users' CPU counters. ps excludes PID 0.
public enum PsText {
    public static let path = "/bin/ps"
    public static let arguments = ["-axo", "pid=,time=,stime="]

    /// CPU time in nanoseconds since each process started, from lines such as `420 8196:55.93`.
    public static func parse(_ output: String) -> [Int32: UInt64] {
        split(output).times
    }

    /// `stime` on macOS is time spent in the kernel on behalf of this process.
    static func split(_ output: String) -> (times: [Int32: UInt64], system: [Int32: UInt64]) {
        var times: [Int32: UInt64] = [:], system: [Int32: UInt64] = [:]
        for line in output.utf8.split(separator: 10) {
            let fields = line.split(separator: 32)
            guard (2...3).contains(fields.count), let pid = Int32(Substring(fields[0])), let time = nanoseconds(fields[1]) else { continue }
            times[pid] = time
            if fields.count == 3, let kernel = nanoseconds(fields[2]) { system[pid] = min(time, kernel) }
        }
        return (times, system)
    }

    private static func nanoseconds(_ text: Substring.UTF8View) -> UInt64? {
        let halves = text.split(separator: 46, omittingEmptySubsequences: false)
        guard let whole = halves.first, halves.count <= 2 else { return nil }
        var seconds: UInt64 = 0
        for part in whole.split(separator: 58, omittingEmptySubsequences: false) {
            guard let value = UInt64(Substring(part)), seconds <= 310_000_000, value < 18_000_000_000 else { return nil }
            seconds = seconds * 60 + value
        }
        guard seconds <= UInt64.max / 1_000_000_000 - 1 else { return nil }
        guard halves.count == 2 else { return seconds * 1_000_000_000 }
        guard halves[1].count == 2, let hundredths = UInt64(Substring(halves[1])) else { return nil }
        return seconds * 1_000_000_000 + hundredths * 10_000_000
    }
}

public enum TopText {
    public struct Memory: Equatable, Sendable {
        public let footprint: UInt64?
        public let compressed: UInt64?
        public init(footprint: UInt64?, compressed: UInt64?) {
            self.footprint = footprint
            self.compressed = compressed
        }
    }

    public static let arguments = ["-F", "-R", "-l", "1", "-n", "99999", "-stats", "pid,mem,cmprs"]

    public static func parse(_ output: String) -> [Int32: Memory] {
        var values: [Int32: Memory] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, let pid = Int32(fields[0]) else { continue }
            values[pid] = Memory(footprint: bytes(fields[1]), compressed: bytes(fields[2]))
        }
        return values
    }

    public static func bytes(_ field: Substring) -> UInt64? {
        var field = field
        while let last = field.last, last == "+" || last == "-" { field.removeLast() }
        while let first = field.first, first == "+" || first == "-" { field.removeFirst() }
        guard let suffix = field.last else { return nil }
        let multiplier: Double
        switch suffix {
        case "B": multiplier = 1
        case "K": multiplier = 1_024
        case "M": multiplier = 1_048_576
        case "G": multiplier = 1_073_741_824
        case "T": multiplier = 1_099_511_627_776
        default: return UInt64(field)
        }
        guard let value = Double(field.dropLast()) else { return nil }
        return UInt64(exactly: (value * multiplier).rounded())
    }
}
