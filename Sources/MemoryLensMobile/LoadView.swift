#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// CPU or GPU of one machine: now, over the day and over the month.
struct LoadCard: View {
    let machine: RemoteMachine
    let isGPU: Bool
    @State private var period = Period.live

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

    private struct Point {
        let date: Date
        let value: Double
        let source: HistoryPoint?
        /// Points before and after a gap belong to different lines.
        let segment: Int
    }

    private var points: [Point] {
        let raw: [(Date, Double, HistoryPoint?)]
        if period == .live {
            let now = machine.sampledAt ?? Date.now, end = machine.history.last?.time ?? 0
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
            return Point(date: item.0, value: item.1, source: item.2, segment: segment)
        }
    }

    var body: some View {
        let points = points
        let end = period == .live ? (machine.sampledAt ?? Date.now).timeIntervalSince1970
            : floor(Date.now.timeIntervalSince1970 / 60) * 60
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text((isGPU ? machine.gpuUse : machine.cpuUse).percent).font(.largeTitle.weight(.semibold)).monospacedDigit()
                Text(details).font(.subheadline).foregroundStyle(.secondary)
            }
            if !isGPU, !machine.cores.isEmpty { CoreBars(loads: machine.cores) }
            Picker("Период", selection: $period) { ForEach(Period.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented)
            Graph(points: points.map { .init(time: $0.date.timeIntervalSince1970, value: $0.value, segment: $0.segment) },
                  range: (end - period.length)...end, scale: period == .live ? .minutes : period == .day ? .day : .month,
                  color: color, label: isGPU ? "Загрузка GPU" : "Загрузка CPU") { index in
                note(points, index.map { points[$0] })
            }
            .id(period)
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

    /// Scrubbing changes only the cursor and the note. The source series is
    /// prepared by the parent when the period or the readings actually change.
    private struct Graph: View {
        let points: [UsagePlot.Point]
        let range: ClosedRange<TimeInterval>
        let scale: UsagePlot.Scale
        let color: Color
        let label: String
        let note: (Int?) -> String
        @State private var selected: TimeInterval?

        var body: some View {
            let index = selected.flatMap { UsagePlot.nearest($0, in: points) }
            UsagePlot(points: points, range: range, scale: scale, color: color, label: label, selected: $selected)
                .frame(height: 170)
            Text(note(index)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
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
