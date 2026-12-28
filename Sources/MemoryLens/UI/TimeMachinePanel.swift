import AppKit
import LensSampling
import MemoryLensCore
import MemoryLensFleet

/// Only the user at the target Mac can select an amount or confirm cleanup.
@MainActor
enum TimeMachinePanel {
    private static func sheet(_ title: String, _ detail: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        return alert
    }

    private static func offer(_ action: String, in alert: NSAlert, destructive: Bool = false) {
        let cancel = alert.addButton(withTitle: "Отмена")
        let proceed = alert.addButton(withTitle: action)
        proceed.hasDestructiveAction = destructive
        proceed.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
    }

    private static func message(_ title: String, _ detail: String, on window: NSWindow) async {
        guard window.isVisible, window.attachedSheet == nil else { return }
        let alert = sheet(title, detail)
        alert.addButton(withTitle: "Готово")
        _ = await alert.beginSheetModal(for: window)
    }

    static func sendReview(to machine: RemoteMachine, on window: NSWindow) async {
        let name = machine.name
        let question = sheet("Открыть управление снимками на «\(name)»?",
            "На этом компьютере должно быть запущено приложение Tyto 4.2 или новее. Выбрать объём и подтвердить удаление можно только на самом Mac «\(name)».")
        offer("Отправить запрос", in: question)
        guard await question.beginSheetModal(for: window) == .alertSecondButtonReturn else { return }
        let sent = await machine.showSnapshotReview()
        await message(sent ? "Запрос отправлен на «\(name)»" : "Не удалось отправить запрос",
            "Перейдите на «\(name)». Если окно не открылось, в Tyto выберите «Этот Mac» → «Диски» → «Снимки Time Machine».", on: window)
    }

    static func confirmation(for goal: TimeMachine.Goal, count: Int, name: String) -> NSAlert {
        let number = Format.plural(count, "снимок", "снимка", "снимков")
        let all = goal == .all
        let heading = all ? "Удалить все локальные снимки на «\(name)»?" : "Очистить локальные снимки на «\(name)»?"
        let action = all
            ? "На системном диске \(number) Time Machine. Все локальные снимки Time Machine будут удалены."
            : "Цель — \(goal.title.lowercased()). Сейчас на системном диске \(number). macOS сама выберет, какие удалить. Объём может отличаться от запрошенного."
        let alert = sheet(heading, action + "\n\nВосстановить файлы из удалённых снимков будет невозможно. Резервные копии на других дисках сохранятся. Отменить удаление нельзя.")
        alert.alertStyle = .warning
        offer(all ? "Удалить все снимки" : "Очистить снимки", in: alert, destructive: true)
        return alert
    }

    static func review(on window: NSWindow, requestedByPeer: Bool, tool: TimeMachine = TimeMachine(),
                       refresh: @MainActor () -> Void) async {
        let name = Machine.hostName()
        do {
            let before = try await Task.detached(priority: .utility) { try tool.review() }.value
            guard window.isVisible, window.attachedSheet == nil else { return }
            if before.snapshots.isEmpty {
                return await message("Локальных снимков нет", "На системном диске «\(name)» нет локальных снимков Time Machine. Освобождаемое место может включать кэши и другие данные macOS.", on: window)
            }
            let note = requestedByPeer ? "Окно открыто по запросу с другого устройства.\n\n" : ""
            let number = Format.plural(before.snapshots.count, "снимок", "снимка", "снимков")
            let free = before.free.map { " Свободно сейчас \(Format.capacity($0))." } ?? ""
            let preview = sheet("Снимки Time Machine на «\(name)»",
                note + "На системном диске \(number).\(free) macOS обычно удаляет старые снимки по мере необходимости. Оценка доступного места включает и другие данные.\n\nСколько места попробовать освободить?")
            let choice = NSPopUpButton(frame: .zero, pullsDown: false)
            choice.setAccessibilityLabel("Объём очистки")
            for goal in TimeMachine.Goal.allCases {
                if goal == .all { choice.menu?.addItem(.separator()) }
                choice.addItem(withTitle: goal.title)
                choice.lastItem?.tag = goal.rawValue
            }
            choice.selectItem(at: 0)
            let latest = NSTextField(wrappingLabelWithString: "Проверяем последнюю резервную копию…")
            latest.font = NSFont.systemFont(ofSize: 12)
            latest.textColor = .secondaryLabelColor
            latest.preferredMaxLayoutWidth = 290
            let options = NSStackView(views: [choice, latest])
            options.orientation = .vertical
            options.alignment = .leading
            options.spacing = 10
            options.frame = NSRect(x: 0, y: 0, width: 290, height: 88)
            choice.widthAnchor.constraint(equalToConstant: 290).isActive = true
            latest.widthAnchor.constraint(equalToConstant: 290).isActive = true
            preview.accessoryView = options
            offer("Продолжить…", in: preview)
            preview.buttons[1].isEnabled = false
            let check = Task { @MainActor in
                let date = await Task.detached(priority: .utility) { tool.lastBackup() }.value
                guard !Task.isCancelled else { return }
                if let date {
                    let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Locale(identifier: "ru_RU")))
                    latest.stringValue = "Последняя завершённая резервная копия — \(when)."
                } else {
                    latest.stringValue = "Подтвердить последнюю копию не удалось. Перед очисткой проверьте дату бэкапа в настройках Time Machine."
                    latest.textColor = .labelColor
                }
                preview.buttons[1].isEnabled = true
            }
            defer { check.cancel() }
            guard await preview.beginSheetModal(for: window) == .alertSecondButtonReturn,
                  let item = choice.selectedItem, !item.isSeparatorItem, let goal = TimeMachine.Goal(rawValue: item.tag),
                  window.isVisible else { return }
            let confirm = confirmation(for: goal, count: before.snapshots.count, name: name)
            guard await confirm.beginSheetModal(for: window) == .alertSecondButtonReturn, window.isVisible else { return }
            let outcome = await Task.detached(priority: .utility) { Result { try tool.clean(goal, confirmed: before) } }.value
            refresh()
            let after = try outcome.get()
            var detail = "Снимков до очистки — \(before.snapshots.count), после — \(after.snapshots.count)."
            if let first = before.free, let last = after.free {
                detail += "\nСвободно до очистки — \(Format.capacity(first)), сейчас — \(Format.capacity(last))."
            }
            detail += "\n\nAPFS может обновить счётчики с задержкой."
            await message("Проверка после очистки", detail, on: window)
        } catch {
            let detail = switch error as? TimeMachine.Problem {
            case .backupInProgress: "Time Machine сейчас создаёт резервную копию. Дождитесь окончания и попробуйте снова."
            case .changed: "Список снимков изменился. Откройте его заново, чтобы проверить новое количество."
            case .denied: "macOS не разрешила операцию. Проверьте права Tyto или откройте «Дисковую утилиту» → «Вид» → «Показать снимки APFS»."
            case .unavailableAfterCleanup: "Запрос выполнен, но проверить результат не удалось. Проверьте список снимков перед повторной очисткой."
            default: "Не удалось проверить состояние Time Machine или выполнить запрос. Проверьте локальные снимки в «Дисковой утилите»."
            }
            await message("Time Machine на «\(name)»", detail, on: window)
        }
    }
}
