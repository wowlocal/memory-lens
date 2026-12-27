import LensSampling
import LensWire

/// Remembers how busy the machine was: a day by minutes and a month by quarters of an hour.
///
/// This is the only thing the agent does when nobody is watching. Kernel counters are running
/// totals, so one look a minute gives the exact average of that minute, not a lucky moment.
final class HistoryKeeper {
    static let day = 24 * 60
    static let month = 30 * 24 * 4
    static let quarter: UInt32 = 15
    private static let saveInterval: UInt64 = 10 * 60_000

    private(set) var minutes = History(minutesPerPoint: 1)
    private(set) var quarters = History(minutesPerPoint: quarter)
    /// When to look next, on the monotonic clock.
    private(set) var due: UInt64
    private var savedAt: UInt64
    private let store: StateStore

    init(store: StateStore, now: UInt64) {
        self.store = store
        due = now
        savedAt = now
        guard let bytes = try? Files.read(store.path("history"), limit: 16 << 20),
              let plain = try? Compression.unpack(bytes, limit: 16 << 20) else { return }
        var reader = WireReader(plain)
        // A damaged file costs the history, nothing else.
        guard let minutes = try? History(from: &reader), let quarters = try? History(from: &reader), minutes.minutesPerPoint == 1,
              quarters.minutesPerPoint == Self.quarter else { return }
        self.minutes = minutes
        self.quarters = quarters
    }

    func record(_ averages: HostAverages?, now: UInt64, unixSeconds: UInt64 = Clock.now()) {
        // Look just after each full minute of the wall clock.
        due = now + 60_000 - unixSeconds % 60 * 1000 + 500
        let minute = UInt32(unixSeconds / 60)
        guard let averages, minute > minutes.points.last?.minute ?? 0 else {
            // The clock was set back: what lies in its future cannot be continued.
            if let last = minutes.points.last?.minute, minute + 5 < last {
                minutes.points.removeAll { $0.minute >= minute }
                quarters.points.removeAll { $0.minute >= minute }
            }
            return
        }
        minutes.points.append(HistoryPoint(minute: minute, cpu: averages.cpu, gpu: averages.gpu, memory: averages.memory, swap: averages.swap,
                                           topCPU: averages.topCPU, topGPU: averages.topGPU))
        addQuarters(before: minute)
        minutes.points.removeFirst(max(0, minutes.points.count - Self.day))
        minutes.points.removeAll { $0.minute + UInt32(Self.day) < minute }
        if now >= savedAt + Self.saveInterval { save(now: now) }
    }

    /// Turns every finished quarter that is not there yet into a point.
    private func addQuarters(before minute: UInt32) {
        let current = minute / Self.quarter
        var first = minutes.points.startIndex
        if let last = quarters.points.last { first = minutes.points.firstIndex { $0.minute > last.minute } ?? minutes.points.endIndex }
        while first < minutes.points.endIndex, (minutes.points[first].minute - 1) / Self.quarter < current {
            let quarter = (minutes.points[first].minute - 1) / Self.quarter
            let end = minutes.points[first...].firstIndex { ($0.minute - 1) / Self.quarter != quarter } ?? minutes.points.endIndex
            guard end < minutes.points.endIndex || (quarter + 1) * Self.quarter <= minute else { break }
            if let point = History.merge(minutes.points[first..<end], minute: (quarter + 1) * Self.quarter) { quarters.points.append(point) }
            first = end
        }
        quarters.points.removeFirst(max(0, quarters.points.count - Self.month))
    }

    func save(now: UInt64) {
        savedAt = now
        var writer = WireWriter(capacity: 64 * 1024)
        minutes.write(to: &writer)
        quarters.write(to: &writer)
        try? store.replace("history", with: Compression.pack(writer.bytes))
    }

    /// Points a client does not have yet.
    func points(isLong: Bool, after minute: UInt32) -> History {
        var history = isLong ? quarters : minutes
        history.points = Array(history.points.drop { $0.minute <= minute })
        return history
    }
}
