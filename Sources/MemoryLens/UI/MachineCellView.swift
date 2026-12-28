import AppKit
import MemoryLensCore
import MemoryLensFleet

/// Where a row of the overview keeps the name and the resources.
private enum RowLayout {
    static let margin: CGFloat = 20
    static let nameStart: CGFloat = 64

    static func nameWidth(in width: CGFloat) -> CGFloat { min(230, (width * 0.2).rounded()) }
    static func columns(in bounds: CGRect, inset: CGFloat) -> CGRect {
        let x = nameStart + nameWidth(in: bounds.width) + 14
        return CGRect(x: x, y: inset, width: max(0, bounds.width - x - margin - 22), height: max(0, bounds.height - inset * 2))
    }
}

/// One machine in the overview. Laid out by hand, like the sidebar rows.
final class MachineCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("machine")
    static func height(for focus: OverviewFocus) -> CGFloat { focus == .all ? 108 : 92 }

    private let icon = NSImageView()
    private let disclosure = NSImageView(image: Icons.symbol("chevron.forward", size: 12, weight: .semibold))
    private var symbol = ""
    private let name = NSTextField.label(size: 14, weight: .semibold)
    private let dot = NSImageView(image: Icons.symbol("circle.fill", size: 7))
    private let state = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let resources = ResourceColumnsView(isTotal: false)
    /// Stands in for the resources of a machine that has told nothing yet.
    private let message = NSTextField.label(size: 12, color: .secondaryLabelColor)

    var focus: OverviewFocus {
        get { resources.focus }
        set { resources.focus = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        icon.contentTintColor = .labelColor
        disclosure.contentTintColor = .tertiaryLabelColor
        disclosure.setAccessibilityElement(false)
        message.maximumNumberOfLines = 3
        message.lineBreakMode = .byWordWrapping
        message.cell?.wraps = true
        ([icon, name, dot, state, resources, message, disclosure] as [NSView]).forEach(addSubview)
        textField = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ machine: RemoteMachine, isHome: Bool) {
        if symbol != machine.symbol {
            symbol = machine.symbol
            icon.image = Icons.symbol(machine.symbol, size: 22)
        }
        name.show(machine.name)
        let status = machine.status(for: focus)
        dot.contentTintColor = Palette.pressure(status.level)
        state.show(status.title + (isHome ? " · дом" : ""))
        let tip = machine.problem ?? machine.info.map { "\($0.systemVersion) · \($0.processor)\n\(status.help)" }
        if toolTip != tip { toolTip = tip }

        resources.isHidden = machine.sample == nil || machine.state == .offline(.localNetworkDenied)
        message.isHidden = !resources.isHidden
        let text = machine.problem ?? (machine.isOnline ? "Ждём первый замер…" : "")
        if message.stringValue != text {
            message.stringValue = text
            needsLayout = true
        }
        for column in resources.columns {
            var reading = machine.reading(column.section), bars: LoadBars?
            // Bars that are not on screen are not worth counting.
            if column.form != .brief, column.section == .cpu || column.section == .gpu {
                let load = machine.loadBars(column.section)
                reading = reading.adding(load)
                bars = load
            }
            column.update(reading, bars: bars, terms: machine.terms)
        }
        // The last reading of a machine that went away stays, visibly out of date.
        resources.alphaValue = machine.hasLiveReading ? 1 : 0.45
        setAccessibilityLabel("\(machine.name), \(state.stringValue)")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        // The height the row will have. While it grows or shrinks, everything goes straight there.
        let height = Self.height(for: focus), middle = (height / 2).rounded(), nameWidth = RowLayout.nameWidth(in: bounds.width)
        icon.frame = CGRect(x: RowLayout.margin, y: middle - 16, width: 34, height: 32)
        disclosure.frame = CGRect(x: bounds.width - RowLayout.margin - 12, y: middle - 9, width: 14, height: 18)
        name.frame = CGRect(x: RowLayout.nameStart, y: middle - 18, width: nameWidth, height: 18)
        dot.frame = CGRect(x: RowLayout.nameStart + 1, y: middle + 6, width: 8, height: 8)
        state.frame = CGRect(x: RowLayout.nameStart + 12, y: middle + 3, width: nameWidth - 12, height: 15)
        resources.frame = RowLayout.columns(in: CGRect(x: 0, y: 0, width: bounds.width, height: height), inset: 14)
        resources.layoutSubtreeIfNeeded()
        let size = message.sizeThatFits(NSSize(width: resources.frame.width, height: 60))
        message.frame = CGRect(x: resources.frame.minX, y: middle - (size.height / 2).rounded(), width: resources.frame.width, height: size.height)
    }
}

/// All answering machines taken together, in the same columns as the machines below.
final class FleetTotalsView: NSView {
    static let height: CGFloat = 126

    private let icon = NSImageView(image: Icons.symbol("chart.bar.fill", size: 17))
    private let title = NSTextField.label("Все вместе", size: 19, weight: .semibold)
    private let detail = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let resources = ResourceColumnsView(isTotal: true)

    var focus: OverviewFocus {
        get { resources.focus }
        set { resources.focus = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        title.setAccessibilityRole(.staticText)
        ([icon, title, detail, resources] as [NSView]).forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ fleet: Fleet) {
        let totals = fleet.totals, count = fleet.machines.count, online = fleet.machines.count(where: \.isOnline)
        detail.show("\(online) из \(count) на связи")
        for column in resources.columns {
            var reading = totals.reading(column.section), bars: LoadBars?
            if column.form != .brief, column.section == .cpu || column.section == .gpu {
                let load = fleet.loadBars(column.section)
                reading = reading.adding(load, namesPeriod: column.form == .full)
                bars = load
            }
            column.update(reading, bars: bars)
        }
    }

    override func layout() {
        super.layout()
        let columns = RowLayout.columns(in: bounds, inset: 12), nameWidth = RowLayout.nameWidth(in: bounds.width)
        // The name stands beside the numbers, not beside the captions over them.
        let middle = columns.minY + ((columns.height - ResourceColumnView.captionHeight) / 2).rounded()
        icon.frame = CGRect(x: RowLayout.margin, y: middle + 2, width: 23, height: 22)
        title.frame = CGRect(x: RowLayout.margin + 31, y: middle, width: nameWidth + 10, height: 25)
        detail.frame = CGRect(x: RowLayout.margin + 31, y: middle - 21, width: nameWidth + 10, height: 17)
        resources.frame = columns
        resources.layoutSubtreeIfNeeded()
    }
}
