#if os(macOS)
import AppKit
import SystemConfiguration
#else
import FoundationEssentials
#endif
import LensDisk
import LensSampling
import LensWire

extension AgentCommand {
    /// Local display only. Do not include raw pairing keys, private state, or
    /// administrator commands in machine-readable output.
    private struct RequestSummary: Encodable {
        let code, device, fingerprint, scope, status: String
        let expiresAt: UInt64?
        let folder: String?
        let always: Bool?
        let ownerCommand: String?

        init(_ entry: ControlEntry) {
            let candidate = entry.candidate(now: Clock.now())
            code = entry.id
            device = entry.name
            fingerprint = entry.fingerprint
            scope = entry.scope == .files ? "files" : "processes"
            status = candidate == nil ? entry.decision.rawValue : "awaiting_owner"
            expiresAt = candidate?.confirmBefore ?? (entry.until == 0 ? nil : entry.until)
            folder = candidate?.root?.path ?? entry.root?.path
            always = candidate.map { $0.until == 0 } ?? (entry.decision == .allowed ? entry.until == 0 : nil)
            ownerCommand = candidate == nil ? nil : "tyto-agent control confirm \(code)"
        }
    }

    private struct FolderRequest: Encodable {
        let status = "needs_folder"
        let request: RequestSummary
        let folders: [ControlFolders.Choice]
    }

    static func controlPrompt(_ text: String) {
        _ = Files.write(Array(text.utf8), to: STDERR_FILENO)
    }

    private static func output<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    static func control(_ options: Options, using existing: StateStore? = nil) throws {
        let args = options.arguments
        if args == ["help"] { return print(controlUsage) }
        guard geteuid() != 0, getuid() == geteuid() else {
            throw AgentError("Запустите tyto-agent control от пользователя агента, без sudo. Подтверждение выполняется отдельно.")
        }
        let interactive = !options.noInteraction && !options.json && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        guard !(options.gui && options.terminal),
              (!options.gui && !options.terminal) || (interactive && (args.first == "allow" || args.first == "confirm")),
              (options.folder == nil && !options.always) || args.first == "allow" else { throw AgentError(controlUsage) }
        #if !os(macOS)
        guard !options.gui else { throw AgentError("На Linux выберите подтверждение через отдельный терминал.") }
        #endif

        if args == ["folders"] {
            let choices = ControlFolders(home: try User.current().home).choices
            if options.json { return try output(choices) }
            for item in choices { print("\(item.id)  \(item.title)  \(item.path)") }
            if choices.isEmpty { print("Готовых вариантов нет. Укажите свою папку через --folder PATH.") }
            return
        }

        let store = try existing ?? store(options)
        if args.isEmpty || args == ["list"] {
            let entries = try store.controlEntries()
            if options.json { return try output(entries.map(RequestSummary.init)) }
            if entries.isEmpty { return print("Viewing only. There are no pending requests or grants.") }
            return print(entries.map(controlListing).joined(separator: "\n\n"))
        }
        #if os(macOS)
        if args == ["review"] || (args.count == 2 && ["prompt", "notify", "menu"].contains(args[0])) {
            guard !options.json, !options.noInteraction else { throw AgentError(controlUsage) }
            try MainActor.assumeIsolated {
                if args.first == "notify", directoryHasPanel(store) { return }
                if args.first == "menu" {
                    guard let pid = Int32(args[1]), pid > 1, pid == getppid() else { throw ControlFailure.denied }
                    return try AgentMenu.run(store, parent: pid)
                }
                try ControlReview.open(store, pending: args.count == 2 ? args[1] : nil)
            }
            return
        }
        #endif
        guard args.count == 2, ["allow", "confirm", "deny", "revoke"].contains(args[0]),
              let entry = try store.controlEntries().first(where: { $0.id == args[1].lowercased() }) else {
            throw AgentError("Код не найден или срок запроса истёк. Проверьте tyto-agent control list.")
        }
        if args[0] == "deny" || args[0] == "revoke" {
            guard entry.decision == (args[0] == "deny" ? .pending : .allowed) else { throw AgentError(controlUsage) }
            try store.decideControl(id: entry.id, allow: false, expected: entry)
            if options.json { return try output(["status": args[0] == "deny" ? "denied" : "revoked", "code": entry.id]) }
            return print(args[0] == "deny" ? "Запрос отклонён." : "Доступ отозван.")
        }

        if args[0] == "confirm" {
            guard entry.candidate(now: Clock.now()) != nil else { throw AgentError("Нет подготовленного запроса. Выполните tyto-agent control list.") }
            return try ownerStep(entry, store: store, options: options, interactive: interactive)
        }
        let extending = options.always && entry.decision == .allowed
        guard extending || entry.decision == .pending else { throw AgentError(controlUsage) }
        if extending && entry.until == 0 && options.folder == nil {
            if options.json { return try output(RequestSummary(entry)) }
            return print("Это разрешение уже действует до отзыва.")
        }
        var root: DeletionRoot?
        if entry.scope == .files && !extending {
            let folders = ControlFolders(home: try User.current().home)
            if let value = options.folder {
                root = try folders.resolve(value)
            } else if interactive {
                controlPrompt("\nУстройство «\(entry.name)» · запрос \(entry.id) · удаление без Корзины\n")
                root = try folders.select()
            } else {
                if options.json { return try output(FolderRequest(request: RequestSummary(entry), folders: folders.choices)) }
                throw AgentError("Укажите --folder ID или --folder PATH. Список доступен через tyto-agent control folders.")
            }
        } else if options.folder != nil { throw AgentError(controlUsage) }
        let prepared = try store.prepareControl(entry, permanent: options.always, root: root)
        try ownerStep(prepared, store: store, options: options, interactive: interactive)
    }

    private static func ownerStep(_ entry: ControlEntry, store: StateStore, options: Options, interactive: Bool) throws {
        guard let candidate = entry.candidate(now: Clock.now()) else { throw ControlFailure.expired }
        if options.json { return try output(RequestSummary(entry)) }
        let action = candidate.scope == .files ? "Удаление без Корзины" : "Завершение процессов"
        let duration = candidate.until == 0 ? "до отзыва" : "на час"
        let folder = candidate.root.map { "\nПапка       \($0.path)" } ?? ""
        let summary = "\n\(action) · \(duration)\nУстройство  \(entry.name) [\(entry.fingerprint)]\nКод         \(entry.id)\(folder)\n"
        let handoff = "Ожидает подтверждения владельца. Права не изменены.\n  tyto-agent control confirm \(entry.id)"
        guard interactive else { print(summary); return print(handoff) }
        controlPrompt(summary + "\n")
        #if os(macOS)
        var useWindow = options.gui
        if !options.terminal && !options.gui {
            var uid: uid_t = 0
            let local = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil && uid == getuid()
            if local && getenv("SSH_CONNECTION") == nil && getenv("SSH_TTY") == nil {
                controlPrompt("  1) Подтвердить в системном окне macOS\n  2) Показать отдельную команду для терминала\n  Enter — решить позже\n\nВыберите способ › ")
                switch readLine() {
                case "1": useWindow = true
                case "2": break
                default: return print(handoff)
                }
            }
        }
        if useWindow {
            return try MainActor.assumeIsolated { try ControlReview.open(store, pending: entry.id) }
        }
        #endif
        guard try store.controlEntries().contains(entry), entry.candidate(now: Clock.now()) == candidate else {
            throw ControlFailure.expired
        }
        let receipt = try ApprovalReceipt(candidate, directory: store.directory)
        let command = try SystemApprovals().terminalCommand(receipt)
        print("""
        Доступ пока не выдан. Tyto завершает работу и не запрашивает пароль.
        Сверьте устройство, действие и папку. Для подтверждения выполните строку
        ниже самостоятельно в доверенном терминале на этом компьютере.
        Системная утилита install -d создаст пустой каталог с отпечатком разрешения.
        Программы и файлы при этом не устанавливаются.

        \(command)

        Статус можно проверить командой tyto-agent control list
        """)
    }
}
