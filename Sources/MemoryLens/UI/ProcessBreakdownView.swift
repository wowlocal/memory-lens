import AppKit
import MemoryLensCore

private extension ProcessBreakdown.Band {
    var title: String {
        switch self {
        case .underTen: "До 10 МиБ"
        case .tenToHundred: "10–<100 МиБ"
        case .hundredToTwoFifty: "100–<250 МиБ"
        case .twoFiftyAndUp: "От 250 МиБ"
        }
    }

    var color: NSColor {
        switch self {
        case .underTen: .systemTeal
        case .tenToHundred: .systemBlue
        case .hundredToTwoFifty: .systemIndigo
        case .twoFiftyAndUp: .systemPurple
        }
    }
}

@MainActor
final class ProcessBreakdownView: NSView {
    private let scope = NSSegmentedControl(labels: ["Группа", "Все процессы"], trackingMode: .selectOne,
                                           target: nil, action: nil)
    private let summary = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = ProcessShareBar()
    private let values = ProcessBreakdown.Band.allCases.map { _ in
        NSTextField.label(size: 11, weight: .medium, monospacedDigits: true)
    }
    private var group: ProcessGroup?
    private var snapshot: ProcessSnapshot?
    private var metric: Metric = .compressed

    override init(frame: NSRect) {
        super.init(frame: frame)
        scope.controlSize = .small
        scope.selectedSegment = 0
        scope.target = self
        scope.action = #selector(update)
        scope.setAccessibilityLabel("Какие процессы включить в разбивку")
        scope.setToolTip("Все строки выбранной группы до применения поиска.", forSegment: 0)
        scope.setToolTip("Все процессы из последнего замера.", forSegment: 1)

        let title = NSTextField.label("Вклад процессов по размеру", size: 12, weight: .semibold)
        let heading = NSStackView(views: [title, NSView(), scope])
        let items = zip(ProcessBreakdown.Band.allCases, values).map { band, value in
            let swatch = SwatchView(color: band.color, size: 7, radius: 2)
            let caption = NSTextField.label(band.title, size: 10, color: .secondaryLabelColor)
            let label = NSStackView(views: [swatch, caption])
            label.spacing = 5
            let column = NSStackView(views: [label, value])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 2
            return column
        }
        let legend = NSStackView(views: items)
        legend.distribution = .fillEqually
        legend.alignment = .top
        legend.spacing = 10

        let stack = NSStackView(views: [heading, summary, bar, legend])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        pinned(stack, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        NSLayoutConstraint.activate([
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.heightAnchor.constraint(equalToConstant: 7),
            legend.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        bar.toolTip = "Длина сегмента показывает его долю в выбранном итоге."
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(group: ProcessGroup, snapshot: ProcessSnapshot, metric: Metric) {
        self.group = group
        self.snapshot = snapshot
        self.metric = metric
        update()
    }

    @objc private func update() {
        guard let group, let snapshot else { return }
        let breakdown = scope.selectedSegment == 0
            ? ProcessBreakdown(group.processes, metric: metric)
            : ProcessBreakdown(snapshot.groups.lazy.flatMap(\.processes), metric: metric)
        let total = Format.bytes(breakdown.measuredCount > 0 ? breakdown.totalBytes : nil)
        let count = breakdown.missingCount == 0
            ? Format.processes(breakdown.processCount)
            : "Данные по \(Format.count(breakdown.measuredCount)) из \(Format.count(breakdown.processCount))"
        let label = metric == .compressed ? "До сжатия" : metric.title
        summary.stringValue = "\(label) · \(total) · \(count)"
        summary.toolTip = metric.help
        for (band, value) in zip(ProcessBreakdown.Band.allCases, values) {
            let bucket = breakdown[band]
            let size = Format.bytes(bucket.bytes)
            value.stringValue = "\(size) · \(Format.count(bucket.count)) проц."
            value.toolTip = "\(band.title) на процесс · \(Format.processes(bucket.count)) · \(size) в сумме"
            value.setAccessibilityLabel(band.title)
            value.setAccessibilityValue("\(size) · \(Format.processes(bucket.count))")
        }
        bar.breakdown = breakdown
    }
}

private final class ProcessShareBar: NSView {
    var breakdown: ProcessBreakdown? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 3.5, yRadius: 3.5).addClip()
        NSColor.quaternaryLabelColor.setFill()
        bounds.fill()
        guard let breakdown, breakdown.totalBytes > 0 else { return }

        var accounted: UInt64 = 0
        var start = bounds.minX
        for band in ProcessBreakdown.Band.allCases {
            accounted += breakdown[band].bytes
            let end = bounds.minX + bounds.width * (Double(accounted) / Double(breakdown.totalBytes))
            band.color.setFill()
            NSRect(x: start, y: bounds.minY, width: end - start, height: bounds.height).fill()
            start = end
        }
    }
}
