import AppKit
import LensWire
import LensWork
import MemoryLensCore
import MemoryLensFleet

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MainWindowController?
    /// Created on first use: somebody who never adds a machine never gets a key or a file.
    private lazy var coordinator: FleetCoordinator? = {
        do { return try FleetCoordinator() } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }()

    /// New readings wait until the list under the fingers stands still.
    private func holdReadingsWhileScrolling() {
        for (name, isMoving) in [(NSScrollView.willStartLiveScrollNotification, true), (NSScrollView.didEndLiveScrollNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { StillGate.shared.isMoving = isMoving }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let cli = Bundle.main.bundleURL.appending(path: "Contents/Helpers/tyto").path
        DispatchQueue.global(qos: .utility).async { SkillInstaller.refreshInstalled(program: cli, isApp: true) }
        NSApp.mainMenu = makeMainMenu()
        holdReadingsWhileScrolling()
        let controller = MainWindowController()
        windowController = controller
        controller.localInbox.start()
        controller.fleetCoordinator = { [weak self] in self?.coordinator }
        let launchRequest = AppCommand.Request(arguments: CommandLine.arguments)
        if !launchRequest.isEmpty { controller.apply(launchRequest) }
        controller.showWindow(nil)
        NSApp.activate()
        // `tyto open …` drives a running app through this notification.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppCommand.notificationName), object: nil, queue: .main
        ) { [weak self] notification in
            let request = AppCommand.Request(userInfo: notification.userInfo)
            MainActor.assumeIsolated {
                guard let controller = self?.windowController else { return }
                controller.apply(request)
                controller.showWindow(nil)
                NSApp.activate()
            }
        }
        // A peer can only bring the non-destructive overview to the user on
        // this Mac. The amount and consent never travel over the network.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(Wire.snapshotReviewNotification), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windowController?.reviewLocalSnapshots()
            }
        }
        #if DEBUG
        if let window = controller.window { DebugCapture.install(window: window) }
        if Fleet.isDemo || ProcessInfo.processInfo.environment["MEMORY_LENS_FLEET"] != nil, let coordinator { DebugCapture.showFleet(coordinator) }
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        guard let link = PairingLink(url.absoluteString) else {
            let alert = NSAlert()
            alert.messageText = "Это не ссылка привязки Tyto"
            alert.informativeText = "Или она скопирована не полностью. Создайте новую: tyto-agent pair."
            alert.runModal()
            return
        }
        coordinator?.confirm(link)
    }

    /// The window of this Mac may have been closed while others stay open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    @objc func showMachines(_ sender: Any?) { coordinator?.showOverview() }
    @objc private func reviewAccess(_ sender: Any?) { windowController?.localInbox.reviewAll() }
    @objc func showThisMac(_ sender: Any?) {
        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let app = submenu(in: main, title: "Tyto")
        app.addItem(withTitle: "О программе Tyto",
                    action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: "Доступ к этому Mac…", action: #selector(reviewAccess(_:)), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Скрыть Tyto", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Скрыть остальные", action: #selector(NSApplication.hideOtherApplications(_:)),
                    keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Показать все", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Завершить Tyto", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(in: main, title: "Файл")
        // AppKit sends the action to the key window, including a remote
        // computer or the fleet list, even when search has keyboard focus.
        file.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = submenu(in: main, title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать все", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Найти", action: #selector(MainWindowController.focusSearch(_:)), keyEquivalent: "f")

        let view = submenu(in: main, title: "Вид")
        for section in MachineSection.allCases {
            view.addItem(withTitle: section.title, action: #selector(MainWindowController.showSection(_:)),
                         keyEquivalent: String(section.rawValue + 1)).tag = section.rawValue
        }
        view.addItem(.separator())
        view.addItem(withTitle: "Папка выше", action: #selector(MainWindowController.goUp(_:)), keyEquivalent: "\u{F700}")
        view.addItem(.separator())
        view.addItem(withTitle: "Обновить", action: #selector(MainWindowController.refresh(_:)), keyEquivalent: "r")
        view.addItem(.separator())
        view.addItem(withTitle: "Показать или скрыть боковую панель",
                     action: #selector(MainWindowController.toggleList(_:)), keyEquivalent: "s")
            .keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: "Полноэкранный режим", action: #selector(NSWindow.toggleFullScreen(_:)),
                     keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]

        let process = submenu(in: main, title: "Процесс")
        process.addItem(withTitle: "Завершить…", action: #selector(MainWindowController.terminateSelection(_:)),
                        keyEquivalent: "\u{8}")
        process.addItem(withTitle: "Завершить принудительно…",
                        action: #selector(MainWindowController.forceTerminateSelection(_:)),
                        keyEquivalent: "\u{8}").keyEquivalentModifierMask = [.command, .option]

        let window = submenu(in: main, title: "Окно")
        window.addItem(withTitle: "Компьютеры", action: #selector(showMachines(_:)), keyEquivalent: "0").target = self
        window.addItem(withTitle: "Этот Mac", action: #selector(showThisMac(_:)), keyEquivalent: "0")
            .keyEquivalentModifierMask = [.command, .option]
        window.items.last?.target = self
        window.addItem(.separator())
        window.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Масштаб", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Все окна на передний план",
                       action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window

        return main
    }

    private func submenu(in menu: NSMenu, title: String) -> NSMenu {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        item.submenu = submenu
        return submenu
    }
}
