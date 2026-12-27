import AppKit
import MemoryLensCore
import MemoryLensFleet

private extension NSToolbarItem.Identifier {
    static let pressure = Self("pressure")
    static let refresh = Self("refresh")
    static let search = Self("search")
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSMenuItemValidation, NSSearchFieldDelegate {
    private let monitor: any MachineMonitor
    /// The machine this window shows, or nil for this Mac.
    let machine: RemoteMachine?
    var onClose: (() -> Void)?
    var onVisibility: ((Bool) -> Void)?
    private let splitController = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private let detail = DetailViewController()
    private let pressureView = PressureView()
    private var searchItem: NSSearchToolbarItem?

    private var metric: Metric = .footprint
    private var query = ""
    private var snapshot: ProcessSnapshot?
    private var footprintPeaks: [ProcessGroup.ID: UInt64] = [:]
    private var processError: String?
    private var privilegedError: String?
    private var selectedGroupID: ProcessGroup.ID?
    private var visibleGroups: [ProcessGroup] = []
    /// A group asked for by the CLI, selected once a snapshot can resolve it.
    private var pendingGroupQuery: String?

    /// Shows this Mac, or another machine through its agent.
    init(machine: RemoteMachine? = nil, fleet: Fleet? = nil) {
        self.machine = machine
        if let machine, let fleet {
            monitor = RemoteMonitor(machine: machine, fleet: fleet)
        } else {
            monitor = MemoryMonitor()
        }
        let frameName = machine == nil ? "MemoryLensMain" : "MemoryLensRemote"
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

        window.title = machine?.name ?? "Память Mac"
        window.subtitle = "Состояние RAM и вклад приложений"
        window.contentViewController = splitController
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 980, height: 680)
        window.isRestorable = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1220, height: 820))
        if !window.setFrameUsingName(frameName) { window.center() }
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MemoryLensSplit") == nil {
            splitController.splitView.layoutSubtreeIfNeeded()
            splitController.splitView.setPosition(310, ofDividerAt: 0)
        }
        window.setFrameAutosaveName(frameName)

        let toolbar = NSToolbar(identifier: "MemoryLensToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        sidebar.isLocal = monitor.isLocal
        detail.processPanel.configure(isLocal: monitor.isLocal) { [monitor] in await monitor.inspect($0) }
        applyTerms()
        sidebar.onSelect = { [weak self] id in
            self?.selectedGroupID = id
            self?.showSelectedGroup()
        }
        detail.processPanel.onTerminate = { [weak self] processes, group, force in
            self?.confirmTermination(processes, groupName: group.name, force: force)
        }
        detail.processPanel.onNavigateToProcess = { [weak self] pid in self?.navigateToProcess(pid) }
        sidebar.onTerminateGroup = { [weak self] group, force in
            self?.confirmTermination(group.processes, groupName: group.name, force: force)
        }
        monitor.onSystem = { [weak self] sample, history in
            guard let self else { return }
            applyTerms()
            detail.update(system: sample, latest: monitor.system, history: history)
            pressureView.update(monitor.system?.pressure)
        }
        monitor.onProcesses = { [weak self] result, privilegedError in
            guard let self else { return }
            switch result {
            case let .success(snapshot):
                self.snapshot = snapshot
                for group in snapshot.groups {
                    if let footprint = group.footprint {
                        footprintPeaks[group.id] = max(footprintPeaks[group.id] ?? 0, footprint)
                    }
                }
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

        visibleGroups = MemoryQuery.groups(in: snapshot, metric: metric, search: query)

        if let pending = pendingGroupQuery {
            pendingGroupQuery = nil
            switch MemoryQuery.lookup(pending, in: visibleGroups) {
            case let .found(group):
                selectedGroupID = group.id
                #if DEBUG
                FileHandle.standardError.write(Data("selected group \(group.name) metric=\(metric.id) search=\(query)\n".utf8))
                #endif
            case let .ambiguous(groups): selectedGroupID = groups.first?.id
            case .notFound: break
            }
        }

        if selectedGroupID == nil || !visibleGroups.contains(where: { $0.id == selectedGroupID }) {
            selectedGroupID = visibleGroups.first?.id
        }

        let scale = MemoryQuery.scale(snapshot: snapshot, ranked: visibleGroups, metric: metric)
        let header = metric == .compressed
            ? "\(Format.bytes(snapshot.compressedTotal)) \(monitor.terms.isLinux ? "в swap" : "сжатых страниц")"
            : "всего \(Format.bytes(snapshot.footprintTotal))"
        sidebar.update(
            groups: visibleGroups, metric: metric, scale: scale, header: header,
            metricTotal: metric == .compressed ? snapshot.compressedTotal : snapshot.footprintTotal,
            isSearching: !MemoryQuery.normalized(query).isEmpty,
            selectedID: selectedGroupID
        )
        updateSubtitle()
        showSelectedGroup()
    }

    /// The system behind an agent is known only after it answers.
    private func applyTerms() {
        detail.setTerms(monitor.terms)
        pressureView.terms = monitor.terms
        if let machine {
            window?.title = machine.name
            updateSubtitle()
        }
    }

    private func updateSubtitle() {
        var parts: [String] = []
        if let machine {
            if !machine.isOnline { parts.append(machine.stateText) }
            if let system = machine.info?.systemVersion { parts.append(system) }
        }
        if let snapshot {
            parts.append(Format.processes(snapshot.processCount))
            parts.append(Format.plural(snapshot.groups.count, "группа", "группы", "групп"))
        }
        if let cpu = machine?.cpuUse { parts.append("CPU \(Format.percent((cpu * 100).rounded() / 100))") }
        if let gpu = machine?.gpuUse { parts.append("GPU \(Format.percent(gpu))") }
        window?.subtitle = parts.joined(separator: " · ")
    }

    private func showSelectedGroup() {
        guard let snapshot else { return }
        guard let group = visibleGroups.first(where: { $0.id == selectedGroupID }) else {
            detail.processPanel.showStatus("Ничего не найдено по запросу «\(query)»", loading: false)
            return
        }
        let stale = processError.map { "\($0) Показан предыдущий замер." }
        detail.processPanel.show(
            group: group, snapshot: snapshot, query: query, footprintPeak: footprintPeaks[group.id],
            privilegedError: stale ?? privilegedError
        )
    }

    private func setMetric(_ metric: Metric) {
        guard metric != self.metric else { return }
        self.metric = metric
        detail.processPanel.setMetric(metric)
        rebuildGroups()
    }

    private func navigateToProcess(_ pid: Int32) {
        guard let groupID = snapshot?.groupID(containing: pid) else { return }
        if groupID == selectedGroupID, detail.processPanel.revealProcess(pid) { return }
        selectedGroupID = groupID
        query = ""
        searchItem?.searchField.stringValue = ""
        rebuildGroups()
        detail.processPanel.revealProcess(pid)
    }

    /// Applies a request from the CLI (`memory-lens open …`) or from launch arguments.
    func apply(_ request: AppCommand.Request) {
        if let metric = request.metric { setMetric(metric) }
        if let search = request.search {
            query = search
        } else if request.group != nil {
            query = ""  // a requested group must not be hidden by an old search
        }
        searchItem?.searchField.stringValue = query
        if let group = request.group { pendingGroupQuery = group }
        if request.refresh { monitor.refreshNow() }
        rebuildGroups()
    }

    // MARK: Termination

    private func confirmTermination(_ processes: [ProcessMemory], groupName: String, force: Bool) {
        guard monitor.isLocal, let window, !processes.isEmpty else { return }
        let targets = processes.filter { ProcessTerminator.protectionReason($0.id) == nil }
        guard !targets.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "Этот процесс нельзя завершить"
            alert.informativeText = "Ядро, launchd и сам Memory Lens защищены."
            alert.beginSheetModal(for: window)
            return
        }

        let subject = targets.count == 1
            ? "«\(targets[0].name)» (PID \(targets[0].id))"
            : "\(Format.processes(targets.count)) группы «\(groupName)»"
        let alert = NSAlert()
        alert.alertStyle = force ? .critical : .warning
        alert.messageText = force ? "Принудительно завершить \(subject)?" : "Завершить \(subject)?"
        var details = force
            ? "Процессы будут остановлены сразу (SIGKILL). Несохранённые данные будут потеряны."
            : "Приложения получат команду «Завершить» и смогут сохранить данные, остальные процессы — сигнал SIGTERM. Если процесс не завершится за 5 секунд, Memory Lens предложит завершить его принудительно."
        if targets.count > 1 {
            let names = targets.prefix(8).map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
            details += "\n\n\(names)\(targets.count > 8 ? " и ещё \(targets.count - 8)" : "")"
        }
        alert.informativeText = details
        let confirm = alert.addButton(withTitle: force ? "Завершить принудительно" : "Завершить")
        confirm.hasDestructiveAction = force
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated { self?.terminate(targets.map(\.id), force: force) }
        }
    }

    private func terminate(_ pids: [Int32], force: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let results = ProcessTerminator.terminate(pids, force: force, escalateAfter: nil, wait: 5)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishTermination(results, force: force) }
            }
        }
    }

    private func finishTermination(_ results: [ProcessTerminator.Result], force: Bool) {
        monitor.refreshNow()
        guard let window else { return }
        let running = results.filter { $0.outcome == .running }.map(\.pid)
        let failures = results.compactMap { result -> String? in
            guard case let .failed(reason) = result.outcome else { return nil }
            return "PID \(result.pid): \(reason)"
        }

        if !running.isEmpty, !force {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = running.count == 1
                ? "Процесс \(running[0]) не завершился за 5 секунд"
                : "\(Format.processes(running.count)) не завершились за 5 секунд"
            alert.informativeText = "Завершить принудительно? Несохранённые данные будут потеряны."
            alert.addButton(withTitle: "Завершить принудительно").hasDestructiveAction = true
            alert.addButton(withTitle: "Отменить")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                MainActor.assumeIsolated { self?.terminate(running, force: true) }
            }
        } else if !failures.isEmpty || !running.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Не все процессы удалось завершить"
            let stillRunning = running.map { "PID \($0): всё ещё работает" }
            alert.informativeText = (failures + stillRunning).prefix(10).joined(separator: "\n")
            alert.beginSheetModal(for: window)
        }
    }

    @objc func terminateSelection(_ sender: Any?) { terminateTargets(force: false) }
    @objc func forceTerminateSelection(_ sender: Any?) { terminateTargets(force: true) }

    private func terminateTargets(force: Bool) {
        guard let targets = detail.processPanel.terminationTargets else { return }
        confirmTermination(targets.processes, groupName: targets.group.name, force: force)
    }

    private func updateActivity() {
        guard let window else { return }
        monitor.isActive = window.isVisible && window.occlusionState.contains(.visible)
        defer { onVisibility?(monitor.isActive) }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MEMORY_LENS_ALWAYS_ACTIVE"] != nil { monitor.isActive = true }
        #endif
    }

    // MARK: Actions

    @objc func refresh(_ sender: Any?) { monitor.refreshNow() }
    @objc func showCompressed(_ sender: Any?) { setMetric(.compressed) }
    @objc func showFootprint(_ sender: Any?) { setMetric(.footprint) }

    @objc func focusSearch(_ sender: Any?) {
        searchItem?.beginSearchInteraction()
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
        case #selector(terminateSelection(_:)), #selector(forceTerminateSelection(_:)):
            return monitor.isLocal && detail.processPanel.terminationTargets != nil
        default: break
        }
        return true
    }

    // MARK: Window

    func windowDidChangeOcclusionState(_ notification: Notification) { updateActivity() }
    func windowWillClose(_ notification: Notification) {
        monitor.isActive = false
        onClose?()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .pressure, .refresh, .search]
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
            item.searchField.stringValue = query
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
