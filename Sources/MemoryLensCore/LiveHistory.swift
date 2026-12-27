import Foundation
import LensWire

/// The last minutes as seen live, completed from the agent's record. While an app is closed or in
/// the background nobody measures here, but the agent keeps writing a point a minute.
package enum LiveHistory {
    /// Live and recorded points this close belong to one line.
    package static let longestStep: TimeInterval = 100

    /// Recorded minutes without a live reading near them, with the middle of each minute.
    package static func missing(from record: History, live: [TimeInterval], since start: TimeInterval) -> [(time: TimeInterval, point: HistoryPoint)] {
        record.points.compactMap { point in
            let time = TimeInterval(point.minute) * 60 - 30
            guard time >= start, !live.contains(where: { abs($0 - time) <= 30 }) else { return nil }
            return (time, point)
        }
    }

    /// The average over time. A recorded minute counts for more than one of many live readings.
    package static func average(_ points: [(time: TimeInterval, value: Double)]) -> Double {
        guard let first = points.first else { return 0 }
        var sum = 0.0, length = 0.0
        for (previous, next) in zip(points, points.dropFirst()) where next.time - previous.time <= longestStep {
            sum += (previous.value + next.value) / 2 * (next.time - previous.time)
            length += next.time - previous.time
        }
        return length > 0 ? sum / length : first.value
    }
}
