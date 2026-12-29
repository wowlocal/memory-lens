import LensDisk
import LensSampling
import LensWire
#if os(macOS)
import AppKit
import SystemConfiguration
#endif

extension AgentCommand {
    static let controlUsage = """
    tyto-agent control list [--json]
    tyto-agent control folders [--json]
    tyto-agent control allow CODE [--folder ID|PATH] [--always] [--gui|--terminal]
    tyto-agent control allow CODE [--folder ID|PATH] [--always] --non-interactive [--json]
    tyto-agent control confirm CODE [--gui|--terminal]
    tyto-agent control deny CODE
    tyto-agent control revoke CODE
    tyto-agent control review              macOS only

    Run as the user of the installed agent. Tyto never accepts a password.
    For files, choose a numbered folder or enter a path such as ~/Downloads.
    Automation can prepare a request with --non-interactive and --folder downloads.
    Only the owner can confirm. Use macOS UI or run the separate system command
    yourself in a trusted terminal after Tyto exits. For SSH use ssh -t.
    Grants last one hour unless you choose --always. Deletion skips the Trash.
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
        if let plan = entry.candidate(now: Clock.now()) {
            let period = plan.until == 0 ? "до отзыва" : "на час"
            lines.append("  Ожидает подтверждения владельца · " + period)
            if let root = plan.root { lines.append("  Папка: " + root.path) }
            option("Подтвердить выбор", "confirm \(entry.id)")
        }
        switch entry.decision {
        case .pending:
            if entry.scope == .files { lines.append("  Выберите папку из списка или укажите --folder PATH.") }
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

}

#if os(macOS)
/// An open Tyto window already has a persistent inbox. On an older or
/// agent-only Mac the agent still presents its own local review dialog.
@MainActor func directoryHasPanel(_ store: StateStore) -> Bool {
    guard store.directory == (try? StateStore.defaultDirectory()) else { return false }
    return NSRunningApplication.runningApplications(withBundleIdentifier: "local.macos.memory-lens").contains { app in
        guard app.isFinishedLaunching, let url = app.bundleURL, let bundle = Bundle(url: url),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return false }
        return version.compare("4.3.2", options: .numeric) != .orderedAscending
    }
}

/// A short-lived local UI, separate from the sampling server. Works on Monterey
/// without the main app. Only the code of an existing local request is passed in.
@MainActor enum ControlReview {
    static func open(_ store: StateStore, pending: String?) throws {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid == getuid(), uid != 0 else {
            throw AgentError("No desktop for this user. Run tyto-agent control list.")
        }
        let entries = try store.controlEntries()
        if let pending, !entries.contains(where: { $0.id == pending && ($0.decision == .pending || $0.proposal != nil) }) { return }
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

    static func reviewWithFeedback(_ entry: ControlEntry, store: StateStore) {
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
        if let candidate = entry.candidate(now: Clock.now()) {
            let lifetime = candidate.until == 0 ? "до отзыва" : "на час"
            let operation = files ? "Безвозвратное удаление файлов" : "Завершение процессов"
            question.messageText = "\(operation) · \(lifetime)"
            let folder = candidate.root.map { "\nПапка \($0.path)" } ?? ""
            question.informativeText = fingerprint + folder +
                "\n\nПроверьте выбор. Для подтверждения откроется системное окно macOS. Tyto не запрашивает пароль."
            question.addButton(withTitle: "Позже").keyEquivalent = "\r"
            question.addButton(withTitle: "Подтвердить в macOS…")
            question.addButton(withTitle: entry.decision == .allowed ? "Отозвать доступ" : "Отклонить").hasDestructiveAction = true
            let choice = question.runModal()
            guard choice == .alertSecondButtonReturn || choice == .alertThirdButtonReturn else { return }
            if choice == .alertThirdButtonReturn {
                return try store.decideControl(id: entry.id, allow: false, channel: .desktop, expected: entry)
            }
            guard entry.candidate(now: Clock.now()) == candidate else { throw ControlFailure.expired }
            if let root = candidate.root {
                let fresh = try DeletionRoot(path: root.path, home: User.current().home)
                guard fresh == root else { throw ControlFailure.changed }
            }
            try store.decideControl(id: entry.id, allow: true, permanent: candidate.until == 0,
                                    root: entry.decision == .pending ? candidate.root : nil,
                                    channel: .desktop, expected: entry)
            return
        }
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
        question.informativeText = "\(fingerprint)\n\nСверьте код на устройстве, отправившем запрос. Подтверждение администратора откроется в системном окне macOS. Tyto не запрашивает пароль.\n\n\(warning)"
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
