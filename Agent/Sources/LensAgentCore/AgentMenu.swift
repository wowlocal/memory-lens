#if os(macOS)
import AppKit
import LensWire
import SystemConfiguration

/// A separate accessory process owns the menu, so the sampling loop never
/// waits for AppKit. Its lifetime and state directory belong to the agent.
@MainActor final class AgentMenu: NSObject, NSMenuDelegate {
    private let store: StateStore
    private let parent: Int32
    private var item: NSStatusItem?
    private var reviewing = false
    private var timer: Timer?

    private init(store: StateStore, parent: Int32) {
        self.store = store
        self.parent = parent
    }

    static func run(_ store: StateStore, parent: Int32) throws {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid == getuid(), uid != 0 else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = AgentMenu(store: store, parent: parent)
        controller.start()
        withExtendedLifetime(controller) { app.run() }
    }

    private func start() {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(refresh),
            name: Notification.Name(Wire.controlChangeNotification), object: nil, suspensionBehavior: .deliverImmediately)
        let check = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        check.tolerance = 1
        RunLoop.main.add(check, forMode: .common)
        timer = check
        refresh()
    }

    @objc private func refresh() {
        guard getppid() == parent else {
            timer?.invalidate()
            NSApp.terminate(nil)
            return
        }
        // The full app already has a shield in its toolbar and a menu for new requests.
        if directoryHasPanel(store) {
            if let item { NSStatusBar.system.removeStatusItem(item); self.item = nil }
            return
        }
        let icon = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if item == nil {
            item = icon
            icon.menu = NSMenu()
            icon.menu?.delegate = self
            icon.button?.imagePosition = .imageLeading
        }
        let count = (try? store.controlEntries().filter { $0.decision == .pending || $0.proposal != nil }.count) ?? 0
        let image = count == 0 ? "lock.shield" : "lock.shield.fill"
        icon.button?.image = NSImage(systemSymbolName: image, accessibilityDescription: "Tyto Agent")
        icon.button?.title = count == 0 ? "" : " \(count)"
        icon.button?.toolTip = count == 0 ? "Tyto Agent · Доступ к этому Mac" : "Tyto Agent · Запросов на управление: \(count)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func heading(_ title: String) {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
        }
        func add(_ request: ControlEntry) {
            let scope = request.scope == .files ? "Удаление файлов" : "Завершение процессов"
            let detail = request.decision == .pending || request.proposal != nil ?
                "\(scope) · \(request.id)" : "\(scope) · \(request.until == 0 ? "До отзыва" : "На час")"
            let row = menu.addItem(withTitle: request.name.isEmpty ? "Устройство" : request.name,
                                   action: #selector(review(_:)), keyEquivalent: "")
            if #available(macOS 14.4, *) { row.subtitle = detail } else { row.title += " · " + detail }
            row.image = NSImage(systemSymbolName: request.scope == .files ? "trash" : "xmark.circle", accessibilityDescription: nil)
            row.representedObject = request
            row.target = self
        }
        let entries = (try? store.controlEntries()) ?? []
        let pending = entries.filter { $0.decision == .pending || $0.proposal != nil }.sorted { $0.until < $1.until }
        let granted = entries.filter { $0.decision == .allowed && $0.proposal == nil }
        heading(pending.isEmpty ? "Tyto Agent · Нет ожидающих запросов" : "Tyto Agent · Ожидают подтверждения")
        for entry in pending { add(entry) }
        if !granted.isEmpty {
            menu.addItem(.separator())
            heading("Доступ выдан")
            for entry in granted { add(entry) }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Управление доступом…", action: #selector(all), keyEquivalent: "").target = self
    }

    @objc private func review(_ sender: NSMenuItem) {
        guard !reviewing, let request = sender.representedObject as? ControlEntry,
              (try? store.controlEntries().contains(request)) == true else { return refresh() }
        reviewing = true
        defer { reviewing = false; refresh() }
        NSApp.activate(ignoringOtherApps: true)
        ControlReview.reviewWithFeedback(request, store: store)
    }

    @objc private func all() {
        guard !reviewing else { return }
        reviewing = true
        defer { reviewing = false; refresh() }
        do { try ControlReview.open(store, pending: nil) }
        catch { NSAlert(error: error).runModal() }
    }
}
#endif
