import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

// MARK: - Physical RAM

@MainActor
struct RAMSegment {
    let category: RAMCategory
    let color: NSColor
    var bytes: (PhysicalMemory) -> UInt64 { category.bytes }

    private static let colors: [String: NSColor] = [
        "anonymous": Palette.anonymous, "compressed": Palette.compressed, "wired": Palette.wired,
        "files": Palette.files, "other": Palette.other, "free": Palette.free,
    ]

    static let all: [RAMSegment] = RAMCategory.all.map { category in
        RAMSegment(category: category, color: colors[category.id] ?? Palette.other)
    }
}

/// Stacked bar drawn with one CALayer per segment; widths animate between samples.
final class RAMBarView: NSView, NSViewToolTipOwner {
    private let segmentLayers = RAMSegment.all.map { _ in CALayer() }
    private var memory: PhysicalMemory?
    var terms = MemoryTerms.mac
    private var hasLaidOut = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        segmentLayers.forEach { layer?.addSublayer($0) }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 30) }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = Palette.free.cgColor
        for (segment, sublayer) in zip(RAMSegment.all, segmentLayers) {
            sublayer.backgroundColor = segment.color.cgColor
        }
    }

    func update(_ memory: PhysicalMemory) {
        guard memory != self.memory else { return }
        self.memory = memory
        withLayerTransaction(duration: hasLaidOut ? 0.5 : nil) { layoutSegments() }
    }

    override func layout() {
        super.layout()
        withLayerTransaction { layoutSegments() }
        hasLaidOut = true
        removeAllToolTips()
        for index in segmentLayers.indices where segmentLayers[index].frame.width > 0 {
            addToolTip(segmentLayers[index].frame, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1))
        }
    }

    private func layoutSegments() {
        guard let memory, memory.total > 0 else { return }
        let gap: CGFloat = 2
        var x: CGFloat = 0
        let scale = bounds.width / CGFloat(memory.total)
        for (segment, sublayer) in zip(RAMSegment.all, segmentLayers) {
            let width = (CGFloat(segment.bytes(memory)) * scale).rounded()
            // The free segment is the track itself; it needs no gap after it.
            let visible = max(0, width - gap)
            sublayer.frame = CGRect(x: x, y: 0, width: visible, height: bounds.height)
            x += width
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        guard let memory, let raw = data.map({ Int(bitPattern: $0) - 1 }), RAMSegment.all.indices.contains(raw) else {
            return ""
        }
        let segment = RAMSegment.all[raw]
        return "\(terms.title(segment.category)) · \(Format.bytes(segment.bytes(memory)))\n\(terms.explanation(segment.category))"
    }
}

/// A small rounded colour chip that resolves its dynamic colour for the current appearance.
final class SwatchView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }

    init(color: NSColor, size: CGFloat = 9, radius: CGFloat = 3) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
}

final class LegendItemView: NSView {
    private let caption: NSTextField
    private let category: RAMCategory
    private let value = NSTextField.label(size: 15, weight: .semibold, monospacedDigits: true)
    private var title = "", compactTitle = ""
    private var titleWidth: CGFloat = 0

    init(segment: RAMSegment) {
        category = segment.category
        caption = NSTextField.label(size: 11, color: .secondaryLabelColor)
        super.init(frame: .zero)
        let swatch = SwatchView(color: segment.color)
        [swatch, caption, value].forEach(addSubview)
        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: leadingAnchor),
            swatch.topAnchor.constraint(equalTo: topAnchor, constant: 3),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setTerms(.mac)
    }

    func setTerms(_ terms: MemoryTerms) {
        title = terms.title(category)
        compactTitle = terms.isLinux && category.id == "compressed" ? "Сжатый swap" : category.shortTitle
        caption.show(title)
        titleWidth = caption.intrinsicContentSize.width
        toolTip = terms.explanation(category)
        setAccessibilityLabel(title)
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // The grid determines the column width. A change of numbers should not
    // force AppKit to recalculate the sizes of all six legend entries.
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 34) }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 16)
        caption.show(width < titleWidth ? compactTitle : title)
        caption.frame = NSRect(x: 16, y: 0, width: width, height: 14)
        value.frame = NSRect(x: 16, y: 15, width: width, height: 19)
    }

    func update(_ bytes: UInt64) {
        let text = Format.bytes(bytes)
        guard value.stringValue != text else { return }
        value.stringValue = text
        setAccessibilityValue(text)
    }
}

final class RAMCardView: NSView {
    private let summary = NSTextField.label("Читаем счётчики RAM…", size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = RAMBarView()
    private let legend = RAMSegment.all.map { LegendItemView(segment: $0) }
    private let note = NSTextField.label(MemoryTerms.mac.filesNote, size: 11, color: .tertiaryLabelColor)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let title = NSTextField.label("Физическая RAM", size: 15, weight: .semibold)
        title.setAccessibilityRole(.staticText)
        summary.alignment = .right
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // A single unbreakable caption used to expand a 980 pt window
        // when the process sidebar and the swap card appeared together.
        note.usesSingleLineMode = false
        note.cell?.wraps = true
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 2
        note.preferredMaxLayoutWidth = 280
        note.setContentCompressionResistancePriority(.init(40), for: .horizontal)
        let header = NSStackView(views: [title, NSView(), summary])
        header.alignment = .firstBaseline

        let grid = NSStackView(views: [legend[0..<3], legend[3..<6]].map { row in
            let stack = NSStackView(views: Array(row))
            stack.distribution = .fillEqually
            stack.alignment = .top
            stack.spacing = 18
            return stack
        })
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 12
        for row in grid.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        }


        let stack = NSStackView(views: [header, bar, grid, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(16, after: bar)
        for view in [header, bar, note] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        pinned(stack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setTerms(_ terms: MemoryTerms) {
        guard terms != bar.terms else { return }
        bar.terms = terms
        note.stringValue = terms.filesNote
        legend.forEach { $0.setTerms(terms) }
    }

    func setStatus(_ status: Status) {
        switch status {
        case .live: break
        case .stale: summary.stringValue = "Счётчики недоступны · показан предыдущий замер"
        case .unavailable: summary.stringValue = "Счётчики RAM временно недоступны"
        }
    }

    func update(_ memory: PhysicalMemory) {
        summary.show("\(Format.bytes(memory.total - memory.free)) занято из \(Format.bytes(memory.total))")
        bar.update(memory)
        for (segment, item) in zip(RAMSegment.all, legend) { item.update(segment.bytes(memory)) }
    }
}

// MARK: - Swap

/// Two-series sparkline rendered with CAShapeLayers; a path rebuild costs microseconds.
final class SparklineView: NSView {
    private let readLine = CAShapeLayer()
    private let writeLine = CAShapeLayer()
    private let writeFill = CAShapeLayer()
    private let baseline = CALayer()
    private var points: [SwapPoint] = []
    private var uptime: TimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.masksToBounds = true
        for line in [readLine, writeLine] {
            line.fillColor = nil
            line.lineWidth = 1.6
            line.lineJoin = .round
            line.lineCap = .round
        }
        layer?.addSublayer(baseline)
        layer?.addSublayer(writeFill)
        layer?.addSublayer(readLine)
        layer?.addSublayer(writeLine)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        readLine.strokeColor = Palette.swapRead.cgColor
        writeLine.strokeColor = Palette.swapWrite.cgColor
        writeFill.fillColor = Palette.swapWrite.withAlphaComponent(0.16).cgColor
        baseline.backgroundColor = NSColor.separatorColor.cgColor
    }

    func update(_ points: [SwapPoint], uptime: TimeInterval) {
        self.points = points
        self.uptime = uptime
        rebuild()
    }

    override func layout() {
        super.layout()
        rebuild()
    }

    private func rebuild() {
        withLayerTransaction {
            for shape in [readLine, writeLine, writeFill] { shape.frame = bounds }
            baseline.frame = CGRect(x: 0, y: 0.5, width: bounds.width, height: 1)
            let window = MemoryMonitor.swapHistoryDuration
            let cutoff = uptime - window
            let visible = points.drop(while: { $0.time < cutoff })
            guard !visible.isEmpty, bounds.width > 0 else {
                readLine.path = nil; writeLine.path = nil; writeFill.path = nil
                return
            }
            let peak = max(1, visible.reduce(0) { max($0, $1.rates.read, $1.rates.written) })
            let inset: CGFloat = 2
            let height = bounds.height - inset * 2
            let width = bounds.width
            func position(_ point: SwapPoint, _ value: Double) -> CGPoint {
                CGPoint(
                    x: width * CGFloat((point.time - cutoff) / window),
                    y: inset + height * CGFloat(value / peak)
                )
            }
            let read = CGMutablePath(), write = CGMutablePath(), fill = CGMutablePath()
            var previous: SwapPoint?
            var segmentStartX: CGFloat = 0
            func closeFill(at point: SwapPoint) {
                fill.addLine(to: CGPoint(x: position(point, 0).x, y: 0))
                fill.addLine(to: CGPoint(x: segmentStartX, y: 0))
                fill.closeSubpath()
            }
            for point in visible {
                let r = position(point, point.rates.read), w = position(point, point.rates.written)
                if previous?.time == point.startTime {
                    read.addLine(to: r)
                    write.addLine(to: w)
                    fill.addLine(to: w)
                } else {
                    if let previous { closeFill(at: previous) }
                    read.move(to: r)
                    write.move(to: w)
                    fill.move(to: w)
                    segmentStartX = w.x
                }
                previous = point
            }
            if let previous { closeFill(at: previous) }
            readLine.path = read
            writeLine.path = write
            writeFill.path = fill
        }
    }
}

final class SwapCardView: NSView {
    private let title = NSTextField.label("Swap на SSD", size: 15, weight: .semibold)
    private let value = NSTextField.label("—", size: 28, weight: .semibold, monospacedDigits: true)
    private let sparkline = SparklineView()
    private let placeholder = NSTextField.label("Измеряем чтение и запись…", size: 11, color: .secondaryLabelColor)
    private let readRate = NSTextField.label(size: 11, weight: .medium, monospacedDigits: true)
    private let writeRate = NSTextField.label(size: 11, weight: .medium, monospacedDigits: true)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let caption = NSTextField.label("на диске", size: 12, color: .secondaryLabelColor)
        let valueRow = NSStackView(views: [value, caption])
        valueRow.alignment = .firstBaseline
        valueRow.spacing = 6

        let rates = NSStackView(views: [
            rateLabel("Чтение", Palette.swapRead, readRate),
            rateLabel("Запись", Palette.swapWrite, writeRate),
        ])
        rates.spacing = 14

        let footnote = NSTextField.label("2 мин · страниц в секунду", size: 10, color: .tertiaryLabelColor)

        let chart = NSView()
        chart.pinned(sparkline)
        chart.addSubview(placeholder)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            placeholder.centerYAnchor.constraint(equalTo: chart.centerYAnchor),
            placeholder.leadingAnchor.constraint(equalTo: chart.leadingAnchor),
        ])

        let stack = NSStackView(views: [title, valueRow, chart, rates, footnote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(2, after: title)
        stack.setCustomSpacing(4, after: rates)
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        chart.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        chart.setContentHuggingPriority(.init(1), for: .vertical)
        stack.distribution = .fill
        stack.setHuggingPriority(.init(1), for: .vertical)
        stack.setCustomSpacing(10, after: valueRow)
        rates.setContentCompressionResistancePriority(.required, for: .vertical)
        pinned(stack)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Swap на SSD")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setTitle(_ text: String) {
        title.stringValue = text
        setAccessibilityLabel(text)
    }

    private func rateLabel(_ title: String, _ color: NSColor, _ value: NSTextField) -> NSView {
        let dot = SwatchView(color: color, size: 7, radius: 3.5)
        let label = NSTextField.label(title, size: 11, color: .secondaryLabelColor)
        let stack = NSStackView(views: [dot, label, value])
        stack.spacing = 4
        return stack
    }

    func update(used: UInt64?, history: [SwapPoint], uptime: TimeInterval) {
        let text = Format.bytes(used)
        if value.stringValue != text { value.stringValue = text }
        sparkline.update(history, uptime: uptime)
        placeholder.isHidden = !history.isEmpty
        let latest = history.last.flatMap { uptime - $0.time < MemoryMonitor.interval ? $0.rates : nil }
        readRate.show(latest.map { Format.rate($0.read) } ?? "—")
        writeRate.show(latest.map { Format.rate($0.written) } ?? "—")
        setAccessibilityValue("\(text), чтение \(readRate.stringValue), запись \(writeRate.stringValue) страниц в секунду")
    }
}

// MARK: - Machine status

/// A reading already present in the current subscription. The overview
/// names the limiting resource, rather than averaging unrelated percentages.
struct MachineStatus: Equatable {
    let level: Pressure?
    let title: String
    let help: String

    static func unavailable(_ title: String, _ detail: String? = nil) -> Self {
        Self(level: nil, title: title, help: detail ?? title)
    }

    @MainActor static func reading(_ section: MachineSection, sample: SystemSample?, memory: SystemMemory?,
                                   terms: MemoryTerms, work: WorkReport? = nil) -> Self {
        func agents() -> Self {
            guard let work else { return .unavailable("Ждём отчёт агентов") }
            let active = work.sessions.count { $0.state == .running }
            let waiting = work.claims.count { $0.state == .waiting }
            let running = Format.plural(active, "агент", "агента", "агентов")
            let limited = work.isLimited ? " Видны только доступные сеансы." : ""
            if waiting > 0 {
                return Self(level: .elevated, title: "В очереди \(waiting)",
                            help: "Активных сеансов — \(active). Заявок на занятые ресурсы в очереди — \(waiting)." + limited)
            }
            return Self(level: active == 0 ? nil : .normal, title: active == 0 ? "Нет активных агентов" : running,
                        help: "Активных сеансов — \(active). Очереди за ресурсами нет." + limited)
        }
        guard let sample else { return .unavailable("Ждём замер") }

        func ram() -> Self {
            guard let pressure = memory?.pressure else { return .unavailable("Память без оценки") }
            let detail = terms.isLinux ? "Оценка по доступной памяти и времени ожидания задач за 10 секунд."
                                       : "Оценка нагрузки на оперативную память от macOS."
            return Self(level: pressure, title: pressure.status, help: detail)
        }
        func load(_ name: String, _ value: Double?) -> Self {
            guard let value else { return .unavailable("Нет данных \(name)") }
            let level: Pressure = value >= 0.95 ? .critical : value >= 0.80 ? .elevated : .normal
            let state = level == .critical ? "на пределе" : level == .elevated ? "загружен" : "в норме"
            return Self(level: level, title: "\(name) \(state)",
                        help: section == .overview ? "" : "Загрузка \(name) за последний интервал — \(ResourceReading.percent(value)). Высокая от 80%, предельная от 95%.")
        }
        func disk() -> Self {
            guard let volume = sample.rootVolume else { return .unavailable("Нет данных диска") }
            let remaining = Double(volume.available) / Double(volume.total)
            let level: Pressure = remaining <= 0.03 ? .critical : remaining <= 0.10 ? .elevated : .normal
            let title = level == .critical ? "Диск почти полон" : level == .elevated ? "Мало места на диске" : "Места хватает"
            return Self(level: level, title: title,
                        help: section == .overview ? "" : volume.primaryUsage + ". Пороги остатка на системном диске — 10% и 3%.")
        }
        switch section {
        case .memory: return ram()
        case .cpu: return load("CPU", sample.cpuUse)
        case .gpu: return sample.gpus.isEmpty ? .unavailable("GPU не найден") : load("GPU", sample.gpuUse)
        case .disk: return disk()
        case .agents: return agents()
        case .overview:
            var readings = [ram(), disk(), load("CPU", sample.cpuUse)]
            if !sample.gpus.isEmpty { readings.append(load("GPU", sample.gpuUse)) }
            let help = readings.map(\.title).joined(separator: " · ")
            if let issue = readings.first(where: { $0.level == .critical }) ?? readings.first(where: { $0.level == .elevated }) {
                return Self(level: issue.level, title: issue.title, help: help)
            }
            if readings.contains(where: { $0.level == nil }) { return .unavailable("Неполные данные", help) }
            return Self(level: .normal, title: "Всё в норме", help: help)
        }
    }
}

extension RemoteMachine {
    @MainActor func status(for focus: OverviewFocus) -> MachineStatus {
        guard hasLiveReading else { return .unavailable(stateText, problem) }
        return MachineStatus.reading(focus.section ?? .overview, sample: sample, memory: memory, terms: terms)
    }
}

final class MachineStatusView: NSView {
    private var displayed: MachineStatus?
    private let dot = NSImageView(image: Icons.symbol("circle.fill", size: 8))
    private let label = NSTextField.label("Нет данных", size: 12, weight: .medium)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let stack = NSStackView(views: [dot, label])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 12)
        pinned(stack)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        widthAnchor.constraint(equalToConstant: 170).isActive = true
        update(.unavailable("Ждём замер"))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Состояние")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ status: MachineStatus) {
        guard displayed != status else { return }
        if displayed?.level != status.level || displayed == nil { dot.contentTintColor = Palette.pressure(status.level) }
        displayed = status
        label.show(status.title)
        toolTip = status.help
        setAccessibilityValue(status.title)
        setAccessibilityHelp(status.help)
    }
}
