import Foundation
import LensWire
import MemoryLensCore

extension ControlScope {
    package var title: String {
        switch self {
        case .processes: "Завершение процессов"
        case .files: "Удаление файлов"
        }
    }

    package var purpose: String {
        switch self {
        case .processes: "Включает принудительное завершение процессов пользователя агента."
        case .files: "Без Корзины. Папку выбирают на управляемом компьютере."
        }
    }
}

extension ControlPermission {
    package var label: String {
        switch self {
        case .off: "Только просмотр"
        case let .pending(code): "Запрос отправлен · \(code)"
        case .denied: "Отклонено. Повторный запрос появится без уведомления."
        case .allowed(0): "Разрешено до отзыва"
        case let .allowed(until):
            "Разрешено до " + Date(timeIntervalSince1970: Double(until)).formatted(date: .omitted, time: .shortened)
        }
    }

    package var actionTitle: String {
        switch self {
        case .off: "Запросить доступ…"
        case .pending: "Запрос отправлен"
        case .denied: "Запросить снова…"
        case .allowed: "Разрешено"
        }
    }
}

extension ControlFailure {
    package var explanation: String {
        switch self {
        case .denied: "На этом компьютере нет разрешения. Проверьте доступ и повторите запрос."
        case .changed: "Объект изменился или исчез. Обновите список и выберите его заново."
        case .protected: "Действие недоступно. Проверьте владельца, разрешённую папку и символические ссылки."
        case .busy: "Агент занят. Повторите через некоторое время."
        case .expired: "Подтверждение устарело. Выберите объект ещё раз."
        case .tooLarge: "Слишком много объектов. Выберите меньшую группу или подпапку."
        case .partial: "Операция выполнена частично. Обновите список перед следующим действием."
        case .failed: "Агенту не удалось выполнить действие. Проверьте права пользователя на управляемом Mac."
        }
    }

    package static func message(_ error: any Error) -> String {
        (error as? Self)?.explanation ?? "Связь прервалась. Результат неизвестен. Проверьте состояние компьютера перед повторной попыткой."
    }
}

extension ControlReply.Outcome {
    package var explanation: String {
        switch self {
        case .exited: "Завершён"
        case .running: "Ещё работает"
        case .protected: "Защищён или принадлежит другому пользователю"
        case .changed: "Завершился или сменился"
        case .failed: "Не удалось завершить"
        }
    }
}

extension RemoteMachine {
    /// An action is never replayed after reconnecting, even when its outcome is unknown.
    private func sendControl(_ command: ControlCommand) async throws -> ControlReply {
        try Task.checkCancellation()
        guard isOnline, control != nil else { throw ControlFailure.denied }
        let message = try await request(timeout: .seconds(60)) { .control(request: $0, command) }
        guard case let .control(_, reply) = message else { throw LinkError.protocolViolation }
        if case let .failure(reason) = reply { throw reason }
        return reply
    }

    package func askForControl(_ scope: ControlScope) async throws {
        guard control?[scope] == .off || control?[scope] == .denied else { throw ControlFailure.denied }
        guard case .done = try await sendControl(.ask(scope)) else { throw LinkError.protocolViolation }
    }

    package func terminate(_ targets: [ProcessTarget], force: Bool) async throws -> [Int32: ControlReply.Outcome] {
        guard control?.processes.granted == true, !targets.isEmpty else { throw ControlFailure.denied }
        guard targets.count <= ControlCommand.maximumTargets else { throw ControlFailure.tooLarge }
        defer { refresh() }
        guard case let .processes(results) = try await sendControl(.terminate(targets, force: force)),
              Set(results.keys) == Set(targets.map(\.pid)) else { throw LinkError.protocolViolation }
        return results
    }

    package func deletionPreview(path: String) async throws -> DeletionPreview {
        guard control?.permitsDeletion(of: path) == true else { throw ControlFailure.protected }
        guard case let .preview(preview) = try await sendControl(.preview(path)) else { throw LinkError.protocolViolation }
        return preview
    }

    package func delete(_ preview: DeletionPreview) async throws {
        guard control?.files.granted == true else { throw ControlFailure.denied }
        defer { diskStamp &+= 1; refresh() }
        guard case .done = try await sendControl(.delete(ticket: preview.ticket)) else { throw LinkError.protocolViolation }
    }
}
