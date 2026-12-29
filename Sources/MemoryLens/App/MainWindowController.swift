import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

private extension NSToolbarItem.Identifier {
    static let listToggle = Self("machineSidebar")
    static let pressure = Self("pressure")
    static let refresh = Self("refresh")
    static let search = Self("search")
    static let sections = Self("sections")
    static let control = Self("remoteControl")
}

/// Keep the entire name on NSWindow for the Window menu, accessibility
/// and copy actions. Only the visible heading is fitted to the sidebar.
private final class MachineHeading: NSView {
    private let name = NSTextField.label(size: 13, weight: .semibold)
    private let detail = NSTextField.label(size: 11, weight: .medium, color: .secondaryLabelColor)
    private var summary = ""
    private var compact = ""

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 146, height: 52))
        addSubview(name)
        addSubview(detail)
        name.lineBreakMode = .byTruncatingTail
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    func show(_ title: String, summary: String, compact: String) {
        guard title != name.stringValue || self.summary != summary || self.compact != compact else { return }
        name.show(title)
        self.summary = summary
        self.compact = compact
        toolTip = [title, summary].filter { !$0.isEmpty }.joined(separator: "\n")
        name.toolTip = toolTip
        detail.toolTip = toolTip
        setAccessibilityLabel(title)
        setAccessibilityValue(summary)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let leading: CGFloat = 14
        let width = max(0, bounds.width - leading)
        let font = detail.font ?? NSFont.systemFont(ofSize: 11)
        let fits = (summary as NSString).size(withAttributes: [.font: font]).width + 4 <= width
        detail.show(fits || compact.isEmpty ? summary : compact)
        let y = floor(bounds.midY)
        name.frame = NSRect(x: leading, y: y - 1, width: width, height: 17)
        detail.frame = NSRect(x: leading, y: y - 15, width: width, height: 15)
    }
}

/// Use the system toolbar and responder chain, but resize the glass cards once.
/// Animating the divider lays out every card on every intermediate frame.
private final class MachineSplitViewController: NSSplitViewController {
    override func toggleSidebar(_ sender: Any?) {
        guard let sidebar = splitViewItems.first, sidebar.canCollapse else { return }
        sidebar.isCollapsed.toggle()
    }
}

/// The split view settles after the toolbar action returns. Applying the old
/// width here and then the new one would resize both tables twice per click.
private final class PageHost: NSView {
    weak var page: NSView? { didSet { needsLayout = true } }

    override func layout() {
        super.layout()
        if let page, page.frame != bounds { page.frame = bounds }
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSMenuItemValidation, NSSearchFieldDelegate {
    private let monitor: any MachineMonitor
    /// The machine this window shows, or nil for this Mac.
    let machine: RemoteMachine?
    var onClose: (() -> Void)?
    var onVisibility: (() -> Void)?
    /// Keep a purely local launch independent of the fleet, its identity and the network.
    var fleetCoordinator: (() -> FleetCoordinator?)?
    private let splitController = MachineSplitViewController()
    // Each resource owns its last completed reading. Only the active
    // table receives changes. No CPU rows ever pass through the GPU table.
    private let memoryList = SidebarViewController()
    private let cpuList = SidebarViewController()
    private let gpuList = SidebarViewController()
    private var sidebar: SidebarViewController {
        switch section {
        case .cpu: cpuList
        case .gpu: gpuList
        default: memoryList
        }
    }
    private let detail = DetailViewController()
    private lazy var overview: OverviewViewController = {
        let page = OverviewViewController(monitor: monitor)
        page.onOpen = { [weak self] in self?.show($0, selecting: $1) }
        return page
    }()
    private lazy var disks = DiskViewController(monitor: monitor, machine: machine)
    private lazy var agents = AgentsViewController(monitor: monitor)
    private let content = NSViewController()
    private let pageHost = PageHost()
    private weak var currentPage: NSViewController?
    private let sidebarItem: NSSplitViewItem
    private let sections = NSSegmentedControl(labels: MachineSection.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private var section = MachineSection.overview
    private let statusView = MachineStatusView()
    private let heading = MachineHeading()
    private let listToggle = NSToolbarItem(itemIdentifier: .listToggle)
    lazy var localInbox = LocalControlInbox()
    private var searchItem: NSSearchToolbarItem?

    private var metric: Metric = .physical
    private var historyLoadedAt = Date.distantPast
    private var appliedTerms: MemoryTerms?
    private var readings: (system: SystemMemory?, history: [SwapPoint])?
    private var readingDisplayPending = false
    private let overviewSidebarKey: String
    private let preferences: UserDefaults
    private var showsComputers: Bool
    private var showsPrograms = true
    /// Disks and Agents start full-width. Opening Computers here doesn't
    /// change the user's persisted preference on the overview.
    private var extraSidebars = Set<MachineSection>()
    private var computers: FleetSidebarViewController?
    private var sidebarObservation: NSKeyValueObservation?
    private var adjustingSidebar = false
    private var isPresented = false
    private var query = ""
    private var snapshot: ProcessSnapshot?
    private var processError: String?
    private var privilegedError: String?
    private var selectedGroupID: ProcessGroup.ID?
    private var displayedList: ProgramList? { sidebar.reading }
    private var snapshotSection: MachineSection?
    private var ranking: Task<Void, Never>?
    private var rankingRevision = 0
    private var revealGroup = false
    private var revealPID: Int32?
    /// A group asked for by the CLI, selected once a snapshot can resolve it.
    private var pendingGroupQuery: String?

    /// Shows this Mac, or another machine through its agent.
    init(machine: RemoteMachine? = nil, fleet: Fleet? = nil, preferences: UserDefaults = .standard) {
        self.machine = machine
        self.preferences = preferences
        if let machine, let fleet {
            monitor = RemoteMonitor(machine: machine, fleet: fleet)
        } else {
            monitor = MemoryMonitor()
        }
        let lists = NSViewController()
        lists.view = NSView()
        sidebarItem = NSSplitViewItem(sidebarWithViewController: lists)
        let frameName = machine == nil ? "MemoryLensMain" : "MemoryLensRemote"
        overviewSidebarKey = frameName + ".showsComputers"
        showsComputers = preferences.bool(forKey: overviewSidebarKey)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true
        )
        super.init(window: window)

        sidebarItem.minimumThickness = 290
        sidebarItem.maximumThickness = 420
        sidebarItem.canCollapse = true
        sidebarItem.canCollapseFromWindowResize = false
        sidebarItem.allowsFullHeightLayout = false
        sidebarItem.collapseBehavior = .useConstraints
        sidebarItem.preferredThicknessFraction = 0.25
        sidebarItem.isCollapsed = !showsComputers
        content.view = pageHost
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 640
        // Only the visible page should change its width with the split.
        contentItem.automaticallyAdjustsSafeAreaInsets = false
        splitController.addSplitViewItem(sidebarItem)
        splitController.addSplitViewItem(contentItem)
        splitController.splitView.autosaveName = "MemoryLensSplit"

        window.title = machine?.name ?? "Этот Mac"
        window.titleVisibility = .hidden
        heading.show(window.title, summary: "Ждём замер", compact: "")
        window.contentViewController = splitController
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 980, height: 680)
        window.isRestorable = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1220, height: 820))
        if !window.setFrameUsingName(frameName) { window.center() }
        window.setFrameAutosaveName(frameName)
        sidebarItem.isCollapsed = !showsComputers

        let toolbar = NSToolbar(identifier: "MemoryLensToolbar")
        toolbar.delegate = self
        toolbar.centeredItemIdentifiers = [.sections]
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .leading
        accessory.view = heading
        window.addTitlebarAccessoryViewController(accessory)
        NotificationCenter.default.addObserver(self, selector: #selector(fitHeading(_:)),
                                              name: NSSplitView.didResizeSubviewsNotification, object: splitController.splitView)
        sidebarObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sidebarChanged() }
        }

        sections.selectedSegment = 0
        sections.target = self
        sections.action = #selector(chooseSection(_:))
        sections.setAccessibilityLabel("Раздел")
        for section in MachineSection.allCases { sections.setToolTip("\(section.title) (⌘\(section.rawValue + 1))", forSegment: section.rawValue) }
        detail.loadCard.onNeedHistory = { [weak self] in self?.loadHistory($0) }
        detail.configurePanel = { [weak self, monitor] panel in
            panel.configure(isLocal: monitor.isLocal) { [monitor] in await monitor.inspect($0) }
            panel.remotePermission = self?.machine?.control?.processes
            panel.onTerminate = { [weak self] processes, group, force in
                self?.confirmTermination(processes, groupName: group.name, force: force)
            }
            panel.onNavigateToProcess = { [weak self] pid in self?.navigateToProcess(pid) }
        }
        applyTerms()
        for list in [memoryList, cpuList, gpuList] {
            list.isLocal = monitor.isLocal
            list.remotePermission = machine?.control?.processes
            list.onSelect = { [weak self, weak list] id in
                guard let self, list === sidebar, section.listsPrograms, displayedList?.metric == metric else { return }
                selectedGroupID = id
                pendingGroupQuery = nil
                revealGroup = false
                revealPID = nil
                showSelectedGroup()
            }
            list.onTerminateGroup = { [weak self] group, force in
                self?.confirmTermination(group.processes, groupName: group.name, force: force)
            }
        }
        machine?.onControl = { [weak self] in
            guard let self else { return }
            let permission = self.machine?.control?.processes
            self.detail.setProcessPermission(permission)
            for list in [self.memoryList, self.cpuList, self.gpuList] { list.remotePermission = permission }
        }
        (monitor as? MemoryMonitor)?.onCapacity = { [weak self] in
            guard let self else { return }
            if section == .overview { overview.updateReadings() }
            if section == .disk { disks.updateCapacity(monitor.sample) }
            if section == .overview || section == .disk { updateStatus() }
        }
        monitor.onSystem = { [weak self] sample, history in
            guard let self else { return }
            let first = readings == nil
            readings = (sample, history)
            if sample != nil {
                detail.loadCard.record(monitor.sample, cores: monitor.cores, snapshot: snapshot)
            }
            if first {
                displayReading()
            } else if !readingDisplayPending {
                // A drag can release several samples at once. Keep every chart
                // point and only lay out the last set of labels and bars.
                readingDisplayPending = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    readingDisplayPending = false
                    if monitor.isActive { displayReading() }
                }
            }
        }
        monitor.onWork = { [weak self] in self?.showWork() }
        monitor.onProcesses = { [weak self] result, privilegedError in
            guard let self else { return }
            switch result {
            case let .success(raw):
                snapshot = raw
                snapshotSection = section
                processError = nil
            case let .failure(error):
                processError = error.localizedDescription
            }
            self.privilegedError = privilegedError
            switch section {
            case .overview: showPrograms()
            case .agents: showWork()
            case .disk: updateSubtitle()
            case .memory, .cpu, .gpu: rebuildGroups()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        // Opening a specific resource from Computers can skip the overview.
        if currentPage == nil { presentPage(overview) }
        isPresented = true
        super.showWindow(sender)
        updateActivity()
        if section.listsPrograms && !sidebarItem.isCollapsed { sidebar.focus() }
    }

    // MARK: State

    private func displayReading() {
        guard let readings else { return }
        applyTerms()
        if section.listsPrograms {
            detail.update(system: readings.system, latest: monitor.system, history: readings.history)
            if section == .memory {
                // An agent sends processes only when they changed, in the same packet.
                if !monitor.isLocal, let memory = monitor.system?.physical, let snapshot, memory != snapshot.memory {
                    rebuildGroups()
                }
            } else if readings.system != nil {
                detail.loadCard.displayLatest()
            }
        } else if section == .overview {
            overview.updateReadings()
        } else if section == .disk, readings.system != nil {
            disks.updateCapacity(monitor.sample)
        }
        refreshHistoryIfDue()
        updateStatus()
    }

    private func updateStatus() {
        if let machine, !machine.hasLiveReading {
            return statusView.update(.unavailable(machine.stateText, machine.problem))
        }
        if section == .agents, let problem = monitor.workProblem {
            return statusView.update(.unavailable("Нет данных агентов", problem))
        }
        statusView.update(.reading(section, sample: monitor.sample, memory: monitor.system, terms: monitor.terms,
                                   work: section == .agents ? monitor.work : nil))
    }

    private func cancelRanking() {
        ranking?.cancel()
        ranking = nil
        rankingRevision &+= 1
    }

    private func rebuildGroups() {
        guard section.listsPrograms else { return }
        cancelRanking()
        // Local sampling is demand-driven. A memory or GPU reading lacks
        // some CPU counters, and CPU readings contain no GPU rates.
        let compatible = switch section {
        case .memory: true
        case .cpu: snapshotSection == .cpu || !monitor.isLocal || (snapshotSection == .overview && revealGroup)
        case .gpu: snapshotSection == .gpu || (!monitor.isLocal && snapshot?.groups.contains { $0.gpu != nil } == true)
        default: false
        }
        guard let snapshot = compatible ? snapshot : displayedList?.snapshot else {
            if let processError {
                sidebar.waiting("Нет данных о процессах")
                detail.processPanel.showStatus("Нет данных о процессах. \(processError)", loading: false)
            } else {
                sidebar.waiting(metric.isMemory ? "Ждём первый замер…" : "Ждём первый замер " + section.title + "…")
                let label = metric == .gpu ? "Измеряем загрузку GPU по программам…" : "Читаем показатели процессов…"
                detail.processPanel.showStatus(label, loading: true)
            }
            return
        }

        sidebar.waiting(nil)
        let revision = rankingRevision
        let memory = metric.isMemory || snapshot.memory == nil ? monitor.system?.physical : nil
        let load = monitor.coresUsed
        ranking = Task { [weak self, metric, query, selectedGroupID, pendingGroupQuery] in
            guard let list = await ProgramList.prepare(
                snapshot, memory: memory, load: load, metric: metric, query: query,
                keeping: selectedGroupID, request: pendingGroupQuery
            ), !Task.isCancelled, let self else { return }
            StillGate.shared.perform(key: "rank \(ObjectIdentifier(self))") { [weak self] in
                // A new sample, search or section can supersede an answer while scrolling.
                guard let self, revision == self.rankingRevision else { return }
                self.ranking = nil
                self.display(list)
            }
        }
    }

    private func display(_ list: ProgramList) {
        if section == .memory, snapshot?.date == list.snapshot.date { snapshot = list.snapshot }
        if pendingGroupQuery != nil {
            pendingGroupQuery = nil
            if let id = list.requestedID {
                selectedGroupID = id
                #if DEBUG
                let name = list.byID[id]?.name ?? id
                FileHandle.standardError.write(Data("selected group \(name) metric=\(metric.id) search=\(query)\n".utf8))
                #endif
            }
        }
        let target = selectedGroupID
        if selectedGroupID.flatMap({ list.byID[$0] }) == nil {
            selectedGroupID = (list.groups.first { !$0.processes.isEmpty } ?? list.groups.first)?.id
        }
        let reveal = revealGroup && selectedGroupID == target
        sidebar.update(list, selectedID: selectedGroupID, reveal: reveal)
        updateSubtitle()
        showSelectedGroup()
        if reveal, let target, let members = list.byID[target]?.processes,
           let pid = revealPID ?? (members.count == 1 ? members.first?.id : nil) {
            detail.processPanel.revealProcess(pid)
        }
        revealGroup = false
        revealPID = nil
    }

    /// The system behind an agent is known only after it answers.
    private func applyTerms() {
        if appliedTerms != monitor.terms {
            appliedTerms = monitor.terms
            detail.setTerms(monitor.terms)
        }
        if let machine {
            if window?.title != machine.name { window?.title = machine.name }
            updateSubtitle()
        }
    }

    private func updateSubtitle() {
        var parts: [String] = []
        if let machine {
            if !machine.isOnline { parts.append(machine.stateText) }
            if let system = machine.info?.systemVersion { parts.append(system) }
        }
        if let snapshot, section.listsPrograms || machine == nil {
            parts.append(Format.processes(snapshot.processCount))
            parts.append(Format.plural(snapshot.processGroupCount, "группа", "группы", "групп"))
        }
        if let cpu = machine?.cpuUse { parts.append("CPU \(Format.percent((cpu * 100).rounded() / 100))") }
        if let gpu = machine?.gpuUse { parts.append("GPU \(Format.percent(gpu))") }
        let subtitle = parts.isEmpty ? section.title : parts.joined(separator: " · ")
        let compact: String
        if let snapshot, section.listsPrograms || machine == nil {
            compact = Format.processes(snapshot.processCount) + " · " + Format.plural(snapshot.processGroupCount, "группа", "группы", "групп")
        } else if let machine, !machine.isOnline {
            compact = machine.stateText
        } else {
            compact = machine?.info?.systemVersion ?? ""
        }
        heading.show(window?.title ?? "", summary: subtitle, compact: compact)
    }

    private func showSelectedGroup() {
        guard let list = displayedList else { return }
        guard let id = selectedGroupID, let group = list.byID[id] else {
            detail.processPanel.showStatus(emptyText, loading: false)
            return
        }
        let stale = processError.map { "\($0) Показан предыдущий замер." }
        detail.processPanel.show(
            group: group, snapshot: list.snapshot, query: list.query, peak: monitor.peak(for: group.id) ?? group.physical,
            privilegedError: stale ?? privilegedError
        )
    }

    private var emptyText: String {
        if !query.isEmpty { return "Ничего не найдено по запросу «\(query)»" }
        guard metric == .gpu else { return "Сейчас никто не нагружает процессор" }
        return monitor.terms.isLinux ? "Linux не сообщает нагрузку GPU по программам" : "Сейчас никто не использует GPU"
    }

    // MARK: Sections

    /// Keep the glass hierarchy in the window, but freeze inactive pages.
    /// Detaching and reattaching it makes AppKit rebuild the glass and cells.
    private func presentPage(_ next: NSViewController) {
        guard currentPage !== next else { return }
        currentPage?.view.isHidden = true
        if next.parent == nil {
            content.addChild(next)
            next.view.autoresizingMask = []
            next.view.frame = pageHost.bounds
            pageHost.addSubview(next.view)
        }
        pageHost.page = next.view
        next.view.isHidden = false
        currentPage = next
    }

    /// `group` is the program to begin with.
    func show(_ section: MachineSection, selecting group: ProcessGroup.ID? = nil) {
        guard section != self.section else { return }
        let previous = self.section
        cancelRanking()
        revealGroup = group != nil
        revealPID = nil
        if group != nil {
            query = ""
            pendingGroupQuery = nil
            searchItem?.searchField.stringValue = ""
            showsPrograms = true
        }
        self.section = section
        sections.selectedSegment = section.rawValue
        let previousReading = section.listsPrograms ? displayedList : nil
        let reusable = group == nil && pendingGroupQuery == nil && previousReading?.query == query
        monitor.select(section, lastReading: reusable ? previousReading?.snapshot.date : nil)
        updateSidebar()
        switch section {
        case .overview: presentPage(overview)
        case .disk: presentPage(disks)
        case .agents: presentPage(agents)
        case .memory, .cpu, .gpu:
            // Choose the correct cards before the first layout of the detail page.
            detail.show(section)
            presentPage(detail)
        }
        searchItem?.searchField.isEnabled = section.listsPrograms || section == .overview
        updateStatus()
        if isPresented, window?.isVisible == true, let backdrop = currentPage?.view as? AmbientBackgroundView {
            let rows = section.listsPrograms && !sidebarItem.isCollapsed ? sidebar.entryLayer : nil
            backdrop.enter(fromTrailing: section.rawValue > previous.rawValue, programRows: rows)
        }
        if section == .overview {
            overview.updateReadings()
            return showPrograms()
        }
        if section == .disk {
            updateSubtitle()
            return disks.activate()
        }
        if section == .agents {
            agents.activate()
            return showWork()
        }
        if let readings { detail.update(system: readings.system, latest: monitor.system, history: readings.history) }
        if let metric = section.metric { self.metric = metric }
        selectedGroupID = group ?? sidebar.displayedSelectionID
        // A complete previous reading is already on both sides. The next
        // sample will replace it once, without an intermediate sort.
        if !reusable { rebuildGroups() }
        updateSubtitle()
        if !sidebarItem.isCollapsed, searchItem?.searchField.currentEditor() == nil { sidebar.focus() }
    }

    // MARK: Sidebars

    @objc private func fitHeading(_ notification: Notification) {
        guard let window else { return }
        let limit = sidebarItem.isCollapsed ? window.frame.width : sidebarItem.viewController.view.frame.width
        // Reserve room to the left of the centered picker for the toggle,
        // its system margins and the gap between the two controls.
        let pickerWidth = sections.frame.width > 0 ? sections.frame.width : sections.fittingSize.width
        let end = min(limit - 14, (window.frame.width - pickerWidth) / 2 - 58)
        let origin = heading.window == nil ? 108 : heading.convert(heading.bounds, to: nil).minX
        let width = min(390, max(100, floor(end - origin)))
        if heading.frame.width != width { heading.setFrameSize(NSSize(width: width, height: 52)) }
    }

    private func describeToggle() {
        listToggle.toolTip = sidebarItem.isCollapsed ? "Показать боковую панель" : "Скрыть боковую панель"
    }

    private func updateSidebar() {
        adjustingSidebar = true
        if section.listsPrograms, sidebar.parent == nil {
            let container = sidebarItem.viewController
            container.addChild(sidebar)
            container.view.pinned(sidebar.view)
        }
        if memoryList.isViewLoaded { memoryList.view.isHidden = section != .memory }
        if cpuList.isViewLoaded { cpuList.view.isHidden = section != .cpu }
        if gpuList.isViewLoaded { gpuList.view.isHidden = section != .gpu }
        computers?.view.isHidden = section.listsPrograms
        let expanded = switch section {
        case .overview: showsComputers
        case .memory, .cpu, .gpu: showsPrograms
        case .disk, .agents: extraSidebars.contains(section)
        }
        if sidebarItem.isCollapsed == expanded { sidebarItem.isCollapsed = !expanded }
        adjustingSidebar = false
        describeToggle()
        updateComputerList()
    }

    /// The toolbar, the menu and divider drags share the same state.
    private func sidebarChanged() {
        guard !adjustingSidebar else { return }
        let expanded = !sidebarItem.isCollapsed
        if section == .overview {
            showsComputers = expanded
            preferences.set(expanded, forKey: overviewSidebarKey)
        } else if section.listsPrograms {
            showsPrograms = expanded
        } else if expanded {
            extraSidebars.insert(section)
        } else {
            extraSidebars.remove(section)
        }
        describeToggle()
        updateComputerList()
    }

    private func updateComputerList() {
        guard monitor.isActive, !section.listsPrograms, !sidebarItem.isCollapsed else {
            computers?.stop()
            return
        }
        if computers == nil {
            let list = FleetSidebarViewController(preferences: preferences, focusKey: overviewSidebarKey + ".focus")
            let container = sidebarItem.viewController
            container.addChild(list)
            container.view.pinned(list.view)
            computers = list
        }
        computers?.start(fleetCoordinator?())
    }

    @objc func toggleList(_ sender: Any?) {
        splitController.toggleSidebar(sender)
    }

    private func showPrograms() {
        guard section == .overview else { return }
        overview.updatePrograms(snapshot, status: processError.map { "Нет данных о процессах. \($0)" } ?? "Читаем показатели процессов…")
        updateSubtitle()
    }

    private func showWork() {
        guard section == .agents else { return }
        updateStatus()
        agents.update(monitor.work, snapshot: snapshot, memory: monitor.system?.physical)
        updateSubtitle()
    }

    #if DEBUG
    func openFolder(_ path: String) { disks.openFolder(path) }
    func openAccess() { disks.openAccess() }

    /// The views that ask for more width than the window should ever need.
    func widest() -> String {
        var found: [(CGFloat, String)] = []
        func visit(_ view: NSView, _ path: String) {
            let name = path + "/" + String(describing: type(of: view)), width = view.fittingSize.width
            let own = view.intrinsicContentSize.width
            if own > 900 { found.append((own, name + " " + ((view as? NSTextField)?.stringValue.prefix(40) ?? ""))) }
            if width > 1400, view.subviews.allSatisfy({ $0.fittingSize.width <= 1400 }) { found.append((width, name)) }
            view.subviews.forEach { visit($0, name) }
        }
        if let view = window?.contentView { visit(view, "") }
        return found.sorted { $0.0 > $1.0 }.prefix(6).map { "\($0.0) \($0.1.suffix(150))" }.joined(separator: "\n")
    }
    #endif

    @objc private func chooseSection(_ sender: NSSegmentedControl) { MachineSection(rawValue: sender.selectedSegment).map { show($0) } }
    @objc func showSection(_ sender: NSMenuItem) { MachineSection(rawValue: sender.tag).map { show($0) } }

    private func loadHistory(_ period: LoadCardView.Period) {
        historyLoadedAt = .now
        detail.loadCard.problem = monitor.historyProblem
        Task {
            let history = period == .live ? await monitor.recentHistory() : await monitor.history(isLong: period == .month)
            detail.loadCard.update(history, for: period)
        }
    }

    /// The record gains one point a minute.
    private func refreshHistoryIfDue() {
        guard section == .cpu || section == .gpu, let period = detail.loadCard.recordedPeriod,
              Date.now.timeIntervalSince(historyLoadedAt) > 60 else { return }
        loadHistory(period)
    }

    private func navigateToProcess(_ pid: Int32) {
        guard let groupID = displayedList?.snapshot.groupID(containing: pid) else { return }
        if groupID == selectedGroupID, detail.processPanel.revealProcess(pid) { return }
        selectedGroupID = groupID
        query = ""
        searchItem?.searchField.stringValue = ""
        revealGroup = true
        revealPID = pid
        rebuildGroups()
    }

    /// Applies a request from the CLI (`memory-lens open …`) or from launch arguments.
    func apply(_ request: AppCommand.Request) {
        if let metric = request.metric, metric.isMemory {
            show(.memory)
            detail.processPanel.sort(by: metric == .compressed ? monitor.terms.secondary.sortKey : .physical)
        }
        if !section.listsPrograms, request.search ?? request.group != nil { show(.memory) }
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
        if let machine, let window {
            RemoteTermination.confirm(processes, group: groupName, on: machine, over: window, force: force)
            return
        }
        guard monitor.isLocal, let window, !processes.isEmpty else { return }
        let targets = processes.filter { ProcessTerminator.protectionReason($0.id) == nil }
        guard !targets.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "Этот процесс нельзя завершить"
            alert.informativeText = "Ядро, launchd и сам Tyto защищены."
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
            : "Приложения получат команду «Завершить» и смогут сохранить данные, остальные процессы — сигнал SIGTERM. Если процесс не завершится за 5 секунд, Tyto предложит завершить его принудительно."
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
        guard isPresented, let window else { return }
        let wasActive = monitor.isActive
        monitor.isActive = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        #if DEBUG
        if ProcessInfo.processInfo.environment["MEMORY_LENS_ALWAYS_ACTIVE"] != nil { monitor.isActive = true }
        #endif
        updateComputerList()
        if !wasActive, monitor.isActive, section == .disk { disks.activate() }
        if wasActive != monitor.isActive { onVisibility?() }
    }

    // MARK: Actions

    @objc func refresh(_ sender: Any?) {
        if section == .overview, !sidebarItem.isCollapsed, let fleet = fleetCoordinator?()?.fleet {
            fleet.refresh()
            if monitor.isLocal { monitor.refreshNow() }
        } else {
            monitor.refreshNow()
        }
        if section == .disk { disks.rescan() }
    }
    @objc func goUp(_ sender: Any?) { if section == .disk { disks.goUp(sender) } }

    func reviewLocalSnapshots() {
        guard machine == nil, window?.attachedSheet == nil else { return }
        showWindow(nil)
        show(.disk)
        disks.reviewSnapshots(requestedByPeer: true)
    }

    @objc func focusSearch(_ sender: Any?) {
        searchItem?.beginSearchInteraction()
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        guard sender.stringValue != query else { return }
        query = sender.stringValue
        // There is no list to search in the overview.
        if section == .overview, !MemoryQuery.normalized(query).isEmpty { return show(.memory) }
        rebuildGroups()
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        if section.listsPrograms && !sidebarItem.isCollapsed { sidebar.focus() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showSection(_:)):
            menuItem.state = menuItem.tag == section.rawValue ? .on : .off
            if let section = MachineSection(rawValue: menuItem.tag) { menuItem.title = section.title }
        case #selector(goUp(_:)): return section == .disk
        case #selector(toggleList(_:)):
            menuItem.title = sidebarItem.isCollapsed ? "Показать боковую панель" : "Скрыть боковую панель"
            return true
        case #selector(terminateSelection(_:)), #selector(forceTerminateSelection(_:)):
            return (monitor.isLocal || machine?.control?.processes.granted == true) && section.listsPrograms
                && detail.processPanel.terminationTargets != nil
        default: break
        }
        return true
    }

    // MARK: Window

    func windowDidChangeOcclusionState(_ notification: Notification) { updateActivity() }
    func windowWillClose(_ notification: Notification) {
        isPresented = false
        cancelRanking()
        monitor.isActive = false
        computers?.stop()
        onClose?()
    }

    // MARK: Toolbar

    @objc private func showControl(_ sender: Any?) {
        guard let machine, let window else { return }
        RemoteControlView.show(machine, over: window)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // The toolbar belongs to the window. Tracking the split divider
        // here moved the control under the pointer when the sidebar closed.
        var items: [NSToolbarItem.Identifier] = [.flexibleSpace, .listToggle, .sections, .flexibleSpace, .pressure, .refresh]
        items.append(.control)
        return items + [.search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .listToggle:
            // A collapsed sidebar is no longer in the responder chain.
            // Route the toolbar action directly to this window.
            listToggle.label = "Боковая панель"
            listToggle.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: listToggle.label)
            listToggle.target = self
            listToggle.action = #selector(toggleList(_:))
            listToggle.autovalidates = false
            listToggle.visibilityPriority = .user
            describeToggle()
            return listToggle
        case .pressure:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = statusView
            item.label = "Состояние"
            item.visibilityPriority = .high
            return item
        case .sections:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = sections
            item.label = "Раздел"
            item.visibilityPriority = .user
            return item
        case .refresh:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Обновить")
            item.label = "Обновить"
            item.toolTip = "Обновить системные счётчики и список процессов (⌘R)"
            item.target = self
            item.action = #selector(refresh(_:))
            return item
        case .control:
            let item = NSToolbarItem(itemIdentifier: identifier)
            if machine == nil {
                localInbox.attach(to: item)
                return item
            }
            item.label = "Права управления"
            item.toolTip = "Завершение процессов и удаление файлов на этом компьютере"
            item.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(showControl(_:))
            return item
        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: identifier)
            item.searchField.placeholderString = "Программа или PID"
            item.searchField.stringValue = query
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged(_:))
            item.searchField.delegate = self
            item.preferredWidthForSearchField = 200
            item.label = "Поиск"
            searchItem = item
            return item
        default:
            return nil
        }
    }
}
