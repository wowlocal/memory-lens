#if os(iOS)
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
            UsagePlot(points: series.map { .init(time: $0.time, value: $0.value) },
                      range: min(points.first?.time ?? end, end - 120)...end, scale: .compact,
                      color: Palette.meter, label: title + ", последние 10 минут", selected: $selected)
                .frame(height: 40)
        }
    }

    private static func ago(_ seconds: TimeInterval) -> String {
        let seconds = Int(max(0, seconds))
        return seconds < 60 ? "\(seconds) с назад" : "\(seconds / 60) мин назад"
    }
}
#endif
