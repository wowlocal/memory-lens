import AppKit
import MemoryLensCore
import MemoryLensFleet

/// A compact version of the Computers window with an independent resource picker.
/// It shares the fleet and never subscribes to process lists.
@MainActor
final class FleetSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private weak var coordinator: FleetCoordinator?
    private let observation = FleetObservation()
    private let table = MachineTableView()
    private let totals = SidebarMeters()
    private let picker = NSSegmentedControl(labels: OverviewFocus.allCases.map(\.title),
                                            trackingMode: .selectOne, target: nil, action: nil)
    private let preferences: UserDefaults
    private let focusKey: String
    private(set) var focus: OverviewFocus
    private var meterHeight: CGFloat { focus == .all ? 42 : 72 }
    private lazy var totalsHeight = totals.heightAnchor.constraint(equalToConstant: meterHeight)
    private let header = NSStackView()
    private let line = NSBox()
    private let count = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let empty = NSTextField(wrappingLabelWithString: "")
    private var rows: [RemoteMachine] = []

    init(preferences: UserDefaults, focusKey: String) {
        self.preferences = preferences
        self.focusKey = focusKey
        focus = (preferences.object(forKey: focusKey) as? Int).flatMap(OverviewFocus.init) ?? .all
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = NSView()
        let title = NSTextField.label("Компьютеры", size: 15, weight: .semibold)
        let open = NSButton(image: Icons.symbol("arrow.up.right.square", size: 15),
                            target: self, action: #selector(showAll))
        open.isBordered = false
        open.contentTintColor = .secondaryLabelColor
        open.toolTip = "Открыть окно «Компьютеры» (⌘0)"
        open.setAccessibilityLabel("Открыть окно «Компьютеры»")
        picker.font = .systemFont(ofSize: 12, weight: .medium)
        picker.segmentDistribution = .fillProportionally
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picker.setAccessibilityLabel("Что показать подробно по компьютерам")
        picker.selectedSegment = focus.place
        picker.target = self
        picker.action = #selector(changeFocus)
        for option in OverviewFocus.allCases {
            let title = option.section?.title ?? MachineSection.overview.title
            picker.setToolTip("При выборе компьютера открыть «\(title)»", forSegment: option.place)
        }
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
        table.rowHeight = 42 + meterHeight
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
        for item in [title, open, picker, header, totals, line, scroll, empty] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(item)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            open.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            open.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            open.widthAnchor.constraint(equalToConstant: 28), open.heightAnchor.constraint(equalToConstant: 28),
            picker.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
            picker.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 14),
            picker.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -14),
            header.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            header.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 14),
            totals.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            totals.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            totals.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            totalsHeight,
            line.topAnchor.constraint(equalTo: totals.bottomAnchor, constant: 14),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: totals.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: totals.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 5),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
            empty.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 20),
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
        coordinator.sidebarVisibility(focus, owner: ObjectIdentifier(self))
        observation.start { [weak self] in self?.update() }
    }

    func stop() {
        guard observation.isActive else { return }
        observation.stop()
        coordinator?.sidebarVisibility(nil, owner: ObjectIdentifier(self))
        coordinator = nil
    }

    @objc private func changeFocus() {
        let index = picker.selectedSegment
        guard OverviewFocus.allCases.indices.contains(index) else { return }
        setFocus(OverviewFocus.allCases[index])
    }

    func setFocus(_ next: OverviewFocus) {
        guard next != focus else { return }
        focus = next
        preferences.set(next.rawValue, forKey: focusKey)
        guard isViewLoaded else { return }
        picker.selectedSegment = next.place
        coordinator?.sidebarVisibility(next, owner: ObjectIdentifier(self))
        let oldHeight = table.rowHeight
        if oldHeight != 42 + meterHeight {
            let scroll = table.enclosingScrollView
            let y = scroll?.contentView.bounds.origin.y ?? 0
            totalsHeight.constant = meterHeight
            table.rowHeight = 42 + meterHeight
            view.layoutSubtreeIfNeeded()
            // Hold the first visible computer in place as the rows get taller.
            if y > 0 { scroll?.restoreScrollOrigin(NSPoint(x: 0, y: y * table.rowHeight / oldHeight)) }
        }
        observation.refresh()
    }

    private func showEmpty(_ message: String?) {
        empty.show(message ?? "")
        picker.isEnabled = message == nil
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
        totals.show([total.memory.fraction, total.cpu.fraction, total.gpu.fraction, total.disk.fraction],
                    focus: focus, reading: focus.section.map(total.reading),
                    bars: focus.sidebarChart.map { fleet.loadBars($0) })
        if !rows.elementsEqual(machines, by: { $0 === $1 }) {
            rows = machines
            table.reloadData()
        } else {
            table.refreshRows { row in
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarMachineCell
                cell?.show(rows[row], focus: focus)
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
        cell.show(rows[row], focus: focus)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MachineRowView() }

    @objc private func showAll() { coordinator?.showOverview() }
    @objc private func openClicked() { open(table.clickedRow) }
    private func open(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        coordinator?.open(rows[index], section: focus.section ?? .overview)
    }
}

extension OverviewFocus {
    var sidebarChart: MachineSection? { self == .cpu || self == .gpu ? section : nil }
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

    func show(_ machine: RemoteMachine, focus: OverviewFocus) {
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
            let disk = machine.reading(.disk)
            meters.show([machine.memoryUse, machine.cpuUse, machine.gpuUse, disk.fraction],
                        focus: focus, reading: focus.section.map { $0 == .disk ? disk : machine.reading($0) },
                        bars: focus.sidebarChart.map { machine.loadBars($0) },
                        terms: machine.terms)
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
        meters.frame = NSRect(x: 18, y: 32, width: max(0, w - 36), height: max(0, bounds.height - 42))
        state.frame = NSRect(x: 18, y: 38, width: max(0, w - 36), height: 18)
    }
}

/// One drawing pass for the numbers. Only a focused resource needs a larger
/// picture, and only the rows on screen allocate the corresponding views.
private final class SidebarMeters: NSView {
    private static let titles = ["Память", "CPU", "GPU", "Диск"]
    private static let colors: [NSColor] = [.systemPurple, Metric.cpu.color, Metric.gpu.color, .systemOrange]
    private static let caption: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.secondaryLabelColor,
    ]
    private static let value: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor,
    ]
    private static let large: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold), .foregroundColor: NSColor.labelColor,
    ]
    private static let small: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.labelColor,
    ]
    private static let detail: [NSAttributedString.Key: Any] = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
    }()
    private var percentages: [Int?] = []
    private var strings: [String] = []
    private var focus = OverviewFocus.all
    private var featured: ResourceReading?
    private var histogram: HistogramView?
    private var ram: RAMBarView?
    private(set) var spoken = ""
    override var isFlipped: Bool { true }

    func show(_ fractions: [Double?], focus: OverviewFocus, reading: ResourceReading?,
              bars: LoadBars?, terms: MemoryTerms = .mac) {
        let next = fractions.map { $0.map { Int((min(1, max(0, $0)) * 100).rounded()) } }
        let current = bars.map { reading?.adding($0, namesPeriod: true) } ?? reading
        let changed = self.focus != focus
        if let bars, bars.peak != nil, current?.fraction != nil {
            if histogram == nil {
                let chart = HistogramView()
                addSubview(chart)
                histogram = chart
                needsLayout = true
            }
            if histogram?.color != Self.colors[focus.rawValue] { histogram?.color = Self.colors[focus.rawValue] }
            histogram?.bars = bars
            histogram?.isHidden = false
        } else {
            histogram?.isHidden = true
        }
        if let memory = current?.memory {
            if ram == nil {
                let composition = RAMBarView()
                composition.layer?.cornerRadius = 5
                addSubview(composition)
                ram = composition
                needsLayout = true
            }
            ram?.terms = terms
            ram?.update(memory)
            ram?.isHidden = false
        } else {
            ram?.isHidden = true
        }
        guard changed || percentages != next || featured != current else { return }
        self.focus = focus
        featured = current
        percentages = next
        strings = next.map { $0.map { "\($0) %" } ?? "—" }
        var words = strings.indices.compactMap { i in
            i == focus.rawValue ? nil : "\(Self.titles[i]) \(strings[i])"
        }
        if let current { words.insert("\(focus.title) \(current.spoken)", at: 0) }
        spoken = words.joined(separator: ", ")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(spoken)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        histogram?.frame = NSRect(x: 0, y: 25, width: bounds.width, height: 22)
        ram?.frame = NSRect(x: 0, y: 30, width: bounds.width, height: 12)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let featured { drawPrimary(featured) }
        let compact = focus != .all
        let step = (bounds.width + 10) / (compact ? 3 : 4)
        var column = 0
        for i in percentages.indices where i != focus.rawValue {
            let x = (CGFloat(column) * step).rounded()
            let width = max(0, step.rounded() - 10)
            let label = Self.titles[i] as NSString, text = strings[i] as NSString
            label.draw(at: NSPoint(x: x, y: compact ? 51 : 0), withAttributes: Self.caption)
            if compact {
                let right = x + width - text.size(withAttributes: Self.small).width
                text.draw(at: NSPoint(x: right.rounded(), y: 51), withAttributes: Self.small)
            } else {
                text.draw(at: NSPoint(x: x, y: 15), withAttributes: Self.value)
            }
            drawMeter(i, in: NSRect(x: x, y: compact ? 68 : 35, width: width, height: compact ? 3 : 4))
            column += 1
        }
    }

    private func drawPrimary(_ item: ResourceReading) {
        let text = item.value as NSString
        text.draw(at: .zero, withAttributes: Self.large)
        let x = ceil(text.size(withAttributes: Self.large).width) + 10
        let note = (focus == .disk ? item.brief : item.note) as NSString
        let end = max(x, bounds.width - ceil(note.size(withAttributes: Self.detail).width))
        (item.amount as NSString).draw(in: NSRect(x: x, y: 6, width: max(0, end - x - 6), height: 15),
                                      withAttributes: Self.detail)
        note.draw(in: NSRect(x: end, y: 6, width: max(0, bounds.width - end), height: 15), withAttributes: Self.detail)
        if focus == .disk || item.fraction == nil || (focus.sidebarChart != nil && histogram?.isHidden != false) {
            drawMeter(focus.rawValue, in: NSRect(x: 0, y: 31, width: bounds.width, height: 10))
        }
    }

    private func drawMeter(_ index: Int, in rect: NSRect) {
        let r = rect.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
        if let percent = percentages[index], percent > 0 {
            Self.colors[index].setFill()
            var fill = rect
            fill.size.width = max(rect.height, rect.width * CGFloat(percent) / 100)
            NSBezierPath(roundedRect: fill, xRadius: r, yRadius: r).fill()
        }
    }
}
