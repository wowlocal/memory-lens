import AppKit
import LensWire
import MemoryLensCore

/// One small bar for each processor core.
final class CoreBarsView: NSView {
    var loads: [UInt8] = [] { didSet { if loads != oldValue { needsDisplay = true; toolTip = summary } } }

    private var summary: String {
        loads.enumerated().map { "Ядро \($0 + 1): \($1) %" }.joined(separator: "\n")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !loads.isEmpty else { return }
        let gap: CGFloat = loads.count > 48 ? 1 : 3
        let width = min(16, (bounds.width - gap * CGFloat(loads.count - 1)) / CGFloat(loads.count))
        for (index, load) in loads.enumerated() {
            let track = NSRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: bounds.height)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            var fill = track
            fill.size.height = max(load > 0 ? 2 : 0, track.height * CGFloat(min(100, load)) / 100)
            Metric.cpu.color.setFill()
            NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
        }
    }
}

/// CPU or GPU: the load now and how it was during the day and the month, with the programs
/// that caused it.
final class LoadCardView: NSView {
    enum Period: Int, CaseIterable {
        case live, day, month
        var title: String { ["10 минут", "Сутки", "Месяц"][rawValue] }
        var length: TimeInterval { [600, 86_400, 30 * 86_400][rawValue] }
    }

    /// Asks for the recorded history of a period.
    var onNeedHistory: ((Period) -> Void)?

    private let title = NSTextField.label(size: 15, weight: .semibold)
    private let value = NSTextField.label("—", size: 28, weight: .semibold, monospacedDigits: true)
    private let details = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let bars = CoreBarsView()
    private let periods = GlassSegmentedControl(labels: Period.allCases.map(\.title))
    private let chart = LoadChartView()
    private let note = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)

    private var section = MachineSection.cpu
    private var live: [HistoryPoint] = []
    private var liveTimes: [TimeInterval] = []
    private var latest: (sample: SystemSample, cores: [UInt8])?
    private var needsRecentHistory = true
    private var recorded: [Period: History] = [:]
    private var shown: [HistoryPoint] = []
    private var shownTimes: [TimeInterval] = []
    private var hovered: Int?
    var problem: String?

    private var period: Period { Period(rawValue: periods.selected) ?? .live }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        periods.onChange = { [weak self] _ in self?.changePeriod() }
        periods.setAccessibilityLabel("Период")
        let top = NSStackView(views: [title, NSView(), periods])
        let numbers = NSStackView(views: [value, details, NSView(), bars])
        numbers.alignment = .centerY
        numbers.spacing = 12
        let stack = NSStackView(views: [top, numbers, chart, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for view in [top, numbers, chart, note] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        details.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bars.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            chart.heightAnchor.constraint(equalToConstant: 130), bars.heightAnchor.constraint(equalToConstant: 36),
            bars.widthAnchor.constraint(equalToConstant: 300),
        ])
        chart.onHover = { [weak self] index in
            self?.hovered = index
            self?.updateNote()
        }
        pinned(stack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ section: MachineSection) {
        self.section = section
        title.stringValue = section == .gpu ? "Загрузка GPU" : "Загрузка CPU"
        bars.isHidden = section == .gpu
        chart.color = (section.metric ?? .cpu).color
        if period != .live { onNeedHistory?(period) }
        if let latest { display(latest.sample, cores: latest.cores) }
        redraw()
    }

    /// One live reading, with the programs of the last process sample.
    func update(_ sample: SystemSample?, cores: [UInt8], snapshot: ProcessSnapshot?, visible: Bool) {
        guard let sample else { return }
        latest = (sample, cores)
        let gpu = sample.gpus.compactMap(\.utilization).max()
        func top(_ metric: Metric) -> [HistoryPoint.Share] {
            guard let snapshot else { return [] }
            return MemoryQuery.leaders(in: snapshot, metric: metric, count: History.topCount, programsOnly: false).map {
                HistoryPoint.Share(name: $0.name, load: UInt32(clamping: metric.value($0) ?? 0))
            }
        }
        let now = Date().timeIntervalSince1970
        // Nobody measured here for a while. The agent did.
        if now - (liveTimes.last ?? 0) > 30 { needsRecentHistory = true }
        live.append(HistoryPoint(minute: UInt32(now / 60), cpu: sample.cpu.map { UInt16(clamping: $0) }, gpu: gpu.map { UInt16(clamping: $0 * 10) },
                                 memory: 0, swap: 0, topCPU: top(.cpu), topGPU: top(.gpu)))
        liveTimes.append(now)
        let old = liveTimes.partitioningIndex { $0 >= now - Period.live.length }
        live.removeFirst(old)
        liveTimes.removeFirst(old)
        // Keep the measurements, but skip chart layout and formatting offscreen.
        guard visible else { return }
        display(sample, cores: cores)
        if period == .live { redraw() }
    }

    private func display(_ sample: SystemSample, cores: [UInt8]) {
        if period == .live, needsRecentHistory {
            needsRecentHistory = false
            onNeedHistory?(.live)
        }
        if section == .cpu {
            value.stringValue = sample.cpu.map { Format.percent(Double($0) / 1000) } ?? "—"
            let load = sample.load.map { "средняя нагрузка за минуту \(Format.rate(Double($0) / 100))" }
            details.stringValue = [cores.isEmpty ? nil : Format.plural(cores.count, "ядро", "ядра", "ядер"), load].compactMap { $0 }.joined(separator: " · ")
            bars.loads = cores
        } else {
            let gpu = sample.gpus.compactMap(\.utilization).max()
            value.stringValue = gpu.map { "\($0) %" } ?? "—"
            details.stringValue = sample.gpus.isEmpty ? "Видеокарта не найдена" : sample.gpus.map(describe).joined(separator: "   ")
        }
    }

    private func describe(_ gpu: GPUSample) -> String {
        var parts = [gpu.name]
        if let used = gpu.memoryUsed {
            parts.append(gpu.memoryTotal.map { "\(Format.bytes(used)) из \(Format.bytes($0))" } ?? "\(Format.bytes(used)) RAM")
        }
        if let temperature = gpu.temperature { parts.append("\(temperature) °C") }
        if let watts = gpu.watts { parts.append("\(watts) Вт") }
        return parts.joined(separator: " · ")
    }

    func update(_ history: History, for period: Period) {
        recorded[period] = history
        if period == self.period, !isHiddenOrHasHiddenAncestor { redraw() }
    }

    private func changePeriod() {
        hovered = nil
        if period == .live, let latest { display(latest.sample, cores: latest.cores) }
        redraw()
        if period != .live { onNeedHistory?(period) }
    }

    /// The period on screen when it needs refreshing from the record.
    var recordedPeriod: Period? { period == .live ? nil : period }

    private func redraw() {
        let now = Date().timeIntervalSince1970
        var points = recorded[period]?.points ?? [], times = points.map { TimeInterval($0.minute) * 60 }
        if period == .live {
            let missing = recorded[.live].map { LiveHistory.missing(from: $0, live: liveTimes, since: now - period.length) } ?? []
            let all = (missing + zip(liveTimes, live).map { (time: $0, point: $1) }).sorted { $0.time < $1.time }
            points = all.map(\.point)
            times = all.map(\.time)
        }
        let isGPU = section == .gpu
        let known = points.indices.filter { (isGPU ? points[$0].gpu : points[$0].cpu) != nil }
        shown = known.map { points[$0] }
        shownTimes = known.map { times[$0] }
        let step: TimeInterval = [LiveHistory.longestStep, 150, 40 * 60][period.rawValue]
        chart.update(zip(shown, shownTimes).map { point, time in
            let (value, peak) = isGPU ? (point.gpu, point.gpuPeak) : (point.cpu, point.cpuPeak)
            return LoadChartView.Point(time: time, value: Double(value ?? 0) / 1000, peak: period == .month ? peak.map { Double($0) / 1000 } : nil)
        }, range: now - period.length...now, longestStep: step)
        updateNote()
    }

    private func updateNote() {
        let isGPU = section == .gpu
        func percent(_ value: UInt16?) -> String { value.map { Format.percent(Double($0) / 1000) } ?? "—" }
        func when(_ index: Int) -> String {
            let date = Date(timeIntervalSince1970: shownTimes[index])
            return period == .live ? Format.time(date) : period == .day ? Format.clock(date) : "\(Format.day(date)), \(Format.clock(date))"
        }
        if let hovered, shown.indices.contains(hovered) {
            let point = shown[hovered]
            var parts = [when(hovered), percent(isGPU ? point.gpu : point.cpu)]
            if period == .month { parts.append("до \(percent(isGPU ? point.gpuPeak : point.cpuPeak))") }
            let top = isGPU ? point.topGPU : point.topCPU
            parts += top.map { "\($0.name) \(Format.percent(Double($0.load) / 1000))" }
            note.stringValue = parts.joined(separator: " · ")
        } else if let peak = shown.indices.max(by: { (isGPU ? shown[$0].gpuPeak : shown[$0].cpuPeak) ?? 0 < (isGPU ? shown[$1].gpuPeak : shown[$1].cpuPeak) ?? 0 }) {
            let values = shown.map { Double((isGPU ? $0.gpu : $0.cpu) ?? 0) }
            let average = UInt16(period == .live ? LiveHistory.average(zip(shownTimes, values).map { (time: $0, value: $1) })
                : values.reduce(0, +) / Double(max(1, values.count)))
            note.stringValue = "В среднем \(percent(average)) · пик \(percent(isGPU ? shown[peak].gpuPeak : shown[peak].cpuPeak)), \(when(peak)) · наведите на график, чтобы увидеть, кто грузил"
        } else {
            note.stringValue = period == .live ? "Измеряем…" : problem ?? "Записи пока нет. Агент добавляет по точке в минуту."
        }
        chart.setAccessibilityLabel(title.stringValue + ", " + period.title.lowercased())
        chart.setAccessibilityValue(note.stringValue)
    }
}
