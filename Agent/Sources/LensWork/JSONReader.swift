extension JSONText {
    /// Reads one JSON document. Nil when it is not valid.
    init?(parsing bytes: [UInt8]) {
        var reader = JSONReader(bytes: bytes)
        guard let value = reader.value(depth: 0) else { return nil }
        reader.skipSpace()
        guard reader.position == bytes.count else { return nil }
        self = value
    }

    subscript(_ key: String) -> JSONText? {
        guard case let .object(fields) = self else { return nil }
        return fields.last { $0.0 == key }?.1
    }

    var string: String? { if case let .text(text) = self { text } else { nil } }
    var unsigned: UInt64? { if case let .number(number) = self { number } else { nil } }
    var isTrue: Bool { if case .flag(true) = self { true } else { false } }
    var items: [JSONText]? { if case let .list(items) = self { items } else { nil } }
}

private struct JSONReader {
    let bytes: [UInt8]
    var position = 0

    private var next: UInt8? { position < bytes.count ? bytes[position] : nil }

    mutating func skipSpace() { while let byte = next, [0x20, 0x09, 0x0A, 0x0D].contains(byte) { position += 1 } }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        position += 1
        return true
    }

    private mutating func take(_ word: StaticString, _ value: JSONText) -> JSONText? {
        let end = position + word.utf8CodeUnitCount
        guard end <= bytes.count, word.withUTF8Buffer({ bytes[position..<end].elementsEqual($0) }) else { return nil }
        position = end
        return value
    }

    mutating func value(depth: Int) -> JSONText? {
        guard depth < 200 else { return nil }
        skipSpace()
        switch next {
        case UInt8(ascii: "{"):
            position += 1
            var fields: [(String, JSONText)] = []
            skipSpace()
            if take(UInt8(ascii: "}")) { return .object([]) }
            repeat {
                skipSpace()
                guard let key = string() else { return nil }
                skipSpace()
                guard take(UInt8(ascii: ":")), let value = value(depth: depth + 1) else { return nil }
                fields.append((key, value))
                skipSpace()
            } while take(UInt8(ascii: ","))
            return take(UInt8(ascii: "}")) ? .object(fields) : nil
        case UInt8(ascii: "["):
            position += 1
            var items: [JSONText] = []
            skipSpace()
            if take(UInt8(ascii: "]")) { return .list([]) }
            repeat {
                guard let value = value(depth: depth + 1) else { return nil }
                items.append(value)
                skipSpace()
            } while take(UInt8(ascii: ","))
            return take(UInt8(ascii: "]")) ? .list(items) : nil
        case UInt8(ascii: "\""): return string().map { .text($0) }
        case UInt8(ascii: "t"): return take("true", .flag(true))
        case UInt8(ascii: "f"): return take("false", .flag(false))
        case UInt8(ascii: "n"): return take("null", .null)
        default: return number()
        }
    }

    private mutating func number() -> JSONText? {
        let start = position
        while let byte = next, (0x30...0x39).contains(byte) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains(byte) { position += 1 }
        let text = String(decoding: bytes[start..<position], as: UTF8.self)
        guard text.first != "+", Double(text) != nil else { return nil }
        // Anything but a plain count is only passed on, exactly as it came.
        return UInt64(text).map { .number($0) } ?? .raw(text)
    }

    private mutating func string() -> String? {
        guard take(UInt8(ascii: "\"")) else { return nil }
        var result: [UInt8] = []
        while let byte = next {
            position += 1
            switch byte {
            case UInt8(ascii: "\""): return String(decoding: result, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard let escape = next else { return nil }
                position += 1
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): result.append(escape)
                case UInt8(ascii: "b"): result.append(8)
                case UInt8(ascii: "f"): result.append(12)
                case UInt8(ascii: "n"): result.append(10)
                case UInt8(ascii: "r"): result.append(13)
                case UInt8(ascii: "t"): result.append(9)
                case UInt8(ascii: "u"):
                    guard var code = unit() else { return nil }
                    if (0xD800..<0xDC00).contains(code), next == UInt8(ascii: "\\") {
                        // The second half of a pair.
                        position += 1
                        guard take(UInt8(ascii: "u")), let low = unit(), (0xDC00..<0xE000).contains(low) else { return nil }
                        code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
                    }
                    result += Array(String(Unicode.Scalar(code) ?? "\u{FFFD}").utf8)
                default: return nil
                }
            case 0..<0x20: return nil
            default: result.append(byte)
            }
        }
        return nil
    }

    private mutating func unit() -> UInt32? {
        guard position + 4 <= bytes.count, let code = UInt32(String(decoding: bytes[position..<(position + 4)], as: UTF8.self), radix: 16) else { return nil }
        position += 4
        return code
    }
}
