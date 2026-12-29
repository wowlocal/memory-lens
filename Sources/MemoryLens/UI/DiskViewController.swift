import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

private final class DiskPlacesDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class DiskTableScrollView: NSScrollView {
    var widthChanged: (() -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.width != newSize.width
        super.setFrameSize(newSize)
        if changed { widthChanged?() }
    }
}

/// What fills a disk. The machine scans itself; only the folder on screen is asked for.
@MainActor
final class DiskViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let monitor: any MachineMonitor
    private let machine: RemoteMachine?
    private var showingSnapshots = false
    private var preparingDeletion = false
    private lazy var comparison = NSStackView()
    private lazy var diskUsage = NSTextField.label(size: 12, color: .labelColor, monospacedDigits: true)
    private lazy var diskFree = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private lazy var explain = NSButton()
    private lazy var placesButton = NSButton()
    private lazy var upButton = NSButton()
    private let places = DiskPlacesView()
    private let placesScroll = NSScrollView()
    private let progress = DiskProgressView()
    private lazy var scan = DiskScanView()
    private lazy var scanHint = DiskScanHint()
    /// The path, the legend, the map and the list. Out of sight until there is a folder to show.
    private var parts: [NSView] = []
    private let content = NSStackView()
    private let body = NSView()
    private lazy var trail = NSStackView()
    private lazy var summary = NSTextField.label(size: 13, color: .secondaryLabelColor, monospacedDigits: true)
    private lazy var refreshButton = NSButton()
    private lazy var map = TreemapView()
    private lazy var table = HoverTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let action = NSButton()
    private let overlay = NSStackView()
    private lazy var warning = NSTextField.label(size: 12, color: .secondaryLabelColor)

    private var volumes: [DiskReply.Volume] = []
    private var loadingVolumes = false
    private var folders: [DiskReply.Place] = []
    private var home = "/"
    /// Path of the program macOS keeps out of some folders, or empty.
    private var lacksAccess = ""
    private lazy var accessButton = NSButton()
    private var root = ""
    private var rootName = ""
    /// Bytes in use on the chosen disk, for the progress bar.
    private var expected: UInt64?
    private var folder: DiskReply.Folder?
    private var kinds: [DiskKind] = []
    private lazy var legend = NSStackView()
    /// Folders already seen, so that going back is instant.
    private var seen: [String: DiskReply.Folder] = [:]
    private var pending: String? {
        didSet {
            if pending == nil {
                isRecounting = false
                if !parts.isEmpty { endScanFeedback() }
            }
        }
    }
    /// The folder on screen is an old count, and a new one is under way.
    private var isRecounting = false
    /// The folder on screen is being counted for the first time and still grows.
    private var isGrowing = false {
        didSet { map.opensFolders = !isGrowing }
    }
    private lazy var stopButton = NSButton()

    init(monitor: any MachineMonitor, machine: RemoteMachine? = nil) {
        self.monitor = monitor
        self.machine = machine
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        places.onChoose = { [weak self] in self?.choose($0) }
        places.onRecount = { [weak self] in self?.recountAll() }
        places.onAccess = { [weak self] in self?.openAccess() }
        places.onSnapshots = { [weak self] in self?.reviewSnapshots() }
        progress.onCancel = { [weak self] in self?.cancelScan() }
        spinner.style = .spinning
        spinner.controlSize = .small
        status.alignment = .center
        status.preferredMaxLayoutWidth = 440
        status.textColor = .secondaryLabelColor
        status.widthAnchor.constraint(lessThanOrEqualToConstant: 440).isActive = true
        action.target = self
        action.bezelStyle = .glass
        [spinner, status, action].forEach(overlay.addArrangedSubview)
        overlay.orientation = .vertical
        overlay.spacing = 12

        func preferred(_ constraint: NSLayoutConstraint) -> NSLayoutConstraint {
            constraint.priority = .defaultHigh
            return constraint
        }
        // Keep short lists centered, but let a long list of volumes and
        // large directories scroll inside the card at the minimum window size.
        let document = DiskPlacesDocument()
        placesScroll.hasVerticalScroller = true
        placesScroll.autohidesScrollers = true
        placesScroll.automaticallyAdjustsContentInsets = false
        placesScroll.drawsBackground = false
        placesScroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        places.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(places)
        let viewport = placesScroll.contentView
        let fitHeight = document.heightAnchor.constraint(equalTo: viewport.heightAnchor)
        fitHeight.priority = .init(1)
        for view in [overlay, placesScroll, progress] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            placesScroll.leadingAnchor.constraint(equalTo: body.leadingAnchor), placesScroll.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            placesScroll.topAnchor.constraint(equalTo: body.topAnchor), placesScroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: viewport.leadingAnchor), document.topAnchor.constraint(equalTo: viewport.topAnchor),
            document.widthAnchor.constraint(equalTo: viewport.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: viewport.heightAnchor), fitHeight,
            places.centerXAnchor.constraint(equalTo: document.centerXAnchor), places.centerYAnchor.constraint(equalTo: document.centerYAnchor),
            places.topAnchor.constraint(greaterThanOrEqualTo: document.topAnchor, constant: 8),
            preferred(places.widthAnchor.constraint(equalToConstant: 560)), places.widthAnchor.constraint(lessThanOrEqualTo: document.widthAnchor),
            progress.centerXAnchor.constraint(equalTo: body.centerXAnchor), progress.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            overlay.centerXAnchor.constraint(equalTo: body.centerXAnchor), overlay.centerYAnchor.constraint(equalTo: body.centerYAnchor),
        ])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.addArrangedSubview(body)
        body.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        body.setContentHuggingPriority(.init(1), for: .vertical)

        let glass = GlassCard(content: content), backdrop = AmbientBackgroundView()
        backdrop.addSubview(glass)
        let safe = backdrop.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10), glass.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            glass.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18), glass.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
        ])
        view = backdrop
        display(places)
    }

    /// The landing page only needs the available volumes. Build the map,
    /// its toolbar and the directory table once the user asks for a folder.
    private func installBrowser() {
        guard parts.isEmpty else { return }
        placesButton.title = "Диски"
        placesButton.image = Icons.symbol("chevron.left", size: 12, weight: .semibold)
        placesButton.imagePosition = .imageLeading
        placesButton.bezelStyle = .glass
        placesButton.toolTip = "Выбрать другую папку или диск"
        placesButton.target = self
        placesButton.action = #selector(choosePlace)
        upButton.image = Icons.symbol("arrow.up", size: 13, weight: .semibold)
        upButton.bezelStyle = .glass
        upButton.setAccessibilityLabel("На уровень выше")
        upButton.toolTip = "На уровень выше (⌘↑)"
        upButton.target = self
        upButton.action = #selector(goUp(_:))
        upButton.isEnabled = false
        accessButton.title = "Открыть доступ…"
        accessButton.bezelStyle = .glass
        accessButton.controlSize = .small
        accessButton.target = self
        accessButton.action = #selector(openAccess)
        accessButton.isHidden = true
        trail.spacing = 2
        trail.setHuggingPriority(.defaultLow, for: .horizontal)
        refreshButton.image = Icons.symbol("arrow.clockwise", size: 12)
        refreshButton.bezelStyle = .glass
        refreshButton.toolTip = "Пересчитать эту папку (⌘R)"
        refreshButton.target = self
        refreshButton.action = #selector(rescan)
        stopButton.title = "Остановить"
        stopButton.image = Icons.symbol("stop.fill", size: 10, weight: .medium)
        stopButton.imagePosition = .imageLeading
        stopButton.bezelStyle = .glass
        stopButton.keyEquivalent = "\u{1b}"
        stopButton.target = self
        stopButton.action = #selector(cancelScan)
        stopButton.isHidden = true
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [placesButton, upButton, trail, NSView(), summary, stopButton, refreshButton])
        bar.spacing = 10

        for (id, title, width) in [("name", "Имя", 200.0), ("size", "Размер", 92), ("share", "Доля", 68), ("files", "Файлов", 84)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.headerCell.alignment = id == "name" ? .left : .right
            column.resizingMask = id == "name" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.style = .inset
        table.rowHeight = 30
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openRow)
        table.onOpen = { [weak self] in self?.open(item: $0) }
        table.onUnavailableOpen = { [weak self] row in
            guard let self, isGrowing, let folder, folder.items.indices.contains(row), folder.items[row].isFolder else { return }
            let rect = table.convert(table.rect(ofRow: row), to: body)
            scanHint.present(near: NSPoint(x: rect.midX, y: rect.midY), in: body)
        }
        table.canOpen = { [weak self] row in
            guard let self, !isGrowing, let folder, folder.items.indices.contains(row) else { return false }
            return folder.items[row].isFolder
        }
        table.onHover = { [weak self] in self?.map.highlight(row: $0) }
        table.setAccessibilityLabel("Содержимое папки")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = DiskTableScrollView()
        scroll.widthChanged = { [weak self] in self?.fitColumns() }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        legend.spacing = 16
        map.onOpen = { [weak self] in self?.load($0) }
        map.onUnavailableOpen = { [weak self] point in self?.explainScan(at: point) }
        map.menuForItem = { [weak self] path, isFolder in
            let menu = NSMenu()
            self?.populate(menu, path: path, isFolder: isFolder)
            return menu
        }
        map.onHover = { [weak self] index in self?.table.highlight(index, reveal: true) }

        for item in [map, scroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(item)
        }
        NSLayoutConstraint.activate([
            map.topAnchor.constraint(equalTo: body.topAnchor), map.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            map.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            scroll.leadingAnchor.constraint(equalTo: map.trailingAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: body.topAnchor), scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: body.widthAnchor, multiplier: 0.42),
        ])
        let foot = NSStackView(views: [warning, accessButton])
        foot.spacing = 10
        explain.bezelStyle = .helpButton
        explain.title = ""
        explain.target = self
        explain.action = #selector(explainDifference)
        explain.setAccessibilityLabel("Почему размеры различаются")
        let numbers = NSStackView(views: [diskUsage, diskFree])
        numbers.orientation = .vertical
        numbers.alignment = .leading
        numbers.spacing = 3
        comparison.addArrangedSubview(numbers)
        comparison.addArrangedSubview(explain)
        comparison.spacing = 12
        comparison.isHidden = true
        for (index, item) in [bar, scan, comparison, legend].enumerated() {
            content.insertArrangedSubview(item, at: index)
        }
        scan.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        content.addArrangedSubview(foot)
        bar.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        warning.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        warning.isHidden = true
        parts = [bar, legend, map, scroll]
    }

    /// Keep a useful filename beside the map in smaller windows. A folder's
    /// file count is also in its tooltip when the last column does not fit.
    private func fitColumns() {
        guard !table.isHidden, let width = table.enclosingScrollView?.contentSize.width, width > 0 else { return }
        var changed = false
        for column in table.tableColumns {
            let hide: Bool
            switch column.identifier.rawValue {
            case "files": hide = width < 455
            case "share": hide = width < 335
            default: continue
            }
            if hide != column.isHidden {
                column.isHidden = hide
                changed = true
            }
        }
        if changed { table.sizeToFit() }
    }

    func reviewSnapshots(requestedByPeer: Bool = false) {
        guard !showingSnapshots, let window = view.window, window.attachedSheet == nil else { return }
        showingSnapshots = true
        Task { [weak self] in
            guard let self else { return }
            defer { showingSnapshots = false }
            if let machine {
                guard !requestedByPeer, machine.system == .macOS else { return }
                await TimeMachinePanel.sendReview(to: machine, on: window)
            } else if monitor.isLocal {
                await TimeMachinePanel.review(on: window, requestedByPeer: requestedByPeer) { [weak self] in
                    guard let self else { return }
                    monitor.refreshNow()
                    if folder == nil, !places.isHidden { activate() }
                }
            }
        }
    }

    private func compareSizes(_ volume: DiskReply.Volume?) {
        guard let folder, !isGrowing, let values = volume?.comparison(with: folder) else {
            comparison.isHidden = true
            return
        }
        diskUsage.show(values.summary)
        diskFree.show(values.availability)
        explain.toolTip = values.note
        comparison.isHidden = false
    }

    @objc private func explainDifference() {
        guard let window = view.window, let text = explain.toolTip else { return }
        let alert = NSAlert()
        alert.messageText = "Почему размеры различаются"
        alert.informativeText = text
        alert.beginSheetModal(for: window)
    }

    // MARK: Asking

    /// Nothing is scanned until this section is opened, and then only after a click.
    func activate() {
        guard !loadingVolumes, pending == nil, folder == nil, volumes.isEmpty || !places.isHidden else { return }
        if volumes.isEmpty { wait("Узнаём, какие есть диски…") }
        loadingVolumes = true
        monitor.browse("", refresh: false) { [weak self] reply in
            guard let self else { return }
            loadingVolumes = false
            guard pending == nil, folder == nil else { return }
            guard case let .volumes(volumes, home, folders, lacksAccess) = reply else {
                if self.volumes.isEmpty { fail() }
                return
            }
            if self.folders != folders { seen = [:] }
            self.volumes = volumes.map { $0.updatingRoot(from: monitor.sample) }
            self.folders = folders
            self.home = home
            self.lacksAccess = lacksAccess
            offer()
        }
    }

    /// Only the root volume is in the live system stream. Updating its
    /// single row must not launch a disk worker or replace an ongoing scan.
    func updateCapacity(_ sample: SystemSample?) {
        if folder?.path == "/", !map.isHidden { compareSizes(sample?.rootVolume) }
        guard let index = volumes.firstIndex(where: { $0.path == "/" }) else { return }
        let current = volumes[index].updatingRoot(from: sample)
        guard current != volumes[index] else { return }
        volumes[index] = current
        if !places.isHidden { places.updateVolume(diskPlace(current)) }
    }

    private func diskPlace(_ volume: DiskReply.Volume) -> DiskPlacesView.Place {
        let usage = volume.usage
        let detail = volume.primaryUsage
        return .init(title: volume.name.isEmpty ? "Весь диск" : volume.name,
                     detail: volume.estimate.map { detail + "\n" + $0 } ?? detail,
                     symbol: volume.path == "/" ? "internaldrive.fill" : "externaldrive.fill",
                     path: volume.path, used: usage.fraction)
    }

    /// Puts one of the states on screen: the places, a scan, a message, or with nil the folder.
    private func display(_ state: NSView?) {
        if state !== progress { progress.stop() }
        placesScroll.isHidden = state !== places
        for view in [places, progress, overlay] as [NSView] { view.isHidden = view !== state }
        if state == nil || (state === overlay && !volumes.isEmpty) { installBrowser() }
        guard !parts.isEmpty else { return }
        upButton.isEnabled = state == nil && !isGrowing && folder != nil && folder?.path != root
        if state != nil { table.clearHover(); endScanFeedback() }
        parts.forEach { $0.isHidden = state != nil }
        // A folder that cannot be read must leave a way back to the other places.
        if state === overlay, !volumes.isEmpty { parts.first?.isHidden = false }
        if state != nil { (warning.isHidden, accessButton.isHidden, comparison.isHidden) = (true, true, true) }
    }

    private func offer() {
        pending = nil
        if folder != nil {
            folder = nil
            show()
        } else {
            spinner.stopAnimation(nil)
        }
        func known(_ kind: DiskReply.Place.Kind) -> DiskReply.Place? { folders.first { $0.kind == kind } }
        let main = known(.home).map { "\(home) · \(Format.diskBytes($0.allocated ?? 0)), посчитано \(Format.age(since: $0.scannedAt))" } ?? home
        let counted = known(.wholeDisk) ?? known(.home)
        places.show([.init(title: "Домашняя папка", detail: main, symbol: "house.fill", path: home, used: nil)] + volumes.map(diskPlace),
        folders: folders.filter { $0.kind != .home && $0.kind != .wholeDisk }.map { folder in
            .init(title: folder.title, detail: folder.allocated.map(Format.diskBytes) ?? "", symbol: folder.symbol, path: folder.path, used: nil,
                  hint: DiskReply.Origin.list(folder.path) == nil ? nil : folder.shortPath(home: home))
        }, counted: counted.map { "Размеры посчитаны \(Format.age(since: $0.scannedAt))" })
        places.lacksAccess = !lacksAccess.isEmpty
        places.showsSnapshots = (monitor.isLocal || machine?.system == .macOS) && volumes.contains { $0.path == "/" }
        display(places)
    }

    @objc func openAccess() {
        guard let window = view.window else { return }
        // Afterwards the list of disks is asked for again, and with it whether the access is there.
        let end = { [weak self] in
            guard let self, folder == nil else { return }
            volumes = []
            activate()
        }
        guard !monitor.isLocal else { return DiskAccessPanel.showLocal(over: window, onEnd: end) }
        DiskAccessPanel.showRemote(window.title, path: lacksAccess.isEmpty ? DiskAccessSteps.usualPath : lacksAccess, over: window, check: { [weak self] in
            await withCheckedContinuation { continuation in
                guard let self else { return continuation.resume(returning: false) }
                self.monitor.browse("", refresh: false) { [weak self] reply in
                    guard case let .volumes(_, _, _, lacksAccess) = reply else { return continuation.resume(returning: false) }
                    self?.lacksAccess = lacksAccess
                    continuation.resume(returning: lacksAccess.isEmpty)
                }
            }
        }, onEnd: end)
    }

    private func choose(_ place: DiskPlacesView.Place) {
        loadingVolumes = false
        root = place.path
        rootName = place.title
        expected = volumes.first { $0.path == place.path }.map { $0.total - min($0.free, $0.total) }
        load(root)
    }

    private func set(action title: String?, _ selector: Selector?) {
        action.isHidden = title == nil
        action.title = title ?? ""
        action.action = selector
    }

    #if DEBUG
    func openFolder(_ path: String) {
        root = path
        rootName = folders.first { $0.path == path }?.title ?? path
        load(path, refresh: true)
    }
    #endif

    @objc private func start() { load(root) }
    @objc private func choosePlace() {
        if isGrowing { return cancelScan() }
        offer()
        activate()
    }

    @objc func rescan() {
        guard !isGrowing, !isRecounting else { return }
        guard let folder else {
            if progress.isHidden { recountAll() }
            return
        }
        recount(folder.path)
    }

    /// From the start screen: everything an earlier scan covered, or the home folder.
    private func recountAll() {
        guard !volumes.isEmpty else { return activate() }
        let whole = folders.contains { $0.kind == .wholeDisk }
        root = whole ? "/" : home
        rootName = whole ? "Весь диск" : "Домашняя папка"
        expected = whole ? volumes.first { $0.path == "/" }.map { $0.total - min($0.free, $0.total) } : nil
        recount(root)
    }

    /// Counts a folder again. The old sizes stay on screen until the new ones are there.
    private func recount(_ path: String) {
        loadingVolumes = false
        let shown = folder?.path
        report(path, files: 0, allocated: 0)
        pending = path
        monitor.browse(path, refresh: true) { [weak self] reply in
            guard let self, pending == path, isGrowing || folder?.path == shown else { return }
            switch reply {
            case let .scanning(files, allocated, soFar): report(path, files: files, allocated: allocated, soFar: soFar)
            case .folder:
                pending = nil
                // Sizes above and below may have changed as well.
                seen = [:]
                stopGrowing()
                guard let shown else {
                    volumes = []
                    return activate()
                }
                load(shown)
            default:
                pending = nil
                stopGrowing()
                guard folder != nil else { return fail() }
                show()
                summary.stringValue += " · не удалось пересчитать"
            }
        }
    }

    private func wait(_ text: String) {
        display(overlay)
        spinner.isHidden = false
        spinner.startAnimation(nil)
        status.stringValue = text
        set(action: nil, nil)
    }

    private func fail() {
        display(overlay)
        spinner.isHidden = true
        status.stringValue = monitor.historyProblem.flatMap { monitor.isLocal ? nil : $0 } ?? "Не удалось прочитать папку. Компьютер не ответил, или она недоступна."
        set(action: "Повторить", volumes.isEmpty ? #selector(retryVolumes) : #selector(start))
    }

    @objc private func retryVolumes() { activate() }

    @objc private func cancelScan() {
        pending = nil
        monitor.cancelBrowsing()
        stopGrowing()
        folder == nil ? offer() : show()
    }

    private func load(_ path: String, refresh: Bool = false) {
        guard !isGrowing else { return }  // it would be counted a second time
        // A cached folder needs no new reply. Clear the previous progress as we leave it.
        if pending != nil { pending = nil }
        if !refresh, let known = seen[path] {
            folder = known
            return show()
        }
        pending = path
        // A folder of a finished scan comes at once. Do not flash a spinner for it.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            if pending == path, progress.isHidden, !isGrowing { report(path, files: 0, allocated: 0) }
        }
        monitor.browse(path, refresh: refresh) { [weak self] reply in
            guard let self, pending == path else { return }
            switch reply {
            case let .scanning(files, allocated, soFar):
                report(path, files: files, allocated: allocated, soFar: soFar)
            case let .folder(folder):
                pending = nil
                seen[path] = folder
                stopGrowing()
                self.folder = folder
                show()
            default:
                pending = nil
                stopGrowing()
                fail()
            }
        }
    }

    private func report(_ path: String, files: UInt64, allocated: UInt64, soFar: [DiskReply.Item] = []) {
        if !isGrowing, folder != nil, places.isHidden, progress.isHidden, overlay.isHidden, pending == nil || isRecounting {
            isRecounting = true
            showScan(path, files: files, allocated: allocated, recount: true)
            return
        }
        if isGrowing || !soFar.isEmpty { return grow(path, files: files, allocated: allocated, soFar: soFar) }
        let name = path == root ? rootName : String(path.split(separator: "/").last ?? "/")
        progress.show(name, files: files, allocated: allocated, expected: path == root ? expected : nil)
        display(progress)
    }

    /// The map and the list fill up while the folder is being counted.
    private func grow(_ path: String, files: UInt64, allocated: UInt64, soFar: [DiskReply.Item]) {
        let items = soFar.isEmpty ? folder?.items ?? [] : soFar
        folder = DiskReply.Folder(counting: path, files: files, allocated: allocated, soFar: items)
        if !isGrowing {
            isGrowing = true
            show()
        } else if !soFar.isEmpty {
            kinds = folder.map(DiskKind.all) ?? []
            map.show(folder, kinds: kinds)
            showLegend()
            table.reloadData()
        }
        showScan(path, files: files, allocated: allocated, recount: false)
    }

    private func showScan(_ path: String, files: UInt64, allocated: UInt64, recount: Bool) {
        let reading = DiskScanProgress(allocated: allocated, expected: path == root ? expected : nil)
        scan.update(reading, recount: recount)
        summary.textColor = .labelColor
        let count = Format.plural(Int(clamping: files), "файл", "файла", "файлов")
        summary.show(files == 0 ? "Читаем папки…" : "\(reading.amount) · \(count)")
        stopButton.isHidden = false
        refreshButton.isHidden = true
    }

    private func endScanFeedback() {
        guard !scan.isHidden else { return }
        scan.stop()
        scanHint.dismiss()
        summary.textColor = .secondaryLabelColor
        stopButton.isHidden = true
        refreshButton.isHidden = false
    }

    private func explainScan(at windowPoint: NSPoint) {
        guard isGrowing else { return }
        scanHint.present(near: body.convert(windowPoint, from: nil), in: body)
    }

    private func stopGrowing() {
        guard isGrowing else { return }
        isGrowing = false
        folder = nil
    }

    // MARK: Showing

    private func show() {
        spinner.stopAnimation(nil)
        if folder != nil { display(nil) }
        kinds = folder.map(DiskKind.all) ?? []
        map.show(folder, kinds: kinds)
        showLegend()
        table.reloadData()
        trail.arrangedSubviews.forEach { $0.removeFromSuperview() }
        compareSizes(monitor.sample?.rootVolume)
        (warning.isHidden, accessButton.isHidden) = (true, true)
        guard let folder else {
            summary.stringValue = ""
            return
        }
        // The list was hidden while the window took its size, so its columns may not fit yet.
        view.layoutSubtreeIfNeeded()
        fitColumns()
        table.sizeToFit()
        table.scrollRowToVisible(0)
        let label = folder.path == "/" ? "На карте " : ""
        summary.stringValue = "\(label)\(Format.diskBytes(folder.allocated)) · \(Format.plural(Int(folder.files), "файл", "файла", "файлов")) · посчитано \(Format.age(since: folder.scannedAt))"

        var path = "", steps: [(String, String)] = [("/", "/")]
        for part in folder.path.split(separator: "/") {
            path += "/" + part
            steps.append((String(part), path))
        }
        // Above the scanned folder a click would start another scan, so begin at the root.
        var visible = steps.filter { root == "/" || $0.1 == root || $0.1.hasPrefix(root + "/") }.suffix(5)
        if folder.list != nil {
            visible = [(rootName, root)]
        } else if let build = build(around: folder.path) {
            visible = [(rootName, root), (build.name, build.path)] + steps.filter { $0.1.hasPrefix(build.path + "/") }.suffix(3)
        }
        for (title, path) in visible {
            if !trail.arrangedSubviews.isEmpty { trail.addArrangedSubview(NSTextField.label("›", size: 14, color: .tertiaryLabelColor)) }
            let button = NSButton(title: title, target: self, action: #selector(openStep(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 15, weight: path == folder.path ? .semibold : .regular)
            button.identifier = NSUserInterfaceItemIdentifier(path)
            button.lineBreakMode = .byTruncatingMiddle
            trail.addArrangedSubview(button)
        }
        if folder.isPartial {
            (warning.isHidden, accessButton.isHidden) = (false, false)
            warning.stringValue = "Личные папки пропущены: «Документы», «Загрузки», «Рабочий стол», данные приложений."
        } else if folder.unreadable > 0 {
            warning.isHidden = false
            warning.stringValue = "\(Format.plural(Int(folder.unreadable), "папка недоступна", "папки недоступны", "папок недоступны")) агенту, размер не учтён."
        } else if let note = folder.originNote {
            warning.isHidden = false
            warning.stringValue = note
        }
        warning.toolTip = warning.stringValue
    }

    /// The kinds present here with what each takes, so color is never the only sign.
    private func showLegend() {
        legend.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let folder else { return }
        var sums: [DiskKind: UInt64] = [:]
        for (item, kind) in zip(folder.items, kinds) { sums[kind, default: 0] += item.allocated }
        if folder.omittedBytes > 0 { sums[.other, default: 0] += folder.omittedBytes }
        for (kind, bytes) in sums.sorted(by: { $0.value > $1.value }) where bytes > 0 {
            let entry = NSStackView(views: [SwatchView(color: kind.color, size: 11, radius: 3), NSTextField.label(kind.title, size: 13),
                                            NSTextField.label(Format.diskBytes(bytes), size: 13, color: .secondaryLabelColor, monospacedDigits: true)])
            entry.spacing = 6
            legend.addArrangedSubview(entry)
        }
    }

    @objc private func openStep(_ sender: NSButton) {
        if isGrowing {
            let rect = sender.convert(sender.bounds, to: body)
            return scanHint.present(near: NSPoint(x: rect.midX, y: body.bounds.maxY), in: body)
        }
        if let path = sender.identifier?.rawValue { load(path) }
    }

    private func path(of item: DiskReply.Item) -> String { folder?.path(of: item) ?? "" }

    /// The entry of the list of builds that a folder belongs to, by path and name.
    private func build(around path: String) -> (path: String, name: String)? {
        guard let base = DiskReply.Origin.list(root)?.folder else { return nil }
        let known = seen[root].flatMap { list in list.items.first { path == list.path(of: $0) || path.hasPrefix(list.path(of: $0) + "/") }.map { (list.path(of: $0), $0.name) } }
        // After a recount the list may be gone. The folder itself will do.
        return known ?? (path, path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path)
    }

    private func open(item index: Int) {
        guard let folder, folder.items.indices.contains(index), folder.items[index].isFolder else { return }
        if isGrowing {
            if let event = NSApp.currentEvent { explainScan(at: event.locationInWindow) }
            return
        }
        load(path(of: folder.items[index]))
    }

    @objc private func openRow() {
        if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
        open(item: table.clickedRow)
    }

    /// ⌘↑, as in Finder.
    @objc func goUp(_ sender: Any?) {
        guard let folder else { return }
        guard !isGrowing else { return cancelScan() }
        guard folder.path != root, let slash = folder.path.lastIndex(of: "/") else { return offer() }
        if build(around: folder.path)?.path == folder.path { return load(root) }
        load(slash == folder.path.startIndex ? "/" : String(folder.path[..<slash]))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { folder?.items.count ?? 0 }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MachineRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let folder, let id = tableColumn?.identifier else { return nil }
        let item = folder.items[row]
        if id.rawValue == "name" {
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? DiskNameCell ?? DiskNameCell(identifier: id)
            cell.show(item, name: folder.shortName(of: item), kind: kinds.indices.contains(row) ? kinds[row] : .other,
                      canOpen: item.isFolder && !isGrowing)
            return cell
        }
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? TextCellView
            ?? TextCellView(identifier: id, alignment: .right, monospaced: true, secondary: id.rawValue == "files", size: 13)
        switch id.rawValue {
        case "size": cell.text = Format.diskBytes(item.allocated)
        case "share": cell.text = folder.allocated > 0 ? Format.percent(Double(item.allocated) / Double(folder.allocated)) : "—"
        default: cell.text = item.isFolder ? Format.count(Int(item.files)) : ""
        }
        return cell
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let folder, folder.items.indices.contains(table.clickedRow) else { return }
        let item = folder.items[table.clickedRow]
        populate(menu, path: path(of: item), isFolder: item.isFolder)
    }

    private func populate(_ menu: NSMenu, path: String, isFolder: Bool) {
        guard !path.isEmpty else { return }
        func add(_ title: String, _ action: Selector) {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = path
        }
        if isFolder, !isGrowing {
            add("Открыть", #selector(openFromMenu(_:)))
            add("Пересчитать", #selector(recountFromMenu(_:)))
        }
        if monitor.isLocal { add("Показать в Finder", #selector(reveal(_:))) }
        add("Скопировать путь", #selector(copyPath(_:)))
        guard !isGrowing, !preparingDeletion, ControlStatus.isAbsolutePath(path) else { return }
        let permission = machine?.control?.files
        guard monitor.isLocal || permission != nil else { return }
        menu.addItem(.separator())
        if let permission, !permission.granted {
            add(permission == .off ? "Запросить право на удаление…" : permission.actionTitle, #selector(requestDeletion(_:)))
            return
        }
        if let machine, machine.control?.permitsDeletion(of: path) != true {
            add("Вне разрешённой папки…", #selector(requestDeletion(_:)))
            return
        }
        add("Удалить навсегда…", #selector(deleteFromMenu(_:)))
        menu.items.last?.tag = isFolder ? 1 : 0
    }

    @objc private func requestDeletion(_ sender: NSMenuItem) {
        guard let machine, let window = view.window else { return }
        RemoteControlView.show(machine, over: window, asking: .files)
    }

    @objc private func deleteFromMenu(_ sender: NSMenuItem) {
        guard !isGrowing, !preparingDeletion, let path = sender.representedObject as? String,
              let window = view.window, let shown = folder?.path, monitor.isLocal || machine != nil else { return }
        let isFolder = sender.tag == 1
        preparingDeletion = true
        Task {
            defer { preparingDeletion = false }
            if await DiskDeletion.remove(path, isFolder: isFolder, from: machine, over: window) {
                seen.removeAll()
                monitor.refreshNow()
                if folder?.path == shown, !isGrowing { recount(shown) }
            }
        }
    }

    @objc private func openFromMenu(_ sender: NSMenuItem) { if let path = sender.representedObject as? String { load(path) } }
    @objc private func recountFromMenu(_ sender: NSMenuItem) { if let path = sender.representedObject as? String { recount(path) } }
    @objc private func reveal(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}

/// A name with the symbol of a folder or file in the color of its kind.
private final class DiskNameCell: NSTableCellView {
    private let icon = NSImageView()
    private let chevron = NSImageView(image: Icons.symbol("chevron.right", size: 10, weight: .semibold))
    private let label = NSTextField.label(size: 13)
    private let mark = NSTextField.label("вне git", size: 11, color: .secondaryLabelColor)

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(icon)
        chevron.contentTintColor = .secondaryLabelColor
        chevron.setAccessibilityElement(false)
        addSubview(chevron)
        addSubview(label)
        addSubview(mark)
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: DiskReply.Item, name: String, kind: DiskKind, canOpen: Bool) {
        icon.image = Icons.symbol(item.isFolder ? "folder.fill" : "doc", size: item.isFolder ? 15 : 13)
        icon.contentTintColor = item.isFolder ? kind.color : .secondaryLabelColor
        label.font = .systemFont(ofSize: 13, weight: item.isFolder ? .medium : .regular)
        label.textColor = item.isFolder ? .labelColor : .secondaryLabelColor
        chevron.isHidden = !canOpen
        label.stringValue = name
        mark.isHidden = item.origin != .untracked || name != item.name
        toolTip = "\(item.name)\n\(item.origin == .rebuildable ? "Можно собрать заново" : item.origin == .untracked ? "Вне git: возможно, единственная копия" : kind.title)"
        if item.isFolder {
            let count = Format.plural(Int(clamping: item.files), "файл", "файла", "файлов")
            toolTip = toolTip.map { $0 + " · " + count + (canOpen ? "" : "\n" + DiskScanProgress.hint) }
            setAccessibilityLabel("Папка \(name), \(count)")
        } else {
            setAccessibilityLabel("Файл \(name)")
        }
        setAccessibilityHelp(item.isFolder && !canOpen ? DiskScanProgress.hint : nil)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: 0, y: (bounds.height - 20) / 2, width: 22, height: 20)
        let end = bounds.width - (chevron.isHidden ? 0 : 16)
        chevron.frame = CGRect(x: bounds.maxX - 13, y: ((bounds.height - 16) / 2).rounded(), width: 12, height: 16)
        label.frame = CGRect(x: 28, y: ((bounds.height - 18) / 2).rounded(), width: max(0, end - 30 - (mark.isHidden ? 0 : 52)), height: 18)
        mark.frame = CGRect(x: end - 46, y: ((bounds.height - 15) / 2).rounded(), width: 46, height: 15)
    }
}
