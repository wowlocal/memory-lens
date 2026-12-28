import AppKit
import LensWire
import MemoryLensCore

/// Leads through letting Tyto read all folders. macOS leaves the last step to the person:
/// no program can turn this switch on by itself. The panel notices when it is on.
@MainActor
final class DiskAccessPanel: NSObject {
    /// A program that needs the access, and how to find out whether it has it.
    struct Program {
        let file: URL
        let title: String
        let purpose: String
        let check: @MainActor () async -> Bool
    }

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    private var rows: [(program: Program, row: AccessProgramRow)] = []
    private let result = NSTextField.label(size: 13, color: .secondaryLabelColor)
    private let done = NSButton(title: "Готово", target: nil, action: nil)
    private var watcher: Task<Void, Never>?
    private var remotePath = ""
    private var remoteCheck: (() async -> Bool)?

    private static let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// For this Mac: the app itself, and the agent if it is installed.
    static func showLocal(over window: NSWindow, onEnd: @escaping () -> Void) {
        var programs = [Program(file: Bundle.main.bundleURL, title: "Tyto", purpose: "для этого окна") { await LocalAgent.hasDiskAccess() }]
        if let agent = LocalAgent.installedItem {
            programs.append(Program(file: agent, title: agent.pathExtension == "app" ? "Tyto Agent" : agent.lastPathComponent,
                                    purpose: "для ваших других устройств") { await LocalAgent.agentHasDiskAccess() })
        }
        DiskAccessPanel(programs: programs).show(over: window, onEnd: onEnd)
    }

    static func showRemote(_ name: String, path: String, over window: NSWindow, check: @escaping () async -> Bool, onEnd: @escaping () -> Void) {
        DiskAccessPanel(machine: name, path: path, check: check).show(over: window, onEnd: onEnd)
    }

    private init(programs: [Program]) {
        super.init()
        rows = programs.map { ($0, AccessProgramRow($0)) }
        let list = NSStackView(views: rows.map(\.row))
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        let open = NSButton(title: "Открыть настройки", target: self, action: #selector(openSettings))
        fill([
            step(1, "Откройте «Полный доступ к диску»", "Системные настройки → Конфиденциальность и безопасность", open),
            step(2, programs.count > 1 ? "Перетащите обе программы в список" : "Перетащите программу в список", "Прямо отсюда, мышью. Если программа уже в списке, этот шаг не нужен.", list),
            step(3, programs.count > 1 ? "Включите переключатели" : "Включите переключатель", "macOS спросит пароль и может предложить перезапустить Tyto. Соглашайтесь."),
        ], buttons: [done])
        for (program, row) in rows { list.setAccessibilityLabel(program.title); row.widthAnchor.constraint(equalToConstant: 420).isActive = true }
    }

    private init(machine: String, path: String, check: @escaping () async -> Bool) {
        super.init()
        remotePath = path
        remoteCheck = check
        let place = NSTextField.label(path, size: 12, color: .secondaryLabelColor)
        place.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        place.lineBreakMode = .byTruncatingMiddle
        place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copy = NSButton(title: "Скопировать", target: self, action: #selector(copyPath))
        let again = NSButton(title: "Проверить", target: self, action: #selector(checkRemote))
        fill([
            step(1, "На «\(machine)» откройте «Полный доступ к диску»", DiskAccessSteps.open),
            step(2, "Добавьте агент", DiskAccessSteps.add, NSStackView(views: [place, copy])),
            step(3, "Включите переключатель агента", DiskAccessSteps.turnOn),
        ], buttons: [again, done])
    }

    private func fill(_ steps: [NSView], buttons: [NSButton]) {
        let title = NSTextField.label("Доступ ко всем папкам", size: 20, weight: .semibold)
        let why = NSTextField(wrappingLabelWithString: DiskAccessSteps.why)
        why.textColor = .secondaryLabelColor
        done.target = self
        done.action = #selector(close)
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [result, NSView()] + buttons)
        let stack = NSStackView(views: [title, why] + steps + [footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.setCustomSpacing(6, after: title)
        let view = NSView()
        view.pinned(stack, insets: NSEdgeInsets(top: 24, left: 26, bottom: 20, right: 26))
        why.widthAnchor.constraint(equalToConstant: 468).isActive = true
        footer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        panel.contentView = view
    }

    private func step(_ number: Int, _ title: String, _ detail: String, _ control: NSView? = nil) -> NSView {
        let badge = NSImageView(image: Icons.symbol("\(number).circle.fill", size: 22))
        badge.contentTintColor = .controlAccentColor
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let note = NSTextField(wrappingLabelWithString: detail)
        note.textColor = .secondaryLabelColor
        note.widthAnchor.constraint(equalToConstant: 426).isActive = true
        let text = NSStackView(views: [NSTextField.label(title, size: 14, weight: .semibold), note] + [control].compactMap { $0 })
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        if control != nil { text.setCustomSpacing(10, after: note) }
        let row = NSStackView(views: [badge, text])
        row.alignment = .top
        row.spacing = 12
        return row
    }

    private func show(over window: NSWindow, onEnd: @escaping () -> Void) {
        window.beginSheet(panel) { _ in
            withExtendedLifetime(self) { self.watcher?.cancel() }
            onEnd()
        }
        // The panel looks for itself while it is open, so nobody has to press anything.
        if !rows.isEmpty {
            watcher = Task { [weak self] in
                while !Task.isCancelled, let self {
                    await checkPrograms()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private func checkPrograms() async {
        var open = 0
        for (program, row) in rows {
            row.isAllowed = await program.check()
            if row.isAllowed { open += 1 }
        }
        result.show(open == rows.count ? "Готово: доступ есть" : "Ждём доступа… Уже включили? Перезапустите Tyto")
    }

    @objc private func openSettings() { NSWorkspace.shared.open(Self.settings) }

    @objc private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(remotePath, forType: .string)
        result.show("Путь скопирован")
    }

    @objc private func checkRemote() {
        result.show("Проверяем…")
        Task { result.show(await remoteCheck?() == true ? "Готово: доступ есть" : "Доступа пока нет") }
    }

    @objc private func close() { panel.sheetParent?.endSheet(panel) }
}

/// One program to drag into System Settings, with a mark once macOS lets it in.
private final class AccessProgramRow: NSView, NSDraggingSource {
    private let file: URL
    private let icon = NSImageView()
    private let mark = NSImageView(image: Icons.symbol("circle.dashed", size: 17))

    var isAllowed = false {
        didSet {
            guard isAllowed != oldValue else { return }
            mark.image = Icons.symbol(isAllowed ? "checkmark.circle.fill" : "circle.dashed", size: 17)
            mark.contentTintColor = isAllowed ? .systemGreen : .tertiaryLabelColor
            setAccessibilityValue(isAllowed ? "Доступ есть" : "Доступа нет")
        }
    }

    init(_ program: DiskAccessPanel.Program) {
        file = program.file
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        icon.image = NSWorkspace.shared.icon(forFile: file.path)
        mark.contentTintColor = .tertiaryLabelColor
        let text = NSStackView(views: [NSTextField.label(program.title, size: 13, weight: .medium), NSTextField.label(program.purpose, size: 12, color: .secondaryLabelColor)])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [icon, text, NSView(), mark])
        row.spacing = 10
        pinned(row, insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 12))
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 32), icon.heightAnchor.constraint(equalToConstant: 32)])
        toolTip = "Перетащите в список «Полный доступ к диску»"
        setAccessibilityElement(true)
        setAccessibilityLabel("\(program.title), \(program.purpose)")
        setAccessibilityValue("Доступа нет")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() { layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor }
    override var wantsUpdateLayer: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    // The whole row is the handle, also its icon and texts.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        item.setDraggingFrame(convert(icon.bounds, from: icon), contents: icon.image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { [.copy, .link, .generic] }
}
