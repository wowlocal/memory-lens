import AppKit
import LensWire
import MemoryLensCore

/// What fills a disk. The machine scans itself; only the folder on screen is asked for.
@MainActor
final class DiskViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let monitor: any MachineMonitor
    private let places = NSPopUpButton()
    private let trail = NSStackView()
    private let summary = NSTextField.label(size: 12, color: .secondaryLabelColor, monospacedDigits: true)
    private let refreshButton = NSButton()
    private let map = TreemapView()
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let action = NSButton()
    private let overlay = NSStackView()
    private let warning = NSTextField.label(size: 11, color: .secondaryLabelColor)

    private var volumes: [DiskReply.Volume] = []
    private var home = "/"
    private var root = ""
    private var folder: DiskReply.Folder?
    /// Folders already seen, so that going back is instant.
    private var seen: [String: DiskReply.Folder] = [:]
    private var pending: String?

    init(monitor: any MachineMonitor) {
        self.monitor = monitor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        places.target = self
        places.action = #selector(choosePlace)
        places.bezelStyle = .glass
        trail.spacing = 2
        trail.setHuggingPriority(.defaultLow, for: .horizontal)
        refreshButton.image = Icons.symbol("arrow.clockwise", size: 12)
        refreshButton.bezelStyle = .glass
        refreshButton.toolTip = "Просканировать заново (⌘R)"
        refreshButton.target = self
        refreshButton.action = #selector(rescan)
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [places, trail, NSView(), summary, refreshButton])
        bar.spacing = 10

        for (id, title, width) in [("name", "Имя", 210.0), ("size", "Размер", 84), ("share", "Доля", 62), ("files", "Файлов", 78)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.headerCell.alignment = id == "name" ? .left : .right
            column.resizingMask = id == "name" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.style = .inset
        table.rowHeight = 25
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openRow)
        table.setAccessibilityLabel("Содержимое папки")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        spinner.style = .spinning
        spinner.controlSize = .small
        status.alignment = .center
        status.textColor = .secondaryLabelColor
        status.widthAnchor.constraint(lessThanOrEqualToConstant: 440).isActive = true
        action.target = self
        action.bezelStyle = .glass
        [spinner, status, action].forEach(overlay.addArrangedSubview)
        overlay.orientation = .vertical
        overlay.spacing = 12

        map.onOpen = { [weak self] in self?.open(item: $0) }
        map.onHover = { [weak self] index in
            guard let self, let index else { return }
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }

        let body = NSView()
        for view in [map, scroll, overlay] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            map.topAnchor.constraint(equalTo: body.topAnchor), map.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            map.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            scroll.leadingAnchor.constraint(equalTo: map.trailingAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: body.topAnchor), scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: body.widthAnchor, multiplier: 0.42),
            overlay.centerXAnchor.constraint(equalTo: body.centerXAnchor), overlay.centerYAnchor.constraint(equalTo: body.centerYAnchor),
        ])
        let content = NSStackView(views: [bar, body, warning])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        for view in [bar, body] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        body.setContentHuggingPriority(.init(1), for: .vertical)

        let glass = GlassCard(content: content), backdrop = AmbientBackgroundView()
        backdrop.addSubview(glass)
        let safe = backdrop.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10), glass.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            glass.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18), glass.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
        ])
        view = backdrop
        warning.isHidden = true
    }

    // MARK: Asking

    /// Nothing is scanned until this section is opened, and then only after a click.
    func activate() {
        guard volumes.isEmpty else { return }
        wait("Узнаём, какие есть диски…")
        monitor.browse("", refresh: false) { [weak self] reply in
            guard let self else { return }
            guard case let .volumes(volumes, home) = reply else { return fail() }
            self.volumes = volumes
            self.home = home
            places.removeAllItems()
            places.addItem(withTitle: "Домашняя папка")
            for volume in volumes {
                places.addItem(withTitle: "\(volume.name.isEmpty ? "Весь диск" : volume.name) — свободно \(Format.bytes(volume.free)) из \(Format.bytes(volume.total))")
            }
            offer()
        }
    }

    private var chosenRoot: String { places.indexOfSelectedItem <= 0 ? home : volumes[places.indexOfSelectedItem - 1].path }

    private func offer() {
        root = chosenRoot
        folder = nil
        show()
        overlay.isHidden = false
        spinner.isHidden = true
        status.stringValue = "Компьютер обойдёт папки с низким приоритетом. На большом диске это занимает до пары минут, дальше переходы мгновенные. По сети передаётся только открытая папка."
        set(action: "Показать, что занимает место", #selector(start))
    }

    private func set(action title: String?, _ selector: Selector?) {
        action.isHidden = title == nil
        action.title = title ?? ""
        action.action = selector
    }

    @objc private func start() { load(root) }
    @objc private func choosePlace() { offer() }

    @objc func rescan() {
        guard let folder else { return volumes.isEmpty ? activate() : load(root) }
        seen = [:]
        load(folder.path, refresh: true)
    }

    private func wait(_ text: String) {
        overlay.isHidden = false
        spinner.isHidden = false
        spinner.startAnimation(nil)
        status.stringValue = text
        set(action: nil, nil)
    }

    private func fail() {
        overlay.isHidden = false
        spinner.isHidden = true
        status.stringValue = monitor.historyProblem.flatMap { monitor.isLocal ? nil : $0 } ?? "Не удалось прочитать папку. Компьютер не ответил, или она недоступна."
        set(action: "Повторить", volumes.isEmpty ? #selector(retryVolumes) : #selector(start))
    }

    @objc private func retryVolumes() { activate() }

    @objc private func cancelScan() {
        pending = nil
        monitor.browse("", refresh: false) { _ in }  // a new request ends the scan
        folder == nil ? offer() : show()
    }

    private func load(_ path: String, refresh: Bool = false) {
        if !refresh, let known = seen[path] {
            folder = known
            return show()
        }
        pending = path
        // A folder of a finished scan comes at once. Do not flash a spinner for it.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            if pending == path, status.stringValue.isEmpty || overlay.isHidden || spinner.isHidden { wait("Читаем \(path)…") }
        }
        monitor.browse(path, refresh: refresh) { [weak self] reply in
            guard let self, pending == path else { return }
            switch reply {
            case let .scanning(files, allocated):
                wait("Обходим папки: \(Format.count(Int(files))) файлов, \(Format.bytes(allocated))")
                set(action: "Отменить", #selector(cancelScan))
            case let .folder(folder):
                pending = nil
                seen[path] = folder
                self.folder = folder
                show()
            default:
                pending = nil
                fail()
            }
        }
    }

    // MARK: Showing

    private func show() {
        overlay.isHidden = folder != nil
        spinner.stopAnimation(nil)
        map.show(folder)
        table.reloadData()
        table.scrollRowToVisible(0)
        trail.arrangedSubviews.forEach { $0.removeFromSuperview() }
        warning.isHidden = true
        guard let folder else {
            summary.stringValue = ""
            return
        }
        let age = max(0, Int(Date().timeIntervalSince1970) - Int(folder.scannedAt)) / 60
        let when = age < 1 ? "только что" : age < 60 ? "\(age) мин назад" : age < 1440 ? "\(age / 60) ч назад" : "\(age / 1440) дн назад"
        summary.stringValue = "\(Format.bytes(folder.allocated)) · \(Format.plural(Int(folder.files), "файл", "файла", "файлов")) · \(when)"

        var path = "", steps: [(String, String)] = [("/", "/")]
        for part in folder.path.split(separator: "/") {
            path += "/" + part
            steps.append((String(part), path))
        }
        // Above the scanned folder a click would start another scan, so begin at the root.
        let visible = steps.filter { root == "/" || $0.1 == root || $0.1.hasPrefix(root + "/") }.suffix(5)
        for (title, path) in visible {
            if !trail.arrangedSubviews.isEmpty { trail.addArrangedSubview(NSTextField.label("›", size: 12, color: .tertiaryLabelColor)) }
            let button = NSButton(title: title, target: self, action: #selector(openStep(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 13, weight: path == folder.path ? .semibold : .regular)
            button.identifier = NSUserInterfaceItemIdentifier(path)
            button.lineBreakMode = .byTruncatingMiddle
            trail.addArrangedSubview(button)
        }
        if folder.isPartial {
            warning.isHidden = false
            warning.stringValue = "Личные папки пропущены: «Документы», «Загрузки», «Рабочий стол», данные приложений. Чтобы учесть их, дайте \(monitor.isLocal ? "Memory Lens" : "memory-lens-agent на том Mac") полный доступ к диску в Системных настройках."
        } else if folder.unreadable > 0 {
            warning.isHidden = false
            warning.stringValue = "\(Format.plural(Int(folder.unreadable), "папка недоступна", "папки недоступны", "папок недоступны")) агенту, их размер не учтён."
        }
        warning.toolTip = warning.stringValue
    }

    @objc private func openStep(_ sender: NSButton) { if let path = sender.identifier?.rawValue { load(path) } }

    private func path(of item: DiskReply.Item) -> String { ((folder?.path ?? "") == "/" ? "" : folder?.path ?? "") + "/" + item.name }

    private func open(item index: Int) {
        guard let folder, folder.items.indices.contains(index), folder.items[index].isFolder else { return }
        load(path(of: folder.items[index]))
    }

    @objc private func openRow() { open(item: table.clickedRow) }

    /// ⌘↑, as in Finder.
    @objc func goUp(_ sender: Any?) {
        guard let folder, folder.path != root, let slash = folder.path.lastIndex(of: "/") else { return }
        load(slash == folder.path.startIndex ? "/" : String(folder.path[..<slash]))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { folder?.items.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let folder, let id = tableColumn?.identifier else { return nil }
        let isName = id.rawValue == "name", item = folder.items[row]
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? TextCellView
            ?? TextCellView(identifier: id, alignment: isName ? .left : .right, monospaced: !isName, secondary: id.rawValue == "files")
        switch id.rawValue {
        case "name": cell.text = (item.isFolder ? "📁 " : "") + item.name
        case "size": cell.text = Format.bytes(item.allocated)
        case "share": cell.text = folder.allocated > 0 ? Format.percent(Double(item.allocated) / Double(folder.allocated)) : "—"
        default: cell.text = item.isFolder ? Format.count(Int(item.files)) : ""
        }
        return cell
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let folder, folder.items.indices.contains(table.clickedRow) else { return }
        let item = folder.items[table.clickedRow]
        func add(_ title: String, _ action: Selector) {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = path(of: item)
        }
        if item.isFolder { add("Открыть", #selector(openFromMenu(_:))) }
        if monitor.isLocal { add("Показать в Finder", #selector(reveal(_:))) }
        add("Скопировать путь", #selector(copyPath(_:)))
    }

    @objc private func openFromMenu(_ sender: NSMenuItem) { if let path = sender.representedObject as? String { load(path) } }
    @objc private func reveal(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}
