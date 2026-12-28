import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet
import Observation

private extension NSToolbarItem.Identifier {
    static let add = Self("add")
    static let devices = Self("devices")
    static let refreshAll = Self("refreshAll")
}

/// "Компьютеры": the totals and a row for each machine. A click opens the machine.
@MainActor
final class FleetWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSMenuItemValidation {
    private unowned let coordinator: FleetCoordinator
    private var fleet: Fleet { coordinator.fleet }
    private let totals = FleetTotalsView()
    private let focusControl = GlassSegmentedControl(labels: OverviewFocus.allCases.map(\.title))
    private var focus = (UserDefaults.standard.object(forKey: OverviewFocus.key) as? Int).flatMap(OverviewFocus.init) ?? .all
    private let tableView = MachineTableView()
    /// Everything that makes no sense without machines.
    private var whenFilled: [NSView] = []
    private let empty = NSStackView()
    private var rows: [MachineID] = []
    private var isUpdateScheduled = false
    /// Never shown. Reading a machine through it registers interest in the machine.
    private let probe = MachineCellView()

    init(coordinator: FleetCoordinator) {
        self.coordinator = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Компьютеры"
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 840, height: 400)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = makeContent()
        if !window.setFrameUsingName("MemoryLensFleet") { window.center() }
        window.setFrameAutosaveName("MemoryLensFleet")
        let toolbar = NSToolbar(identifier: "MemoryLensFleetToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        track()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func makeContent() -> NSView {
        tableView.addTableColumn(NSTableColumn(identifier: MachineCellView.identifier))
        tableView.headerView = nil
        // The cells keep their own margins, the same as in the summary above.
        tableView.style = .plain
        tableView.intercellSpacing = .zero
        tableView.rowHeight = MachineCellView.height(for: focus)
        tableView.backgroundColor = .clear
        tableView.onOpen = { [weak self] row in
            if let self, let machine = machine(at: row) { coordinator.open(machine, section: focus.section) }
        }
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(openClicked(_:))
        tableView.setAccessibilityLabel("Компьютеры")
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        let text = NSTextField(wrappingLabelWithString: """
        Компьютеры с агентом из вашей сети Tailscale или Headscale появятся здесь сами. Для остальных вставьте \
        ссылку, которую печатает memory-lens-agent. \
        Чтобы видеть этот Mac с iPhone и iPad, добавьте и его.
        """)
        text.alignment = .center
        text.textColor = .secondaryLabelColor
        text.widthAnchor.constraint(equalToConstant: 420).isActive = true
        let addButton = NSButton(title: "Вставить ссылку…", target: self, action: #selector(addMachine(_:)))
        let ownButton = NSButton(title: "Добавить этот Mac", target: self, action: #selector(addThisMac(_:)))
        let buttons = NSStackView(views: [ownButton, addButton])
        [text, buttons].forEach(empty.addArrangedSubview)
        empty.orientation = .vertical
        empty.spacing = 14

        let focusLabel = NSTextField.label("Подробно:", size: 13, color: .secondaryLabelColor)
        focusControl.selected = focus.place
        focusControl.setAccessibilityLabel("Что показать подробно")
        focusControl.onChange = { [weak self] in self?.setFocus(OverviewFocus.allCases[$0]) }
        totals.focus = focus
        fleet.overviewShowsLoad = focus.showsLoad

        // The summary is part of the window header. Only computers are inside the list.
        let listLabel = NSTextField.label("По компьютерам", size: 13, weight: .semibold, color: .secondaryLabelColor)
        let listGlass = GlassCard(content: scroll, padding: NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0))
        whenFilled = [focusLabel, focusControl, totals, listLabel]
        let backdrop = AmbientBackgroundView()
        for view in [focusLabel, focusControl, totals, listLabel, listGlass, empty] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(view)
        }
        let safe = backdrop.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            focusControl.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            focusLabel.leadingAnchor.constraint(equalTo: totals.leadingAnchor, constant: 20),
            focusLabel.centerYAnchor.constraint(equalTo: focusControl.centerYAnchor),
            focusControl.leadingAnchor.constraint(equalTo: focusLabel.trailingAnchor, constant: 10),
            totals.topAnchor.constraint(equalTo: focusControl.bottomAnchor, constant: 8),
            totals.heightAnchor.constraint(equalToConstant: FleetTotalsView.height),
            totals.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            totals.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            listLabel.topAnchor.constraint(equalTo: totals.bottomAnchor, constant: 3),
            listLabel.leadingAnchor.constraint(equalTo: focusLabel.leadingAnchor),
            listGlass.topAnchor.constraint(equalTo: listLabel.bottomAnchor, constant: 8),
            listGlass.leadingAnchor.constraint(equalTo: totals.leadingAnchor),
            listGlass.trailingAnchor.constraint(equalTo: totals.trailingAnchor),
            listGlass.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
            empty.centerXAnchor.constraint(equalTo: listGlass.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: listGlass.centerYAnchor),
        ])
        return backdrop
    }
}

// MARK: - Updates

extension FleetWindowController {
    /// Redraws when anything read during the last redraw changes. Several machines report within
    /// a moment, so changes are gathered into one pass.
    private func track() {
        withObservationTracking { update() } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleUpdate() }
        }
    }

    private func scheduleUpdate() {
        guard !isUpdateScheduled else { return }
        isUpdateScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            isUpdateScheduled = false
            track()
        }
    }

    private func update() {
        let machines = fleet.machines
        totals.update(fleet)
        empty.isHidden = !machines.isEmpty
        whenFilled.forEach { $0.isHidden = machines.isEmpty }
        window?.subtitle = fleet.storageError ?? Format.plural(machines.count, "компьютер", "компьютера", "компьютеров")
        rows = machines.map(\.id)
        // Any row can show any machine, so a new or renamed one does not rebuild the list.
        var shown = IndexSet()
        tableView.refreshRows { row in
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MachineCellView else { return }
            shown.insert(row)
            cell.focus = focus
            cell.configure(machines[row], isHome: machines[row].id == fleet.home)
        }
        // Reads the others too, so that a change in any of them is noticed.
        for (row, machine) in machines.enumerated() where !shown.contains(row) {
            let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MachineCellView
            let view = cell ?? probe
            view.focus = focus
            view.configure(machine, isHome: machine.id == fleet.home)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: MachineCellView.identifier, owner: nil) as? MachineCellView ?? MachineCellView()
        cell.focus = focus
        if let machine = machine(at: row) { cell.configure(machine, isHome: machine.id == fleet.home) }
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { MachineCellView.height(for: focus) }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MachineRowView() }

    private func machine(at row: Int) -> RemoteMachine? { rows.indices.contains(row) ? fleet.machine(rows[row]) : nil }

    // MARK: Focus

    /// ⌘1–⌘5 as in the window of a machine.
    @objc func showSection(_ sender: NSMenuItem) { MachineSection(rawValue: sender.tag).flatMap(OverviewFocus.init).map(setFocus) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showSection(_:)):
            guard let section = MachineSection(rawValue: menuItem.tag) else { return false }
            let focus = OverviewFocus(section)
            menuItem.state = focus == self.focus ? .on : .off
            menuItem.title = focus == .all ? "Все ресурсы" : section.title
            return focus != nil
        default: break
        }
        return true
    }

    func setFocus(_ focus: OverviewFocus) {
        guard focus != self.focus else { return }
        self.focus = focus
        UserDefaults.standard.set(focus.rawValue, forKey: OverviewFocus.key)
        focusControl.selected = focus.place
        totals.focus = focus
        fleet.overviewShowsLoad = focus.showsLoad
        // Fills the new pictures before they widen, and follows what they are made of.
        track()
        let everyRow = IndexSet(integersIn: 0..<tableView.numberOfRows)
        NSAnimationContext.runAnimationGroup { context in
            let isStill = window?.isVisible != true || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            context.duration = isStill ? 0 : 0.28
            context.allowsImplicitAnimation = !isStill
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            tableView.noteHeightOfRows(withIndexesChanged: everyRow)
            totals.layoutSubtreeIfNeeded()
            tableView.enumerateAvailableRowViews { view, _ in view.layoutSubtreeIfNeeded() }
        }
    }

    #if DEBUG
    func selectForCapture() {
        window?.makeFirstResponder(tableView)
        tableView.selectRowIndexes([rows.count - 1], byExtendingSelection: false)
        tableView.scrollRowToVisible(rows.count - 1)
        // A window in the background does not mark the row.
        tableView.rowView(atRow: rows.count - 1, makeIfNecessary: true)?.isEmphasized = true
    }
    #endif

    // MARK: Window

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowWillClose(_ notification: Notification) { coordinator.overviewVisibility(false) }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        updateVisibility()
    }

    private func updateVisibility() {
        guard let window else { return }
        var isVisible = window.isVisible && window.occlusionState.contains(.visible)
        #if DEBUG
        if ProcessInfo.processInfo.environment["MEMORY_LENS_ALWAYS_ACTIVE"] != nil { isVisible = true }
        #endif
        coordinator.overviewVisibility(isVisible)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .refreshAll, .devices, .add]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let (symbol, label, action): (String, String, Selector) = switch identifier {
        case .add: ("plus", "Добавить компьютер", #selector(addMachine(_:)))
        case .devices: ("qrcode", "iPhone, iPad и другие устройства", #selector(showDevices(_:)))
        default: ("arrow.clockwise", "Обновить", #selector(refresh(_:)))
        }
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = label
        item.target = self
        item.action = action
        return item
    }

    // MARK: Actions

    @objc func refresh(_ sender: Any?) { fleet.refresh() }

    @objc private func openClicked(_ sender: Any?) {
        if let machine = machine(at: tableView.clickedRow) { coordinator.open(machine, section: focus.section) }
    }

    @objc private func showDevices(_ sender: Any?) {
        guard let window else { return }
        DevicesPanel.show(fleet: fleet, over: window)
    }

    @objc private func addMachine(_ sender: Any?) {
        guard let window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 66))
        field.placeholderString = "memorylens://pair/…, ssh://user@host или имя в Tailscale"
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        if let copied = NSPasteboard.general.string(forType: .string), PairingLink(copied) != nil { field.stringValue = copied }
        let alert = NSAlert()
        alert.messageText = "Новый компьютер"
        alert.informativeText = "Вставьте ссылку, которую напечатает memory-lens-agent install или pair.\n\nЕсли вы заходите на компьютер по SSH, введите ssh://user@host: открытый порт и постоянно работающий агент не нужны. В Tailscale и Headscale достаточно имени."
        alert.accessoryView = field
        alert.addButton(withTitle: "Подключить")
        alert.addButton(withTitle: "Отменить")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let link = PairingLink(text) {
                pair(link)
            } else if let address = SSHAddress(text) {
                connect(text) { try await $0.pair(over: address) }
            } else if HostRecord.isAddress(text) {
                connect(text) { try await $0.introduce(to: text) }
            } else {
                show("Адрес не распознан", "Нужна ссылка memorylens:// целиком, адрес ssh://user@host или имя компьютера в Tailscale.")
            }
        }
    }

    /// Asks before using a link that came from another program.
    func confirm(_ link: PairingLink) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Подключить «\(link.host.name)»?"
        alert.informativeText = "Адреса: \(link.host.addresses.joined(separator: ", ")).\n\nЭтот Mac сможет видеть память, процессы и загрузку компьютера, но не сможет ничего на нём менять."
        alert.addButton(withTitle: "Подключить")
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.pair(link) }
        }
    }

    private func pair(_ link: PairingLink) { connect(link.host.name) { try await $0.pair(link) } }

    private func connect(_ name: String, _ body: @escaping (Fleet) async throws -> RemoteMachine) {
        Task {
            do { _ = try await body(fleet) } catch { show("Не удалось подключить «\(name)»", error.fleetDescription) }
        }
    }

    @objc private func addThisMac(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Добавить этот Mac?"
        alert.informativeText = "Memory Lens установит небольшой агент, который запускается при входе в систему и ждёт подключений на порту \(Wire.defaultPort). Видеть этот Mac смогут только привязанные устройства. Удалить агент можно командой memory-lens-agent uninstall."
        alert.addButton(withTitle: "Установить агент")
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task {
                do { try await self.fleet.pair(try await LocalAgent.install()) } catch {
                    self.show("Не удалось добавить этот Mac", error.fleetDescription)
                }
            }
        }
    }

    private func show(_ title: String, _ text: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let machine = machine(at: tableView.clickedRow) else {
            menu.addItem(withTitle: "Добавить этот Mac…", action: #selector(addThisMac(_:)), keyEquivalent: "").target = self
            return
        }
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = machine.id
        }
        add("Открыть", #selector(openMachine(_:)))
        // A machine reached through ssh is known to this Mac only.
        if machine.ssh == nil { add("Адреса…", #selector(editAddresses(_:))) }
        if machine.id != fleet.home, machine.ssh == nil { add("Сделать домом", #selector(makeHome(_:))) }
        menu.addItem(.separator())
        add("Удалить…", #selector(removeMachine(_:)))
    }

    private func machine(of sender: NSMenuItem) -> RemoteMachine? {
        (sender.representedObject as? MachineID).flatMap { fleet.machine($0) }
    }

    @objc private func openMachine(_ sender: NSMenuItem) { machine(of: sender).map { coordinator.open($0, section: focus.section) } }
    @objc private func makeHome(_ sender: NSMenuItem) { machine(of: sender).map { fleet.setHome($0.id) } }

    @objc private func editAddresses(_ sender: NSMenuItem) {
        guard let window, let machine = machine(of: sender) else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 66))
        field.stringValue = machine.host.addresses.joined(separator: ", ")
        field.cell?.wraps = true
        let alert = NSAlert()
        alert.messageText = "Адреса «\(machine.name)»"
        alert.informativeText = "IP-адреса и имена через запятую. Числовые адреса компьютер обновляет сам, имена сохраняются."
        alert.accessoryView = field
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let list = field.stringValue.split { $0.isWhitespace || $0 == "," }.map(String.init)
            guard !list.isEmpty, list.allSatisfy(HostRecord.isAddress) else {
                return show("Адреса не сохранены", "Укажите IP-адреса или имена без пробелов внутри.")
            }
            fleet.edit(machine.id, addresses: list, port: machine.host.port)
        }
    }

    @objc private func removeMachine(_ sender: NSMenuItem) {
        guard let window, let machine = machine(of: sender) else { return }
        let alert = NSAlert()
        alert.messageText = "Удалить «\(machine.name)»?"
        alert.informativeText = "Компьютер исчезнет и с других ваших устройств. Агент на нём останется установленным."
        alert.addButton(withTitle: "Удалить").hasDestructiveAction = true
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.coordinator.remove(machine) }
        }
    }
}
