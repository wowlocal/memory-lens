/// How busy a machine was during one minute, or during a quarter of an hour.
public struct HistoryPoint: Equatable, Sendable {
    public struct Share: Equatable, Sendable {
        public var name: String
        /// Thousandths of one processor core, or of one GPU.
        public var load: UInt32
        public init(name: String, load: UInt32) {
            self.name = name
            self.load = load
        }
    }

    /// The minute it ends at, counted from 1970.
    public var minute: UInt32
    /// Thousandths of the whole machine, averaged over the period.
    public var cpu: UInt16?
    public var gpu: UInt16?
    /// The busiest minute of the period.
    public var cpuPeak: UInt16?
    public var gpuPeak: UInt16?
    /// Thousandths of the installed memory, file cache not counted.
    public var memory: UInt16
    /// MiB.
    public var swap: UInt32
    /// The programs that used most, the largest first.
    public var topCPU: [Share]
    public var topGPU: [Share]

    public init(minute: UInt32, cpu: UInt16?, gpu: UInt16?, cpuPeak: UInt16? = nil, gpuPeak: UInt16? = nil, memory: UInt16,
                swap: UInt32, topCPU: [Share] = [], topGPU: [Share] = []) {
        self.minute = minute
        self.cpu = cpu
        self.gpu = gpu
        self.cpuPeak = cpuPeak ?? cpu
        self.gpuPeak = gpuPeak ?? gpu
        self.memory = memory
        self.swap = swap
        self.topCPU = topCPU
        self.topGPU = topGPU
    }
}

/// Points of equal length in time order. Missing ones mean the machine slept or was off.
public struct History: Equatable, Sendable {
    /// Programs remembered for each point.
    public static let topCount = 3

    public var minutesPerPoint: UInt32
    public var points: [HistoryPoint]

    public init(minutesPerPoint: UInt32, points: [HistoryPoint] = []) {
        self.minutesPerPoint = minutesPerPoint
        self.points = points
    }

    /// One period made of shorter ones. The averages count missing minutes as missing, not zero.
    public static func merge(_ points: ArraySlice<HistoryPoint>, minute: UInt32) -> HistoryPoint? {
        guard !points.isEmpty else { return nil }
        func average(_ values: [UInt16]) -> UInt16? {
            values.isEmpty ? nil : UInt16(values.reduce(0) { $0 + Int($1) } / values.count)
        }
        func top(_ shares: [HistoryPoint.Share]) -> [HistoryPoint.Share] {
            var sums: [String: UInt64] = [:]
            for share in shares { sums[share.name, default: 0] += UInt64(share.load) }
            return sums.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(topCount)
                .map { HistoryPoint.Share(name: $0.key, load: UInt32(clamping: $0.value / UInt64(points.count))) }.filter { $0.load > 0 }
        }
        return HistoryPoint(
            minute: minute, cpu: average(points.compactMap(\.cpu)), gpu: average(points.compactMap(\.gpu)),
            cpuPeak: points.compactMap(\.cpuPeak).max(), gpuPeak: points.compactMap(\.gpuPeak).max(),
            memory: average(points.map(\.memory)) ?? 0, swap: UInt32(points.reduce(0) { $0 + UInt64($1.swap) } / UInt64(points.count)),
            topCPU: top(points.flatMap(\.topCPU)), topGPU: top(points.flatMap(\.topGPU)))
    }

    /// Columns of differences: neighboring minutes are alike, so they pack well.
    public func write(to writer: inout WireWriter) {
        writer.varint(UInt64(minutesPerPoint))
        writer.varint(points.count)
        func column(_ writer: inout WireWriter, _ value: (HistoryPoint) -> UInt64) {
            var last: UInt64 = 0
            for point in points {
                let next = value(point)
                writer.signed(Int64(next) - Int64(last))
                last = next
            }
        }
        func some(_ value: UInt16?) -> UInt64 { value.map { UInt64($0) + 1 } ?? 0 }
        column(&writer) { UInt64($0.minute) }
        column(&writer) { some($0.cpu) }
        column(&writer) { some($0.gpu) }
        column(&writer) { UInt64($0.memory) }
        column(&writer) { UInt64($0.swap) }
        if minutesPerPoint > 1 {
            column(&writer) { some($0.cpuPeak) }
            column(&writer) { some($0.gpuPeak) }
        }
        var names: [String: Int] = [:], order: [String] = []
        for share in points.lazy.flatMap({ $0.topCPU + $0.topGPU }) where names[share.name] == nil {
            names[share.name] = order.count
            order.append(share.name)
        }
        writer.varint(order.count)
        order.forEach { writer.string($0) }
        for list in [\HistoryPoint.topCPU, \.topGPU] {
            for point in points {
                writer.varint(point[keyPath: list].count)
                for share in point[keyPath: list] {
                    writer.varint(names[share.name] ?? 0)
                    // Tenths of a percent say more than anybody needs about the past.
                    writer.varint(UInt64(share.load / 10))
                }
            }
        }
    }

    public init(from reader: inout WireReader) throws {
        minutesPerPoint = max(1, try reader.integer())
        let count = try reader.count(minimumSize: 7)
        func column(_ reader: inout WireReader) throws -> [UInt64] {
            var last: UInt64 = 0
            return try (0..<count).map { _ in
                last = try reader.difference(from: last)
                guard last <= UInt64(UInt32.max) else { throw WireError.malformed }
                return last
            }
        }
        func some(_ value: UInt64) -> UInt16? { value == 0 ? nil : UInt16(clamping: value - 1) }
        let minutes = try column(&reader), cpu = try column(&reader), gpu = try column(&reader)
        let memory = try column(&reader), swap = try column(&reader)
        let cpuPeak = minutesPerPoint > 1 ? try column(&reader) : cpu, gpuPeak = minutesPerPoint > 1 ? try column(&reader) : gpu
        guard zip(minutes, minutes.dropFirst()).allSatisfy({ $0 < $1 }) else { throw WireError.malformed }
        let names = try (0..<reader.count()).map { _ in try reader.string(limit: 512).singleLine() }
        func shares(_ reader: inout WireReader) throws -> [HistoryPoint.Share] {
            try (0..<reader.count(minimumSize: 2)).map { _ in
                let index: Int = try reader.integer()
                guard names.indices.contains(index) else { throw WireError.malformed }
                return HistoryPoint.Share(name: names[index], load: UInt32(clamping: min(try reader.varint(), 1 << 28) * 10))
            }
        }
        let topCPU = try (0..<count).map { _ in try shares(&reader) }, topGPU = try (0..<count).map { _ in try shares(&reader) }
        points = (0..<count).map {
            HistoryPoint(minute: UInt32(minutes[$0]), cpu: some(cpu[$0]), gpu: some(gpu[$0]), cpuPeak: some(cpuPeak[$0]), gpuPeak: some(gpuPeak[$0]),
                         memory: UInt16(clamping: memory[$0]), swap: UInt32(swap[$0]), topCPU: topCPU[$0], topGPU: topGPU[$0])
        }
    }
}
