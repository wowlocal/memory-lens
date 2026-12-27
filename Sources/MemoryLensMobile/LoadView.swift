#if os(iOS)
import Charts
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// CPU or GPU of one machine: now, over the day and over the month.
struct LoadCard: View {
    let machine: RemoteMachine
    let isGPU: Bool
    @State private var period = Period.live
    @State private var selected: Date?

    enum Period: String, CaseIterable {
        case live = "10 минут", day = "Сутки", month = "Месяц"
        var length: TimeInterval { self == .live ? 600 : self == .day ? 86_400 : 30 * 86_400 }
        /// A longer distance between points is a gap in the record.
        var step: TimeInterval { self == .live ? LiveHistory.longestStep : self == .day ? 150 : 2400 }
    }

    /// Coming back from the background reconnects, and then the chart has a gap to fill.
    private struct Need: Equatable {
        let period: Period
        let isOnline: Bool
    }

    private struct Point: Identifiable {
        let id: Int
        let date: Date
        let value: Double
        let source: HistoryPoint?
        /// Points before and after a gap belong to different lines.
        let segment: Int
    }

    private var points: [Point] {
        let raw: [(Date, Double, HistoryPoint?)]
        if period == .live {
            let now = Date.now, end = machine.history.last?.time ?? 0
            let live: [(Date, Double, HistoryPoint?)] = machine.history.compactMap { point in
                (isGPU ? point.gpu : point.cpu).map { (now.addingTimeInterval(point.time - end), $0, nil) }
            }
            // While the app was in the background only the agent measured.
            let missing = LiveHistory.missing(from: machine.recent, live: live.map(\.0.timeIntervalSince1970), since: now.timeIntervalSince1970 - period.length)
                .compactMap { item in (isGPU ? item.point.gpu : item.point.cpu).map { (Date(timeIntervalSince1970: item.time), Double($0) / 1000, Optional(item.point)) } }
            raw = (missing + live).sorted { $0.0 < $1.0 }
        } else {
            let start = UInt32(max(0, Date.now.timeIntervalSince1970 - period.length) / 60)
            raw = (period == .day ? machine.day : machine.month).points.compactMap { point in
                guard point.minute >= start, let value = isGPU ? point.gpu : point.cpu else { return nil }
                return (Date(timeIntervalSince1970: TimeInterval(point.minute) * 60), Double(value) / 1000, point)
            }
        }
        var segment = 0
        return raw.enumerated().map { index, item in
            if index > 0, item.0.timeIntervalSince(raw[index - 1].0) > period.step { segment += 1 }
            return Point(id: index, date: item.0, value: item.1, source: item.2, segment: segment)
        }
    }

    var body: some View {
        let points = points
        let picked = selected.flatMap { date in points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text((isGPU ? machine.gpuUse : machine.cpuUse).percent).font(.largeTitle.weight(.semibold)).monospacedDigit()
                Text(details).font(.subheadline).foregroundStyle(.secondary)
            }
            if !isGPU, !machine.cores.isEmpty { CoreBars(loads: machine.cores) }
            Picker("Период", selection: $period) { ForEach(Period.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented)
            Chart(Self.drawn(points)) { point in
                AreaMark(x: .value("Время", point.date), y: .value("Загрузка", point.value), series: .value("", point.segment))
                    .foregroundStyle(color.opacity(0.16))
                LineMark(x: .value("Время", point.date), y: .value("Загрузка", point.value), series: .value("", point.segment))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2))
            }
            // Apart from the line, so that a finger on the chart does not build the line anew.
            .chartOverlay { chart in
                if let picked, let frame = chart.plotFrame, let x = chart.position(forX: picked.date) {
                    GeometryReader { area in
                        Rectangle().fill(.secondary).frame(width: 1, height: area[frame].height).offset(x: area[frame].minX + x, y: area[frame].minY)
                    }
                    .allowsHitTesting(false)
                }
            }
            .chartXScale(domain: Date.now.addingTimeInterval(-period.length)...Date.now)
            .chartYScale(domain: 0...1)
            .chartYAxis { AxisMarks(values: [0, 0.5, 1]) { AxisGridLine(); AxisValueLabel(format: FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))) } }
            .chartXSelection(value: $selected)
            .frame(height: 170)
            .accessibilityLabel(isGPU ? "Загрузка GPU" : "Загрузка CPU")
            Text(note(points, picked)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 6)
        .task(id: Need(period: period, isOnline: machine.isOnline)) {
            if period == .live, machine.isOnline { await machine.updateRecent() }
            // The record gains a point a minute.
            while !Task.isCancelled, period != .live {
                await machine.updateHistory(isLong: period == .month)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// A month has thousands of points, and a phone some hundreds of pixels. The lowest and the
    /// highest of neighbors stay, so that no peak is lost.
    private static func drawn(_ points: [Point], atMost limit: Int = 320) -> [Point] {
        guard points.count > limit else { return points }
        let size = (points.count * 2 + limit - 1) / limit
        return stride(from: 0, to: points.count, by: size).flatMap { start -> [Point] in
            let part = points[start..<min(start + size, points.count)]
            // The ends of a gap must stay where they are.
            guard let first = part.first, let last = part.last, first.segment == last.segment else { return Array(part) }
            guard let low = part.min(by: { $0.value < $1.value }), let high = part.max(by: { $0.value < $1.value }), low.id != high.id else { return [first] }
            return low.id < high.id ? [low, high] : [high, low]
        }
    }

    private var color: Color { isGPU ? Palette.files : Palette.anonymous }

    private var details: String {
        guard isGPU else { return machine.info.map { Format.plural($0.cores, "ядро", "ядра", "ядер") } ?? "" }
        return (machine.sample?.gpus ?? []).map { gpu in
            gpu.name + (gpu.memoryUsed.map { " · " + Format.bytes($0) } ?? "") + (gpu.temperature.map { " · \($0) °C" } ?? "")
        }.joined(separator: "\n")
    }

    private func note(_ points: [Point], _ picked: Point?) -> String {
        if machine.isOutdated, period != .live { return "Агент на этом компьютере нужно обновить до версии 2.1." }
        guard !points.isEmpty else { return period == .live ? "Измеряем…" : "Записи пока нет. Агент добавляет по точке в минуту." }
        func when(_ date: Date) -> String { period == .month ? "\(Format.day(date)), \(Format.clock(date))" : Format.clock(date) }
        guard let picked else {
            let peak = points.max { $0.value < $1.value }!
            let average = period == .live ? LiveHistory.average(points.map { ($0.date.timeIntervalSince1970, $0.value) })
                : points.reduce(0) { $0 + $1.value } / Double(points.count)
            return "В среднем \(Format.percent(average)) · пик \(Format.percent(peak.value)), \(when(peak.date))"
        }
        let top = picked.source.map { isGPU ? $0.topGPU : $0.topCPU } ?? []
        return ([when(picked.date), Format.percent(picked.value)] + top.map { "\($0.name) \(Format.percent(Double($0.load) / 1000))" }).joined(separator: " · ")
    }
}

/// Drawn in one pass: a server has a hundred cores.
struct CoreBars: View {
    let loads: [UInt8]

    var body: some View {
        Canvas { context, size in
            let gap: CGFloat = loads.count > 24 ? 2 : 4
            let width = (size.width - gap * CGFloat(loads.count - 1)) / CGFloat(max(1, loads.count))
            var tracks = Path(), bars = Path()
            for (index, load) in loads.enumerated() {
                let x = (width + gap) * CGFloat(index), height = size.height * CGFloat(min(100, load)) / 100
                tracks.addRoundedRect(in: CGRect(x: x, y: 0, width: width, height: size.height), cornerSize: CGSize(width: 2, height: 2))
                if height > 0 { bars.addRoundedRect(in: CGRect(x: x, y: size.height - height, width: width, height: height), cornerSize: CGSize(width: 2, height: min(2, height / 2))) }
            }
            context.fill(tracks, with: .color(Color(.quaternarySystemFill)))
            context.fill(bars, with: .color(Palette.anonymous))
        }
        .frame(height: 34)
        .accessibilityElement()
        .accessibilityLabel("Загрузка по ядрам")
        .accessibilityValue(loads.map { "\($0) %" }.joined(separator: ", "))
    }
}
#endif
