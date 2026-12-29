import AppKit
import LensDisk
import LensWire
import MemoryLensCore
import MemoryLensFleet

@MainActor private func confirmAction(over window: NSWindow, question: String, description: String, action: String) async -> Bool {
    guard window.isVisible, window.attachedSheet == nil else { return false }
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = question
    alert.informativeText = description
    let cancel = alert.addButton(withTitle: "Отменить")
    cancel.keyEquivalent = "\r"
    alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
    alert.addButton(withTitle: action).hasDestructiveAction = true
    return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn && window.isVisible && !Task.isCancelled
}

@MainActor private func report(_ problem: String, title: String, over window: NSWindow) async {
    guard window.isVisible else { return }
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = problem
    _ = await alert.beginSheetModal(for: window)
}

@MainActor enum RemoteTermination {
    static func confirm(_ processes: [ProcessMemory], group: String, on machine: RemoteMachine,
                        over window: NSWindow, force: Bool) {
        guard machine.control?.processes.granted == true else {
            return RemoteControlView.show(machine, over: window, asking: .processes)
        }
        let targets = processes.compactMap(\.controlTarget)
        Task {
            let host = machine.name
            guard !targets.isEmpty else {
                return await report("Доступны только процессы пользователя агента из свежего замера.",
                                    title: "Нечего завершать на «\(host)»", over: window)
            }
            guard targets.count <= ControlCommand.maximumTargets else {
                return await report(ControlFailure.tooLarge.explanation, title: "Выберите часть группы", over: window)
            }
            let subject = processes.count == 1 ? "«\(processes[0].name)» (PID \(targets[0].pid))"
                : "\(Format.processes(targets.count)) группы «\(group)»"
            let action = force ? "Завершить принудительно" : "Завершить"
            var description = force ? "Процессы будут остановлены сразу. Несохранённые данные будут потеряны."
                : "Агент отправит сигнал SIGTERM. Несохранённые данные могут быть потеряны. Для принудительного завершения понадобится отдельное подтверждение."
            if processes.count > 1 {
                let names = processes.filter { $0.controlTarget != nil }.prefix(8).map { "\($0.name) (\($0.id))" }
                description += "\n\n" + names.joined(separator: ", ")
                if targets.count > names.count { description += " и ещё \(targets.count - names.count)" }
            }
            if targets.count < processes.count { description += "\n\nНедоступные процессы будут пропущены (\(processes.count - targets.count))." }
            guard await confirmAction(over: window, question: "\(action) \(subject) на «\(host)»?",
                                      description: description, action: action) else { return }
            do {
                var results = try await machine.terminate(targets, force: force)
                let running = targets.filter { results[$0.pid] == .running }
                if !force, !running.isEmpty,
                   await confirmAction(over: window, question: "Завершить принудительно на «\(host)»?",
                                       description: "Через 5 секунд ещё работают \(Format.processes(running.count)) из группы «\(group)». Несохранённые данные будут потеряны.",
                                       action: "Завершить принудительно") {
                    let forced = try await machine.terminate(running, force: true)
                    results.merge(forced) { _, latest in latest }
                } else if !force {
                    for target in running { results.removeValue(forKey: target.pid) }
                }
                let problems = results.filter { $0.value != .exited }.sorted { $0.key < $1.key }
                if !problems.isEmpty {
                    let lines = problems.prefix(12).map { "PID \($0.key) · \($0.value.explanation)" }
                    await report(lines.joined(separator: "\n"), title: "На «\(host)» часть процессов пропущена", over: window)
                }
            } catch {
                await report(ControlFailure.message(error), title: "Завершение на «\(host)»", over: window)
            }
        }
    }
}

@MainActor enum DiskDeletion {
    /// Cancelling, closing the window or leaving the app never sends a commit.
    static func countdown(name: String, over window: NSWindow) async -> Bool {
        guard window.isVisible else { return false }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Удаление на «\(name)»"
        let label = NSTextField.label(size: 28, weight: .semibold, monospacedDigits: true)
        label.frame = NSRect(x: 0, y: 0, width: 280, height: 40)
        label.alignment = .center
        label.textColor = .systemRed
        label.stringValue = String(DeletionPreview.countdown)
        alert.accessoryView = label
        alert.informativeText = "Ещё можно отменить. После отсчёта файлы удалятся без Корзины."
        alert.addButton(withTitle: "Отменить удаление").keyEquivalent = "\r"
        let timer = Task {
            for second in (1...DeletionPreview.countdown).reversed() {
                label.stringValue = String(second)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard alert.window.sheetParent === window else { return }
                guard window.isVisible, NSApp.isActive, !window.isMiniaturized else {
                    return window.endSheet(alert.window, returnCode: .cancel)
                }
            }
            window.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
        }
        defer { timer.cancel() }
        let result = await alert.beginSheetModal(for: window)
        return result == .alertSecondButtonReturn && window.isVisible && !Task.isCancelled
    }

    static func remove(_ path: String, isFolder: Bool, from machine: RemoteMachine?, over window: NSWindow) async -> Bool {
        guard window.attachedSheet == nil, ControlStatus.isAbsolutePath(path) else { return false }
        let host = machine?.name ?? "Этот Mac"
        let local: DeletionPlan?
        let preview: DeletionPreview
        do {
            if let machine {
                guard machine.control?.files.granted == true else {
                    RemoteControlView.show(machine, over: window, asking: .files)
                    return false
                }
                preview = try await machine.deletionPreview(path: path)
                local = nil
            } else {
                let home = NSHomeDirectory()
                let plan = try await Task.detached(priority: .userInitiated) {
                    let parent = (path as NSString).deletingLastPathComponent
                    let root = try DeletionRoot(path: parent, home: home)
                    return try DeletionPlan(root: root, path: path)
                }.value
                local = plan
                preview = plan.preview
            }
            guard preview.folder == isFolder else { throw ControlFailure.changed }
            let kind = isFolder ? "папку со всем содержимым" : "файл"
            let detail = isFolder ? "Объектов внутри — \(Format.count(Int(clamping: preview.items) - 1)) · " : ""
            guard await confirmAction(over: window, question: "Навсегда удалить \(kind) на «\(host)»?",
                                      description: "\(path)\n\n\(detail)\(Format.diskBytes(preview.bytes))\n\nБез Корзины. После подтверждения у вас будет 4 секунды на отмену.",
                                      action: "Удалить навсегда"),
                  await countdown(name: host, over: window) else { return false }
            if let machine { try await machine.delete(preview) }
            else if let local { try await Task.detached(priority: .userInitiated) { try local.commit { true } }.value }
            return true
        } catch {
            await report(ControlFailure.message(error), title: "Удаление на «\(host)»", over: window)
            // A partial deletion or an uncertain result needs a fresh listing.
            if let reason = error as? ControlFailure { return reason == .partial || reason == .changed }
            return true
        }
    }
}
