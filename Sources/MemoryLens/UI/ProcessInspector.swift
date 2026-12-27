import AppKit
import MemoryLensCore

@MainActor
final class ProcessInspector: NSObject, NSPopoverDelegate {
    /// Reads a process of the machine the window shows.
    var read: @MainActor (Int32) async -> ProcessInspection? = { _ in nil }
    /// Paths of another machine cannot be shown in Finder.
    var isLocal = true

    private let popover = NSPopover()
    private let content = NSStackView()
    private let name = NSTextField.label(size: 16, weight: .semibold)
    private let subtitle = NSTextField.label(size: 11, color: .secondaryLabelColor, monospacedDigits: true)
    private let status = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let parent = Field("Родитель")
    private let started = Field("Запущен")
    private let executable = Field("Исполняемый файл")
    private let subtype = Field("Подтип")
    private let profile = Field("Папка профиля")
    private let port = Field("Порт отладки")
    private let finderActions = NSStackView()
    private let revealExecutableButton = NSButton(title: "Показать файл в Finder", target: nil, action: nil)
    private let revealProfileButton = NSButton(title: "Показать профиль в Finder", target: nil, action: nil)
    private let width: CGFloat = 490
    private var executablePath: String?
    private var profileDirectory: String?
    private var loading: Task<Void, Never>?

    override init() {
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        revealExecutableButton.action = #selector(revealExecutable)
        revealProfileButton.action = #selector(revealProfile)
        [revealExecutableButton, revealProfileButton].forEach { button in
            button.target = self
            button.controlSize = .small
            finderActions.addArrangedSubview(button)
        }
        [name, subtitle, parent, started, executable, subtype, profile, port, status, finderActions].forEach {
            content.addArrangedSubview($0)
        }
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(11, after: subtitle)
        let view = NSView()
        view.pinned(content, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        let controller = NSViewController()
        controller.view = view
        popover.contentViewController = controller
    }

    func show(_ process: ProcessMemory, anchoredTo anchor: NSView) {
        guard let container = anchor.window?.contentView else { return }
        loading?.cancel()
        name.stringValue = process.name
        name.toolTip = process.name
        subtitle.stringValue = "PID \(process.id)"
        subtitle.toolTip = nil
        if let parentPID = process.parentPID {
            parent.show(process.parentName.map { "\($0) · \(parentPID)" } ?? "PID \(parentPID)")
        } else {
            parent.show(nil)
        }
        updateFields(nil)
        status.stringValue = "Читаем сведения о запуске…"
        status.isHidden = false
        resize()
        if !popover.isShown {
            let button = container.convert(anchor.bounds, from: anchor)
            let horizontalInset = min(width / 2 + 12, container.bounds.width / 2)
            let center = min(max(button.midX, container.bounds.minX + horizontalInset),
                             container.bounds.maxX - horizontalInset)
            let position = NSRect(x: center, y: button.minY, width: 1, height: button.height)
            popover.show(relativeTo: position, of: container, preferredEdge: .maxY)
        }

        let pid = process.id
        loading = Task { [weak self, read] in
            let inspection = await read(pid)
            guard !Task.isCancelled, let self else { return }
            updateFields(inspection)
            if let role = inspection?.options.role {
                subtitle.stringValue = "PID \(pid) · \(roleTitle(role))"
                subtitle.toolTip = "--type=\(role.rawValue)"
            } else {
                subtitle.toolTip = nil
            }
            status.stringValue = "Сведения о запуске недоступны"
            status.isHidden = inspection != nil
            resize()
        }
    }

    func close() {
        loading?.cancel()
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        loading?.cancel()
    }

    private func updateFields(_ inspection: ProcessInspection?) {
        executablePath = inspection?.executablePath
        profileDirectory = inspection?.options.browserProfile
        executable.show(executablePath)
        started.show(inspection?.startedAt?.formatted(.dateTime.day().month().year().hour().minute().second()
            .locale(Locale(identifier: "ru_RU"))))
        subtype.show(inspection?.options.utilitySubtype)
        profile.show(profileDirectory)
        port.show(inspection?.options.debuggingPort.map { $0 == 0 ? "Автовыбор" : String($0) })
        revealExecutableButton.isHidden = executablePath == nil
        revealProfileButton.isHidden = profileDirectory == nil
        finderActions.isHidden = !isLocal || (executablePath == nil && profileDirectory == nil)
    }

    private func resize() {
        popover.contentSize = NSSize(width: width, height: ceil(content.fittingSize.height) + 28)
    }

    private func roleTitle(_ role: ProcessInspection.LaunchOptions.Role) -> String {
        switch role {
        case .gpu: "GPU-процесс"
        case .renderer: "Рендерер веб-контента"
        case .utility: "Служебный процесс"
        }
    }

    @objc private func revealExecutable() {
        guard let executablePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: executablePath)])
    }

    @objc private func revealProfile() {
        guard let profileDirectory else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: profileDirectory, isDirectory: true)])
    }
}

private final class Field: NSStackView {
    private let value = NSTextField.label(size: 11)

    init(_ title: String) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 1
        addArrangedSubview(NSTextField.label(title, size: 10, color: .secondaryLabelColor))
        addArrangedSubview(value)
        value.isSelectable = true
        value.lineBreakMode = .byTruncatingMiddle
        value.widthAnchor.constraint(lessThanOrEqualToConstant: 458).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String?) {
        value.stringValue = text ?? ""
        value.toolTip = text
        isHidden = text == nil
    }
}
