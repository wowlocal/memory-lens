import AppKit
import MemoryLensCore
import MemoryLensFleet

/// A compact version of the Computers window. It shares the fleet and uses only
/// current system readings, without fetching process lists or chart history.
@MainActor
final class FleetSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private weak var coordinator: FleetCoordinator?
    private let observation = FleetObservation()
    private let table = MachineTableView()
    private let totals = SidebarMeters()
    private let header = NSStackView()
    private let line = NSBox()
    private let count = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let empty = NSTextField(wrappingLabelWithString: "")
    private var rows: [RemoteMachine] = []

    override func loadView() {
        let container = NSView()
        let title = NSTextField.label("Компьютеры", size: 15, weight: .semibold)
        let open = NSButton(image: Icons.symbol("arrow.up.right.square", size: 15),
                            target: self, action: #selector(showAll))
        open.isBordered = false
        open.contentTintColor = .secondaryLabelColor
        open.toolTip = "Открыть окно «Компьютеры» (⌘0)"
        open.setAccessibilityLabel("Открыть окно «Компьютеры»")
        let symbol = NSImageView(image: Icons.symbol("chart.bar.fill", size: 13))
        symbol.contentTintColor = .controlAccentColor
        let together = NSTextField.label("Все вместе", size: 12, weight: .medium)
        [symbol, together, NSView(), count].forEach(header.addArrangedSubview)
        header.spacing = 6
        line.boxType = .separator

        table.addTableColumn(NSTableColumn(identifier: SidebarMachineCell.identifier))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = 84
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openClicked)
        table.onOpen = { [weak self] in self?.open($0) }
        table.setAccessibilityLabel("Подключённые компьютеры")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false

        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13)
        empty.alignment = .center
        let safe = container.safeAreaLayoutGuide
        for item in [title, open, header, totals, line, scroll, empty] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(item)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            open.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            open.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            open.widthAnchor.constraint(equalToConstant: 28), open.heightAnchor.constraint(equalToConstant: 28),
            header.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            header.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 18),
            totals.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            totals.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            totals.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            totals.heightAnchor.constraint(equalToConstant: 42),
            line.topAnchor.constraint(equalTo: totals.bottomAnchor, constant: 14),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: totals.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: totals.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 5),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
            empty.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 30),
            empty.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
        ])
        view = container
    }

    func start(_ coordinator: FleetCoordinator?) {
        guard !observation.isActive else { return }
        guard let coordinator else {
            showEmpty("Не удалось прочитать список компьютеров.")
            return
        }
        self.coordinator = coordinator
        coordinator.sidebarVisibility(true, owner: ObjectIdentifier(self))
        observation.start { [weak self] in self?.update() }
    }

    func stop() {
        guard observation.isActive else { return }
        observation.stop()
        coordinator?.sidebarVisibility(false, owner: ObjectIdentifier(self))
        coordinator = nil
    }

    private func showEmpty(_ message: String?) {
        empty.show(message ?? "")
        empty.isHidden = message == nil
        header.isHidden = message != nil
        totals.isHidden = message != nil
        line.isHidden = message != nil
    }

    private func update() {
        guard let fleet = coordinator?.fleet else { return }
        let machines = fleet.machines
        showEmpty(machines.isEmpty ? fleet.storageError ?? "Компьютеры с Tyto Agent появятся здесь. Для подключения по ссылке откройте «Компьютеры» (⌘0)." : nil)
        let online = machines.count(where: \.isOnline)
        count.show("\(online) из \(machines.count) на связи")
        let total = fleet.totals
        totals.show([total.memory.fraction, total.cpu.fraction, total.gpu.fraction, total.disk.fraction])
        if !rows.elementsEqual(machines, by: { $0 === $1 }) {
            rows = machines
            table.reloadData()
        } else {
            table.refreshRows { row in
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarMachineCell
                cell?.show(rows[row])
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: SidebarMachineCell.identifier, owner: nil) as? SidebarMachineCell ?? SidebarMachineCell()
        cell.onPress = { [weak self, weak cell] in
            guard let self, let cell else { return false }
            let index = self.table.row(for: cell)
            guard self.rows.indices.contains(index) else { return false }
            self.open(index)
            return true
        }
        cell.show(rows[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MachineRowView() }

    @objc private func showAll() { coordinator?.showOverview() }
    @objc private func openClicked() { open(table.clickedRow) }
    private func open(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        coordinator?.open(rows[index], section: .overview)
    }
}

private final class SidebarMachineCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("sidebarMachine")
    var onPress: (() -> Bool)?
    private let symbol = NSImageView()
    private let name = NSTextField.label(size: 13, weight: .semibold)
    private let dot = NSImageView(image: Icons.symbol("circle.fill", size: 7))
    private let chevron = NSImageView(image: Icons.symbol("chevron.forward", size: 11, weight: .medium))
    private let state = NSTextField.label(size: 12, color: .secondaryLabelColor)
    private let meters = SidebarMeters()
    private var currentSymbol = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        symbol.contentTintColor = .secondaryLabelColor
        chevron.contentTintColor = .tertiaryLabelColor
        [symbol, name, dot, chevron, state, meters].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func accessibilityPerformPress() -> Bool { onPress?() ?? false }

    func show(_ machine: RemoteMachine) {
        if currentSymbol != machine.symbol {
            currentSymbol = machine.symbol
            symbol.image = Icons.symbol(currentSymbol, size: 15)
        }
        name.show(machine.name)
        dot.contentTintColor = machine.isOnline ? Palette.pressure(machine.memory?.pressure) : .tertiaryLabelColor
        let tip = machine.problem ?? machine.stateText
        if toolTip != tip { toolTip = tip }
        let ready = machine.isOnline && machine.sample != nil
        meters.isHidden = !ready
        state.isHidden = ready
        if ready {
            meters.show([machine.memoryUse, machine.cpuUse, machine.gpuUse, machine.reading(.disk).fraction])
        } else {
            state.show(machine.isOnline ? "Ждём первый замер…" : machine.stateText)
        }
        setAccessibilityLabel(machine.name + ", " + machine.stateText)
        setAccessibilityValue(ready ? meters.spoken : state.stringValue)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        symbol.frame = NSRect(x: 16, y: 9, width: 21, height: 18)
        name.frame = NSRect(x: 42, y: 9, width: max(0, w - 98), height: 18)
        dot.frame = NSRect(x: w - 45, y: 13, width: 10, height: 10)
        chevron.frame = NSRect(x: w - 28, y: 10, width: 12, height: 16)
        meters.frame = NSRect(x: 18, y: 32, width: max(0, w - 36), height: 42)
        state.frame = NSRect(x: 18, y: 38, width: max(0, w - 36), height: 18)
    }
}

/// Four values and their bars in one drawing pass. Sub-percent changes do not
/// invalidate the row unless one of the rounded numbers actually changes.
private final class SidebarMeters: NSView {
    private static let titles = ["Память", "CPU", "GPU", "Диск"]
    private static let colors: [NSColor] = [.systemBlue, .systemTeal, .systemPurple, .systemOrange]
    private static let caption: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.secondaryLabelColor]
    private static let value: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]
    private var percentages: [Int?] = []
    private var strings: [String] = []
    private(set) var spoken = ""
    override var isFlipped: Bool { true }

    func show(_ fractions: [Double?]) {
        let next = fractions.map { $0.map { Int((min(1, max(0, $0)) * 100).rounded()) } }
        guard percentages != next else { return }
        percentages = next
        strings = next.map { $0.map { "\($0) %" } ?? "—" }
        spoken = zip(Self.titles, strings).map { "\($0) \($1)" }.joined(separator: ", ")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(spoken)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let step = (bounds.width + 10) / 4
        for i in percentages.indices {
            let x = (CGFloat(i) * step).rounded()
            let width = max(0, step.rounded() - 10)
            (Self.titles[i] as NSString).draw(at: NSPoint(x: x, y: 0), withAttributes: Self.caption)
            (strings[i] as NSString).draw(at: NSPoint(x: x, y: 15), withAttributes: Self.value)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 35, width: width, height: 4), xRadius: 2, yRadius: 2).fill()
            if let percent = percentages[i], percent > 0 {
                Self.colors[i].setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 35, width: max(4, width * CGFloat(percent) / 100), height: 4), xRadius: 2, yRadius: 2).fill()
            }
        }
    }
}
