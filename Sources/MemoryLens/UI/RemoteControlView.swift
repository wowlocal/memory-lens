import AppKit
import LensWire
import MemoryLensFleet
import MemoryLensCore
import Observation

/// One sheet for the two independent permissions. An action can open it with
/// one request already in flight. Approval never repeats the original action.
@MainActor final class RemoteControlView: NSView {
    private let machine: RemoteMachine
    private let states = ControlScope.allCases.map { _ in NSTextField.label(size: 12, color: .secondaryLabelColor) }
    private let details = ControlScope.allCases.map { NSTextField(wrappingLabelWithString: $0.purpose) }
    private let actions = ControlScope.allCases.map { _ in NSButton() }
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private var sending = Set<ControlScope>()
    private var problem: String?
    private var copied: (scope: ControlScope, code: String, kind: ApprovalCommand)?
    private var resetCopy: Task<Void, Never>?

    static func show(_ machine: RemoteMachine, over window: NSWindow, asking scope: ControlScope? = nil) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Доступ к «\(machine.name)»"
        alert.informativeText = "Каждое право действует только с этого устройства. Подтверждение и отзыв — на управляемом компьютере."
        let view = RemoteControlView(machine)
        alert.accessoryView = view
        alert.addButton(withTitle: "Готово")
        alert.beginSheetModal(for: window)
        if let scope, machine.control?[scope] == .off || machine.control?[scope] == .denied { view.ask(scope) }
    }

    init(_ machine: RemoteMachine) {
        self.machine = machine
        super.init(frame: NSRect(x: 0, y: 0, width: 488, height: 242))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        for (index, scope) in ControlScope.allCases.enumerated() {
            let symbol = scope == .processes ? "xmark.circle" : "trash"
            let icon = NSImageView(image: Icons.symbol(symbol, size: 20))
            icon.contentTintColor = .secondaryLabelColor
            let title = NSTextField.label(scope.title, size: 13, weight: .semibold)
            let detail = details[index]
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            detail.preferredMaxLayoutWidth = 240
            detail.maximumNumberOfLines = 2
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            states[index].isSelectable = true
            states[index].lineBreakMode = .byTruncatingMiddle
            states[index].setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let labels = NSStackView(views: [title, detail, states[index]])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 3
            let button = actions[index]
            button.tag = index
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(activate(_:))
            let row = NSStackView(views: [icon, labels, NSView(), button])
            row.alignment = .centerY
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            labels.widthAnchor.constraint(equalToConstant: 242).isActive = true
            detail.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor).isActive = true
            states[index].widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor).isActive = true
            let line = NSBox()
            line.boxType = .separator
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        explanation.font = .systemFont(ofSize: 12)
        explanation.textColor = .secondaryLabelColor
        explanation.isSelectable = true
        explanation.preferredMaxLayoutWidth = frame.width
        stack.addArrangedSubview(explanation)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), explanation.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func observe() {
        withObservationTracking {
            render()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func render() {
        let control = machine.control
        var waiting = false
        for (index, scope) in ControlScope.allCases.enumerated() {
            let button = actions[index]
            let permission = control?[scope]
            let folder = scope == .files ? control?.folder : nil
            let state = states[index]
            state.show(permission?.label ?? "Недоступно")
            details[index].show(folder ?? scope.purpose)
            details[index].toolTip = folder
            state.toolTip = [permission?.label, folder].compactMap { $0 }.joined(separator: "\n")
            button.image = nil
            button.imagePosition = .noImage
            button.toolTip = nil
            button.isEnabled = false
            state.textColor = .secondaryLabelColor
            switch permission {
            case .off:
                button.title = sending.contains(scope) ? "Отправляем…" : "Запросить"
                button.isEnabled = !sending.contains(scope)
            case let .pending(code):
                let done = copied?.scope == scope && copied?.code == code
                button.title = done ? "Скопировано" : "Скопировать команду"
                button.image = Icons.symbol(done ? "checkmark" : "chevron.down", size: 11, weight: .semibold)
                button.imagePosition = .imageTrailing
                button.toolTip = "На час, до отзыва или только код"
                button.isEnabled = true
                waiting = true
            case .allowed:
                state.textColor = .labelColor
                button.title = folder == nil ? "Разрешено" : "Скопировать путь"
                button.isEnabled = folder != nil
            case .denied:
                button.title = sending.contains(scope) ? "Отправляем…" : "Запросить снова"
                button.isEnabled = !sending.contains(scope)
                state.toolTip = permission?.label
                state.show("Отклонено · повтор без уведомления")
            case nil: button.title = "Нет связи"
            }
            button.setAccessibilityLabel("\(scope.title). \(button.title)")
        }
        if let problem { explanation.stringValue = problem }
        else if !machine.isOnline { explanation.stringValue = "Дождитесь подключения к компьютеру." }
        else if control == nil { explanation.stringValue = "Нужен пользовательский Tyto Agent 2.9.3 или новее на Mac или Linux." }
        else if waiting {
            if let copied, control?[copied.scope] == .pending(code: copied.code), copied.kind != .code {
                explanation.stringValue = "Вставьте команду на управляемом компьютере. " +
                    (copied.scope == .files ? "Выберите папку по номеру. " : "") +
                    "Подтвердите отдельно. Не вводите пароль в Tyto."
            } else {
                explanation.stringValue = "Запрос действует 10 минут. Сверьте код и скопируйте команду для терминала на том компьютере. На Mac запросы доступны под щитом в строке меню."
            }
        } else {
            explanation.stringValue = machine.system == .linux
                ? "Для проверки прав выполните tyto-agent control list в терминале управляемого компьютера."
                : "На управляемом Mac откройте Tyto → Доступ к этому Mac или выполните tyto-agent control list в терминале."
        }
    }

    @objc private func activate(_ sender: NSButton) {
        let scope = ControlScope.allCases[sender.tag]
        switch machine.control?[scope] {
        case .off, .denied: ask(scope)
        case let .pending(code):
            let menu = NSMenu()
            menu.addItem(.sectionHeader(title: "Скопировать команду для терминала"))
            for kind in ApprovalCommand.allCases {
                if kind == .code { menu.addItem(.separator()) }
                let item = menu.addItem(withTitle: kind.title, action: #selector(copyApproval(_:)), keyEquivalent: "")
                item.image = Icons.symbol(kind.symbol, size: 14)
                item.target = self
                item.representedObject = (scope, code, kind)
                item.toolTip = kind.text(for: .pending(code: code))
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
        case .allowed: if let folder = machine.control?.folder, scope == .files { copyText(folder) }
        default: break
        }
    }

    @objc private func copyApproval(_ item: NSMenuItem) {
        guard let (scope, code, kind) = item.representedObject as? (ControlScope, String, ApprovalCommand),
              machine.isOnline, machine.control?[scope] == .pending(code: code),
              let command = kind.text(for: machine.control?[scope]) else { return }
        copyText(command)
        copied = (scope, code, kind)
        render()
        resetCopy?.cancel()
        resetCopy = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.copied = nil
            self?.render()
        }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func ask(_ scope: ControlScope) {
        guard sending.insert(scope).inserted else { return }
        problem = nil
        render()
        Task {
            defer { sending.remove(scope); render() }
            do { try await machine.askForControl(scope) }
            catch { problem = ControlFailure.message(error) }
        }
    }
}
