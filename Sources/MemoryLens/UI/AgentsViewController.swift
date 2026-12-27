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
    private let skill = NSButton()
    private let agents = WorkListView(title: "Агенты")
    private let resources = WorkListView(title: "Общие ресурсы")
    private let limits = NSTextField.label("Часть агентов запущена другим пользователем: их папки и аренды отсюда не видны.", size: 12, color: .secondaryLabelColor)
    private let empty = NSStackView()
    private let emptyTitle = NSTextField.label(size: 22, weight: .semibold)
    private let emptyText = NSTextField(wrappingLabelWithString: "")
    private let emptyButton = NSButton()
    private var cards: [NSView] = []
    private var bottom = NSLayoutConstraint()
    private var board: WorkBoard?

    init(monitor: any MachineMonitor) {
        self.monitor = monitor
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        for button in [skill, emptyButton] {
            button.bezelStyle = .glass
            button.target = self
            button.action = #selector(offerSkill)
            button.isHidden = !monitor.isLocal
        }
        emptyButton.controlSize = .large

        let numbers = NSView()
        for view in [total, share, skill] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            numbers.addSubview(view)
        }
        share.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            total.topAnchor.constraint(equalTo: numbers.topAnchor), total.bottomAnchor.constraint(equalTo: numbers.bottomAnchor),
            total.leadingAnchor.constraint(equalTo: numbers.leadingAnchor),
            share.leadingAnchor.constraint(equalTo: total.trailingAnchor, constant: 8), share.firstBaselineAnchor.constraint(equalTo: total.firstBaselineAnchor),
            skill.leadingAnchor.constraint(greaterThanOrEqualTo: share.trailingAnchor, constant: 12),
            skill.trailingAnchor.constraint(equalTo: numbers.trailingAnchor), skill.centerYAnchor.constraint(equalTo: total.centerYAnchor),
        ])
        let header = NSStackView(views: [NSTextField.label("Память агентов", size: 13, weight: .medium, color: .secondaryLabelColor), numbers, bar])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.setCustomSpacing(10, after: numbers)
        // The lists take the rest of the height.
        header.setHuggingPriority(.required, for: .vertical)
        for view in [numbers, bar] as [NSView] { view.widthAnchor.constraint(equalTo: header.widthAnchor).isActive = true }

        let top = GlassCard(content: header), left = GlassCard(content: agents), right = GlassCard(content: resources)
        let backdrop = AmbientBackgroundView()
        emptyText.alignment = .center
        emptyText.textColor = .secondaryLabelColor
        emptyText.font = .systemFont(ofSize: 14)
        emptyText.preferredMaxLayoutWidth = 460
        emptyText.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        let picture = NSImageView(image: Icons.symbol(MachineSection.agents.symbol, size: 40, weight: .light))
        picture.contentTintColor = .secondaryLabelColor
        [picture, emptyTitle, emptyText, emptyButton].forEach(empty.addArrangedSubview)
        empty.orientation = .vertical
        empty.spacing = 10
        empty.setCustomSpacing(16, after: picture)
        empty.setCustomSpacing(18, after: emptyText)

        for view in [top, left, right, limits, empty] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            backdrop.addSubview(view)
        }
        let safe = backdrop.safeAreaLayoutGuide
        bottom = right.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10), top.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            top.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            left.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 14), left.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            left.bottomAnchor.constraint(equalTo: right.bottomAnchor), left.widthAnchor.constraint(equalTo: right.widthAnchor, multiplier: 1.25),
            right.topAnchor.constraint(equalTo: left.topAnchor), right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 14),
            right.trailingAnchor.constraint(equalTo: top.trailingAnchor), bottom,
            limits.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 4), limits.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor),
            limits.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            empty.centerXAnchor.constraint(equalTo: safe.centerXAnchor), empty.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
        ])
        view = backdrop
        cards = [top, left, right]
        resources.onMenu = { [weak self] in self?.menu(for: $0) }
        showSkill()
        show(nil, memory: nil)
    }

    /// The skill may have been installed or removed in a terminal meanwhile.
    func activate() { showSkill() }

    func update(_ report: WorkReport?, snapshot: ProcessSnapshot?, memory: PhysicalMemory?) {
        guard let report, let snapshot else { return show(nil, memory: memory) }
        show(WorkBoard(report, processes: snapshot.groups.flatMap(\.processes)), memory: memory)
    }

    private func show(_ board: WorkBoard?, memory: PhysicalMemory?) {
        guard board != self.board || board == nil else { return }
        self.board = board
        let isEmpty = board?.isEmpty ?? true
        cards.forEach { $0.isHidden = isEmpty }
        empty.isHidden = !isEmpty
        limits.isHidden = isEmpty || board?.isLimited != true
        bottom.constant = limits.isHidden ? -18 : -36
        guard let board, !isEmpty else { return showEmpty(isKnown: board != nil) }

        total.show(Format.bytes(board.agentMemory))
        let part = memory.map { ", это \(Format.percent((Double(board.agentMemory) / Double(max(1, $0.total)) * 100).rounded() / 100)) всей RAM" } ?? ""
        let devices = board.deviceMemory > 0 ? " · симуляторы и эмуляторы ещё \(Format.bytes(board.deviceMemory))" : ""
        share.show("\(Format.plural(board.agents.count, "агент", "агента", "агентов"))\(part)\(devices)")
        bar.show(board, total: memory?.total)

        agents.show(board.agents.map(WorkRow.init), and: board.leftovers.map(WorkRow.init), titled: "Осталось без агента",
                    placeholder: "Сейчас агентов нет.")
        resources.show(board.resources.map(WorkRow.init), placeholder: "Ничего не занято. Агент с навыком занимает симулятор, порт или сборку, пока работает с ними, а остальные ждут своей очереди.")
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
                + (monitor.isLocal ? " Чтобы агенты называли задачи и не мешали друг другу, установите им навык."
                    : " Чтобы агенты называли задачи и не мешали друг другу, выполните там memory-lens-agent skill install.")
        }
        emptyButton.isHidden = !monitor.isLocal || !isKnown
    }

    // MARK: The skill

    /// The CLI inside the app. It is what the skill tells agents to run.
    private var installer: SkillInstaller {
        SkillInstaller(program: Bundle.main.bundleURL.appending(path: "Contents/Helpers/memory-lens").path)
    }

    private func showSkill() {
        guard monitor.isLocal else { return }
        let targets = installer.targets()
        let isReady = !targets.isEmpty && targets.allSatisfy { $0.state == .current || $0.state == .foreign }
        skill.title = isReady ? "Навык установлен" : "Научить агентов делиться…"
        skill.image = Icons.symbol(isReady ? "checkmark" : "graduationcap", size: 12)
        skill.imagePosition = .imageLeading
        skill.toolTip = "Навык memory-lens-leases: агенты занимают общие ресурсы по очереди и называют задачу"
        emptyButton.title = isReady ? "Навык установлен…" : "Научить агентов делиться…"
    }

    /// Says what will be written and where before anything is.
    @objc private func offerSkill() {
        guard let window = view.window else { return }
        let installer = installer, targets = installer.targets(), alert = NSAlert()
        // A program on a disk image or in quarantine will have another path tomorrow.
        guard FileManager.default.isExecutableFile(atPath: installer.program), !installer.program.hasPrefix("/Volumes/"), !installer.program.contains("/AppTranslocation/") else {
            alert.messageText = "Сначала переместите Memory Lens в «Программы»"
            alert.informativeText = "Навык запоминает, где лежит программа. С образа диска она пропадёт."
            return alert.beginSheetModal(for: window)
        }
        guard !targets.isEmpty else {
            alert.messageText = "Агентов на этом Mac не нашлось"
            alert.informativeText = "Memory Lens ищет Claude Code, Codex, Gemini CLI, Cursor, OpenCode и Copilot по их папкам в вашей домашней папке."
            return alert.beginSheetModal(for: window)
        }
        let home = NSHomeDirectory()
        func path(_ target: SkillInstaller.Target) -> String { target.file.hasPrefix(home) ? "~" + target.file.dropFirst(home.count) : target.file }
        let fresh = targets.filter { $0.state == .missing || $0.state == .outdated }, ours = targets.filter { $0.state == .current || $0.state == .outdated }
        let foreign = targets.filter { $0.state == .foreign }
        var lines: [String] = []
        if fresh.isEmpty {
            alert.messageText = ours.isEmpty ? "Навык уже есть, но не от Memory Lens" : "Навык установлен"
            lines = ours.map { "\($0.agents.joined(separator: ", ")): \(path($0))" }
        } else {
            alert.messageText = "Научить агентов делиться ресурсами?"
            lines = ["Агенты будут занимать симуляторы, порты и тяжёлые сборки по очереди и называть свою задачу. Появится по одному файлу, настройки агентов не изменятся:", ""]
                + fresh.map { "\($0.agents.joined(separator: ", ")): \(path($0))" }
        }
        if !foreign.isEmpty { lines += ["", "Не тронем, потому что файл изменён или создан не нами:"] + foreign.map(path) }
        alert.informativeText = lines.joined(separator: "\n")
        var actions: [() throws -> Void] = []
        if !fresh.isEmpty {
            alert.addButton(withTitle: ours.isEmpty ? "Установить" : "Обновить")
            actions.append { _ = try installer.install() }
        }
        alert.addButton(withTitle: fresh.isEmpty ? "Готово" : "Отменить")
        actions.append {}
        if !ours.isEmpty {
            alert.addButton(withTitle: "Удалить навык")
            actions.append { _ = try installer.remove() }
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard let self, actions.indices.contains(index) else { return }
                do { try actions[index]() } catch { self.report(error) }
                self.showSkill()
            }
        }
    }

    // MARK: Leases

    /// Only for this Mac: other devices look, but do not touch.
    private func menu(for id: String) -> NSMenu? {
        guard monitor.isLocal, let resource = board?.resources.first(where: { $0.id == id }) else { return nil }
        let menu = NSMenu()
        for user in resource.users + resource.waiting where user.claim != nil {
            let isWaiting = resource.waiting.contains(user)
            let item = menu.addItem(withTitle: "\(isWaiting ? "Убрать из очереди" : "Снять аренду"): \(user.who)…", action: #selector(askToFree(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (resource, user, isWaiting)
        }
        return menu.items.isEmpty ? nil : menu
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
                do { try LeaseBook().free(claim, by: "the person, in Memory Lens") } catch { self?.report(error) }
                self?.monitor.refreshNow()
            }
        }
    }

    private func report(_ error: any Error) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Не получилось"
        alert.informativeText = "\(error)"
        alert.beginSheetModal(for: window)
    }
}
