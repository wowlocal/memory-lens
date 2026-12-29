import LensDisk
import LensSampling
import LensWire
#if os(macOS)
import AppKit
import SystemConfiguration
#endif

extension AgentCommand {
    static let controlUsage = """
    tyto-agent control list
    tyto-agent control allow CODE [--folder PATH] [--always]
    tyto-agent control deny CODE
    tyto-agent control revoke CODE
    tyto-agent control review              macOS only

    Run on the managed computer as the user of the installed agent. Use ssh -t
    for a remote terminal. The agent calls sudo for each approval and extension.
    It cannot approve access from a pipe or a background process.
    Approvals last one hour unless you choose --always. Use allow CODE --always
    on an active grant to keep its scope until revoked. For a new file grant,
    enter a folder inside your home when prompted, or specify --folder PATH.
    Deletion is permanent and skips the Trash.
    """

    static func controlListing(_ entry: ControlEntry) -> String {
        #if os(macOS)
        let expiry = entry.until == 0 ? "until revoked" : "until " + DateFormatter.localizedString(
            from: Date(timeIntervalSince1970: Double(entry.until)), dateStyle: .short, timeStyle: .short)
        #else
        var time = time_t(entry.until), components = tm(), buffer = [CChar](repeating: 0, count: 40)
        _ = localtime_r(&time, &components)
        _ = strftime(&buffer, buffer.count, "%Y-%m-%d %H:%M:%S %z", &components)
        let expiry = entry.until == 0 ? "until revoked" : "until " + String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #endif
        let action = entry.scope == .files ? "DELETE permanently" : "terminate processes"
        var lines = ["\(entry.id)  \(entry.decision.rawValue)  \(action)  \(entry.name) [\(entry.fingerprint)]  \(expiry)"]
        if let root = entry.root { lines.append("  Only inside \(root.path)") }
        func option(_ title: String, _ command: String) {
            lines.append("  \(title)\n    tyto-agent control \(command)")
        }
        switch entry.decision {
        case .pending:
            if entry.scope == .files { lines.append("  Enter the folder when asked, or append --folder PATH.") }
            option("Allow for one hour", "allow \(entry.id)")
            option("Allow until revoked", "allow \(entry.id) --always")
            option("Deny", "deny \(entry.id)")
        case .allowed:
            if entry.until != 0 { option("Keep until revoked", "allow \(entry.id) --always") }
            option("Revoke", "revoke \(entry.id)")
        case .denied: break
        }
        return lines.joined(separator: "\n")
    }

    static func control(_ options: Options, using existing: StateStore? = nil) throws {
        if options.arguments == ["help"] { return print(controlUsage) }
        // Never act on user-controlled state as root. sudo identifies the original account.
        if geteuid() == 0 {
            let user = try User.current()
            #if os(macOS)
            let group = Int32(user.group)
            #else
            let group = user.group
            #endif
            guard user.id != 0, initgroups(user.name, group) == 0,
                  setgid(user.group) == 0, setuid(user.id) == 0, geteuid() == user.id else {
                throw AgentError("Run as the user who installed the agent, or via sudo from that account.")
            }
        }
        let store = try existing ?? store(options)
        let args = options.arguments
        if args.isEmpty || args == ["list"] {
            let entries = try store.controlEntries()
            if entries.isEmpty { return print("Viewing only. There are no pending requests or grants.") }
            return print(entries.map(controlListing).joined(separator: "\n\n"))
        }
        #if os(macOS)
        if args == ["review"] || (args.count == 2 && ["prompt", "notify"].contains(args[0])) {
            try MainActor.assumeIsolated {
                if args.first == "notify", directoryHasPanel(store) { return }
                try ControlReview.open(store, pending: args.count == 2 ? args[1] : nil)
            }
            return
        }
        #endif
        guard args.count == 2, ["allow", "deny", "revoke"].contains(args[0]),
              let entry = try store.controlEntries().first(where: { $0.id == args[1].lowercased() }) else {
            throw AgentError("Unknown or expired code. Run tyto-agent control list.\n\(controlUsage)")
        }
        let allow = args[0] == "allow"
        let extending = allow && options.always && entry.decision == .allowed
        guard (args[0] == "revoke" || extending ? entry.decision == .allowed : entry.decision == .pending),
              (allow || (!options.always && options.folder == nil)) else { throw AgentError(controlUsage) }
        var root: DeletionRoot?
        if allow && entry.scope == .files && !extending {
            let home = try User.current().home
            var folder: String
            if let path = options.folder {
                folder = path
            } else {
                guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else {
                    throw AgentError("Choose the folder interactively or specify --folder PATH.")
                }
                let prompt = "Permanent deletion for \(entry.name.singleLine()) [\(entry.fingerprint)].\n"
                    + "Folder inside your home (absolute path or ~/…, empty cancels): "
                guard Files.write(Array(prompt.utf8), to: STDERR_FILENO) else { throw ControlFailure.denied }
                guard let input = readLine(), !input.isEmpty else { throw AgentError("Cancelled.") }
                folder = input
            }
            if folder.hasPrefix("~/") { folder = home + folder.dropFirst() }
            while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
            do { root = try DeletionRoot(path: folder, home: home) }
            catch { throw AgentError("Choose a specific folder you own inside your home, without symbolic links.") }
        } else if options.folder != nil { throw AgentError(controlUsage) }
        try store.decideControl(id: entry.id, allow: allow, permanent: options.always, root: root, expected: entry)
        let action = entry.scope == .files ? "permanent file deletion" : "process termination"
        let period = allow ? (options.always ? " until revoked" : " for one hour") : ""
        print("\(allow ? "Allowed" : "Disabled") \(action) for \(entry.name)\(period).")
    }
}

#if os(macOS)
/// An open Tyto window already has a persistent inbox. On an older or
/// agent-only Mac the agent still presents its own local review dialog.
@MainActor private func directoryHasPanel(_ store: StateStore) -> Bool {
    guard store.directory == (try? StateStore.defaultDirectory()) else { return false }
    return NSRunningApplication.runningApplications(withBundleIdentifier: "local.macos.memory-lens").contains { app in
        guard app.isFinishedLaunching, let url = app.bundleURL, let bundle = Bundle(url: url),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return false }
        return version.compare("4.3.1", options: .numeric) != .orderedAscending
    }
}

/// A short-lived local UI, separate from the sampling server. Works on Monterey
/// without the main app. Only the code of an existing local request is passed in.
@MainActor private enum ControlReview {
    static func open(_ store: StateStore, pending: String?) throws {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid == getuid(), uid != 0 else {
            throw AgentError("No desktop for this user. Run tyto-agent control list.")
        }
        let entries = try store.controlEntries()
        if let pending, !entries.contains(where: { $0.id == pending && $0.decision == .pending }) { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        if let pending, let entry = entries.first(where: { $0.id == pending }) {
            reviewWithFeedback(entry, store: store)
            return
        }
        while true {
            let entries = try store.controlEntries().filter { $0.decision != .denied }
            let alert = NSAlert()
            alert.messageText = "Управление этим Mac"
            alert.informativeText = entries.isEmpty
                ? "Прав на завершение процессов и удаление файлов нет. Запросов тоже нет."
                : "Выберите устройство и право. Изменения действуют только на этом Mac."
            alert.addButton(withTitle: "Готово")
            let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 410, height: 28))
            if !entries.isEmpty {
                for entry in entries {
                    let state = entry.decision == .pending ? "Запрос" : "Разрешено"
                    list.addItem(withTitle: "\(state) · \(entry.name) · \(entry.scope == .files ? "Файлы" : "Процессы") · \(entry.id)")
                    list.lastItem?.toolTip = entry.root?.path
                }
                alert.accessoryView = list
                alert.addButton(withTitle: "Подробнее…")
            }
            guard alert.runModal() == .alertSecondButtonReturn, entries.indices.contains(list.indexOfSelectedItem) else { break }
            reviewWithFeedback(entries[list.indexOfSelectedItem], store: store)
        }
    }

    private static func reviewWithFeedback(_ entry: ControlEntry, store: StateStore) {
        do { try review(entry, store: store) }
        catch {
            let alert = NSAlert()
            alert.messageText = "Не удалось изменить доступ"
            alert.informativeText = error is ControlFailure ? "Запрос изменился или истёк. Проверьте текущий список." : String(describing: error)
            alert.runModal()
        }
    }

    private static func review(_ entry: ControlEntry, store: StateStore) throws {
        let files = entry.scope == .files
        let question = NSAlert()
        question.alertStyle = .warning
        let fingerprint = "Устройство «\(entry.name)» · ключ \(entry.fingerprint)\nКод запроса \(entry.id)"
        if entry.decision == .allowed {
            question.messageText = files ? "Удаление файлов без Корзины" : "Завершение процессов"
            let until = entry.until == 0 ? "До отзыва" : "До " + DateFormatter.localizedString(
                from: Date(timeIntervalSince1970: Double(entry.until)), dateStyle: .short, timeStyle: .short)
            question.informativeText = fingerprint + "\n\(until)" + (entry.root.map { "\nПапка \($0.path)" } ?? "")
            question.addButton(withTitle: "Назад")
            question.addButton(withTitle: "Отозвать доступ").hasDestructiveAction = true
            if entry.until != 0 { question.addButton(withTitle: "Разрешить до отзыва") }
            switch question.runModal() {
            case .alertSecondButtonReturn: try store.decideControl(id: entry.id, allow: false, channel: .desktop, expected: entry)
            case .alertThirdButtonReturn: try store.decideControl(id: entry.id, allow: true, permanent: true, channel: .desktop, expected: entry)
            default: break
            }
            return
        }

        question.messageText = files ? "Разрешить удалять файлы на этом Mac?" : "Разрешить завершать процессы на этом Mac?"
        let warning = files
            ? "Удаление безвозвратное, без Корзины. На следующем шаге выберите папку. Разрешение действует только внутри неё."
            : "Устройство сможет завершать ваши процессы, в том числе принудительно. Несохранённые данные могут быть потеряны."
        question.informativeText = "\(fingerprint)\n\nСверьте код на устройстве, отправившем запрос. Для выдачи прав macOS попросит подтверждение администратора.\n\n\(warning)"
        question.addButton(withTitle: "Позже").keyEquivalent = "\r"
        question.addButton(withTitle: files ? "На час…" : "Разрешить на час")
        question.addButton(withTitle: files ? "До отзыва…" : "Разрешить до отзыва")
        question.addButton(withTitle: "Отклонить").hasDestructiveAction = true
        // A terminal approval, a revocation or a timeout dismisses the pending prompt.
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if (try? store.controlEntries().contains(where: { $0 == entry })) != true { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        let choice = question.runModal()
        guard try store.controlEntries().contains(entry) else { return }
        guard choice == .alertSecondButtonReturn || choice == .alertThirdButtonReturn ||
              choice.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 else { return }
        let permanent = choice == .alertThirdButtonReturn
        let allow = permanent || choice == .alertSecondButtonReturn
        var root: DeletionRoot?
        if files && allow {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            let home = try User.current().home
            panel.directoryURL = URL(fileURLWithPath: home)
            panel.message = "Разрешите «\(entry.name)» навсегда удалять содержимое выбранной папки. Выберите папку в домашнем каталоге."
            panel.prompt = permanent ? "Разрешить до отзыва" : "Разрешить на час"
            while true {
                guard panel.runModal() == .OK, let url = panel.url else { return }
                if let approved = try? DeletionRoot(path: url.path, home: home) { root = approved; break }
                let info = NSAlert()
                info.messageText = "Выберите другую папку"
                info.informativeText = "Нужна ваша папка внутри домашнего каталога. Домашний каталог целиком, служебные папки и ссылки недоступны."
                info.runModal()
            }
        }
        try store.decideControl(id: entry.id, allow: allow, permanent: permanent, root: root, channel: .desktop, expected: entry)
    }
}
#endif
