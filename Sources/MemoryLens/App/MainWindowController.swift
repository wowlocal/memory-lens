import AppKit

private extension NSToolbarItem.Identifier {
    static let pressure = Self("pressure")
    static let metric = Self("metric")
    static let refresh = Self("refresh")
    static let search = Self("search")
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSMenuItemValidation, NSSearchFieldDelegate {
    private let monitor = MemoryMonitor()
    private let splitController = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private let detail = DetailViewController()
    private let pressureView = PressureView()
    private var metricItem: NSToolbarItemGroup?
    private var searchItem: NSSearchToolbarItem?

    private var metric: Metric = .compressed
    private var query = ""
    private var snapshot: ProcessSnapshot?
    private var processError: String?
    private var privilegedError: String?
    private var selectedGroupID: ProcessGroup.ID?
    private var visibleGroups: [ProcessGroup] = []

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init(window: window)

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 290
        sidebarItem.maximumThickness = 420
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(viewController: detail)
        contentItem.minimumThickness = 640
        contentItem.automaticallyAdjustsSafeAreaInsets = true
        splitController.addSplitViewItem(sidebarItem)
        splitController.addSplitViewItem(contentItem)
        splitController.splitView.autosaveName = "MemoryLensSplit"

        window.title = "Память Mac"
        window.subtitle = "Состояние RAM и вклад приложений"
        window.contentViewController = splitController
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 980, height: 680)
        window.isRestorable = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1220, height: 820))
        if !window.setFrameUsingName("MemoryLensMain") { window.center() }
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MemoryLensSplit") == nil {
            splitController.splitView.layoutSubtreeIfNeeded()
            splitController.splitView.setPosition(310, ofDividerAt: 0)
        }
        window.setFrameAutosaveName("MemoryLensMain")

        let toolbar = NSToolbar(identifier: "MemoryLensToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        sidebar.onSelect = { [weak self] id in
            self?.selectedGroupID = id
            self?.showSelectedGroup()
        }
        monitor.onSystem = { [weak self] sample, history in
            guard let self else { return }
            detail.update(system: sample, latest: monitor.system, history: history)
            pressureView.update(monitor.system?.pressure)
        }
        monitor.onProcesses = { [weak self] result, privilegedError in
            guard let self else { return }
            switch result {
            case let .success(snapshot):
                self.snapshot = snapshot
                processError = nil
            case let .failure(error):
                processError = error.localizedDescription
            }
            self.privilegedError = privilegedError
            rebuildGroups()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        updateActivity()
        sidebar.focus()
    }

    // MARK: State

    private func rebuildGroups() {
        guard let snapshot else {
            if let processError {
                detail.processPanel.showStatus("Нет данных о процессах. \(processError)", loading: false)
            } else {
                detail.processPanel.showStatus("Читаем показатели процессов…", loading: true)
            }
            return
        }

        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let metric = metric
        visibleGroups = snapshot.groups.filter { group in
            term.isEmpty || group.name.localizedStandardContains(term)
                || group.processes.contains { ProcessPanelView.matches($0, term) }
        }.sorted { lhs, rhs in
            let a = metric.value(lhs) ?? 0, b = metric.value(rhs) ?? 0
            if a != b { return a > b }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }

        if selectedGroupID == nil || !visibleGroups.contains(where: { $0.id == selectedGroupID }) {
            selectedGroupID = visibleGroups.first?.id
        }

        let scale = metric == .compressed ? snapshot.compressedTotal : visibleGroups.first.flatMap(metric.value) ?? 0
        let header = metric == .compressed
            ? "\(Format.bytes(snapshot.compressedTotal)) до сжатия"
            : "всего \(Format.bytes(snapshot.footprintTotal))"
        sidebar.update(groups: visibleGroups, metric: metric, scale: scale, header: header, selectedID: selectedGroupID)
        window?.subtitle = "\(Format.processes(snapshot.processCount)) · \(Format.plural(snapshot.groups.count, "группа", "группы", "групп"))"
        showSelectedGroup()
    }

    private func showSelectedGroup() {
        guard let snapshot else { return }
        guard let group = visibleGroups.first(where: { $0.id == selectedGroupID }) else {
            detail.processPanel.showStatus("Ничего не найдено по запросу «\(query)»", loading: false)
            return
        }
        let stale = processError.map { "\($0) Показан предыдущий замер." }
        detail.processPanel.show(
            group: group, query: query,
            missingCompressed: snapshot.missingCompressedCount,
            privilegedError: stale ?? privilegedError,
            date: snapshot.date
        )
    }

    private func setMetric(_ metric: Metric) {
        guard metric != self.metric else { return }
        self.metric = metric
        metricItem?.selectedIndex = metric.rawValue
        detail.processPanel.setMetric(metric)
        rebuildGroups()
    }

    private func updateActivity() {
        guard let window else { return }
        monitor.isActive = window.isVisible && window.occlusionState.contains(.visible)
    }

    // MARK: Actions

    @objc func refresh(_ sender: Any?) { monitor.refreshNow() }
    @objc func showCompressed(_ sender: Any?) { setMetric(.compressed) }
    @objc func showFootprint(_ sender: Any?) { setMetric(.footprint) }

    @objc func focusSearch(_ sender: Any?) {
        searchItem?.beginSearchInteraction()
    }

    @objc private func metricChanged(_ sender: NSToolbarItemGroup) {
        setMetric(Metric(rawValue: sender.selectedIndex) ?? .compressed)
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        guard sender.stringValue != query else { return }
        query = sender.stringValue
        rebuildGroups()
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        sidebar.focus()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showCompressed(_:)): menuItem.state = metric == .compressed ? .on : .off
        case #selector(showFootprint(_:)): menuItem.state = metric == .footprint ? .on : .off
        default: break
        }
        return true
    }

    // MARK: Window

    func windowDidChangeOcclusionState(_ notification: Notification) { updateActivity() }
    func windowWillClose(_ notification: Notification) { monitor.isActive = false }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .pressure, .metric, .refresh, .search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .pressure:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = pressureView
            item.label = "Нагрузка"
            item.visibilityPriority = .high
            return item
        case .metric:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                titles: Metric.allCases.map(\.shortTitle),
                selectionMode: .selectOne,
                labels: Metric.allCases.map(\.title),
                target: self, action: #selector(metricChanged(_:))
            )
            group.label = "Показатель"
            group.selectedIndex = metric.rawValue
            group.toolTip = Metric.allCases.map { "\($0.title): \($0.help)" }.joined(separator: "\n\n")
            for (subitem, metric) in zip(group.subitems, Metric.allCases) { subitem.toolTip = metric.help }
            metricItem = group
            return group
        case .refresh:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Обновить")
            item.label = "Обновить"
            item.toolTip = "Обновить системные счётчики и список процессов (⌘R)"
            item.target = self
            item.action = #selector(refresh(_:))
            return item
        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: identifier)
            item.searchField.placeholderString = "Приложение, процесс или PID"
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged(_:))
            item.searchField.delegate = self
            item.preferredWidthForSearchField = 230
            item.label = "Поиск"
            searchItem = item
            return item
        default:
            return nil
        }
    }
}
