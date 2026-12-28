import Foundation
import LensWire
import MemoryLensCore

/// The load of the last ten minutes as equal bars.
///
/// Made only of what the overview receives anyway. An agent is silent while nothing changes, so
/// a reading holds until the next one. Minutes nobody watched come from the agent's own record.
package struct LoadBars: Equatable, Sendable {
    package static let count = 60
    package static let step: TimeInterval = 10

    /// From 0 to 1, the oldest first. Nil where nobody measured.
    package private(set) var values: [Double?]
    /// Steps since 1970 at the end of the last bar. Bars stand at round moments, so that a new
    /// reading changes only the last one.
    private var end: Int

    package static let empty = LoadBars(values: [Double?](repeating: nil, count: count), end: 0)

    /// `live` is in time order and holds until `until`. A recorded minute is named by its end.
    package init(live: [(time: TimeInterval, value: Double)], until: TimeInterval, recorded: [(time: TimeInterval, value: Double)],
                 now: TimeInterval) {
        end = Int((now / Self.step).rounded(.up))
        let first = end - Self.count, start = Double(first) * Self.step
        var sums = [Double](repeating: 0, count: Self.count), lengths = sums
        for (index, reading) in live.enumerated() {
            let next = index + 1 < live.count ? live[index + 1].time : max(until, reading.time)
            // After a longer silence nobody was listening.
            guard next - reading.time <= LiveHistory.longestStep, next > start else { continue }
            var time = max(start, reading.time)
            while time < next {
                let bar = Int(time / Self.step) - first
                guard bar < Self.count else { break }
                let edge = min(next, Double(first + bar + 1) * Self.step)
                sums[bar] += reading.value * (edge - time)
                lengths[bar] += edge - time
                time = edge
            }
        }
        values = zip(sums, lengths).map { $1 > 0 ? $0 / $1 : nil }
        for minute in recorded {
            for bar in Int(minute.time / Self.step) - first - 6..<Int(minute.time / Self.step) - first
            where values.indices.contains(bar) && values[bar] == nil { values[bar] = minute.value }
        }
    }

    private init(values: [Double?], end: Int) { (self.values, self.end) = (values, end) }

    /// All machines together, each with its own weight. Every part must be made at the same moment.
    package init(_ parts: [(bars: LoadBars, weight: Double)]) {
        end = parts.lazy.map(\.bars.end).max() ?? 0
        values = (0..<Self.count).map { bar in
            var sum = 0.0, weight = 0.0
            for part in parts {
                guard let value = part.bars.values[bar] else { continue }
                sum += value * part.weight
                weight += part.weight
            }
            return weight > 0 ? sum / weight : nil
        }
    }

    package var peak: Double? { values.lazy.compactMap { $0 }.max() }
    package var average: Double? {
        let known = values.compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
    }

    /// As many bars as fit, each at least `pitch` wide with its gap.
    package func fitted(to width: Double, pitch: Double = 4.5) -> [Double?] {
        let size = [1, 2, 3].first { width * Double($0) / Double(Self.count) >= pitch } ?? 4
        guard size > 1 else { return values }
        let count = Self.count / size
        var bars = [Double?](repeating: nil, count: count)
        // Joined at round moments too, or every bar would change with each step.
        var stop = (end + size - 1) / size * size
        for i in bars.indices.reversed() {
            let range = max(0, stop - size - end + Self.count)..<min(Self.count, stop - end + Self.count)
            var sum = 0.0, known = 0
            for index in range {
                if let value = values[index] { sum += value; known += 1 }
            }
            if known > 0 { bars[i] = sum / Double(known) }
            stop -= size
        }
        return bars
    }
}

extension RemoteMachine {
    /// CPU or GPU over the last ten minutes. Other resources have no bars.
    package func loadBars(_ section: MachineSection, now: Date = .now) -> LoadBars {
        let live: (HistoryPoint) -> Double?, recorded: (LensWire.HistoryPoint) -> UInt16?
        switch section {
        case .cpu: (live, recorded) = ({ $0.cpu }, { $0.cpu })
        case .gpu: (live, recorded) = ({ $0.gpu }, { $0.gpu })
        case .overview, .memory, .disk, .agents: return .empty
        }
        // Readings carry the machine's own clock.
        let last = history.last?.time ?? 0, seen = sampledAt?.timeIntervalSince1970 ?? 0, now = now.timeIntervalSince1970
        return LoadBars(
            live: history.compactMap { point in live(point).map { (seen + point.time - last, $0) } },
            until: isOnline ? min(now, seen + LiveHistory.longestStep) : seen,
            recorded: recent.points.compactMap { point in recorded(point).map { (TimeInterval(point.minute) * 60, Double($0) / 1000) } },
            now: now)
    }

    /// Whether some of the last ten minutes were not seen here, so that the agent's record helps.
    var hasGap: Bool {
        guard let sampledAt, let first = history.first, let last = history.last else { return true }
        let age = Date.now.timeIntervalSince(sampledAt)
        return age > LiveHistory.longestStep || age + last.time - first.time < Self.historyDuration - LiveHistory.longestStep
            || zip(history, history.dropFirst()).contains { $1.time - $0.time > LiveHistory.longestStep }
    }

    /// Asks once for the minutes missing from the bars.
    func fillGap() {
        guard fillsGaps, isOnline, hasGap else { return }
        Task { [weak self] in
            guard let self, fillsGaps else { return }
            await updateRecent()
        }
    }
}

extension Fleet {
    /// The answering machines together: processors weigh by their cores, video cards are equal.
    package func loadBars(_ section: MachineSection, now: Date = .now) -> LoadBars {
        LoadBars(machines.filter(\.isOnline).map { machine in
            let weight = section == .cpu ? machine.info?.cores ?? 0 : machine.sample?.gpus.count ?? 0
            return (machine.loadBars(section, now: now), Double(weight))
        })
    }
}
