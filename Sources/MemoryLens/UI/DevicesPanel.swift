import AppKit
import CoreImage.CIFilterBuiltins
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// A sheet with a code for one more device and the list of devices that have access.
@MainActor
final class DevicesPanel: NSObject {
    private let fleet: Fleet
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 520), styleMask: [.titled],
                                backing: .buffered, defer: false)
    private let code = NSImageView()
    private let note = NSTextField(wrappingLabelWithString: "Готовим код…")
    private let copyButton = NSButton(title: "Скопировать ссылку", target: nil, action: nil)
    private let list = NSStackView()
    private var link: PairingLink?

    static func show(fleet: Fleet, over window: NSWindow) {
        let panel = DevicesPanel(fleet: fleet)
        // The closure keeps the object alive for as long as the sheet is open.
        window.beginSheet(panel.panel) { _ in withExtendedLifetime(panel) {} }
        panel.load()
    }

    private init(fleet: Fleet) {
        self.fleet = fleet
        super.init()
        let title = NSTextField.label("Подключить iPhone, iPad или Mac", size: 15, weight: .semibold)
        code.wantsLayer = true
        code.layer?.backgroundColor = .white
        code.layer?.cornerRadius = 14
        code.imageScaling = .scaleProportionallyUpOrDown
        note.alignment = .center
        note.textColor = .secondaryLabelColor
        copyButton.target = self
        copyButton.action = #selector(copyLink)
        copyButton.isEnabled = false
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        let done = NSButton(title: "Готово", target: self, action: #selector(close))
        done.keyEquivalent = "\r"
        let heading = NSTextField.label("Устройства с доступом", size: 12, weight: .semibold)
        let stack = NSStackView(views: [title, code, note, copyButton, heading, list, done])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(20, after: copyButton)
        let view = NSView()
        view.pinned(stack, insets: NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24))
        NSLayoutConstraint.activate([
            code.widthAnchor.constraint(equalToConstant: 250), code.heightAnchor.constraint(equalToConstant: 250),
            note.widthAnchor.constraint(equalToConstant: 350), list.widthAnchor.constraint(equalToConstant: 350),
        ])
        panel.contentView = view
        reloadDevices()
    }

    private func load() {
        Task {
            do {
                let link = try await fleet.invitation()
                self.link = link
                code.image = Self.image(for: link.text)
                copyButton.isEnabled = true
                note.stringValue = "Наведите камеру iPhone или iPad с установленным Memory Lens. Устройство увидит все компьютеры. Код действует 10 минут и срабатывает один раз."
            } catch {
                let home = fleet.home.flatMap { fleet.machine($0)?.name }
                note.stringValue = home.map { "«\($0)» хранит общий список, но сейчас не отвечает. Включите его или сделайте домом другой компьютер." }
                    ?? "Сначала добавьте хотя бы один компьютер."
            }
        }
    }

    private func reloadDevices() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for device in fleet.devices {
            let isOwn = device.key == fleet.publicKey
            let name = NSTextField.label(isOwn ? "\(device.name) (этот Mac)" : device.name, size: 13)
            let row = NSStackView(views: [name, NSView()])
            if !isOwn {
                let button = NSButton(title: "Закрыть доступ", target: self, action: #selector(revoke(_:)))
                button.controlSize = .small
                button.identifier = NSUserInterfaceItemIdentifier(Hex.encode(device.key))
                row.addArrangedSubview(button)
            }
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    @objc private func revoke(_ sender: NSButton) {
        guard let device = fleet.devices.first(where: { Hex.encode($0.key) == sender.identifier?.rawValue }) else { return }
        let alert = NSAlert()
        alert.messageText = "Закрыть доступ для «\(device.name)»?"
        alert.informativeText = "Устройство перестанет видеть все компьютеры. Выключенные узнают об этом, когда включатся."
        alert.addButton(withTitle: "Закрыть доступ").hasDestructiveAction = true
        alert.addButton(withTitle: "Отменить")
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            fleet.revoke(device)
            sender.isEnabled = false
            sender.title = "Доступ закрыт"
        }
    }

    @objc private func copyLink() {
        guard let link else { return }
        NSPasteboard.general.clearContents()
        // Asks clipboard managers not to keep a link that grants access.
        NSPasteboard.general.setString(link.text, forType: .string)
        NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    @objc private func close() { panel.sheetParent?.endSheet(panel) }

    private static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage else { return nil }
        // Whole modules stay sharp, and the margin is the quiet zone scanners need.
        let representation = NSCIImageRep(ciImage: output.transformed(by: CGAffineTransform(scaleX: 8, y: 8)))
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}
