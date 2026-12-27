import AppKit
import MemoryLensCore
import MemoryLensFleet

/// One machine in the overview. Laid out by hand, like the sidebar rows.
final class MachineCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("machine")
    static let height: CGFloat = 78

    private let icon = NSImageView()
    private let name = NSTextField.label(size: 14, weight: .semibold)
    private let dot = NSImageView(image: Icons.symbol("circle.fill", size: 7))
    private let state = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let bar = RAMBarView()
    private let amount = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let share = NSTextField.label(size: 18, weight: .semibold, monospacedDigits: true)
    private let others = (0..<4).map { _ in NSTextField.label(size: 13, weight: .medium, monospacedDigits: true) }
    private let captions = ["Swap", "CPU", "GPU", "Диск"].map { NSTextField.label($0, size: 10, color: .secondaryLabelColor) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        icon.contentTintColor = .labelColor
        ([share] + others + captions).forEach { $0.alignment = .right }
        ([icon, name, dot, state, bar, amount, share] as [NSView] + others + captions).forEach(addSubview)
        textField = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ machine: RemoteMachine, isHome: Bool) {
        icon.image = Icons.symbol(machine.symbol, size: 22)
        name.stringValue = machine.name
        dot.contentTintColor = machine.isOnline ? Palette.pressure(machine.memory?.pressure) : .tertiaryLabelColor
        state.stringValue = machine.stateText + (isHome ? " · дом" : "")
        toolTip = machine.problem ?? machine.info.map { "\($0.systemVersion) · \($0.processor)" }

        let sample = machine.sample
        bar.isHidden = machine.memory == nil
        if let memory = machine.memory?.physical {
            bar.terms = machine.terms
            bar.update(memory)
            amount.stringValue = "\(Format.bytes(memory.used)) из \(Format.bytes(memory.total)), без кэша"
        } else {
            amount.stringValue = machine.problem ?? ""
        }
        func percent(_ value: Double?) -> String { value.map { Format.percent(($0 * 100).rounded() / 100) } ?? "—" }
        share.stringValue = percent(machine.memoryUse)
        let disk = sample.flatMap { sample -> Double? in
            guard let total = sample.diskTotal, let free = sample.diskFree, total > 0 else { return nil }
            return 1 - Double(min(free, total)) / Double(total)
        }
        let values = [Format.bytes(sample?.swapUsed), percent(machine.cpuUse), percent(machine.gpuUse), percent(disk)]
        for (field, value) in zip(others, values) { field.stringValue = value }
        // The last reading of a machine that went away stays, visibly out of date.
        ([bar, amount, share] as [NSView] + others).forEach { $0.alphaValue = machine.isOnline ? 1 : 0.45 }
        setAccessibilityLabel("\(machine.name), \(state.stringValue)")
        setAccessibilityValue("RAM \(share.stringValue), CPU \(others[1].stringValue)")
    }

    override func layout() {
        super.layout()
        let width = bounds.width, middle = (bounds.height / 2).rounded()
        icon.frame = CGRect(x: 6, y: middle - 16, width: 34, height: 32)
        let nameWidth = min(210, width * 0.24)
        name.frame = CGRect(x: 50, y: middle, width: nameWidth, height: 18)
        dot.frame = CGRect(x: 51, y: middle - 14, width: 8, height: 8)
        state.frame = CGRect(x: 62, y: middle - 18, width: nameWidth - 12, height: 15)

        let columns: [CGFloat] = [76, 58, 58, 58]
        var x = width - 10
        for index in columns.indices.reversed() {
            x -= columns[index]
            captions[index].frame = CGRect(x: x, y: middle + 2, width: columns[index], height: 13)
            others[index].frame = CGRect(x: x, y: middle - 16, width: columns[index], height: 17)
        }
        share.frame = CGRect(x: x - 66, y: middle - 10, width: 60, height: 23)
        let barX = 50 + nameWidth + 14
        let barWidth = max(40, x - 66 - barX - 8)
        bar.frame = CGRect(x: barX, y: middle - 1, width: barWidth, height: 18)
        amount.frame = CGRect(x: barX - 2, y: middle - 20, width: barWidth + 4, height: 15)
    }
}

/// All answering machines taken together.
final class FleetTotalsView: NSView {
    private let caption = NSTextField.label(size: 12, color: .secondaryLabelColor)
    private let value = NSTextField.label(size: 30, weight: .semibold, monospacedDigits: true)
    private let total = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = ShareBarView()
    private let others: [(name: String, value: NSTextField, detail: NSTextField)] = ["Swap", "CPU", "GPU", "Диски"].map {
        ($0, .label(size: 17, weight: .semibold, monospacedDigits: true), .label(size: 10, color: .secondaryLabelColor, monospacedDigits: true))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let valueRow = NSStackView(views: [value, total])
        valueRow.alignment = .firstBaseline
        valueRow.spacing = 8
        let memory = NSStackView(views: [caption, valueRow, bar])
        memory.orientation = .vertical
        memory.alignment = .leading
        memory.spacing = 5
        bar.color = Palette.anonymous
        bar.translatesAutoresizingMaskIntoConstraints = false
        let columns = others.map { item in
            let column = NSStackView(views: [NSTextField.label(item.name, size: 12, color: .secondaryLabelColor), item.value, item.detail])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 3
            column.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
            return column
        }
        let row = NSStackView(views: [memory] + columns)
        row.alignment = .top
        row.spacing = 26
        memory.setContentHuggingPriority(.init(1), for: .horizontal)
        pinned(row)
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalTo: memory.widthAnchor), bar.heightAnchor.constraint(equalToConstant: 6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ totals: FleetTotals, online: Int, count: Int) {
        caption.stringValue = online == count ? "Память всех компьютеров" : "Память \(online) из \(count) компьютеров"
        value.stringValue = online == 0 ? "—" : Format.bytes(totals.memory.used)
        total.stringValue = online == 0 ? "" : "занято из \(Format.bytes(totals.memory.total)), без файлового кэша"
        bar.setFraction(totals.memory.fraction ?? 0, animated: true)
        func percent(_ amount: FleetTotals.Amount) -> String {
            amount.fraction.map { Format.percent(($0 * 100).rounded() / 100) } ?? "—"
        }
        let cores = Format.plural(Int(totals.cpu.total / 1000), "ядро", "ядра", "ядер")
        let video = totals.graphicsMemory
        let texts = [
            (totals.swap.machines == 0 ? "—" : Format.bytes(totals.swap.used), ""),
            (percent(totals.cpu), totals.cpu.machines == 0 ? "" : cores),
            (percent(totals.gpu), video.machines == 0 ? "" : "\(Format.bytes(video.used)) из \(Format.bytes(video.total))"),
            (percent(totals.disk), totals.disk.machines == 0 ? "" : "свободно \(Format.bytes(totals.disk.total - totals.disk.used))"),
        ]
        for (item, text) in zip(others, texts) { (item.value.stringValue, item.detail.stringValue) = text }
    }
}
