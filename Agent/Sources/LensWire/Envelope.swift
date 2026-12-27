/// Several messages in one record. Everything due at the same moment travels together: one
/// packet, one encryption tag and one chance for the compressor to see it all.
public enum Envelope {
    public static func seal(_ messages: [[UInt8]]) -> [UInt8] {
        var writer = WireWriter(capacity: messages.reduce(8) { $0 + $1.count + 3 })
        for message in messages { writer.data(message) }
        return Compression.pack(writer.bytes)
    }

    public static func open(_ bytes: [UInt8], limit: Int) throws -> [[UInt8]] {
        var reader = WireReader(try Compression.unpack(bytes, limit: limit))
        var messages: [[UInt8]] = []
        while reader.remaining > 0 { messages.append(try reader.data()) }
        return messages
    }

    /// Names the contents of a greeting, so that it need not be sent again.
    public static func digest(_ messages: [[UInt8]]) -> [UInt8] {
        Array(Digest.sha256(messages.flatMap { $0 }).prefix(8))
    }
}

extension WireWriter {
    /// Small differences in either direction take one byte.
    mutating func signed(_ value: Int64) { varint(UInt64(bitPattern: (value << 1) ^ (value >> 63))) }
}

extension WireReader {
    mutating func signed() throws -> Int64 {
        let value = try varint()
        return Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
    }

    /// Applies a difference to an optional value stored with zero for "none".
    mutating func difference(from old: UInt64) throws -> UInt64 {
        let (value, overflow) = Int64(bitPattern: old).addingReportingOverflow(try signed())
        guard !overflow, value >= 0 else { throw WireError.malformed }
        return UInt64(value)
    }
}
