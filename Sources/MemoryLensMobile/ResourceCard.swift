#if os(iOS)
import Charts
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// The RAM over the last ten minutes, and the swap.
struct MemoryHistoryCard: View {
    let machine: RemoteMachine

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HistoryRow(title: "RAM без кэша", value: machine.memoryUse.percent, points: machine.history) { $0.memory }
            if let sample = machine.sample { Stat(title: "Swap", value: Format.bytes(sample.swapUsed)) }
        }
        .padding(.vertical, 6)
    }
}

/// A headline number and the last ten minutes of the same measure. Touch the chart to read a point.
struct HistoryRow: View {
    let title: String
    let value: String
    let points: [RemoteMachine.HistoryPoint]
    let measure: (RemoteMachine.HistoryPoint) -> Double?
    @State private var selected: TimeInterval?

    var body: some View {
        let end = points.last?.time ?? 0
        let series = points.compactMap { point in measure(point).map { (time: point.time, value: $0) } }
        let picked = selected.flatMap { time in series.min { abs($0.time - time) < abs($1.time - time) } }
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let picked {
                    Text("\(Self.ago(end - picked.time)) · \(Optional(picked.value).percent)").font(.subheadline.weight(.semibold))
                } else {
                    Text(value).font(.subheadline.weight(.semibold))
                }
            }
            .monospacedDigit()
            Chart {
                ForEach(series, id: \.time) { point in
                    AreaMark(x: .value("Время", point.time), y: .value(title, point.value))
                        .foregroundStyle(Palette.meter.opacity(0.14))
                    LineMark(x: .value("Время", point.time), y: .value(title, point.value))
                        .foregroundStyle(Palette.meter).lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let picked {
                    RuleMark(x: .value("Время", picked.time)).foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
            .chartYScale(domain: 0...1)
            // The scale grows with the session, from two minutes up to ten.
            .chartXScale(domain: min(points.first?.time ?? end, end - 120)...end)
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(values: [0, 1]) { AxisGridLine() } }
            .chartXSelection(value: $selected)
            .frame(height: 40)
            .accessibilityLabel("\(title), последние 10 минут")
            .accessibilityValue(value)
        }
    }

    private static func ago(_ seconds: TimeInterval) -> String {
        let seconds = Int(max(0, seconds))
        return seconds < 60 ? "\(seconds) с назад" : "\(seconds / 60) мин назад"
    }
}
#endif
