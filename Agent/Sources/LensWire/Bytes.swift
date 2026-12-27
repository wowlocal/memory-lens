public enum WireError: Error, Equatable {
    case truncated
    case malformed
    case tooLarge
    /// Authentication or decryption failed. Never says more, on purpose.
    case cryptography
}

/// Append-only encoder. Integers are LEB128 varints, so small numbers cost one byte.
public struct WireWriter: Sendable {
    public private(set) var bytes: [UInt8]

    public init(capacity: Int = 128) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    public mutating func byte(_ value: UInt8) { bytes.append(value) }

    public mutating func varint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    public mutating func varint(_ value: Int) { varint(UInt64(max(0, value))) }

    /// Zero means "no value", so a missing measurement never looks like a measured zero.
    public mutating func optional(_ value: UInt64?) {
        varint(value.map { $0 == .max ? $0 : $0 + 1 } ?? 0)
    }

    public mutating func raw<S: Sequence>(_ value: S) where S.Element == UInt8 { bytes.append(contentsOf: value) }

    public mutating func data<C: Collection>(_ value: C) where C.Element == UInt8 {
        varint(value.count)
        bytes.append(contentsOf: value)
    }

    public mutating func string(_ value: String) { data(value.utf8) }

    /// An empty string stands for a missing one.
    public mutating func optional(_ value: String?) { string(value ?? "") }
}

/// Bounds-checked decoder: every read either succeeds or throws, whatever the input.
public struct WireReader: Sendable {
    private let bytes: [UInt8]
    private var cursor = 0

    public init(_ bytes: [UInt8]) { self.bytes = bytes }

    public var remaining: Int { bytes.count - cursor }

    public mutating func byte() throws -> UInt8 {
        guard cursor < bytes.count else { throw WireError.truncated }
        defer { cursor += 1 }
        return bytes[cursor]
    }

    public mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let next = try byte()
            let bits = UInt64(next & 0x7F)
            guard shift < 63 || (shift == 63 && bits <= 1) else { throw WireError.malformed }
            result |= bits << shift
            if next < 0x80 { return result }
            shift += 7
        }
    }

    /// A number of items that each take at least `minimumSize` bytes. Checking it against what is
    /// left keeps a forged count from reserving memory.
    public mutating func count(minimumSize: Int = 1) throws -> Int {
        let value = try varint()
        guard value <= UInt64(remaining / max(1, minimumSize)) else { throw WireError.truncated }
        return Int(value)
    }

    public mutating func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        guard let value = T(exactly: try varint()) else { throw WireError.malformed }
        return value
    }

    public mutating func optional() throws -> UInt64? {
        let value = try varint()
        return value == 0 ? nil : value - 1
    }

    public mutating func raw(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining else { throw WireError.truncated }
        defer { cursor += count }
        return Array(bytes[cursor..<cursor + count])
    }

    public mutating func data(limit: Int = .max) throws -> [UInt8] {
        let length = try count()
        guard length <= limit else { throw WireError.tooLarge }
        return try raw(length)
    }

    public mutating func string(limit: Int = 4096) throws -> String {
        String(decoding: try data(limit: limit), as: UTF8.self)
    }

    public mutating func optionalString(limit: Int = 4096) throws -> String? {
        let value = try string(limit: limit)
        return value.isEmpty ? nil : value
    }
}

public enum Hex {
    private static let digits = Array("0123456789abcdef".utf8)

    public static func encode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var text: [UInt8] = []
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 15)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    public static func decode<S: StringProtocol>(_ text: S) -> [UInt8]? {
        var bytes: [UInt8] = []
        var high: UInt8?
        for character in text.utf8 {
            let value: UInt8
            switch character {
            case 48...57: value = character - 48
            case 97...102: value = character - 87
            case 65...70: value = character - 55
            default: return nil
            }
            if let first = high {
                bytes.append(first << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        return high == nil ? bytes : nil
    }
}

public enum Base64URL {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    public static func encode(_ bytes: [UInt8]) -> String {
        var text: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let chunk = bytes[index..<min(index + 3, bytes.count)]
            var value: UInt32 = 0
            for offset in 0..<3 { value = value << 8 | UInt32(offset < chunk.count ? chunk[index + offset] : 0) }
            for position in 0...chunk.count { text.append(alphabet[Int(value >> UInt32(18 - 6 * position) & 63)]) }
            index += 3
        }
        return String(decoding: text, as: UTF8.self)
    }

    public static func decode<S: StringProtocol>(_ text: S) -> [UInt8]? {
        var bytes: [UInt8] = []
        var value: UInt32 = 0
        var bits = 0
        for character in text.utf8 {
            let digit: UInt32
            switch character {
            case 65...90: digit = UInt32(character) - 65
            case 97...122: digit = UInt32(character) - 71
            case 48...57: digit = UInt32(character) + 4
            case 45, 43: digit = 62
            case 95, 47: digit = 63
            case 61: continue
            default: return nil
            }
            value = value << 6 | digit
            bits += 6
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(bits)))
                value &= (1 << UInt32(bits)) - 1
            }
        }
        return bytes
    }
}

extension String {
    /// A name safe to print in a terminal and to keep on one line of a text file.
    public func singleLine(limit: Int = 128) -> String {
        var result = ""
        for scalar in unicodeScalars {
            // C0, DEL, C1, line separators and bidi controls could rewrite what a reader sees.
            switch scalar.value {
            case 0..<0x20, 0x7F..<0xA0, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069: continue
            default: result.unicodeScalars.append(scalar)
            }
            if result.utf8.count >= limit { break }
        }
        return result
    }
}
