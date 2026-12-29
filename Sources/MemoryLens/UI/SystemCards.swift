import AppKit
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
    private let reveal = CALayer()
    private let segmentLayers = RAMSegment.all.map { _ in CALayer() }
    private var memory: PhysicalMemory?
    private var drawnSize: CGSize?
    var terms = MemoryTerms.mac

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // The track stays full-size. Clip just the coloured content from the left.
        reveal.anchorPoint = .zero
        reveal.masksToBounds = true
        layer?.addSublayer(reveal)
        for segment in segmentLayers {
            segment.anchorPoint = .zero
            reveal.addSublayer(segment)
        }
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
        render()
    }

    override func layout() {
        super.layout()
        if drawnSize != bounds.size { render() }
        removeAllToolTips()
        if !bounds.isEmpty { addToolTip(bounds, owner: self, userData: nil) }
    }

    private func render() {
        guard let memory, memory.total > 0, !bounds.isEmpty else { return }
        let first = drawnSize == nil
        let resizing = drawnSize != nil && drawnSize != bounds.size
        let animate = window != nil && !isHiddenOrHasHiddenAncestor && !inLiveResize && !resizing
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        drawnSize = bounds.size
        withLayerTransaction {
            if !animate { reveal.removeAllAnimations() }
            reveal.frame = bounds
            var total: UInt64 = 0
            var x: CGFloat = 0
            for (segment, part) in zip(RAMSegment.all, segmentLayers) {
                total += segment.bytes(memory)
                let end = (bounds.width * CGFloat(total) / CGFloat(memory.total)).rounded()
                let frame = CGRect(x: x, y: 0, width: max(0, end - x - 2), height: bounds.height)
                let source = part.presentation()?.frame ?? part.frame
                if !animate { part.removeAllAnimations() }
                if part.frame != frame {
                    part.frame = frame
                    if animate && !first {
                        part.animateBarChange("position.x", from: source.minX, to: frame.minX)
                        part.animateBarChange("bounds.size.width", from: source.width, to: frame.width)
                    }
                }
                x = end
            }
            if first && animate {
                reveal.animateBarChange("bounds.size.width", from: 0, to: bounds.width)
            }
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        guard let memory, (reveal.presentation() ?? reveal).frame.contains(point),
              let raw = segmentLayers.firstIndex(where: { ($0.presentation() ?? $0).frame.contains(point) }) else { return "" }
        let segment = RAMSegment.all[raw]
        let hint = segment.category.id == "anonymous" ? terms.dataNote(memory) : nil
        let detail = hint ?? terms.explanation(segment.category)
        return "\(terms.title(segment.category)) · \(Format.bytes(segment.bytes(memory)))\n\(detail)"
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
        compactTitle = switch category.id {
        case "compressed" where terms.isLinux: "Сжат. swap"
        case "wired": terms.isLinux ? title : "Закрепл."
        default: category.shortTitle
        }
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
        caption.show(width < titleWidth + 6 ? compactTitle : title)
        let size: CGFloat = width < 76 ? 13 : 15
        if value.font?.pointSize != size { value.font = .monospacedDigitSystemFont(ofSize: size, weight: .semibold) }
        caption.frame = NSRect(x: 16, y: 0, width: width, height: 14)
        value.frame = NSRect(x: 16, y: 15, width: width, height: 19)
    }

    func update(_ memory: PhysicalMemory, terms: MemoryTerms) {
        if category.id == "anonymous" {
            toolTip = terms.dataNote(memory) ?? terms.explanation(category)
            setAccessibilityHelp(toolTip)
        }
        let text = Format.bytes(category.bytes(memory))
        guard value.stringValue != text else { return }
        value.stringValue = text
        setAccessibilityValue(text)
    }
}

final class RAMCardView: NSView {
    private let title = NSTextField.label("Физическая RAM", size: 15, weight: .semibold)
    private let summary = NSTextField.label("Читаем счётчики RAM…", size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = RAMBarView()
    private let legend = RAMSegment.all.map { LegendItemView(segment: $0) }
    private let note = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.setAccessibilityRole(.staticText)
        title.setAccessibilityLabel("Физическая RAM")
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

    override func layout() {
        title.show(bounds.width < 345 ? "RAM" : "Физическая RAM")
        super.layout()
    }

    func setTerms(_ terms: MemoryTerms) {
        guard terms != bar.terms else { return }
        bar.terms = terms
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
        summary.show("Занято \(ResourceReading.part(memory.used, of: memory.total, precise: true))")
        note.show(bar.terms.filesNote(memory))
        bar.update(memory)
        for item in legend { item.update(memory, terms: bar.terms) }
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
