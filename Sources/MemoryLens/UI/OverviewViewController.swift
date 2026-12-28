import AppKit
import MemoryLensCore
import MemoryLensFleet

/// The first screen of a machine: every resource at a glance and who takes the most. A card
/// leads to the section about it, a program to itself in that section.
@MainActor
final class OverviewViewController: NSViewController {
    var onOpen: ((MachineSection, ProcessGroup.ID?) -> Void)?

    private let monitor: any MachineMonitor
    private let cards = MachineSection.resources.map { OverviewCard($0) }
    private let backdrop = AmbientBackgroundView()

    init(monitor: any MachineMonitor) {
        self.monitor = monitor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let stage = NSView(), glass = cards.map { GlassCard(content: $0, padding: NSEdgeInsetsZero) }
        glass.forEach(stage.addSubview)
        let (memory, cpu, gpu, disk) = (glass[0], glass[1], glass[2], glass[3])
        for (left, right) in [(memory, cpu), (gpu, disk)] {
            NSLayoutConstraint.activate([
                left.leadingAnchor.constraint(equalTo: stage.leadingAnchor), right.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 14), left.widthAnchor.constraint(equalTo: right.widthAnchor),
                left.topAnchor.constraint(equalTo: right.topAnchor), left.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            memory.topAnchor.constraint(equalTo: stage.topAnchor), gpu.topAnchor.constraint(equalTo: memory.bottomAnchor, constant: 14),
            gpu.bottomAnchor.constraint(equalTo: stage.bottomAnchor), gpu.heightAnchor.constraint(equalToConstant: OverviewCard.summaryHeight),
        ])
        // One container: the panes share a single sampling pass.
        let container = NSGlassEffectContainerView()
        container.spacing = 0
        container.contentView = stage
        container.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(container)
        let safe = backdrop.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10), container.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
            container.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18), container.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
        ])
        for card in cards {
            let section = card.section
            card.onClick = { [weak self] in self?.onOpen?(section, nil) }
            card.onProgram = { [weak self] in self?.onOpen?(section, $0) }
        }
        view = backdrop
    }

    func updateReadings() {
        backdrop.pressure = monitor.system?.pressure
        for card in cards {
            let isLoad = card.section == .cpu || card.section == .gpu
            card.update(monitor.reading(card.section), bars: isLoad ? monitor.loadBars(card.section) : nil, terms: monitor.terms)
        }
    }

    /// `status` tells why there are no programs yet.
    func updatePrograms(_ snapshot: ProcessSnapshot?, status: String) {
        for card in cards { card.updatePrograms(snapshot, status: status) }
    }
}

/// One resource: its reading with a picture and, with enough room below, the largest programs.
private final class OverviewCard: HoverButton {
    static let summaryHeight: CGFloat = 144
    private static let padding: CGFloat = 18
    private static let rowHeight: CGFloat = 38

    let section: MachineSection
    var onProgram: ((ProcessGroup.ID) -> Void)?
    private let symbol: NSImageView
    private let name: NSTextField
    private let arrow = NSImageView(image: Icons.symbol("chevron.right", size: 12, weight: .semibold))
    private let resource: ResourceColumnView
    private let line = NSBox()
    private let status = NSTextField.label(size: 13, color: .secondaryLabelColor)
    private let rows: [ProgramRow]
    private var count = 0

    init(_ section: MachineSection) {
        self.section = section
        symbol = NSImageView(image: Icons.symbol(section.symbol, size: 14, weight: .medium))
        name = .label(section.title, size: 15, weight: .semibold)
        resource = ResourceColumnView(section, isTotal: true, hasCaption: false)
        // Graphics by program is measured only in its own section.
        rows = section == .memory || section == .cpu ? (0..<10).map { _ in ProgramRow() } : []
        super.init(radius: 22)
        resource.form = .wide
        symbol.contentTintColor = .secondaryLabelColor
        arrow.contentTintColor = .tertiaryLabelColor
        line.boxType = .separator
        line.isHidden = rows.isEmpty
        [symbol, name, arrow, resource, line, status].forEach(addSubview)
        for row in rows {
            row.isHidden = true
            row.onClick = { [weak self, weak row] in row?.group.map { self?.onProgram?($0.id) } }
            addSubview(row)
        }
        setAccessibilityLabel(section.title)
    }

    override var isFlipped: Bool { true }
    /// Only the programs are buttons of their own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // HoverButton deliberately turns hits on any subview into a hit
        // on itself. Route rows by their frames before falling back to it.
        guard super.hitTest(point) != nil else { return nil }
        let local = convert(point, from: superview)
        if let row = rows.first(where: { !$0.isHidden && $0.frame.contains(local) }) { return row }
        return self
    }
    override func accessibilityChildren() -> [Any]? { rows.filter { !$0.isHidden } }

    func update(_ reading: ResourceReading, bars: LoadBars?, terms: MemoryTerms) {
        resource.update(bars.map { reading.adding($0, namesPeriod: false) } ?? reading, bars: bars, terms: terms)
        setAccessibilityValue(reading.spoken)
    }

    func updatePrograms(_ snapshot: ProcessSnapshot?, status text: String) {
        guard !rows.isEmpty, let metric = section.metric else { return }
        let leaders = snapshot.map { MemoryQuery.leaders(in: $0, metric: metric, count: rows.count) } ?? []
        let largest = leaders.first.flatMap(metric.value) ?? 0
        for (row, group) in zip(rows, leaders) { row.show(group, metric: metric, largest: largest) }
        status.show(!leaders.isEmpty ? "" : snapshot == nil ? text : "Сейчас никто не нагружает процессор")
        guard count != leaders.count else { return }
        count = leaders.count
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inset = Self.padding, width = bounds.width - 2 * inset
        symbol.frame = CGRect(x: inset, y: 15, width: 22, height: 20)
        name.frame = CGRect(x: inset + 26, y: 15, width: width - 50, height: 20)
        arrow.frame = CGRect(x: bounds.width - inset - 12, y: 15, width: 12, height: 20)
        resource.frame = CGRect(x: inset, y: 48, width: width, height: 78)
        line.frame = CGRect(x: inset, y: Self.summaryHeight - 4, width: width, height: 1)
        let top = Self.summaryHeight + 6
        status.frame = CGRect(x: inset, y: top + 6, width: width, height: 18)
        for (index, row) in rows.enumerated() {
            // The highlight of a row reaches a little beyond its text.
            row.frame = CGRect(x: inset - 8, y: top + CGFloat(index) * Self.rowHeight, width: width + 16, height: Self.rowHeight)
            row.isHidden = index >= count || row.frame.maxY > bounds.height - 8
        }
    }
}

private final class ProgramRow: HoverButton {
    private(set) var group: ProcessGroup?
    private let icon = ProgramIconView()
    private let name = NSTextField.label(size: 13)
    private let value = NSTextField.label(size: 13, weight: .medium, monospacedDigits: true)
    private let bar = ShareBarView()

    init() {
        super.init(radius: 8)
        value.alignment = .right
        [icon, name, value, bar].forEach(addSubview)
    }

    override var isFlipped: Bool { true }

    func show(_ group: ProcessGroup, metric: Metric, largest: UInt64) {
        if group.id != self.group?.id {
            icon.image = Icons.icon(for: group)
            name.show(group.name)
        }
        self.group = group
        let size = metric.value(group) ?? 0
        value.show(metric.format(size))
        bar.color = metric.color
        bar.setFraction(largest > 0 ? CGFloat(size) / CGFloat(largest) : 0, animated: window != nil)
        setAccessibilityLabel("\(group.name), \(value.stringValue)")
    }

    override func layout() {
        super.layout()
        let width = bounds.width, valueWidth: CGFloat = 90
        icon.frame = CGRect(x: 8, y: 8, width: 22, height: 22)
        name.frame = CGRect(x: 38, y: 6, width: width - 38 - valueWidth - 12, height: 17)
        value.frame = CGRect(x: width - valueWidth - 6, y: 6, width: valueWidth, height: 17)
        bar.frame = CGRect(x: 40, y: 27, width: width - 48, height: 3)
    }
}
