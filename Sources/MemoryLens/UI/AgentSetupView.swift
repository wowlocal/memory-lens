import AppKit
import LensWork
import MemoryLensCore

/// What coding agents on this Mac can be given: two skills, the MCP server and a hook. One click adds
/// each of them, another takes it away.
@MainActor
final class AgentSetupView: NSStackView {
    var onProblem: ((String) -> Void)?

    private enum Kind: CaseIterable { case leases, inspection, server, hook }

    /// What a tile shows, gathered away from the main thread: it reads the settings of the agents.
    private struct Status: Sendable {
        var agents: [String] = []
        /// Agents that do not have it yet.
        var missing: [String] = []
        var isOutdated = false
        var canRemove = false
        /// Files or servers that somebody else made.
        var foreign: [String] = []
        /// Cursor adds a server only by itself.
        var link: String?
        /// Codex runs a new hook only when the person allowed it.
        var isWaiting = false
    }

    /// The CLI inside the app. It is what agents are told to run.
    private nonisolated static let program = Bundle.main.bundleURL.appending(path: "Contents/Helpers/memory-lens").path
    private let tiles: [Kind: SetupTile] = [
        .leases: SetupTile(symbol: "arrow.triangle.2.circlepath", title: "Навык: общие ресурсы",
                           hint: "Агенты занимают симуляторы, порты и тяжёлые сборки по очереди и называют свою задачу"),
        .inspection: SetupTile(symbol: "gauge.with.dots.needle.33percent", title: "Навык: память и диски",
                               hint: "Агенты сами узнают, что занимает память и диск, через команду memory-lens"),
        .server: SetupTile(symbol: "powerplug", title: "MCP-сервер",
                           hint: "Память, диски, агенты и аренда как инструменты MCP. Работает, только пока агент открыт"),
        .hook: SetupTile(symbol: "text.bubble", title: "Названия задач",
                         hint: "Задача называется по первым словам вашего запроса в Claude Code и Codex. Слова остаются на этом компьютере и видны только в Memory Lens"),
    ]
    private var isBusy = false

    init() {
        super.init(frame: .zero)
        distribution = .fillEqually
        spacing = 10
        heightAnchor.constraint(equalToConstant: 40).isActive = true
        for kind in Kind.allCases {
            guard let tile = tiles[kind] else { continue }
            tile.onAdd = { [weak self] in self?.change(kind, isAdding: true) }
            tile.onMenu = { [weak self] in self?.menu(for: kind) ?? NSMenu() }
            addArrangedSubview(tile)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Something may have been installed or removed in a terminal meanwhile.
    func refresh() {
        guard !isBusy else { return }
        for kind in Kind.allCases {
            Task { [weak self] in
                let status = await Task.detached(priority: .userInitiated) { Self.status(of: kind) }.value
                self?.show(status, for: kind)
            }
        }
    }

    private var statuses: [Kind: Status] = [:]

    private func show(_ status: Status, for kind: Kind) {
        statuses[kind] = status
        let tile = tiles[kind]
        if status.agents.isEmpty { return tile?.show("Агентов не нашлось", nil) ?? () }
        let agents = status.agents.joined(separator: ", ")
        if status.isWaiting {
            tile?.show("Codex: разрешите в /hooks", .added)
        } else if status.missing.isEmpty {
            tile?.show(agents, status.canRemove ? .added : .foreign)
        } else {
            tile?.show(status.missing.count < status.agents.count ? "Нет у \(status.missing.joined(separator: ", "))" : agents, status.isOutdated ? .outdated : .missing)
        }
    }

    // MARK: Reading and changing

    private nonisolated static func skill(_ kind: Kind) -> SkillInstaller { SkillInstaller(program: program, skill: kind == .leases ? .leases : .inspection) }

    private nonisolated static func status(of kind: Kind) -> Status {
        var status = Status()
        if kind == .server {
            let installer = MCPInstaller(program: program)
            for target in installer.targets() {
                status.agents.append(target.title)
                switch target.state {
                case .missing, .outdated:
                    status.missing.append(target.title)
                    if target.needsLink { status.link = installer.link }
                case .current: break
                case .foreign: status.foreign.append(target.title)
                }
                status.isOutdated = status.isOutdated || target.state == .outdated
                status.canRemove = status.canRemove || !target.needsLink && (target.state == .current || target.state == .outdated)
            }
        } else if kind == .hook {
            for target in HookInstaller(program: program).targets() {
                status.agents.append(target.title)
                if target.state == .missing || target.state == .outdated { status.missing.append(target.title) } else { status.canRemove = true }
                status.isOutdated = status.isOutdated || target.state == .outdated
                status.isWaiting = status.isWaiting || target.state == .waiting
            }
            status.isWaiting = status.isWaiting && status.missing.isEmpty
        } else {
            for target in skill(kind).targets() {
                status.agents += target.agents
                switch target.state {
                case .missing, .outdated: status.missing += target.agents
                case .current: break
                case .foreign: status.foreign.append(target.file)
                }
                status.isOutdated = status.isOutdated || target.state == .outdated
                status.canRemove = status.canRemove || target.state == .current || target.state == .outdated
            }
        }
        return status
    }

    private nonisolated static func change(_ kind: Kind, isAdding: Bool) throws {
        if kind == .server {
            let installer = MCPInstaller(program: program)
            _ = try isAdding ? installer.install() : installer.remove()
        } else if kind == .hook {
            let installer = HookInstaller(program: program)
            _ = try isAdding ? installer.install() : installer.remove()
        } else {
            _ = try isAdding ? skill(kind).install() : skill(kind).remove()
        }
    }

    private func change(_ kind: Kind, isAdding: Bool) {
        // A program on a disk image or in quarantine will have another path tomorrow.
        guard !isAdding || FileManager.default.isExecutableFile(atPath: Self.program) && !Self.program.hasPrefix("/Volumes/") && !Self.program.contains("/AppTranslocation/") else {
            onProblem?("Сначала переместите Memory Lens в «Программы»: агенты запоминают, где лежит программа.")
            return
        }
        guard !isBusy else { return }
        isBusy = true
        tiles[kind]?.showProgress()
        let link = isAdding ? statuses[kind]?.link : nil
        Task {
            // The commands of the agents take a second or two.
            let problem = await Task.detached(priority: .userInitiated) { () -> String? in
                do { try Self.change(kind, isAdding: isAdding) } catch { return "\(error)" }
                return nil
            }.value
            isBusy = false
            if let problem { onProblem?(problem) }
            // Cursor shows the server and asks for itself.
            if let link, let url = URL(string: link) { NSWorkspace.shared.open(url) }
            refresh()
        }
    }

    // MARK: Menu

    private func menu(for kind: Kind) -> NSMenu {
        let menu = NSMenu(), status = statuses[kind] ?? Status()
        menu.autoenablesItems = false
        func add(_ title: String, isEnabled: Bool = true, _ action: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
            item.isEnabled = isEnabled
        }
        if kind == .server {
            add("Скопировать настройку для другого агента") { Self.copy(MCPInstaller(program: Self.program).settings) }
            add("Скопировать команду для Claude Code") { Self.copy("claude mcp add --scope user memory-lens -- \"\(Self.program)\" mcp") }
        } else if kind == .hook {
            let files = HookInstaller(program: Self.program).targets().filter { $0.state != .missing }.map { URL(fileURLWithPath: $0.file) }
            add("Показать настройки в Finder", isEnabled: !files.isEmpty) { NSWorkspace.shared.activateFileViewerSelecting(files) }
        } else {
            let files = Self.skill(kind).targets().filter { $0.state != .missing }.map { URL(fileURLWithPath: $0.file) }
            add("Показать в Finder", isEnabled: !files.isEmpty) { NSWorkspace.shared.activateFileViewerSelecting(files) }
        }
        if !status.foreign.isEmpty {
            let note = menu.addItem(withTitle: kind == .server ? "Чужой сервер с таким же именем: \(status.foreign.joined(separator: ", "))" : "Есть файл, созданный не Memory Lens. Он останется как есть", action: nil, keyEquivalent: "")
            note.isEnabled = false
        }
        menu.addItem(.separator())
        add("Удалить", isEnabled: status.canRemove) { [weak self] in self?.change(kind, isAdding: false) }
        return menu
    }

    @objc private func choose(_ sender: NSMenuItem) { (sender.representedObject as? () -> Void)?() }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One thing to add: what it is, who gets it and a button.
private final class SetupTile: NSView {
    enum State { case missing, outdated, added, foreign }

    var onAdd: (() -> Void)?
    var onMenu: (() -> NSMenu)?
    private let detail = NSTextField.label("Ищем агентов…", size: 12, color: .secondaryLabelColor)
    private let button = NSButton(title: "Добавить", target: nil, action: nil)
    private let more = NSButton(image: Icons.symbol("ellipsis", size: 13), target: nil, action: nil)
    private let progress = NSProgressIndicator()

    init(symbol: String, title: String, hint: String) {
        super.init(frame: .zero)
        let icon = NSImageView(image: Icons.symbol(symbol, size: 18)), name = NSTextField.label(title, size: 13, weight: .medium)
        icon.contentTintColor = Palette.anonymous
        toolTip = hint
        button.bezelStyle = .glass
        button.target = self
        button.action = #selector(add)
        button.setAccessibilityLabel("Добавить: \(title)")
        more.isBordered = false
        more.contentTintColor = .secondaryLabelColor
        more.target = self
        more.action = #selector(showMenu)
        more.setAccessibilityLabel("Ещё: \(title)")
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for view in [icon, text, button, progress, more] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        for field in [name, detail] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40), icon.leadingAnchor.constraint(equalTo: leadingAnchor), icon.widthAnchor.constraint(equalToConstant: 26),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), text.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8),
            button.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -4), progress.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            more.trailingAnchor.constraint(equalTo: trailingAnchor), more.widthAnchor.constraint(equalToConstant: 24),
        ])
        show("Ищем агентов…", nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Without a state there is nobody to give it to.
    func show(_ text: String, _ state: State?) {
        progress.stopAnimation(nil)
        detail.show(text)
        button.isHidden = state == nil
        button.isEnabled = state == .missing || state == .outdated
        button.title = switch state { case .outdated: "Обновить"; case .added: "Добавлено"; case .foreign: "Уже есть"; default: "Добавить" }
        button.image = button.isEnabled ? nil : Icons.symbol("checkmark", size: 11, weight: .semibold)
        button.imagePosition = button.isEnabled ? .noImage : .imageLeading
    }

    func showProgress() {
        button.isHidden = true
        progress.startAnimation(nil)
    }

    @objc private func add() { onAdd?() }
    @objc private func showMenu() { onMenu?().popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: more) }
}
