/// One process in a stream. Sizes are bytes, whole KiB.
public struct WireProcess: Equatable, Sendable {
    public var pid: Int32
    public var parent: Int32
    /// The executable path, or the bare name when the kernel does not reveal the path.
    public var identity: String
    public var footprint: UInt64?
    public var compressed: UInt64?
    /// Tenths of a percent of one core. Nil until two samples exist.
    public var cpu: UInt64?

    public init(pid: Int32, parent: Int32, identity: String, footprint: UInt64?, compressed: UInt64?, cpu: UInt64? = nil) {
        self.pid = pid
        self.parent = parent
        self.identity = identity
        self.footprint = footprint.map { $0 & ~1023 }
        self.compressed = compressed.map { $0 & ~1023 }
        self.cpu = cpu
    }

    public var path: String? { identity.utf8.first == 47 ? identity : nil }

    public var name: String {
        guard identity.utf8.first == 47, let slash = identity.utf8.lastIndex(of: 47) else { return identity }
        return String(identity[identity.index(after: slash)...])
    }
}

/// An encoded update of a process list. The first frame of a stream carries everything, later
/// ones only what changed since the previous frame of the same stream.
public struct ProcessFrame: Equatable, Sendable {
    public var bytes: [UInt8]
    public init(bytes: [UInt8]) { self.bytes = bytes }
}

private enum Field {
    static let identity: UInt8 = 1
    static let footprint: UInt8 = 2
    static let compressed: UInt8 = 4
    static let cpu: UInt8 = 8
}

/// Remembers what one client has seen and encodes the difference.
///
/// Strings are sent once and then referred to by number. New ones are sorted, and each drops the
/// prefix it shares with the one before, which removes most of a list of paths.
public struct ProcessFrameEncoder: Sendable {
    /// Restarting the stream bounds the table when short-lived processes keep adding paths.
    static let maximumStrings = 16_384

    private var sent: [Int32: WireProcess] = [:]
    private var strings: [String: Int] = [:]

    public init() {}

    public mutating func reset() {
        sent = [:]
        strings = [:]
    }

    /// `processes` must not repeat a PID.
    public mutating func encode(_ processes: [WireProcess], uptimeMilliseconds: UInt64) -> ProcessFrame {
        if strings.count > Self.maximumStrings { reset() }
        let isFirst = sent.isEmpty
        let sorted = processes.sorted { $0.pid < $1.pid }

        var added = Set<String>()
        for process in sorted where sent[process.pid]?.identity != process.identity {
            if strings[process.identity] == nil { added.insert(process.identity) }
        }
        var writer = WireWriter(capacity: isFirst ? 32_768 : 1024)
        writer.byte(isFirst ? 1 : 0)
        writer.varint(uptimeMilliseconds)
        writer.varint(added.count)
        var previous: [UInt8] = []
        for text in added.sorted() {
            let bytes = Array(text.utf8)
            let shared = zip(previous, bytes).prefix { $0 == $1 }.count
            writer.varint(shared)
            writer.data(bytes[shared...])
            strings[text] = strings.count
            previous = bytes
        }

        let present = Set(sorted.lazy.map(\.pid))
        let removed = sent.keys.filter { !present.contains($0) }.sorted()
        writer.varint(removed.count)
        var last: Int64 = 0
        for pid in removed {
            writer.varint(UInt64(Int64(pid) - last))
            last = Int64(pid)
            sent[pid] = nil
        }

        var changes: [(WireProcess, UInt8)] = []
        for process in sorted {
            let old = sent[process.pid]
            if old == process { continue }
            var mask: UInt8 = 0
            if old?.identity != process.identity || old?.parent != process.parent { mask |= Field.identity }
            if old?.footprint != process.footprint { mask |= Field.footprint }
            if old?.compressed != process.compressed { mask |= Field.compressed }
            if old?.cpu != process.cpu { mask |= Field.cpu }
            changes.append((process, mask))
            sent[process.pid] = process
        }
        writer.varint(changes.count)
        last = 0
        for (process, mask) in changes {
            writer.varint(UInt64(Int64(process.pid) - last))
            last = Int64(process.pid)
            writer.byte(mask)
            if mask & Field.identity != 0 {
                writer.varint(UInt64(UInt32(bitPattern: process.parent)))
                writer.varint(strings[process.identity] ?? 0)
            }
            if mask & Field.footprint != 0 { writer.optional(process.footprint.map { $0 >> 10 }) }
            if mask & Field.compressed != 0 { writer.optional(process.compressed.map { $0 >> 10 }) }
            if mask & Field.cpu != 0 { writer.optional(process.cpu) }
        }
        return ProcessFrame(bytes: writer.bytes)
    }
}

/// Rebuilds the list on the client. A frame either applies completely or throws, and a client
/// that sees an error reconnects, which starts a new stream.
public struct ProcessFrameDecoder: Sendable {
    private var strings: [String] = []
    public private(set) var processes: [Int32: WireProcess] = [:]
    public private(set) var uptimeMilliseconds: UInt64 = 0

    public init() {}

    public mutating func apply(_ frame: ProcessFrame) throws {
        var reader = WireReader(frame.bytes)
        var next = self
        if try reader.byte() & 1 != 0 { next = Self() }
        next.uptimeMilliseconds = try reader.varint()

        var previous: [UInt8] = []
        for _ in 0..<(try reader.count(minimumSize: 2)) {
            let shared: Int = try reader.integer()
            guard shared <= previous.count else { throw WireError.malformed }
            previous = previous[..<shared] + (try reader.data(limit: 16_384))
            guard previous.count <= 16_384 else { throw WireError.tooLarge }
            next.strings.append(String(decoding: previous, as: UTF8.self).singleLine(limit: 16_384))
        }

        var last: Int64 = 0
        for _ in 0..<(try reader.count()) {
            next.processes[try Self.pid(after: &last, from: &reader)] = nil
        }
        last = 0
        for _ in 0..<(try reader.count(minimumSize: 2)) {
            let pid = try Self.pid(after: &last, from: &reader)
            let mask = try reader.byte()
            var process = next.processes[pid]
                ?? WireProcess(pid: pid, parent: 0, identity: "PID \(pid)", footprint: nil, compressed: nil)
            if mask & Field.identity != 0 {
                process.parent = Int32(bitPattern: try reader.integer(UInt32.self))
                let index: Int = try reader.integer()
                guard next.strings.indices.contains(index) else { throw WireError.malformed }
                process.identity = next.strings[index]
            }
            if mask & Field.footprint != 0 { process.footprint = try reader.optionalKibibytes() }
            if mask & Field.compressed != 0 { process.compressed = try reader.optionalKibibytes() }
            if mask & Field.cpu != 0 { process.cpu = try reader.optional() }
            next.processes[pid] = process
        }
        self = next
    }

    private static func pid(after last: inout Int64, from reader: inout WireReader) throws -> Int32 {
        let step: UInt32 = try reader.integer()
        last += Int64(step)
        guard let pid = Int32(exactly: last) else { throw WireError.malformed }
        return pid
    }
}
