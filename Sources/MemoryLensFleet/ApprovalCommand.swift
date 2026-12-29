import LensWire

/// The clipboard must contain only a fixed executable, fixed flags and a canonical
/// request code. Never paste device names or paths supplied by another machine.
package enum ApprovalCommand: Int, CaseIterable, Sendable {
    case hour, always, code

    package var title: String {
        switch self {
        case .hour: "На час"
        case .always: "До отзыва"
        case .code: "Только код"
        }
    }

    package var symbol: String {
        switch self {
        case .hour: "clock"
        case .always: "infinity"
        case .code: "number"
        }
    }

    package func text(for permission: ControlPermission?) -> String? {
        guard case let .pending(code) = permission, code.utf8.count == 12,
              let bytes = Hex.decode(code), bytes.count == 6 else { return nil }
        let safe = Hex.encode(bytes)
        if self == .code { return safe }
        return "tyto-agent control allow " + safe + (self == .always ? " --always" : "")
    }
}
