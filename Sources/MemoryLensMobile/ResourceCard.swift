#if os(iOS)
import Charts
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// Everything besides RAM, one measure per row, each with its own scale from 0 to 100 %.
struct ResourceCard: View {
    let machine: RemoteMachine

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HistoryRow(title: "RAM без кэша", value: machine.memoryUse.percent, points: machine.history) { $0.memory }
            HistoryRow(title: "CPU", value: machine.cpuUse.percent, points: machine.history) { $0.cpu }
            ForEach(Array((machine.sample?.gpus ?? []).enumerated()), id: \.offset) { index, gpu in
                if index == 0, gpu.utilization != nil {
                    HistoryRow(title: gpu.name, value: machine.gpuUse.percent, points: machine.history) { $0.gpu }
                }
                Text(details(of: gpu, numbered: index > 0)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack(alignment: .top, spacing: 26) {
                if let sample = machine.sample {
                    Stat(title: "Swap", value: Format.bytes(sample.swapUsed))
                    if let free = sample.diskFree { Stat(title: "Свободно на диске", value: Format.bytes(free)) }
                    if let load = sample.load { Stat(title: "Нагрузка, 1 мин", value: Format.rate(Double(load) / 100)) }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func details(of gpu: GPUSample, numbered: Bool) -> String {
        var parts: [String] = numbered ? [gpu.name] : []
        if numbered, let load = gpu.utilization { parts.append("\(load) %") }
        if let used = gpu.memoryUsed {
            parts.append(gpu.memoryTotal.map { "видеопамять \(Format.bytes(used)) из \(Format.bytes($0))" }
                ?? "занимает \(Format.bytes(used)) RAM")
        }
        if let temperature = gpu.temperature { parts.append("\(temperature) °C") }
        if let watts = gpu.watts { parts.append("\(watts) Вт") }
        return parts.isEmpty ? gpu.name : parts.joined(separator: " · ")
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
