/// An encoded system sample: the fields that changed, as differences.
public struct SystemFrame: Equatable, Sendable {
    public var bytes: [UInt8]
    public init(bytes: [UInt8]) { self.bytes = bytes }
}

/// The fields of a sample as numbers, zero standing for "none". New fields go before the GPUs'.
private struct SystemFields {
    static let count = 15
    static let perGPU = 5
    static let memory = 1...5
    static let diskFree = 14

    var values: [UInt64]
    var names: [String]

    init(_ sample: SystemSample) {
        func some(_ value: UInt64?) -> UInt64 { value.map { $0 + 1 } ?? 0 }
        func pages(_ value: UInt64) -> UInt64 { value >> 12 }
        values = [
            pages(sample.total), pages(sample.anonymous), pages(sample.compressed), pages(sample.wired), pages(sample.files),
            pages(sample.free), some(sample.pressure.map(UInt64.init)), some(sample.swapUsed.map(pages)),
            some(sample.swapTotal.map(pages)), sample.swapIns, sample.swapOuts, some(sample.cpu), some(sample.load),
            some(sample.diskTotal.map(pages)), some(sample.diskFree.map(pages)),
        ]
        for gpu in sample.gpus {
            values += [some(gpu.utilization), some(gpu.memoryUsed.map(pages)), some(gpu.memoryTotal.map(pages)),
                       some(gpu.temperature), some(gpu.watts)]
        }
        names = sample.gpus.map(\.name)
    }

    init() {
        values = [UInt64](repeating: 0, count: Self.count)
        names = []
    }

    func sample(uptimeMilliseconds: UInt64) -> SystemSample {
        func some(_ index: Int) -> UInt64? { values[index] == 0 ? nil : values[index] - 1 }
        func size(_ index: Int) -> UInt64? { some(index).map { $0 << 12 } }
        return SystemSample(
            uptimeMilliseconds: uptimeMilliseconds, total: values[0] << 12, anonymous: values[1] << 12, compressed: values[2] << 12,
            wired: values[3] << 12, files: values[4] << 12, free: values[5] << 12, pressure: some(6).flatMap(UInt8.init(exactly:)),
            swapUsed: size(7), swapTotal: size(8), swapIns: values[9], swapOuts: values[10], cpu: some(11), load: some(12),
            diskTotal: size(13), diskFree: size(14),
            gpus: names.enumerated().map { index, name in
                let base = Self.count + index * Self.perGPU
                return GPUSample(name: name, utilization: some(base), memoryUsed: size(base + 1), memoryTotal: size(base + 2),
                                 temperature: some(base + 3), watts: some(base + 4))
            }
        )
    }

    /// How far each field may drift before it warrants an extra message.
    func step(_ index: Int, isCoarse: Bool) -> UInt64 {
        guard isCoarse else { return Self.memory.contains(index) || index == 7 || index == 14 ? 16 : 1 }
        switch index {
        case Self.memory, 7: return max(16, values[0] >> 10)
        case 9, 10, 12: return .max  // paging and load are shown only in detail
        case 11: return 10
        // The free-space label is in bytes, independent of drive capacity.
        // A 4 TiB drive used to need a 4 GiB change to wake the overview.
        case Self.diskFree: return min(8192, max(16, values[13] >> 10)) // at most 32 MiB
        case Self.count...:
            switch (index - Self.count) % Self.perGPU {
            case 0, 3: return 2
            case 1: return max(16, values[0] >> 10)
            case 4: return 5
            default: return 1
            }
        default: return 1
        }
    }
}

/// Remembers what one client knows and encodes the difference.
public struct SystemFrameEncoder: Sendable {
    private var sent: [UInt64] = []
    private var names: [String] = []
    private var time: UInt64 = 0
    private var reclaimable: UInt64?
    private var purgeable: UInt64?
    private var reusable: UInt64?

    public init() {}

    public mutating func reset() { self = Self() }

    /// Nil when nothing changed enough to matter; `always` sends the frame anyway.
    public mutating func encode(_ sample: SystemSample, isCoarse: Bool, always: Bool) -> SystemFrame? {
        let fields = SystemFields(sample)
        let isFirst = sent.isEmpty || names != fields.names
        if isFirst {
            sent = [UInt64](repeating: 0, count: fields.values.count)
            names = fields.names
            time = 0
            reclaimable = nil
            purgeable = nil
            reusable = nil
        }
        var changed = fields.values.indices.filter { index in
            let old = sent[index], new = fields.values[index]
            guard old != new else { return false }
            return isFirst || old == 0 || new == 0 || max(old, new) - min(old, new) >= fields.step(index, isCoarse: isCoarse)
        }
        // Fields drift separately. If together they no longer fit in the installed memory, send
        // them all as they are.
        let memory = SystemFields.memory.reduce(0) { $0 + (changed.contains($1) ? fields.values[$1] : sent[$1]) }
        if memory > fields.values[0] {
            changed = fields.values.indices.filter { sent[$0] != fields.values[$0] && (changed.contains($0) || SystemFields.memory.contains($0)) }
        }
        // The extra estimate can change even when APFS retains exactly the
        // same number of blocks (for example after emptying the Trash).
        let extra = sample.diskReclaimable.map { $0 >> 12 }
        let hasEstimateUpdate = extra != reclaimable
        // The extra counters describe existing pages. Keep them out of the physical sum
        // and don't wake an idle overview just because a page changed its reclaim policy.
        let purgeablePages = sample.purgeable.map { $0 >> 12 }
        let reusablePages = sample.reusable.map { $0 >> 12 }
        let hasRAMUpdate = purgeablePages != purgeable || reusablePages != reusable
        guard isFirst || always || !changed.isEmpty || hasEstimateUpdate || (!isCoarse && hasRAMUpdate) else { return nil }
        // If a packet is already going out (including a heartbeat), keep the
        // free-space counter exact. Values follow the mask in field order.
        let disk = SystemFields.diskFree
        if sent[disk] != fields.values[disk], !changed.contains(disk) {
            changed.insert(disk, at: changed.firstIndex { $0 > disk } ?? changed.endIndex)
        }

        var writer = WireWriter()
        // Earlier readers test bit 0 and stop after the last GPU. Keep all
        // field offsets intact and append a trailer only when it changes.
        writer.byte((isFirst ? 1 : 0) | (hasEstimateUpdate ? 2 : 0) | (hasRAMUpdate ? 4 : 0))
        writer.varint(sample.uptimeMilliseconds - min(time, sample.uptimeMilliseconds))
        time = sample.uptimeMilliseconds
        if isFirst {
            writer.varint(names.count)
            names.forEach { writer.string($0) }
        }
        for start in stride(from: 0, to: sent.count, by: 49) {
            writer.varint(changed.reduce(UInt64(0)) { $1 >= start && $1 < start + 49 ? $0 | 1 << UInt64($1 - start) : $0 })
        }
        for index in changed {
            writer.signed(Int64(bitPattern: fields.values[index] &- sent[index]))
            sent[index] = fields.values[index]
        }
        if hasEstimateUpdate {
            writer.optional(extra)
            reclaimable = extra
        }
        if hasRAMUpdate {
            writer.optional(purgeablePages)
            writer.optional(reusablePages)
            purgeable = purgeablePages
            reusable = reusablePages
        }
        return SystemFrame(bytes: writer.bytes)
    }
}

public struct SystemFrameDecoder: Sendable {
    private var fields = SystemFields()
    private var time: UInt64 = 0
    private var reclaimable: UInt64?
    private var purgeable: UInt64?
    private var reusable: UInt64?

    public init() {}

    public mutating func apply(_ frame: SystemFrame) throws -> SystemSample {
        var reader = WireReader(frame.bytes)
        let flags = try reader.byte()
        if flags & 1 != 0 {
            self = Self()
            time = try reader.varint()
            fields.names = try (0..<reader.count()).map { _ in try reader.string(limit: 512).singleLine() }
            fields.values = [UInt64](repeating: 0, count: SystemFields.count + fields.names.count * SystemFields.perGPU)
        } else {
            let (sum, overflow) = time.addingReportingOverflow(try reader.varint())
            guard !overflow else { throw WireError.malformed }
            time = sum
        }
        var masks: [UInt64] = []
        for _ in stride(from: 0, to: fields.values.count, by: 49) { masks.append(try reader.varint()) }
        for index in fields.values.indices where masks[index / 49] >> UInt64(index % 49) & 1 != 0 {
            let value = try reader.difference(from: fields.values[index])
            guard value < 1 << 50 else { throw WireError.malformed }
            fields.values[index] = value
        }
        func optionalBytes() throws -> UInt64? {
            let pages = try reader.optional()
            guard (pages ?? 0) < 1 << 50 else { throw WireError.malformed }
            return pages.map { $0 << 12 }
        }
        if flags & 2 != 0 { reclaimable = try optionalBytes() }
        if flags & 4 != 0 {
            purgeable = try optionalBytes()
            reusable = try optionalBytes()
        }
        var sample = fields.sample(uptimeMilliseconds: time)
        sample.diskReclaimable = reclaimable
        sample.purgeable = purgeable
        sample.reusable = reusable
        return sample
    }
}
