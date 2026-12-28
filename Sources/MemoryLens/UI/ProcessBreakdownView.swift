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
    private lazy var groupScope = NSButton(title: "Группа", target: nil, action: nil)
    private lazy var allProcessesScope = NSButton(title: "Все процессы", target: nil, action: nil)
    private lazy var summary = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private lazy var bar = ProcessShareBar()
    private lazy var values = ProcessBreakdown.Band.allCases.map { _ in
        NSTextField.label(size: 11, weight: .medium, monospacedDigits: true)
    }
    private var group: ProcessGroup?
    private var snapshot: ProcessSnapshot?
    private var metric: Metric = .physical
    var terms = MemoryTerms.mac { didSet { if terms != oldValue { update() } } }

    /// Only the RAM section needs this legend and its scope buttons.
    private func installContents() {
        for button in [groupScope, allProcessesScope] {
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .glass
            button.borderShape = .capsule
            button.controlSize = .small
            button.target = self
            button.action = #selector(changeScope(_:))
        }
        groupScope.toolTip = "Все строки выбранной группы до применения поиска."
        allProcessesScope.toolTip = "Все процессы из последнего замера."
        setScope(includeAllProcesses: false)

        let title = NSTextField.label("Вклад процессов по размеру", size: 12, weight: .semibold)
        let scope = NSStackView(views: [groupScope, allProcessesScope])
        scope.spacing = 6
        scope.setAccessibilityRole(.group)
        scope.setAccessibilityLabel("Какие процессы включить в разбивку")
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

    func clear() {
        group = nil
        snapshot = nil
    }

    func show(group: ProcessGroup, snapshot: ProcessSnapshot, metric: Metric) {
        if subviews.isEmpty { installContents() }
        self.group = group
        self.snapshot = snapshot
        self.metric = metric
        update()
    }

    @objc private func changeScope(_ sender: NSButton) {
        setScope(includeAllProcesses: sender === allProcessesScope)
        update()
    }

    private func setScope(includeAllProcesses: Bool) {
        groupScope.state = includeAllProcesses ? .off : .on
        allProcessesScope.state = includeAllProcesses ? .on : .off
        groupScope.tintProminence = includeAllProcesses ? .none : .secondary
        allProcessesScope.tintProminence = includeAllProcesses ? .secondary : .none
    }

    private func update() {
        guard let group, let snapshot else { return }
        let breakdown = allProcessesScope.state == .on
            ? ProcessBreakdown(snapshot.groups.lazy.flatMap(\.processes), metric: metric)
            : ProcessBreakdown(group.processes, metric: metric)
        let total = Format.bytes(breakdown.measuredCount > 0 ? breakdown.totalBytes : nil)
        let count = breakdown.missingCount == 0
            ? Format.processes(breakdown.processCount)
            : "Данные по \(Format.count(breakdown.measuredCount)) из \(Format.count(breakdown.processCount))"
        let label = terms.title(metric)
        summary.show("\(label) · \(total) · \(count)")
        summary.toolTip = terms.help(metric)
        for (band, value) in zip(ProcessBreakdown.Band.allCases, values) {
            let bucket = breakdown[band]
            let size = Format.bytes(bucket.bytes)
            value.show("\(size) · \(Format.count(bucket.count)) проц.")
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
