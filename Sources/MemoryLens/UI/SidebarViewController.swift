import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// Thin capsule showing a group's share. Layer-only; the fill animates on in-place updates.
final class ShareBarView: NSView {
    private let fill = CALayer()
    private(set) var fraction: CGFloat = 0
    var color: NSColor = Palette.compressed { didSet { if color != oldValue { updateColors() } } }
    var radius: CGFloat = 1.5 {
        didSet {
            layer?.cornerRadius = radius
            fill.cornerRadius = radius
        }
    }
    var emphasized = false { didSet { if emphasized != oldValue { updateColors() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = 1.5
        layer?.masksToBounds = true
        fill.cornerRadius = 1.5
        fill.anchorPoint = .zero
        layer?.addSublayer(fill)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let tint = emphasized ? NSColor.white : color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            withLayerTransaction {
                layer?.backgroundColor = tint.withAlphaComponent(emphasized ? 0.3 : 0.16).cgColor
                fill.backgroundColor = tint.cgColor
            }
        }
    }

    func setFraction(_ value: CGFloat, animated: Bool) {
        let next = min(1, max(0, value))
        let animate = animated && !bounds.isEmpty && !inLiveResize && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animate { fill.removeAllAnimations() }
        guard next != fraction else { return }
        fraction = next
        let width = (fill.presentation() ?? fill).bounds.width
        withLayerTransaction { layoutFill() }
        if animate { fill.animateBarChange("bounds.size.width", from: width, to: fill.bounds.width) }
    }

    override func layout() {
        super.layout()
        let previous = fill.bounds.size
        withLayerTransaction { layoutFill() }
        if previous != fill.bounds.size { fill.removeAllAnimations() }
    }

    private func layoutFill() {
        fill.frame = CGRect(x: 0, y: 0, width: (bounds.width * fraction).rounded(), height: bounds.height)
    }
}

/// Sidebar row with manual layout: no Auto Layout work while scrolling or refreshing.
final class GroupCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("group")

    private let icon = ProgramIconView()
    private let name = NSTextField.label(size: 13, weight: .medium)
    private let value = NSTextField.label(size: 12, weight: .medium, monospacedDigits: true)
    private let detail = NSTextField.label(size: 10, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = ShareBarView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        name.lineBreakMode = .byTruncatingMiddle
        value.alignment = .right
        detail.alignment = .right
        [icon, name, value, detail, bar].forEach(addSubview)
        textField = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { bar.emphasized = backgroundStyle == .emphasized }
    }

    func configure(group: ProcessGroup, metric: Metric, scale: UInt64, showShare: Bool, animated: Bool) {
        let amount = metric.value(group)
        let fraction = scale > 0 ? Double(amount ?? 0) / Double(scale) : 0
        name.show(group.name)
        icon.show(group)
        value.show(metric.format(amount))
        if metric == .cpu, group.processes.isEmpty {
            detail.show(group.id == "cpu.kernel" ? "оценка" : group.id == "cpu.rest" ? "разница" : "завершены")
        } else {
            detail.show(!metric.isMemory ? Format.bytes(group.physical ?? group.footprint)
                : showShare && amount != nil ? Format.percent(fraction) : Format.processes(group.processes.count))
        }
        bar.color = metric.color
        bar.setFraction(fraction, animated: animated)
        let tip = group.explanation ?? "\(group.name) · \(Format.processes(group.processes.count))"
        if toolTip != tip { toolTip = tip }
        setAccessibilityLabel(group.name)
        setAccessibilityValue("\(value.stringValue), \(detail.stringValue)")
    }

    override func layout() {
        super.layout()
        let height = bounds.height, width = bounds.width
        let iconSize: CGFloat = 26
        icon.frame = CGRect(x: 2, y: ((height - iconSize) / 2).rounded(), width: iconSize, height: iconSize)
        let trailingWidth: CGFloat = 86
        let textX: CGFloat = 36
        let textWidth = max(0, width - textX - trailingWidth - 8)
        let middle = (height / 2).rounded()
        name.frame = CGRect(x: textX - 2, y: middle - 1, width: textWidth + 4, height: 17)
        bar.frame = CGRect(x: textX, y: middle - 9, width: textWidth, height: 3)
        value.frame = CGRect(x: width - trailingWidth - 2, y: middle, width: trailingWidth, height: 16)
        detail.frame = CGRect(x: width - trailingWidth - 2, y: middle - 15, width: trailingWidth, height: 14)
    }
}

final class SidebarHeaderView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("header")
    let title = NSTextField.label("Группы", size: 11, weight: .semibold, color: .secondaryLabelColor)
    let detail = NSTextField.label(size: 11, color: .tertiaryLabelColor, monospacedDigits: true)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        detail.alignment = .right
        addSubview(title)
        addSubview(detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let y = ((bounds.height - 15) / 2).rounded()
        title.frame = CGRect(x: 0, y: y, width: bounds.width * 0.45, height: 15)
        detail.frame = CGRect(x: bounds.width * 0.45, y: y, width: bounds.width * 0.55 - 4, height: 15)
    }
}

private extension GroupListSections.Band {
    var title: String {
        switch self {
        case .gigabyteAndUp: "1 ГиБ и больше"
        case .twoHundredToGigabyte: "От 200 МиБ до 1 ГиБ"
        case .belowTwoHundred: "До 200 МиБ"
        case .unavailable: "Нет данных"
        }
    }
}

private final class SidebarSizeSectionView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("size-section")
    let toggle = NSButton()
    private let chevron = NSImageView()
    private let title = NSTextField.label(size: 13, weight: .medium)
    private let count = NSTextField.label(size: 10, color: .secondaryLabelColor)
    private let amount = NSTextField.label(size: 12, weight: .medium, monospacedDigits: true)
    private let share = NSTextField.label(size: 10, color: .secondaryLabelColor, monospacedDigits: true)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        toggle.isBordered = false
        toggle.isTransparent = true
        chevron.contentTintColor = .secondaryLabelColor
        amount.alignment = .right
        share.alignment = .right
        [chevron, title, count, amount, share, toggle].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ section: GroupListSections.Section, total: UInt64, expanded: Bool) {
        toggle.tag = section.band.rawValue
        chevron.image = Icons.symbol(expanded ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        title.stringValue = section.band.title
        let groups = Format.plural(section.groups.count, "группа", "группы", "групп")
        count.stringValue = "\(groups) · \(Format.processes(section.processCount))"
        amount.stringValue = Format.bytes(section.bytes)
        if let bytes = section.bytes, total > 0 {
            share.stringValue = Format.percent(Double(bytes) / Double(total))
        } else {
            share.stringValue = ""
        }
        let action = expanded ? "Свернуть" : "Раскрыть"
        let label = "\(action) · \(section.band.title)"
        let description = "\(count.stringValue) · \(amount.stringValue)"
        toggle.setAccessibilityLabel("\(label) · \(description)")
        toggle.toolTip = "\(label)\n\(description)"
    }

    override func layout() {
        super.layout()
        let trailing: CGFloat = 88
        let middle = (bounds.height / 2).rounded()
        let leadingWidth = max(0, bounds.width - trailing)
        toggle.frame = bounds
        chevron.frame = CGRect(x: 3, y: middle + 2, width: 11, height: 11)
        title.frame = CGRect(x: 18, y: middle - 1, width: max(0, leadingWidth - 20), height: 17)
        count.frame = CGRect(x: 18, y: middle - 16, width: max(0, leadingWidth - 20), height: 14)
        amount.frame = CGRect(x: leadingWidth - 2, y: middle, width: trailing, height: 16)
        share.frame = CGRect(x: leadingWidth - 2, y: middle - 15, width: trailing, height: 14)
    }
}

/// A coherent snapshot for both the list and the selected program. Search can
/// visit thousands of process names, so keep it and the sort off the UI thread.
struct ProgramList: Sendable {
    let snapshot: ProcessSnapshot
    let metric: Metric
    let groups: [ProcessGroup]
    let byID: [ProcessGroup.ID: ProcessGroup]
    let bands: [GroupListSections.Section]
    let total: UInt64
    let scale: UInt64
    let query: String
    var isSearching: Bool { !MemoryQuery.normalized(query).isEmpty }
    let requestedID: ProcessGroup.ID?

    @concurrent static func prepare(_ raw: ProcessSnapshot, memory: PhysicalMemory?, load: Double?, metric: Metric,
                                    query: String, keeping selected: ProcessGroup.ID?, request: String?) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let snapshot: ProcessSnapshot
        if let memory, raw.memory != memory {
            snapshot = raw.reconciled(with: memory, load: load)
        } else {
            snapshot = raw
        }
        let searching = !MemoryQuery.normalized(query).isEmpty
        let groups = MemoryQuery.groups(in: snapshot, metric: metric, search: query,
                                        least: metric.isMemory ? 0 : 1, keeping: selected)
        guard !Task.isCancelled else { return nil }
        var requestedID: ProcessGroup.ID?
        if let request {
            switch MemoryQuery.lookup(request, in: groups) {
            case let .found(group): requestedID = group.id
            case let .ambiguous(groups): requestedID = groups.first?.id
            case .notFound: break
            }
        }
        return Self(
            snapshot: snapshot, metric: metric, groups: groups,
            byID: Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) }),
            bands: metric.isMemory && !searching ? GroupListSections.partition(groups, metric: metric) : [],
            total: snapshot.groups.reduce(0) { $0 + (metric.value($1) ?? 0) },
            scale: MemoryQuery.scale(snapshot: snapshot, ranked: groups, metric: metric),
            query: query, requestedID: requestedID
        )
    }
}

@MainActor
final class SidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((ProcessGroup.ID) -> Void)?
    /// Asks to terminate every process of a group; `force` sends SIGKILL.
    var onTerminateGroup: ((ProcessGroup, _ force: Bool) -> Void)?

    /// Finder actions remain local, even on a Mac with process controls.
    var isLocal = true
    var remotePermission: ControlPermission?

    private enum Row: Equatable {
        case header, section(GroupListSections.Band), group(ProcessGroup.ID), waiting(String)
    }

    private let tableView = NSTableView()
    var entryLayer: CALayer? { tableView.layer }
    private var groups: [ProcessGroup] = []
    private var groupsByID: [ProcessGroup.ID: ProcessGroup] = [:]
    private var rows: [Row] = []
    private var sections: [GroupListSections.Band: GroupListSections.Section] = [:]
    private var bands: [GroupListSections.Section] = []
    private var metric: Metric = .footprint
    private var scale: UInt64 = 0
    private var metricTotal: UInt64 = 0
    private var headerDetail = ""
    private var isSearching = false
    private var expandedBands: Set<GroupListSections.Band> = [.gigabyteAndUp]
    private var isApplyingUpdate = false
    private(set) var displayedSelectionID: ProcessGroup.ID?
    private(set) var reading: ProgramList?

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.wantsLayer = true
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 44
        tableView.floatsGroupRows = false
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel("Приложения и группы процессов")
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = true
        view = scrollView
    }

    func waiting(_ message: String?) {
        guard reading == nil else { return }
        let next: [Row] = message.map { [.header, .waiting($0)] } ?? [.header]
        guard next != rows else { return }
        rows = next
        tableView.reloadData()
    }

    func update(_ list: ProgramList, selectedID: ProcessGroup.ID?, reveal: Bool) {
        // A live reordering, or a program exiting, must not scroll the
        // table back to a newly selected default. A search or a jump may.
        let revealSelection = reveal || reading == nil || reading?.query != list.query
        let metricChanged = metric != list.metric
        reading = list
        displayedSelectionID = selectedID
        groups = list.groups
        groupsByID = list.byID
        metric = list.metric
        scale = list.scale
        metricTotal = list.total
        isSearching = list.isSearching
        bands = list.bands
        headerDetail = metric.isMemory ? "По процессам \(metric.format(metricTotal))"
            : metricTotal > 0 ? "всего \(metric.format(metricTotal))" : ""
        updateRows(revealSelection: revealSelection, forceReload: metricChanged)
    }

    private func updateRows(revealSelection: Bool, forceReload: Bool = false) {
        let scrollView = tableView.enclosingScrollView
        let origin = scrollView?.contentView.bounds.origin
        var newRows: [Row] = groups.isEmpty ? [] : [.header]
        if isSearching || !metric.isMemory {
            // Bands by size mean nothing for a load.
            sections = [:]
            newRows += groups.map { .group($0.id) }
        } else {
            sections = Dictionary(uniqueKeysWithValues: bands.map { ($0.band, $0) })
            for section in bands {
                newRows.append(.section(section.band))
                if expandedBands.contains(section.band) {
                    newRows += section.groups.map { .group($0.id) }
                } else if let selectedID = displayedSelectionID,
                          section.groups.contains(where: { $0.id == selectedID }) {
                    newRows.append(.group(selectedID))
                }
            }
        }
        let old = rows
        rows = newRows

        isApplyingUpdate = true
        // AppKit otherwise crossfades outgoing rows on count changes.
        // Leave only the explicit share-bar animation on unchanged programs.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        defer {
            NSAnimationContext.endGrouping()
            isApplyingUpdate = false
        }

        // Reorder programs in place. Only rows changing between a band and
        // a program need a new view, even when a whole section is expanded.
        var changed = IndexSet()
        tableView.refreshRows { row in
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { return }
            switch (rows[row], cell) {
            case (.header, is SidebarHeaderView), (.group, is GroupCellView), (.section, is SidebarSizeSectionView):
                let same = !forceReload && old.indices.contains(row) && old[row] == rows[row]
                configure(cell, row: row, animated: same)
            default:
                changed.insert(row)
            }
        }
        if !changed.isEmpty { tableView.reloadData(forRowIndexes: changed, columnIndexes: [0]) }

        if let selectedID = displayedSelectionID, let row = rows.firstIndex(of: .group(selectedID)) {
            if tableView.selectedRow != row {
                tableView.selectRowIndexes([row], byExtendingSelection: false)
            }
            if revealSelection {
                if row == 1 { scrollView?.restoreScrollOrigin(nil) }
                else { tableView.scrollRowToVisible(row) }
            }
        } else {
            tableView.deselectAll(nil)
        }
        // An in-place refresh with the same rows leaves the clip untouched.
        // Avoid forcing an extra layout in the middle of the update.
        if !revealSelection, let origin,
           old.count != rows.count || origin != scrollView?.contentView.bounds.origin {
            scrollView?.restoreScrollOrigin(origin)
        }
    }

    @objc private func toggleSection(_ sender: NSButton) {
        guard let band = GroupListSections.Band(rawValue: sender.tag), sections[band] != nil else { return }
        if expandedBands.remove(band) == nil { expandedBands.insert(band) }
        updateRows(revealSelection: false)
    }

    func focus() { view.window?.makeFirstResponder(tableView) }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { row == 0 }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { row == 0 ? 26 : 44 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { group(at: row) != nil }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let view: NSTableCellView
        switch rows[row] {
        case let .waiting(message):
            let text = NSTextField.label(message, size: 12, color: .secondaryLabelColor)
            text.alignment = .center
            let cell = NSTableCellView()
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        case .header:
            view = tableView.makeView(withIdentifier: SidebarHeaderView.identifier, owner: nil) as? SidebarHeaderView
                ?? SidebarHeaderView()
        case .group:
            view = tableView.makeView(withIdentifier: GroupCellView.identifier, owner: nil) as? GroupCellView
                ?? GroupCellView()
        case .section:
            let cell = tableView.makeView(withIdentifier: SidebarSizeSectionView.identifier, owner: nil) as? SidebarSizeSectionView
                ?? SidebarSizeSectionView()
            cell.toggle.target = self
            cell.toggle.action = #selector(toggleSection(_:))
            view = cell
        }
        configure(view, row: row, animated: false)
        return view
    }

    private func configure(_ view: NSView?, row: Int, animated: Bool) {
        if let header = view as? SidebarHeaderView {
            header.title.stringValue = isSearching ? "Результаты" : "Группы"
            header.detail.toolTip = metric.isMemory && !isSearching ? "Доли групп рассчитаны от суммы по процессам." : nil
            header.detail.stringValue = isSearching
                ? Format.plural(groups.count, "группа", "группы", "групп")
                : headerDetail
        } else if let cell = view as? GroupCellView, let group = group(at: row) {
            cell.configure(group: group, metric: metric, scale: scale,
                           showShare: metric == .compressed, animated: animated)
        } else if let cell = view as? SidebarSizeSectionView,
                  case let .section(band) = rows[row], let section = sections[band] {
            cell.configure(section, total: metricTotal, expanded: expandedBands.contains(band))
        }
    }

    private func group(at row: Int) -> ProcessGroup? {
        guard rows.indices.contains(row), case let .group(id) = rows[row] else { return nil }
        return groupsByID[id]
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingUpdate, let group = group(at: tableView.selectedRow) else { return }
        displayedSelectionID = group.id
        onSelect?(group.id)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let group = group(at: tableView.clickedRow), !group.processes.isEmpty else { return }
        switch group.kind {
        case let .app(path) where isLocal, let .executable(path?) where isLocal:
            let item = menu.addItem(withTitle: "Показать в Finder", action: #selector(revealInFinder(_:)), keyEquivalent: "")
            item.representedObject = path
            item.target = self
        default:
            break
        }
        if let path = group.kind.path {
            let item = menu.addItem(withTitle: "Скопировать путь", action: #selector(copyText(_:)), keyEquivalent: "")
            item.representedObject = path
            item.target = self
        }
        let copy = menu.addItem(withTitle: "Скопировать PID процессов", action: #selector(copyText(_:)), keyEquivalent: "")
        copy.representedObject = group.processes.map { String($0.id) }.joined(separator: " ")
        copy.target = self
        let list = menu.addItem(withTitle: "Скопировать список процессов", action: #selector(copyText(_:)), keyEquivalent: "")
        // Formatting a long list belongs to the copy action, not opening the menu.
        list.representedObject = group
        list.target = self
        let name = menu.addItem(withTitle: "Скопировать название", action: #selector(copyText(_:)), keyEquivalent: "")
        name.representedObject = group.name
        name.target = self
        guard isLocal || remotePermission != nil else { return }
        menu.addItem(.separator())
        if !isLocal, let permission = remotePermission, !permission.granted {
            let ask = menu.addItem(withTitle: permission.actionTitle, action: #selector(terminateGroup(_:)), keyEquivalent: "")
            ask.representedObject = group
            ask.target = self
            return
        }
        let processes = Format.processes(group.processes.count)
        let quit = menu.addItem(withTitle: "Завершить группу (\(processes))…",
                                action: #selector(terminateGroup(_:)), keyEquivalent: "")
        quit.representedObject = group
        quit.target = self
        let force = menu.addItem(withTitle: "Завершить группу принудительно…",
                                 action: #selector(terminateGroup(_:)), keyEquivalent: "")
        force.representedObject = group
        force.target = self
        force.tag = 1
    }

    @objc private func terminateGroup(_ sender: NSMenuItem) {
        guard let group = sender.representedObject as? ProcessGroup else { return }
        onTerminateGroup?(group, sender.tag == 1)
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func copyText(_ sender: NSMenuItem) {
        guard let text = (sender.representedObject as? String) ?? (sender.representedObject as? ProcessGroup)?.listing else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
