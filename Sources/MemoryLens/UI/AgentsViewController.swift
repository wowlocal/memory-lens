import AppKit
import LensWire
import LensWork
import MemoryLensCore

extension CodingAgent {
    static func color(of id: String) -> NSColor {
        switch CodingAgent(rawValue: id) {
        case .claude: .systemOrange
        case .codex: .systemTeal
        case .gemini: .systemBlue
        case .cursor: .systemPurple
        case .openCode: .systemGreen
        case .copilot: .systemIndigo
        case .droid: .systemPink
        case .aider: .systemMint
        case nil: .systemGray
        }
    }
}

/// Which coding agent works on what, what it uses and what it holds.
@MainActor
final class AgentsViewController: NSViewController {
    private let monitor: any MachineMonitor
    private let total = NSTextField.label(size: 26, weight: .semibold, monospacedDigits: true)
    private let share = NSTextField.label(size: 13, color: .secondaryLabelColor, monospacedDigits: true)
    private let bar = WorkBar()
    /// Only on this Mac: elsewhere the agent there has the same commands.
    private lazy var setup = monitor.isLocal ? AgentSetupView() : nil
    private let agents = WorkListView(title: "Агенты")
    private let resources = WorkListView(title: "Общие ресурсы")
    private let limits = NSTextField.label("Часть агентов запущена другим пользователем: их папки и аренды отсюда не видны.", size: 12, color: .secondaryLabelColor)
    private let empty = NSStackView()
    private let emptyTitle = NSTextField.label(size: 22, weight: .semibold)
    private let emptyText = NSTextField(wrappingLabelWithString: "")
    private var cards: [NSView] = []
    private var bottom = NSLayoutConstraint()
    private var gap: CGFloat = 18
    private var board: WorkBoard?
    private var measurement: Task<Void, Never>?

    init(monitor: any MachineMonitor) {
        self.monitor = monitor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let numbers = NSView()
        for view in [total, share] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            numbers.addSubview(view)
        }
        share.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            total.topAnchor.constraint(equalTo: numbers.topAnchor), total.bottomAnchor.constraint(equalTo: numbers.bottomAnchor),
            total.leadingAnchor.constraint(equalTo: numbers.leadingAnchor),
            share.leadingAnchor.constraint(equalTo: total.trailingAnchor, constant: 8), share.firstBaselineAnchor.constraint(equalTo: total.firstBaselineAnchor),
            share.trailingAnchor.constraint(lessThanOrEqualTo: numbers.trailingAnchor),
        ])
        let copy = NSButton(title: "Скопировать сводку", image: Icons.symbol("doc.on.doc", size: 12),
                            target: self, action: #selector(copySummary))
        copy.bezelStyle = .glass
        copy.imagePosition = .imageLeading
        copy.setContentHuggingPriority(.required, for: .horizontal)
        copy.setContentHuggingPriority(.required, for: .vertical)
        let heading = NSStackView(views: [NSTextField.label("Память агентов", size: 13, weight: .medium, color: .secondaryLabelColor),
                                          NSView(), copy])
        // The flexible spacer must expand horizontally only. Otherwise the heading
        // can take all the height available to the two scroll views below it.
        heading.alignment = .centerY
        heading.heightAnchor.constraint(equalTo: copy.heightAnchor).isActive = true
        let header = NSStackView(views: [heading, numbers, bar])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.setCustomSpacing(10, after: numbers)
        // The lists take the rest of the height.
        header.setHuggingPriority(.required, for: .vertical)
        for view in [heading, numbers, bar] as [NSView] { view.widthAnchor.constraint(equalTo: header.widthAnchor).isActive = true }

        let top = GlassCard(content: header), left = GlassCard(content: agents), right = GlassCard(content: resources)
        let backdrop = AmbientBackgroundView()
        emptyText.alignment = .center
        emptyText.textColor = .secondaryLabelColor
        emptyText.font = .systemFont(ofSize: 14)
        emptyText.preferredMaxLayoutWidth = 460
        emptyText.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        let picture = NSImageView(image: Icons.symbol(MachineSection.agents.symbol, size: 40, weight: .light))
        picture.contentTintColor = .secondaryLabelColor
        [picture, emptyTitle, emptyText].forEach(empty.addArrangedSubview)
        empty.orientation = .vertical
        empty.spacing = 10
        empty.setCustomSpacing(16, after: picture)

        for view in [top, left, right, limits, empty] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(view)
        }
        let safe = backdrop.safeAreaLayoutGuide
        // The cards end above the strip with the skills, if there is one.
        var floor = safe.bottomAnchor
        if let setup {
            let strip = GlassCard(content: setup, padding: NSEdgeInsets(top: 10, left: 18, bottom: 10, right: 12))
            backdrop.addSubview(strip)
            NSLayoutConstraint.activate([
                strip.leadingAnchor.constraint(equalTo: top.leadingAnchor), strip.trailingAnchor.constraint(equalTo: top.trailingAnchor),
                strip.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
            ])
            floor = strip.topAnchor
            setup.onProblem = { [weak self] in self?.report($0) }
        }
        gap = setup == nil ? 18 : 14
        bottom = right.bottomAnchor.constraint(equalTo: floor, constant: -gap)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10), top.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            top.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            left.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 14), left.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            left.bottomAnchor.constraint(equalTo: right.bottomAnchor), left.widthAnchor.constraint(equalTo: right.widthAnchor, multiplier: 1.25),
            right.topAnchor.constraint(equalTo: left.topAnchor), right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 14),
            right.trailingAnchor.constraint(equalTo: top.trailingAnchor), bottom,
            limits.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 4), limits.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor),
            limits.bottomAnchor.constraint(equalTo: floor, constant: -10),
            empty.centerXAnchor.constraint(equalTo: safe.centerXAnchor), empty.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
        ])
        view = backdrop
        cards = [top, left, right]
        agents.onMenu = { [weak self] in self?.agentMenu(for: $0) }
        resources.onMenu = { [weak self] in self?.menu(for: $0) }
        show(nil, memory: nil)
    }

    func activate() { setup?.refresh() }

    func update(_ report: WorkReport?, snapshot: ProcessSnapshot?, memory: PhysicalMemory?) {
        measurement?.cancel()
        guard let report, let snapshot else { return show(nil, memory: memory) }
        measurement = Task { [weak self] in
            guard let board = await WorkBoard.make(report, snapshot: snapshot), !Task.isCancelled else { return }
            self?.show(board, memory: memory)
        }
    }

    private func show(_ board: WorkBoard?, memory: PhysicalMemory?) {
        guard board != self.board || board == nil else { return }
        self.board = board
        let isEmpty = board?.isEmpty ?? true
        cards.forEach { $0.isHidden = isEmpty }
        empty.isHidden = !isEmpty
        limits.isHidden = isEmpty || board?.isLimited != true
        bottom.constant = limits.isHidden ? -gap : -36
        guard let board, !isEmpty else { return showEmpty(isKnown: board != nil) }

        total.show(Format.bytes(board.agentMemory))
        let part = memory.map { ", это \(Format.percent((Double(board.agentMemory) / Double(max(1, $0.total)) * 100).rounded() / 100)) всей RAM" } ?? ""
        let devices = board.deviceMemory > 0 ? " · симуляторы и эмуляторы ещё \(Format.bytes(board.deviceMemory))" : ""
        share.show("\(Format.plural(board.agents.count, "агент", "агента", "агентов"))\(part)\(devices)")
        bar.show(board, total: memory?.total)

        agents.show(board.agents.map(WorkRow.init), and: board.leftovers.map(WorkRow.init), titled: "Осталось без агента",
                    placeholder: "Сейчас агентов нет.")
        resources.show(board.resources.map(WorkRow.init), placeholder: "Нет активных аренд, симуляторов или портов агентов.\n\nЗагрузка слева считается по процессам. Прочерк означает, что замера нет. Если агент не назвал задачу, показана его папка.\n\nАренда появится, когда агент запросит её на компьютере, где работает.")
    }

    private func showEmpty(isKnown: Bool) {
        if let problem = monitor.workProblem {
            emptyTitle.stringValue = "Нужно обновление"
            emptyText.stringValue = problem
        } else if !isKnown {
            emptyTitle.stringValue = "Ищем агентов…"
            emptyText.stringValue = ""
        } else {
            emptyTitle.stringValue = "Сейчас агентов нет"
            emptyText.stringValue = "Здесь появятся Claude Code, Codex, Gemini CLI и другие: сколько памяти занимает каждый, какие порты и симуляторы у него и над чем он работает."
                + (monitor.isLocal ? " Чтобы агенты называли задачи и не мешали друг другу, добавьте им навык или MCP-сервер внизу."
                    : " Чтобы агенты называли задачи и не мешали друг другу, выполните там tyto-agent skill install или tyto-agent mcp install.")
        }
    }

    // MARK: Copy

    @objc private func copySummary() {
        guard let board else { return }
        write(board.summary(machine: view.window?.title ?? "Этот Mac"))
    }

    private func agentMenu(for id: String) -> NSMenu? {
        guard let board, let agent = board.agents.first(where: { $0.id == id })
                ?? board.leftovers.first(where: { $0.id == id }) else { return nil }
        return copyMenu(agent.copyActions)
    }

    private func copyMenu(_ actions: [WorkCopy]) -> NSMenu {
        let menu = NSMenu()
        for action in actions {
            let item = menu.addItem(withTitle: action.title, action: #selector(copyEntry(_:)), keyEquivalent: "")
            item.target = self
            item.image = Icons.symbol(action.symbol, size: 13)
            item.representedObject = action
        }
        return menu
    }

    @objc private func copyEntry(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? WorkCopy else { return }
        write(action.text())
    }

    private func write(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Leases

    /// Only a local lease can be released. Any machine can be copied.
    private func menu(for id: String) -> NSMenu? {
        guard let resource = board?.resources.first(where: { $0.id == id }) else { return nil }
        let menu = copyMenu(resource.copyActions)
        let claims = (resource.users + resource.waiting).filter { $0.claim != nil }
        guard monitor.isLocal, !claims.isEmpty else { return menu }
        menu.addItem(.separator())
        for user in claims {
            let isWaiting = resource.waiting.contains(user)
            let item = menu.addItem(withTitle: "\(isWaiting ? "Убрать из очереди" : "Снять аренду"): \(user.who)…", action: #selector(askToFree(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (resource, user, isWaiting)
        }
        return menu
    }

    @objc private func askToFree(_ sender: NSMenuItem) {
        guard let window = view.window, let (resource, user, isWaiting) = sender.representedObject as? (WorkBoard.Resource, WorkBoard.User, Bool), let claim = user.claim else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isWaiting ? "Убрать \(user.who) из очереди на «\(resource.title)»?" : "Снять аренду «\(resource.title)»?"
        alert.informativeText = isWaiting ? "Агент узнает, что не дождался, и решит сам, что делать дальше."
            : "\(user.who)\(user.task.map { " занимает его для задачи «\($0)»" } ?? " его занимает"). Программы продолжат работать, но ресурс сможет занять другой агент. \(user.who) узнает об этом при следующем обращении."
        alert.addButton(withTitle: isWaiting ? "Убрать" : "Снять аренду").hasDestructiveAction = true
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                do { try LeaseBook().free(claim, by: "the person, in Tyto") } catch { self?.report("\(error)") }
                self?.monitor.refreshNow()
            }
        }
    }

    private func report(_ problem: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Не получилось"
        alert.informativeText = problem
        alert.beginSheetModal(for: window)
    }
}
