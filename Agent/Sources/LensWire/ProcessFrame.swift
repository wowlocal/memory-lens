/// One process in a stream. Sizes are bytes.
public struct WireProcess: Equatable, Sendable {
    public var pid: Int32
    public var parent: Int32
    /// The executable path, or the bare name when the kernel does not reveal the path.
    public var identity: String
    public var footprint: UInt64?
    public var compressed: UInt64?
    /// Tenths of a percent of one core. Nil until two samples exist.
    public var cpu: UInt64?
    /// Opaque identifier of this lifetime of the PID. Absent for read-only subscriptions.
    public var startID: UInt64?

    public init(pid: Int32, parent: Int32, identity: String, footprint: UInt64?, compressed: UInt64?, cpu: UInt64? = nil,
                startID: UInt64? = nil) {
        self.pid = pid
        self.parent = parent
        self.identity = identity
        self.footprint = footprint
        self.compressed = compressed
        self.cpu = cpu
        self.startID = startID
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

/// Rates over the same interval as the process list, in thousandths of one core. The first
/// entries of `parents` explain part of `exited`, never extra CPU time.
public struct CPUAttribution: Equatable, Sendable {
    public var busy: UInt64
    public var exited: UInt64
    public var kernel: UInt64?
    public var parents: [HistoryPoint.Share]

    public init(busy: UInt64, exited: UInt64, kernel: UInt64?, parents: [HistoryPoint.Share] = []) {
        self.busy = busy
        self.exited = exited
        self.kernel = kernel
        self.parents = parents
    }

    func write(to writer: inout WireWriter) {
        writer.varint(busy)
        writer.varint(exited)
        writer.optional(kernel)
        writer.varint(parents.count)
        for parent in parents {
            writer.string(parent.name)
            writer.varint(UInt64(parent.load))
        }
    }

    init(from reader: inout WireReader) throws {
        busy = try reader.varint()
        exited = try reader.varint()
        kernel = try reader.optional()
        let count = try reader.count(minimumSize: 2)
        guard busy <= 16_384_000, exited <= busy, kernel ?? 0 <= busy, count <= 16 else { throw WireError.malformed }
        parents = []
        for _ in 0..<count {
            parents.append(.init(name: try reader.string(limit: 512).singleLine(limit: 80), load: try reader.integer()))
        }
    }
}

/// Numbers of one process as they travel: 4 KiB pages and tenths of a percent, zero for "none".
private struct Row: Equatable, Sendable {
    var pid: Int32
    var parent: Int32
    var identity: Int
    var footprint: UInt64
    var compressed: UInt64
    var cpu: UInt64
    var startID: UInt64?

    static func pages(_ bytes: UInt64?) -> UInt64 { bytes.map { ($0 + 2048) >> 12 + 1 } ?? 0 }
    static func bytes(_ pages: UInt64) -> UInt64? { pages == 0 ? nil : (pages - 1) << 12 }

    /// Below 0.3 % a process only blinks as the scheduler looks at it.
    static func load(_ cpu: UInt64?) -> UInt64 { cpu.map { ($0 < 3 ? 0 : $0) + 1 } ?? 0 }

    /// Sizes may drift by 64 KiB, less for small processes. The apps show tenths of a MiB.
    static func differs(size new: UInt64, from old: UInt64) -> Bool {
        guard new != old else { return false }
        return new == 0 || old == 0 || max(new, old) - min(new, old) >= max(1, min(16, old / 64))
    }

    static func differs(load new: UInt64, from old: UInt64) -> Bool {
        guard new != old else { return false }
        return new <= 1 || old <= 1 || max(new, old) - min(new, old) >= max(3, old / 20)
    }
}

private enum Field {
    static let identity: UInt64 = 1
    static let footprint: UInt64 = 2
    static let compressed: UInt64 = 4
    static let cpu: UInt64 = 8
}

/// Remembers what one client has seen and encodes the difference.
///
/// Both ends keep the list in PID order and refer to a process by its place, which takes less
/// than a PID. Values of one kind stand together, so that they pack well. Strings are sent once
/// and then referred to by number; new ones are sorted, and each drops the prefix it shares
/// with the one before.
public struct ProcessFrameEncoder: Sendable {
    /// Restarting the stream bounds the table when short-lived processes keep adding paths.
    static let maximumStrings = 16_384

    private var sent: [Row] = []
    private var strings: [String: Int] = [:]
    /// The same strings by number.
    private var texts: [String] = []
    private var isFirst = true
    private var lastAttribution: CPUAttribution?

    public init() {}

    public mutating func reset() { self = Self() }

    /// A client may only act on identities it actually received on this connection.
    public func executables(for targets: [ProcessTarget]) -> [Int32: String] {
        let wanted = Set(targets)
        var matches: [Int32: String] = [:]
        for row in sent {
            guard let startID = row.startID, wanted.contains(ProcessTarget(pid: row.pid, startID: startID)) else { continue }
            matches[row.pid] = texts[row.identity]
        }
        return matches
    }

    /// Nil when nothing changed enough to be seen. `processes` must not repeat a PID.
    public mutating func encode(_ processes: [WireProcess], attribution: CPUAttribution? = nil,
                                includeStartIDs: Bool = false) -> ProcessFrame? {
        if strings.count > Self.maximumStrings { reset() }
        let order = processes.indices.sorted { processes[$0].pid < processes[$1].pid }

        // A known process nearly always keeps its path, and comparing is cheaper than hashing.
        var identities = [Int](repeating: -1, count: processes.count)
        var added = Set<String>(), place = 0
        for index in order {
            while place < sent.count, sent[place].pid < processes[index].pid { place += 1 }
            let text = processes[index].identity
            if place < sent.count, sent[place].pid == processes[index].pid, texts[sent[place].identity] == text {
                identities[index] = sent[place].identity
            } else if let known = strings[text] {
                identities[index] = known
            } else {
                added.insert(text)
            }
        }
        var writer = WireWriter(capacity: isFirst ? 48 * 1024 : 1024)
        writer.byte((isFirst ? 1 : 0) | (attribution == nil ? 0 : 2) | (includeStartIDs ? 4 : 0))
        writer.varint(added.count)
        var previous: [UInt8] = []
        for text in added.sorted() {
            let bytes = Array(text.utf8)
            let shared = zip(previous, bytes).prefix { $0 == $1 }.count
            writer.varint(shared)
            writer.data(bytes[shared...])
            strings[text] = texts.count
            texts.append(text)
            previous = bytes
        }

        // Walk both sorted lists at once.
        var removed: [Int] = [], fresh: [Row] = [], next: [Row] = []
        var starts: [Int] = []
        var heads: [(place: Int, mask: UInt64)] = [], changedIdentities = WireWriter(), footprints = WireWriter()
        var compressed = WireWriter(), loads = WireWriter()
        next.reserveCapacity(processes.count)
        var old = 0, kept = 0
        for index in order {
            let process = processes[index]
            while old < sent.count, sent[old].pid < process.pid {
                removed.append(old)
                old += 1
            }
            let identity = identities[index] >= 0 ? identities[index] : strings[process.identity] ?? 0
            var row = Row(pid: process.pid, parent: process.parent, identity: identity,
                          footprint: Row.pages(process.footprint), compressed: Row.pages(process.compressed),
                          cpu: attribution == nil ? Row.load(process.cpu) : process.cpu.map { $0 + 1 } ?? 0,
                          startID: includeStartIDs ? process.startID : nil)
            let previous = old < sent.count && sent[old].pid == process.pid ? sent[old].startID : nil
            if includeStartIDs, row.startID != previous { starts.append(next.count) }
            guard old < sent.count, sent[old].pid == process.pid else {
                fresh.append(row)
                next.append(row)
                continue
            }
            let known = sent[old]
            var mask: UInt64 = 0
            if row.identity != known.identity || row.parent != known.parent {
                mask |= Field.identity
                changedIdentities.varint(row.identity)
                changedIdentities.varint(UInt64(UInt32(bitPattern: row.parent)))
            }
            if Row.differs(size: row.footprint, from: known.footprint) {
                mask |= Field.footprint
                footprints.signed(Int64(row.footprint) - Int64(known.footprint))
            } else {
                row.footprint = known.footprint
            }
            if Row.differs(size: row.compressed, from: known.compressed) {
                mask |= Field.compressed
                compressed.signed(Int64(row.compressed) - Int64(known.compressed))
            } else {
                row.compressed = known.compressed
            }
            if attribution != nil ? row.cpu != known.cpu : Row.differs(load: row.cpu, from: known.cpu) {
                mask |= Field.cpu
                loads.varint(row.cpu)
            } else {
                row.cpu = known.cpu
            }
            if mask != 0 { heads.append((kept, mask)) }
            next.append(row)
            old += 1
            kept += 1
        }
        while old < sent.count {
            removed.append(old)
            old += 1
        }
        guard isFirst || !removed.isEmpty || !fresh.isEmpty || !heads.isEmpty || !starts.isEmpty || lastAttribution != attribution else { return nil }

        writer.gaps(removed)
        var last = 0
        writer.varint(heads.count)
        for head in heads {
            writer.varint(UInt64(head.place - last) << 4 | head.mask)
            last = head.place
        }
        for column in [changedIdentities, footprints, compressed, loads] { writer.raw(column.bytes) }

        writer.gaps(fresh.map { Int($0.pid) })
        fresh.forEach { writer.varint(UInt64(UInt32(bitPattern: $0.parent))) }
        fresh.forEach { writer.varint($0.identity) }
        fresh.forEach { writer.varint($0.footprint) }
        fresh.forEach { writer.varint($0.compressed) }
        fresh.forEach { writer.varint($0.cpu) }
        // Old decoders ignore the tail and continue reading the ordinary process deltas.
        attribution?.write(to: &writer)
        if includeStartIDs {
            writer.gaps(starts)
            for index in starts { writer.optional(next[index].startID) }
        }
        lastAttribution = attribution
        sent = next
        isFirst = false
        return ProcessFrame(bytes: writer.bytes)
    }
}

private extension WireWriter {
    /// A rising list as its length and the steps between its items.
    mutating func gaps(_ values: [Int]) {
        varint(values.count)
        var last = 0
        for value in values {
            varint(value - last)
            last = value
        }
    }
}

private extension WireReader {
    mutating func gaps(below limit: Int) throws -> [Int] {
        var last = 0
        return try (0..<count()).map { index in
            let step = try varint()
            guard step < UInt64(limit), index == 0 || step > 0 else { throw WireError.malformed }
            last += Int(step)
            guard last < limit else { throw WireError.malformed }
            return last
        }
    }

    mutating func size(from old: UInt64 = 0) throws -> UInt64 {
        let value = try difference(from: old)
        guard value < 1 << 44 else { throw WireError.malformed }
        return value
    }
}

/// Rebuilds the list on the client. After an error the decoder is useless: the client
/// reconnects, which starts a new stream.
public struct ProcessFrameDecoder: Sendable {
    private var strings: [String] = []
    private var rows: [Row] = []
    public private(set) var attribution: CPUAttribution?

    public init() {}

    /// In PID order.
    public var processes: [WireProcess] {
        rows.map {
            WireProcess(pid: $0.pid, parent: $0.parent, identity: strings[$0.identity], footprint: Row.bytes($0.footprint),
                        compressed: Row.bytes($0.compressed), cpu: $0.cpu == 0 ? nil : $0.cpu - 1, startID: $0.startID)
        }
    }

    public mutating func apply(_ frame: ProcessFrame) throws {
        var reader = WireReader(frame.bytes)
        let flags = try reader.byte()
        if flags & 1 != 0 { self = Self() }
        var previous: [UInt8] = []
        for _ in 0..<(try reader.count(minimumSize: 2)) {
            let shared: Int = try reader.integer()
            guard shared <= previous.count else { throw WireError.malformed }
            previous = previous[..<shared] + (try reader.data(limit: 16_384))
            guard previous.count <= 16_384, strings.count < 1 << 20 else { throw WireError.tooLarge }
            strings.append(String(decoding: previous, as: UTF8.self).singleLine(limit: 16_384))
        }

        let removed = try reader.gaps(below: rows.count)
        if !removed.isEmpty {
            var next = removed[...], kept: [Row] = []
            kept.reserveCapacity(rows.count)
            for (place, row) in rows.enumerated() {
                if place == next.first { next.removeFirst() } else { kept.append(row) }
            }
            rows = kept
        }

        var heads: [(place: Int, mask: UInt64)] = [], place = 0
        for _ in 0..<(try reader.count()) {
            let head = try reader.varint()
            guard head >> 4 < UInt64(rows.count) else { throw WireError.malformed }
            place += Int(head >> 4)
            guard place < rows.count else { throw WireError.malformed }
            heads.append((place, head & 15))
        }
        for head in heads where head.mask & Field.identity != 0 {
            let identity: Int = try reader.integer()
            guard strings.indices.contains(identity) else { throw WireError.malformed }
            rows[head.place].identity = identity
            rows[head.place].parent = Int32(bitPattern: try reader.integer(UInt32.self))
        }
        for head in heads where head.mask & Field.footprint != 0 {
            rows[head.place].footprint = try reader.size(from: rows[head.place].footprint)
        }
        for head in heads where head.mask & Field.compressed != 0 {
            rows[head.place].compressed = try reader.size(from: rows[head.place].compressed)
        }
        for head in heads where head.mask & Field.cpu != 0 { rows[head.place].cpu = try reader.varint() }

        var fresh = try reader.gaps(below: Int(Int32.max)).map {
            Row(pid: Int32($0), parent: 0, identity: 0, footprint: 0, compressed: 0, cpu: 0)
        }
        for index in fresh.indices { fresh[index].parent = Int32(bitPattern: try reader.integer(UInt32.self)) }
        for index in fresh.indices {
            fresh[index].identity = try reader.integer()
            guard strings.indices.contains(fresh[index].identity) else { throw WireError.malformed }
        }
        for keyPath in [\Row.footprint, \Row.compressed] {
            for index in fresh.indices {
                let value = try reader.varint()
                guard value < 1 << 44 else { throw WireError.malformed }
                fresh[index][keyPath: keyPath] = value
            }
        }
        for index in fresh.indices { fresh[index].cpu = try reader.varint() }
        attribution = flags & 2 != 0 ? try CPUAttribution(from: &reader) : nil
        if !fresh.isEmpty { try merge(fresh) }
        if flags & 4 != 0 {
            for index in try reader.gaps(below: rows.count) { rows[index].startID = try reader.optional() }
        }
    }

    private mutating func merge(_ fresh: [Row]) throws {
        var merged: [Row] = [], left = rows[...], right = fresh[...]
        merged.reserveCapacity(rows.count + fresh.count)
        while let a = left.first, let b = right.first {
            guard a.pid != b.pid else { throw WireError.malformed }
            merged.append(a.pid < b.pid ? left.removeFirst() : right.removeFirst())
        }
        rows = merged + left + right
    }
}
