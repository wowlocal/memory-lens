import AppKit
import LensWire
import MemoryLensFleet

/// The panel shows pending requests only. Accepting one always goes through
/// the local agent, which re-reads the pairing and obtains system confirmation.
@MainActor
final class LocalControlInbox: NSObject {
    struct Request: Decodable, Equatable {
        let id: String
        let name: String
        let until: UInt64
        let decision: String
        let scope: ControlScope
        struct Proposal: Decodable, Equatable { let deadline: UInt64 }
        let proposal: Proposal?
        var expires: UInt64 { min(until, proposal?.deadline ?? until) }
    }

    private var requests: [Request] = []
    private var statusItem: NSStatusItem?
    private var expiry: Task<Void, Never>?
    private weak var toolbarItem: NSToolbarItem?
    private let file = URL.applicationSupportDirectory.appending(path: "memory-lens-agent/control.json")

    /// Notifications are hints only. The contents always come from this user's local file.
    func start() {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(refresh),
            name: Notification.Name(Wire.controlChangeNotification), object: nil, suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: NSApplication.didBecomeActiveNotification, object: NSApp)
        refresh()
    }

    func attach(to item: NSToolbarItem) {
        toolbarItem = item
        item.label = "Доступ к этому Mac"
        item.autovalidates = false
        item.target = self
        item.action = #selector(show)
        item.visibilityPriority = .high
        updateButton()
    }

    static func pending(in data: Data, now: UInt64) -> [Request] {
        guard data.count <= 1 << 20, let entries = try? JSONDecoder().decode([Request].self, from: data),
              entries.count <= 128, Set(entries.map(\.id)).count == entries.count else { return [] }
        return entries.filter {
            ($0.decision == "pending" || ($0.decision == "allowed" && $0.proposal != nil)) &&
                $0.expires > now && $0.expires - now <= 600 &&
                $0.id.utf8.count == 12 && Hex.decode($0.id)?.count == 6 && $0.name == $0.name.singleLine()
        }.sorted { $0.expires < $1.expires }
    }

    private func read() -> [Request] {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: (1 << 20) + 1) else { return [] }
        return Self.pending(in: data, now: UInt64(Date.now.timeIntervalSince1970))
    }

    @objc private func refresh() {
        let previous = requests
        requests = read()
        guard previous != requests else { return }
        updateButton()
        expiry?.cancel()
        if let first = requests.first {
            let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = item
            item.button?.image = Icons.symbol("lock.shield.fill", size: 15)
            item.button?.imagePosition = .imageLeading
            item.button?.title = " \(requests.count)"
            item.button?.toolTip = "Tyto · Запросы на управление этим Mac"
            item.menu = requestMenu()
            let delay = max(1, Double(first.expires) - Date.now.timeIntervalSince1970 + 0.1)
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { self?.refresh() }
            }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    private func updateButton() {
        guard let item = toolbarItem else { return }
        item.image = NSImage(systemSymbolName: requests.isEmpty ? "lock.shield" : "lock.shield.fill",
                             accessibilityDescription: item.label)
        item.badge = requests.isEmpty ? nil : .count(requests.count)
        item.toolTip = requests.isEmpty ? "Кто может управлять этим Mac" : "Запросы на управление этим Mac · \(requests.count)"
    }

    private func requestMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Доступ к этому Mac"))
        for request in requests {
            let title = request.name.isEmpty ? "Устройство" : request.name
            let item = menu.addItem(withTitle: title, action: #selector(openRequest(_:)), keyEquivalent: "")
            item.subtitle = "\(request.scope.title) · \(request.id)"
            item.image = Icons.symbol(request.scope == .files ? "trash" : "xmark.circle")
            item.representedObject = request.id
            item.target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Все разрешения…", action: #selector(reviewAll), keyEquivalent: "").target = self
        return menu
    }

    @objc private func show() {
        refresh()
        guard !requests.isEmpty else { return reviewAll() }
        requestMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func openRequest(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String, read().contains(where: { $0.id == code }) else { return refresh() }
        run(["control", "prompt", code])
    }

    @objc func reviewAll() { run(["control", "review"]) }

    private func run(_ arguments: [String]) {
        let process = Process()
        process.executableURL = LocalAgent.program
        process.arguments = arguments
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        do { try process.run() }
        catch { NSAlert(error: error).runModal() }
    }
}
