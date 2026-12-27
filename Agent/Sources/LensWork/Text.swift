import LensSampling
import LensWire

/// Compact JSON without Foundation, which would add 40 MB to the static Linux build.
indirect enum JSONText {
    case text(String), number(UInt64), decimal(Double), flag(Bool), null, list([JSONText]), object([(String, JSONText)])
    /// JSON as it is.
    case raw(String)

    static func optional(_ text: String?) -> JSONText { text.map { $0.isEmpty ? .null : .text($0) } ?? .null }
    static func optional(_ number: UInt64?) -> JSONText { number.map { .number($0) } ?? .null }

    var encoded: String {
        switch self {
        case let .text(text): return Self.quote(text)
        case let .number(value): return String(value)
        case let .decimal(value):
            // The native counters resolve tenths of a percent. Keep that digit in the CLI too.
            let thousandths = Int((value * 1000).rounded())
            let digits = String(1000 + thousandths % 1000).dropFirst()
            return "\(thousandths / 1000).\(digits)"
        case let .flag(value): return value ? "true" : "false"
        case .null: return "null"
        case let .raw(text): return text
        case let .list(items): return "[" + items.map(\.encoded).joined(separator: ",") + "]"
        case let .object(fields): return "{" + fields.map { "\(Self.quote($0.0)):\($0.1.encoded)" }.joined(separator: ",") + "}"
        }
    }

    private static func quote(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case _ where scalar.value < 0x20 || (0x7F..<0xA0).contains(scalar.value):
                let digits = String(scalar.value, radix: 16)
                result += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

enum Words {
    static func size(_ bytes: UInt64) -> String {
        for (scale, unit) in [(1 << 40, "TiB"), (1 << 30, "GiB"), (1 << 20, "MiB"), (1 << 10, "KiB")] as [(UInt64, String)] where bytes >= scale {
            let tenths = (bytes * 10 + scale / 2) / scale
            return "\(tenths / 10).\(tenths % 10) \(unit)"
        }
        return "\(bytes) B"
    }

    static func duration(_ seconds: UInt64) -> String {
        seconds < 60 ? "\(seconds) s" : seconds < 3600 ? "\((seconds + 30) / 60) min" : "\(seconds / 3600) h \(seconds % 3600 / 60) min"
    }

    /// `90`, `45s`, `30m` or `2h`, in seconds.
    static func parse(duration text: String) -> UInt64? {
        let scale: UInt64 = text.hasSuffix("h") ? 3600 : text.hasSuffix("m") ? 60 : 1
        guard let value = UInt64(text.hasSuffix("h") || text.hasSuffix("m") || text.hasSuffix("s") ? text.dropLast() : text[...]), value <= 1_000_000 else { return nil }
        return value * scale
    }

    /// Who holds or wants something, for people.
    static func holder(_ claim: Claim) -> String {
        let who = claim.agentKind.isEmpty ? "process \(claim.owner.pid)" : CodingAgent.title(of: claim.agentKind)
        return "\(who)\(claim.task.isEmpty ? "" : " for “\(claim.task)”")\(claim.folder.isEmpty ? "" : " in \(claim.folder)")"
    }

    static func names(_ claim: Claim) -> String { claim.resources.map(\.text).joined(separator: ", ") }
}

/// Exit statuses of the commands here, the same as of the other commands plus one.
enum WorkExit {
    static let success: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 2
    /// Somebody else holds it. The number is `EX_TEMPFAIL`: try again later.
    static let busy: Int32 = 75
}

extension String {
    /// The place right after the first occurrence.
    ///
    /// `contains` with a text looks harmless, but on Linux it is the one of Foundation and brings
    /// all of ICU into the program.
    func range(ofFirst text: String) -> String.Index? {
        let own = Array(utf8), sought = Array(text.utf8)
        guard sought.count <= own.count, let first = sought.first else { return nil }
        for start in 0...(own.count - sought.count) where own[start] == first && own[start..<(start + sought.count)].elementsEqual(sought) {
            return utf8.index(startIndex, offsetBy: start + sought.count)
        }
        return nil
    }

    func includes(_ text: String) -> Bool { range(ofFirst: text) != nil }
}
