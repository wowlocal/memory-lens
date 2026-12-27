import Foundation
import LensWire
import MemoryLensCore

/// Wording about machines and connections, the same in every app.
extension LinkError {
    package var explanation: String {
        switch self {
        case .unreachable: "Компьютер не отвечает. Проверьте, что он включён и агент запущен."
        case .timedOut: "Компьютер не ответил вовремя. Если на нём есть Little Snitch или другой фильтр сети, разрешите memory-lens-agent входящие подключения."
        case .wrongAgent: "По этому адресу отвечает не тот компьютер. Возможно, вы в другой сети или соединение перехватывает VPN."
        case .closed: "Соединение прервалось."
        case .rejected(.notPaired):
            "Нет доступа. Откройте Memory Lens на устройстве, у которого он есть, или привяжите компьютер заново."
        case .rejected(.badToken): "Ссылка уже использована или устарела. Создайте новую."
        case .protocolViolation: "Агент ответил непонятным образом. Возможно, его нужно обновить."
        }
    }
}

extension RemoteMachine {
    package var terms: MemoryTerms { MemoryTerms(isLinux: system == .linux) }

    package var symbol: String {
        switch system {
        case .linux: "server.rack"
        case .macOS where (info?.name ?? "").localizedCaseInsensitiveContains("book"): "macbook"
        case .macOS: "macmini"
        case .other: "desktopcomputer"
        }
    }

    package var stateText: String {
        switch state {
        case .paused: "Пауза"
        case .connecting: "Подключаемся…"
        case .online: memory?.pressure.map { "Нагрузка: \($0.title.lowercased())" } ?? "На связи"
        case .offline(.rejected): "Нет доступа"
        case .offline: "Не в сети"
        }
    }

    package var problem: String? {
        if case let .offline(error) = state { error.explanation } else { nil }
    }
}

extension Error {
    /// Text for an alert.
    package var fleetDescription: String { (self as? LinkError)?.explanation ?? localizedDescription }
}
