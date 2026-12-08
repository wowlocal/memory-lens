import AppKit

/// Single-label table cell with manual layout.
final class TextCellView: NSTableCellView {
    private let label: NSTextField

    init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment, monospaced: Bool, secondary: Bool) {
        label = NSTextField.label(size: 12, color: secondary ? .secondaryLabelColor : .labelColor,
                                  monospacedDigits: monospaced)
        label.alignment = alignment
        label.lineBreakMode = alignment == .left ? .byTruncatingMiddle : .byClipping
        super.init(frame: .zero)
        self.identifier = identifier
        addSubview(label)
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var text: String {
        get { label.stringValue }
        set { if label.stringValue != newValue { label.stringValue = newValue } }
    }

    override func layout() {
        super.layout()
        label.frame = CGRect(x: 2, y: ((bounds.height - 16) / 2).rounded(), width: bounds.width - 4, height: 16)
    }
}

private final class StatView: NSView {
    let value = NSTextField.label("—", size: 17, weight: .semibold, monospacedDigits: true)
    private let caption: NSTextField

    init(title: String, color: NSColor) {
        caption = NSTextField.label(title, size: 11, color: .secondaryLabelColor)
        super.init(frame: .zero)
        let swatch = SwatchView(color: color, size: 7, radius: 3.5)
        let captionRow = NSStackView(views: [swatch, caption])
        captionRow.spacing = 5
        let stack = NSStackView(views: [captionRow, value])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 1
        pinned(stack)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ bytes: UInt64?) {
        value.stringValue = Format.bytes(bytes)
        setAccessibilityValue(value.stringValue)
    }
}

/// The selected group: header, sortable process table and footnotes.
@MainActor
final class ProcessPanelView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum Column: String, CaseIterable {
        case name, pid, footprint, compressed

        var title: String {
            switch self {
            case .name: "Процесс"
            case .pid: "PID"
            case .footprint: "След в памяти"
            case .compressed: "До сжатия"
            }
        }

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
    }

    private let icon = NSImageView()
    private let name = NSTextField.label(size: 18, weight: .semibold)
    private let subtitle = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let footprintStat = StatView(title: "След в памяти", color: Palette.anonymous)
    private let compressedStat = StatView(title: "До сжатия", color: Palette.compressed)
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let footnote = NSTextField.label(size: 11, color: .tertiaryLabelColor)
    private let timestamp = NSTextField.label(size: 11, color: .tertiaryLabelColor, monospacedDigits: true)
    private let status = NSTextField.label(size: 13, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let statusStack: NSStackView
    private let header: NSStackView

    private var group: ProcessGroup?
    private var rows: [ProcessMemory] = []
    private var metric: Metric = .compressed

    override init(frame frameRect: NSRect) {
        spinner.style = .spinning
        spinner.controlSize = .small
        status.alignment = .center
        status.maximumNumberOfLines = 3
        status.lineBreakMode = .byWordWrapping
        statusStack = NSStackView(views: [spinner, status])
        statusStack.orientation = .vertical
        statusStack.spacing = 10

        icon.imageScaling = .scaleProportionallyUpOrDown
        name.lineBreakMode = .byTruncatingMiddle
        subtitle.lineBreakMode = .byTruncatingMiddle
        let titles = NSStackView(views: [name, subtitle])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header = NSStackView(views: [icon, titles, NSView(), footprintStat, compressedStat])
        header.spacing = 12
        header.setCustomSpacing(22, after: footprintStat)
        header.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)

        super.init(frame: frameRect)

        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 38),
            icon.heightAnchor.constraint(equalToConstant: 38),
        ])
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureTable()

        let footer = NSStackView(views: [footnote, NSView(), timestamp])
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        footnote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in [header, scrollView, footer, statusStack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusStack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])
        showStatus("Ждём первый замер…", loading: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureTable() {
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            let numeric = column != .name
            tableColumn.headerCell.alignment = numeric ? .right : .left
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: !numeric || column == .pid)
            switch column {
            case .name: tableColumn.minWidth = 160; tableColumn.width = 320; tableColumn.resizingMask = .autoresizingMask
            case .pid: tableColumn.width = 70; tableColumn.minWidth = 60; tableColumn.maxWidth = 90
            case .footprint, .compressed: tableColumn.width = 120; tableColumn.minWidth = 100; tableColumn.maxWidth = 160
            }
            tableView.addTableColumn(tableColumn)
        }
        tableView.style = .inset
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 26
        tableView.intercellSpacing = NSSize(width: 10, height: 0)
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.sortDescriptors = [NSSortDescriptor(key: Column.compressed.rawValue, ascending: false)]
        tableView.setAccessibilityLabel("Процессы группы")
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
    }

    // MARK: Updates

    func setMetric(_ metric: Metric) {
        guard metric != self.metric else { return }
        self.metric = metric
        let key = metric == .compressed ? Column.compressed.rawValue : Column.footprint.rawValue
        tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: false)]
    }

    func show(group: ProcessGroup, query: String, missingCompressed: Int, privilegedError: String?, date: Date) {
        let groupChanged = group.id != self.group?.id
        self.group = group
        statusStack.isHidden = true
        spinner.stopAnimation(nil)
        header.isHidden = false
        scrollView.isHidden = false

        if groupChanged {
            icon.image = Icons.icon(for: group)
            name.stringValue = group.name
        }
        var details = [Format.processes(group.processes.count)]
        switch group.kind {
        case let .app(path): details.append(path)
        case let .executable(path?): details.append((path as NSString).deletingLastPathComponent)
        case .simulator: details.append("Все процессы симуляторов Apple")
        case .androidEmulator: details.append("Виртуальная машина Android")
        case .executable(nil): break
        }
        subtitle.stringValue = details.joined(separator: " · ")
        footprintStat.update(group.footprint)
        compressedStat.update(group.compressed)

        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesGroup = term.isEmpty || group.name.localizedStandardContains(term)
        let filtered = matchesGroup ? group.processes : group.processes.filter { Self.matches($0, term) }
        let selectedPIDs = Set(tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        rows = sorted(filtered)
        tableView.reloadData()
        if !groupChanged, !selectedPIDs.isEmpty {
            let indexes = IndexSet(rows.indices.filter { selectedPIDs.contains(rows[$0].id) })
            tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        if groupChanged { tableView.scrollRowToVisible(0) }

        var notes: [String] = []
        if filtered.count != group.processes.count {
            notes.append("Показано \(Format.count(filtered.count)) из \(Format.count(group.processes.count))")
        }
        if missingCompressed > 0 {
            notes.append("Без данных о сжатии: \(Format.processes(missingCompressed))")
        }
        if let privilegedError { notes.append("Системные процессы: \(privilegedError)") }
        if notes.isEmpty { notes.append(metric.help) }
        footnote.stringValue = notes.joined(separator: " · ")
        footnote.toolTip = footnote.stringValue
        timestamp.stringValue = "Замер \(Format.time(date))"
    }

    func showStatus(_ message: String, loading: Bool) {
        group = nil
        rows = []
        tableView.reloadData()
        header.isHidden = true
        scrollView.isHidden = true
        statusStack.isHidden = false
        status.stringValue = message
        spinner.isHidden = !loading
        loading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        footnote.stringValue = ""
        timestamp.stringValue = ""
    }

    static func matches(_ process: ProcessMemory, _ term: String) -> Bool {
        process.name.localizedStandardContains(term) || String(process.id).contains(term)
    }

    private func sorted(_ processes: [ProcessMemory]) -> [ProcessMemory] {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
              let column = Column(rawValue: key) else { return processes }
        let ascending = descriptor.ascending
        return processes.sorted { lhs, rhs in
            switch column {
            case .name:
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            case .pid:
                break
            case .footprint, .compressed:
                let a = (column == .footprint ? lhs.footprint : lhs.compressed) ?? 0
                let b = (column == .footprint ? rhs.footprint : rhs.compressed) ?? 0
                if a != b { return ascending ? a < b : a > b }
            }
            return ascending || column != .pid ? lhs.id < rhs.id : lhs.id > rhs.id
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, let column = Column(rawValue: identifier.rawValue) else {
            return nil
        }
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? TextCellView
            ?? TextCellView(identifier: identifier, alignment: column == .name ? .left : .right,
                            monospaced: column != .name, secondary: column == .pid)
        let process = rows[row]
        switch column {
        case .name: cell.text = process.name
        case .pid: cell.text = String(process.id)
        case .footprint: cell.text = Format.bytes(process.footprint)
        case .compressed: cell.text = Format.bytes(process.compressed)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        rows = sorted(rows)
        tableView.reloadData()
    }

    // MARK: Context menu & copy

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(tableView.clickedRow) else { return }
        if !tableView.selectedRowIndexes.contains(tableView.clickedRow) {
            tableView.selectRowIndexes([tableView.clickedRow], byExtendingSelection: false)
        }
        menu.addItem(withTitle: "Скопировать", action: #selector(copy(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Скопировать PID", action: #selector(copyPID(_:)), keyEquivalent: "").target = self
    }

    private var selectedProcesses: [ProcessMemory] {
        tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    @objc func copy(_ sender: Any?) {
        let lines = selectedProcesses.map {
            "\($0.name)\t\($0.id)\t\(Format.bytes($0.footprint))\t\(Format.bytes($0.compressed))"
        }
        write(lines.joined(separator: "\n"))
    }

    @objc private func copyPID(_ sender: Any?) {
        write(selectedProcesses.map { String($0.id) }.joined(separator: " "))
    }

    private func write(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
