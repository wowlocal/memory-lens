import AppKit
import MemoryLensCore

/// Thin capsule showing a group's share. Layer-only; the fill animates on in-place updates.
final class ShareBarView: NSView {
    private let fill = CALayer()
    private(set) var fraction: CGFloat = 0
    var color: NSColor = Palette.compressed { didSet { needsDisplay = true } }
    var emphasized = false { didSet { if emphasized != oldValue { needsDisplay = true } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = 1.5
        layer?.masksToBounds = true
        fill.cornerRadius = 1.5
        layer?.addSublayer(fill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let tint = emphasized ? NSColor.white : color
        layer?.backgroundColor = tint.withAlphaComponent(emphasized ? 0.3 : 0.16).cgColor
        fill.backgroundColor = tint.cgColor
    }

    func setFraction(_ value: CGFloat, animated: Bool) {
        fraction = min(1, max(0, value))
        withLayerTransaction(duration: animated ? 0.4 : nil) { layoutFill() }
    }

    override func layout() {
        super.layout()
        withLayerTransaction { layoutFill() }
    }

    private func layoutFill() {
        fill.frame = CGRect(x: 0, y: 0, width: (bounds.width * fraction).rounded(), height: bounds.height)
    }
}

/// Sidebar row with manual layout: no Auto Layout work while scrolling or refreshing.
final class GroupCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("group")

    private let icon = NSImageView()
    private let name = NSTextField.label(size: 13, weight: .medium)
    private let value = NSTextField.label(size: 12, weight: .medium, monospacedDigits: true)
    private let detail = NSTextField.label(size: 10, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = ShareBarView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        icon.imageScaling = .scaleProportionallyUpOrDown
        name.lineBreakMode = .byTruncatingMiddle
        value.alignment = .right
        detail.alignment = .right
        [icon, name, value, detail, bar].forEach(addSubview)
        imageView = icon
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
        if name.stringValue != group.name { name.stringValue = group.name }
        icon.image = Icons.icon(for: group)
        value.stringValue = Format.bytes(amount)
        detail.stringValue = showShare && amount != nil
            ? Format.percent(fraction)
            : Format.processes(group.processes.count)
        bar.color = metric.color
        bar.setFraction(fraction, animated: animated)
        toolTip = "\(group.name) · \(Format.processes(group.processes.count))"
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
    let title = NSTextField.label("Приложения", size: 11, weight: .semibold, color: .secondaryLabelColor)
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

@MainActor
final class SidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var onSelect: ((ProcessGroup.ID) -> Void)?
    /// Asks to terminate every process of a group; `force` sends SIGKILL.
    var onTerminateGroup: ((ProcessGroup, _ force: Bool) -> Void)?

    private let tableView = NSTableView()
    private var groups: [ProcessGroup] = []
    private var metric: Metric = .compressed
    private var scale: UInt64 = 0
    private var headerDetail = ""
    private var isApplyingUpdate = false

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .sourceList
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

    func update(groups: [ProcessGroup], metric: Metric, scale: UInt64, header: String, selectedID: ProcessGroup.ID?) {
        let sameLayout = metric == self.metric && groups.map(\.id) == self.groups.map(\.id)
        self.groups = groups
        self.metric = metric
        self.scale = scale
        headerDetail = header

        isApplyingUpdate = true
        defer { isApplyingUpdate = false }

        if sameLayout {
            // Same rows in the same order: refresh only what is on screen, animating the bars.
            let visible = tableView.rows(in: tableView.visibleRect)
            for row in visible.lowerBound..<visible.upperBound {
                configure(tableView.view(atColumn: 0, row: row, makeIfNecessary: false), row: row, animated: true)
            }
        } else {
            tableView.reloadData()
        }

        if let selectedID, let index = groups.firstIndex(where: { $0.id == selectedID }) {
            let row = index + 1
            if tableView.selectedRow != row {
                tableView.selectRowIndexes([row], byExtendingSelection: false)
                tableView.scrollRowToVisible(row)
            }
        } else {
            tableView.deselectAll(nil)
        }
    }

    func focus() { view.window?.makeFirstResponder(tableView) }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { groups.isEmpty ? 0 : groups.count + 1 }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { row == 0 }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { row == 0 ? 26 : 44 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { row > 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = row == 0 ? SidebarHeaderView.identifier : GroupCellView.identifier
        let view = tableView.makeView(withIdentifier: identifier, owner: nil)
            ?? (row == 0 ? SidebarHeaderView() : GroupCellView())
        configure(view, row: row, animated: false)
        return view
    }

    private func configure(_ view: NSView?, row: Int, animated: Bool) {
        if let header = view as? SidebarHeaderView {
            header.detail.stringValue = headerDetail
        } else if let cell = view as? GroupCellView, groups.indices.contains(row - 1) {
            cell.configure(group: groups[row - 1], metric: metric, scale: scale,
                           showShare: metric == .compressed, animated: animated)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingUpdate, groups.indices.contains(tableView.selectedRow - 1) else { return }
        onSelect?(groups[tableView.selectedRow - 1].id)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = tableView.clickedRow
        guard groups.indices.contains(row - 1) else { return }
        let group = groups[row - 1]
        switch group.kind {
        case let .app(path), let .executable(path?):
            let item = menu.addItem(withTitle: "Показать в Finder", action: #selector(revealInFinder(_:)), keyEquivalent: "")
            item.representedObject = path
            item.target = self
        default:
            break
        }
        let copy = menu.addItem(withTitle: "Скопировать PID процессов", action: #selector(copyPIDs(_:)), keyEquivalent: "")
        copy.representedObject = group.processes.map { String($0.id) }.joined(separator: " ")
        copy.target = self
        menu.addItem(.separator())
        let processes = Format.processes(group.processes.count)
        let quit = menu.addItem(withTitle: "Завершить группу (\(processes))…",
                                action: #selector(terminateGroup(_:)), keyEquivalent: "")
        quit.representedObject = group.id
        quit.target = self
        let force = menu.addItem(withTitle: "Завершить группу принудительно…",
                                 action: #selector(terminateGroup(_:)), keyEquivalent: "")
        force.representedObject = group.id
        force.target = self
        force.tag = 1
    }

    @objc private func terminateGroup(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let group = groups.first(where: { $0.id == id }) else {
            return
        }
        onTerminateGroup?(group, sender.tag == 1)
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func copyPIDs(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
