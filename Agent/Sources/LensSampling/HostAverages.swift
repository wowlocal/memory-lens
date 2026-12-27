import LensWire

/// What a machine did since the last look.
public struct HostAverages: Sendable {
    public var cpu: UInt16?
    public var gpu: UInt16?
    public var memory: UInt16
    public var swap: UInt32
    public var topCPU: [HistoryPoint.Share]
    public var topGPU: [HistoryPoint.Share]
}

/// Baselines of the history, separate from those of the live readings: the two have different
/// intervals and must not shorten each other's.
struct AverageBaselines {
    /// After a longer gap the machine slept, and an average over it would mean nothing.
    static let maximumAge: UInt64 = 150_000

    var cpu = CPURates(maximumAge: maximumAge)
    var processes = ProcessCPURates(maximumAge: maximumAge)
    var graphics = ProcessCPURates(maximumAge: maximumAge)
    /// Hardware busy time includes short-lived GPU clients that disappeared between samples.
    var gpu: UInt16?
    #if os(macOS)
    /// Read by `ps` at moments of its own.
    var others = ProcessCPURates(maximumAge: maximumAge)
    #else
    var sleeps: [String: (time: UInt64, asleep: UInt64)] = [:]
    #endif
}

enum ProgramNames {
    /// The app a process belongs to, or the program itself.
    static func program(_ identity: String) -> String {
        guard identity.utf8.first == 47 else { return identity }
        // Python lives in an app of its own, often inside Xcode, and works for neither.
        if identity.hasSuffix("/Resources/Python.app/Contents/MacOS/Python") { return "Python" }
        for part in identity.split(separator: "/") where part.hasSuffix(".app") { return String(part.dropLast(4)) }
        return identity.utf8.lastIndex(of: 47).map { String(identity[identity.index(after: $0)...]) } ?? identity
    }

    static func top(_ loads: [Int32: UInt64], _ identities: [Int32: String]) -> [HistoryPoint.Share] {
        var sums: [String: UInt64] = [:]
        for (pid, load) in loads where load > 0 {
            if let identity = identities[pid] { sums[program(identity), default: 0] += load }
        }
        // Below one percent of a core nobody will ask who it was.
        return sums.filter { $0.value >= 10 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(History.topCount)
            .map { HistoryPoint.Share(name: $0.key.singleLine(limit: 80), load: UInt32(clamping: $0.value)) }
    }
}

extension HostSampler {
    /// Averages since the previous call. Nil without one in the last minutes.
    public func averages() -> HostAverages? {
        let now = Clock.monotonic()
        guard let sample = system(forHistory: true) else { return nil }
        let (times, identities) = processTimes()
        var loads = baselines.processes.update(times, now: now)
        #if os(macOS)
        if let otherTimes {
            for (pid, load) in baselines.others.update(otherTimes.values, now: otherTimes.time) where times[pid] == nil { loads[pid] = load }
        }
        #endif
        let hadGraphics = !graphicsTimes.isEmpty
        graphicsTimes = readGraphicsTimes()
        let graphics = baselines.graphics.update(graphicsTimes, now: now)
        guard let cpu = sample.cpu else { return nil }
        // Without hardware residency counters, estimate from the surviving clients or the driver.
        let fallback: UInt16? = hadGraphics && !graphicsTimes.isEmpty
            ? UInt16(clamping: min(1000, graphics.values.reduce(0, +)))
            : sample.gpus.compactMap(\.utilization).max().map { UInt16(clamping: min(100, $0) * 10) }
        let used = sample.total - min(sample.total, sample.free + sample.files)
        return HostAverages(
            cpu: UInt16(clamping: cpu), gpu: baselines.gpu ?? fallback, memory: sample.total > 0 ? UInt16(clamping: used * 1000 / sample.total) : 0,
            swap: UInt32(clamping: (sample.swapUsed ?? 0) >> 20), topCPU: ProgramNames.top(loads, identities),
            topGPU: ProgramNames.top(graphics, identities))
    }
}
