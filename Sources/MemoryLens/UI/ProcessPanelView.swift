import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// Single-label table cell with manual layout.
final class TextCellView: NSTableCellView {
    private let label: NSTextField

    init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment, monospaced: Bool, secondary: Bool,
         size: CGFloat = 12) {
        label = NSTextField.label(size: size, color: secondary ? .secondaryLabelColor : .labelColor,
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
        label.frame = CGRect(x: 2, y: ((bounds.height - 17) / 2).rounded(), width: bounds.width - 4, height: 17)
    }
}

/// The selected group: header, sortable process table and footnotes.
@MainActor
final class ProcessPanelView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum Column: String, CaseIterable {
        case name, pid, parent, cpu, physical, compressed

        var title: String {
            switch self {
            case .name: "Процесс"
            case .pid: "PID"
            case .parent: "Родитель"
            case .cpu: "CPU"
            case .physical: "В RAM"
            case .compressed: MemoryTerms.mac.compressedColumn
            }
        }

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
    }

    private let icon = ProgramIconView()
    private let name = NSTextField.label(size: 18, weight: .semibold)
    private let subtitle = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let footprintStat = NSTextField.label(size: 16, weight: .semibold, monospacedDigits: true)
    private let compressedStat = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let peakStat = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let breakdown = ProcessBreakdownView()
    private let chain = ProcessChainView()
    private let inspector = ProcessInspector()
    private let tableView = NSTableView()
    private var changingMetric = false
    private let scrollView = NSScrollView()
    private let footnote = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let timestamp = NSTextField.label(size: 11, color: .tertiaryLabelColor, monospacedDigits: true)
    private let status = NSTextField.label(size: 13, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let statusStack: NSStackView
    private let header: NSStackView

    /// Asks to terminate processes; `force` sends SIGKILL.
    var onTerminate: ((_ processes: [ProcessMemory], _ group: ProcessGroup, _ force: Bool) -> Void)?
    var onNavigateToProcess: ((Int32) -> Void)?

    private let terminateButton = NSButton()
    private var group: ProcessGroup?
    private var snapshot: ProcessSnapshot?
    private var rows: [ProcessMemory] = []
    private var metric: Metric = .physical
    private var replacingRows = false
    private lazy var breakdownHeight = breakdown.heightAnchor.constraint(equalToConstant: 0)
    private var isLocal = true
    var remotePermission: ControlPermission? { didSet { updateAction() } }
    private var terms = MemoryTerms.mac

    override init(frame frameRect: NSRect) {
        spinner.style = .spinning
        spinner.controlSize = .small
        status.alignment = .center
        // Without a width of its own a long text would stretch the whole window.
        status.maximumNumberOfLines = 0
        status.usesSingleLineMode = false
        status.cell?.wraps = true
        status.lineBreakMode = .byWordWrapping
        status.preferredMaxLayoutWidth = 460
        status.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        statusStack = NSStackView(views: [spinner, status])
        statusStack.orientation = .vertical
        statusStack.spacing = 10

        name.lineBreakMode = .byTruncatingMiddle
        subtitle.lineBreakMode = .byTruncatingMiddle
        let titles = NSStackView(views: [name, subtitle])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        terminateButton.bezelStyle = .glass
        terminateButton.image = Icons.symbol("xmark.circle", size: 13)
        terminateButton.imagePosition = .imageLeading
        terminateButton.title = "Завершить"
        terminateButton.controlSize = .large
        terminateButton.toolTip = "Завершить выбранные процессы или всю группу (⌘⌫). С клавишей ⌥ — принудительно."
        let titleRow = NSStackView(views: [icon, titles, NSView(), terminateButton])
        titleRow.spacing = 12
        let memoryRow = NSStackView(views: [footprintStat, compressedStat, peakStat])
        memoryRow.spacing = 10
        memoryRow.alignment = .firstBaseline
        compressedStat.lineBreakMode = .byTruncatingTail
        compressedStat.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footprintStat.toolTip = Metric.physical.help
        compressedStat.toolTip = Metric.packed.help
        peakStat.toolTip = "Больше всего RAM по замерам с момента открытия Tyto."
        header = NSStackView(views: [titleRow, memoryRow])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)

        super.init(frame: frameRect)

        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 38),
            icon.heightAnchor.constraint(equalToConstant: 38),
            titleRow.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -header.edgeInsets.right),
            memoryRow.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -header.edgeInsets.right),
        ])
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureTable()
        terminateButton.target = self
        terminateButton.action = #selector(terminateClicked(_:))
        chain.onNavigate = { [weak self] pid in self?.onNavigateToProcess?(pid) }
        chain.onInspect = { [weak self] pid in self?.inspect(pid) }

        let footer = NSStackView(views: [footnote, NSView(), timestamp])
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        footnote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in [header, breakdown, chain, scrollView, footer, statusStack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            breakdown.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            breakdown.leadingAnchor.constraint(equalTo: leadingAnchor),
            breakdown.trailingAnchor.constraint(equalTo: trailingAnchor),
            chain.topAnchor.constraint(equalTo: breakdown.bottomAnchor, constant: 10),
            chain.leadingAnchor.constraint(equalTo: leadingAnchor),
            chain.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: chain.bottomAnchor, constant: 3),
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

    /// Local inspection and the right to signal a remote process are independent.
    func configure(isLocal: Bool, inspect: @escaping @MainActor (Int32) async -> ProcessInspection?) {
        self.isLocal = isLocal
        updateAction()
        inspector.isLocal = isLocal
        inspector.read = inspect
    }

    private func updateAction() {
        terminateButton.isHidden = !isLocal && remotePermission == nil
        let authorized = isLocal || remotePermission?.granted == true
        terminateButton.title = authorized ? "Завершить" : (remotePermission?.actionTitle ?? "Нет связи")
        terminateButton.image = Icons.symbol(authorized ? "xmark.circle" : "lock", size: 13)
        terminateButton.toolTip = authorized ? "Завершить выбранные процессы или всю группу (⌘⌫). С клавишей ⌥ — принудительно."
            : "Доступ к завершению процессов на этом Mac"
    }

    func setTerms(_ terms: MemoryTerms) {
        guard terms != self.terms else { return }
        self.terms = terms
        if let column = tableView.tableColumn(withIdentifier: Column.compressed.identifier) {
            column.title = terms.compressedColumn
            column.sortDescriptorPrototype = NSSortDescriptor(key: terms.secondary.sortKey.rawValue, ascending: false)
        }
        compressedStat.toolTip = terms.help(terms.secondary)
        breakdown.terms = terms
    }

    /// The last column holds different things on macOS and Linux.
    private func sortKey(of column: Column) -> ProcessSortKey {
        column == .compressed ? terms.secondary.sortKey : ProcessSortKey(rawValue: column.rawValue)!
    }

    private func configureTable() {
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            let numeric = column != .name && column != .parent
            tableColumn.headerCell.alignment = numeric ? .right : .left
            let key = sortKey(of: column)
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: key.defaultAscending)
            switch column {
            case .name: tableColumn.minWidth = 108; tableColumn.width = 230; tableColumn.resizingMask = .autoresizingMask
            case .pid: tableColumn.width = 70; tableColumn.minWidth = 60; tableColumn.maxWidth = 90
            case .parent:
                tableColumn.width = 160
                tableColumn.minWidth = 80
                tableColumn.maxWidth = 220
                tableColumn.resizingMask = [.autoresizingMask, .userResizingMask]
            case .cpu: tableColumn.width = 66; tableColumn.minWidth = 56; tableColumn.maxWidth = 90
            case .physical: tableColumn.width = 100; tableColumn.minWidth = 84; tableColumn.maxWidth = 150
            case .compressed: tableColumn.width = 118; tableColumn.minWidth = 100; tableColumn.maxWidth = 160
            }
            tableView.addTableColumn(tableColumn)
        }
        tableView.style = .inset
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 26
        tableView.intercellSpacing = NSSize(width: 10, height: 0)
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        // Share the remaining width between both names. At the smallest
        // window size the last numeric column must still fit next to them.
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.sortDescriptors = [NSSortDescriptor(key: Column.physical.rawValue, ascending: false)]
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

    func leaveSection() {
        inspector.close()
        if !statusStack.isHidden { spinner.stopAnimation(nil) }
    }

    // MARK: Updates

    /// The load column shows the CPU, or the GPU in its section. Memory stays in view either way.
    func setMetric(_ metric: Metric) {
        guard metric != self.metric else { return }
        self.metric = metric
        let load: Metric = metric == .gpu ? .gpu : .cpu
        if let column = tableView.tableColumn(withIdentifier: Column.cpu.identifier) {
            column.title = load == .gpu ? "GPU" : "CPU"
            column.sortDescriptorPrototype = NSSortDescriptor(key: load.sortKey.rawValue, ascending: false)
        }
        if !metric.isMemory { breakdown.clear() }
        breakdownHeight.isActive = !metric.isMemory || group == nil
        breakdown.isHidden = !metric.isMemory || group == nil
        // The freshly ranked group is about to replace the previous one.
        // Do not sort and paint the old group's processes in the new units.
        changingMetric = true
        defer { changingMetric = false }
        tableView.sortDescriptors = [NSSortDescriptor(key: metric.sortKey.rawValue, ascending: false)]
    }

    /// Sorts the process table by a column, as a click on its header would.
    func sort(by key: ProcessSortKey) {
        tableView.sortDescriptors = [NSSortDescriptor(key: key.rawValue, ascending: key.defaultAscending)]
    }

    func show(group: ProcessGroup, snapshot: ProcessSnapshot, query: String, peak: UInt64?,
              privilegedError: String?) {
        if group.processes.isEmpty {
            showStatus("\(group.name) — \(metric.format(metric.value(group)))\n\n\(group.explanation ?? "")\n\n\(terms.help(metric))", loading: false)
            return
        }
        let groupChanged = group.id != self.group?.id
        if groupChanged { inspector.close() }
        self.group = group
        self.snapshot = snapshot
        statusStack.isHidden = true
        spinner.stopAnimation(nil)
        header.isHidden = false
        breakdown.isHidden = !metric.isMemory
        chain.isHidden = false
        scrollView.isHidden = false

        if groupChanged {
            icon.show(group)
            name.stringValue = group.name
        }
        var details = [Format.processes(group.processes.count)]
        switch group.kind {
        case let .app(path): details.append(path)
        case let .executable(path?): details.append((path as NSString).deletingLastPathComponent)
        case .simulator: details.append("Все процессы симуляторов Apple")
        case .androidEmulator: details.append("Виртуальная машина Android")
        case .kernel: details.append("Ядро Linux, без собственной памяти")
        case .system: break
        case .executable(nil): break
        }
        subtitle.show(details.joined(separator: " · "))
        let current = Format.bytes(group.physical ?? group.footprint)
        let peakText = Format.bytes(peak)
        if metric.isMemory {
            footprintStat.show("В RAM \(current)")
            footprintStat.toolTip = terms.help(.physical)
            compressedStat.show("·  \(terms.compressedColumn.lowercased()) \(Format.bytes(terms.secondary.value(group)))")
            peakStat.show("·  Пик \(peakText)")
            breakdownHeight.isActive = false
            breakdown.show(group: group, snapshot: snapshot, metric: metric)
        } else {
            footprintStat.show("\(metric == .gpu ? "GPU" : "CPU") \(metric.format(metric.value(group)))  ·  память \(current)")
            footprintStat.toolTip = metric.help
        }
        compressedStat.isHidden = !metric.isMemory
        peakStat.isHidden = !metric.isMemory || peak == nil || peakText == current

        let (key, ascending) = sortKey
        let filtered = MemoryQuery.processes(in: group, search: query, sort: key, ascending: ascending)
        replaceRows(filtered, preservePosition: !groupChanged)

        let totals = ProcessTotals(filtered)
        let counts = "\(Format.count(filtered.count)) из \(Format.count(group.processes.count))"
        let inRAM = filtered.compactMap(\.physical), second = filtered.compactMap { terms.secondary.value($0) }
        footnote.stringValue = "Итого по строкам (\(counts)) · В RAM \(Format.bytes(inRAM.isEmpty ? totals.footprint : inRAM.reduce(0, +))) · \(terms.compressedColumn) \(Format.bytes(second.isEmpty ? nil : second.reduce(0, +)))"
        var notes = [footnote.stringValue, terms.help(metric)]
        if snapshot.missingCompressedCount > 0 {
            notes.append("Без данных о сжатии: \(Format.processes(snapshot.missingCompressedCount))")
        }
        if let privilegedError {
            footnote.stringValue += " · Замер неполный"
            notes.append(privilegedError)
        }
        footnote.toolTip = notes.joined(separator: "\n")
        timestamp.stringValue = "Замер \(Format.time(snapshot.date))"
    }

    func showStatus(_ message: String, loading: Bool) {
        inspector.close()
        group = nil
        snapshot = nil
        rows = []
        tableView.reloadData()
        header.isHidden = true
        breakdown.isHidden = true
        breakdown.clear()
        breakdownHeight.isActive = true
        chain.isHidden = true
        scrollView.isHidden = true
        statusStack.isHidden = false
        status.stringValue = message
        spinner.isHidden = !loading
        loading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        footnote.stringValue = ""
        timestamp.stringValue = ""
    }

    private var sortKey: (ProcessSortKey, Bool) {
        guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
              let sortKey = ProcessSortKey(rawValue: key) else { return (.footprint, false) }
        return (sortKey, descriptor.ascending)
    }

    private func replaceRows(_ updated: [ProcessMemory], preservePosition: Bool) {
        replacingRows = true
        defer {
            replacingRows = false
            updateChain()
        }
        let origin = preservePosition && !rows.isEmpty ? scrollView.contentView.bounds.origin : nil
        let countChanged = rows.count != updated.count
        let selectedPIDs = preservePosition ? Set(selectedProcesses.map(\.id)) : []
        rows = updated
        tableView.refreshRows { [self] row in
            for (place, column) in tableView.tableColumns.enumerated() {
                guard let column = Column(rawValue: column.identifier.rawValue),
                      let cell = tableView.view(atColumn: place, row: row, makeIfNecessary: false) as? TextCellView else { continue }
                fill(cell, column, rows[row])
            }
        }
        let selection = IndexSet(rows.indices.filter { selectedPIDs.contains(rows[$0].id) })
        if tableView.selectedRowIndexes != selection {
            tableView.selectRowIndexes(selection, byExtendingSelection: false)
        }
        if countChanged || origin != scrollView.contentView.bounds.origin {
            scrollView.restoreScrollOrigin(origin)
        }
    }

    @discardableResult
    func revealProcess(_ pid: Int32) -> Bool {
        guard let row = rows.firstIndex(where: { $0.id == pid }) else { return false }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        window?.makeFirstResponder(tableView)
        return true
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !replacingRows { updateChain() }
    }

    private func updateChain() {
        let selection = selectedProcesses
        let nodes = selection.count == 1 ? snapshot?.processChain(for: selection[0].id) : nil
        chain.show(nodes ?? [], multipleSelection: selection.count > 1)
    }

    // MARK: Termination

    /// Selected rows, or the whole group when nothing is selected.
    var terminationTargets: (processes: [ProcessMemory], group: ProcessGroup)? {
        guard let group else { return nil }
        let selected = selectedProcesses
        return (selected.isEmpty ? group.processes : selected, group)
    }

    @objc private func terminateClicked(_ sender: Any?) {
        let force = NSEvent.modifierFlags.contains(.option)
        guard let targets = terminationTargets else { return }
        onTerminate?(targets.processes, targets.group, force)
    }

    @objc private func terminateSelected(_ sender: NSMenuItem) {
        guard let group, !selectedProcesses.isEmpty else { return }
        onTerminate?(selectedProcesses, group, sender.tag == 1)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, let column = Column(rawValue: identifier.rawValue) else {
            return nil
        }
        let isNumeric = column != .name && column != .parent
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? TextCellView
            ?? TextCellView(identifier: identifier, alignment: isNumeric ? .right : .left,
                            monospaced: isNumeric, secondary: column == .pid || column == .parent)
        fill(cell, column, rows[row])
        return cell
    }

    private func fill(_ cell: TextCellView, _ column: Column, _ process: ProcessMemory) {
        cell.toolTip = nil
        switch column {
        case .name: cell.text = process.name
        case .pid: cell.text = String(process.id)
        case .parent:
            cell.text = "—"
            if let pid = process.parentPID {
                cell.text = process.parentName.map { "\($0) · \(pid)" } ?? "PID \(pid)"
                cell.toolTip = "\(cell.text)\nТекущий родитель по данным \(terms.systemName)."
            }
        case .cpu: cell.text = (metric == .gpu ? Metric.gpu : .cpu).format((metric == .gpu ? Metric.gpu : .cpu).value(process))
        case .physical:
            cell.text = Format.bytes(process.physical)
            cell.toolTip = "\(terms.isLinux ? "Вместе с тем, что в swap" : "След, как в «Мониторинге системы», со сжатыми данными до сжатия"): \(Format.bytes(process.footprint))"
        case .compressed: cell.text = Format.bytes(terms.secondary.value(process))
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !changingMetric else { return }
        let (key, ascending) = sortKey
        replaceRows(MemoryQuery.sorted(rows, by: key, ascending: ascending), preservePosition: true)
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
        menu.addItem(withTitle: selectedProcesses.count == 1 ? "Скопировать название" : "Скопировать названия", action: #selector(copyNames(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: selectedProcesses.count == 1 ? "Скопировать путь" : "Скопировать пути", action: #selector(copyPaths(_:)), keyEquivalent: "").target = self
        if selectedProcesses.count == 1 {
            menu.addItem(withTitle: "Сведения о процессе", action: #selector(inspectSelection(_:)),
                         keyEquivalent: "").target = self
        }
        guard isLocal || remotePermission != nil else { return }
        menu.addItem(.separator())
        if !isLocal, let permission = remotePermission, !permission.granted {
            menu.addItem(withTitle: permission.actionTitle, action: #selector(terminateSelected(_:)), keyEquivalent: "").target = self
            return
        }
        let count = selectedProcesses.count
        let suffix = count > 1 ? " (\(Format.processes(count)))" : ""
        menu.addItem(withTitle: "Завершить\(suffix)…", action: #selector(terminateSelected(_:)), keyEquivalent: "").target = self
        let force = menu.addItem(withTitle: "Завершить принудительно\(suffix)…",
                                 action: #selector(terminateSelected(_:)), keyEquivalent: "")
        force.target = self
        force.tag = 1
    }

    private var selectedProcesses: [ProcessMemory] {
        tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    private func inspect(_ pid: Int32) {
        guard let process = rows.first(where: { $0.id == pid }) else { return }
        inspector.show(process, anchoredTo: chain.inspectionAnchor)
    }

    @objc private func inspectSelection(_ sender: Any?) {
        if let process = selectedProcesses.first { inspect(process.id) }
    }

    @objc func copy(_ sender: Any?) {
        let lines = selectedProcesses.map {
            "\($0.name)\t\($0.id)\t\(Format.bytes($0.physical))\t\(Format.bytes(terms.secondary.value($0)))"
        }
        write(lines.joined(separator: "\n"))
    }

    @objc private func copyPID(_ sender: Any?) {
        write(selectedProcesses.map { String($0.id) }.joined(separator: " "))
    }

    @objc private func copyNames(_ sender: Any?) {
        write(selectedProcesses.map(\.name).joined(separator: "\n"))
    }

    /// Ask the computer only about paths missing from this reading.
    @objc private func copyPaths(_ sender: Any?) {
        let read = inspector.read, processes = selectedProcesses
        Task {
            var paths: [String] = [], seen: Set<String> = []
            for process in processes {
                var path = process.executablePath
                if path == nil { path = await read(process.id)?.executablePath }
                if let path, seen.insert(path).inserted { paths.append(path) }
            }
            paths.isEmpty ? NSSound.beep() : write(paths.joined(separator: "\n"))
        }
    }

    private func write(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
