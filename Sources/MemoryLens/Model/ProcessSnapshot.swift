import Foundation

/// One process as read from the kernel (or from `top` for processes we may not inspect).
struct ProcessRecord: Sendable {
    let pid: Int32
    let parent: Int32
    /// Absolute executable path, when the kernel reveals it.
    let path: String?
    let name: String
    var footprint: UInt64?
    var compressed: UInt64?
}

struct ProcessMemory: Identifiable, Sendable {
    let id: Int32
    let name: String
    let footprint: UInt64?
    let compressed: UInt64?
}

struct ProcessGroup: Identifiable, Sendable {
    enum Kind: Sendable {
        case app(bundlePath: String)
        case simulator
        case androidEmulator
        case executable(path: String?)
    }

    let id: String
    let name: String
    let kind: Kind
    let processes: [ProcessMemory]
    let compressed: UInt64?
    let footprint: UInt64?

    init(id: String, name: String, kind: Kind, processes: [ProcessMemory]) {
        self.id = id
        self.name = name
        self.kind = kind
        self.processes = processes
        var compressed: UInt64 = 0, footprint: UInt64 = 0
        var hasCompressed = false, hasFootprint = false
        for process in processes {
            if let value = process.compressed { compressed += value; hasCompressed = true }
            if let value = process.footprint { footprint += value; hasFootprint = true }
        }
        self.compressed = hasCompressed ? compressed : nil
        self.footprint = hasFootprint ? footprint : nil
    }
}

struct ProcessSnapshot: Sendable {
    let date: Date
    let groups: [ProcessGroup]
    let processCount: Int
    let compressedTotal: UInt64
    let footprintTotal: UInt64
    let missingCompressedCount: Int

    /// What an executable path says about its group; computed once per path and cached across samples.
    enum PathClass: Sendable {
        case simulator
        case app(bundlePath: String, name: String)
        case plain
    }

    static func classify(_ path: String) -> PathClass {
        if path.hasSuffix("/launchd_sim")
            || path.contains("/CoreSimulator/") || path.contains("/CoreSimulator.framework/")
            || path.contains("/Simulator.app/") {
            return .simulator
        }
        if let end = path.range(of: ".app/") {
            let bundlePath = String(path[..<end.upperBound].dropLast())
            return .app(bundlePath: bundlePath, name: String((bundlePath as NSString).lastPathComponent.dropLast(4)))
        }
        return .plain
    }

    static func build(_ records: [ProcessRecord], date: Date = .now) throws -> Self {
        var cache: [String: PathClass] = [:]
        return try build(records, date: date, pathCache: &cache)
    }

    static func build(_ records: [ProcessRecord], date: Date = .now, pathCache: inout [String: PathClass]) throws -> Self {
        guard !records.isEmpty else { throw SamplingError.noProcesses }

        var identities: [Int32: Identity] = [:]
        identities.reserveCapacity(records.count)
        for record in records {
            var pathClass = PathClass.plain
            if let path = record.path {
                if let cached = pathCache[path] {
                    pathClass = cached
                } else {
                    pathClass = classify(path)
                    pathCache[path] = pathClass
                }
            }
            identities[record.pid] = Identity(parent: record.parent, pathClass: pathClass)
        }

        var members: [GroupIdentity: [ProcessMemory]] = [:]
        var memo: [Int32: GroupIdentity] = [:]
        memo.reserveCapacity(records.count)
        var compressedTotal: UInt64 = 0, footprintTotal: UInt64 = 0
        var missing = 0

        for record in records {
            if let value = record.compressed { compressedTotal += value } else { missing += 1 }
            footprintTotal += record.footprint ?? 0
            let row = ProcessMemory(
                id: record.pid, name: record.name,
                footprint: record.footprint, compressed: record.compressed
            )
            members[group(for: record, identities: identities, memo: &memo), default: []].append(row)
        }

        return Self(
            date: date,
            groups: members.map { ProcessGroup(id: $0.key.id, name: $0.key.name, kind: $0.key.kind, processes: $0.value) },
            processCount: records.count,
            compressedTotal: compressedTotal,
            footprintTotal: footprintTotal,
            missingCompressedCount: missing
        )
    }

    private struct Identity {
        let parent: Int32
        let pathClass: PathClass
    }

    private struct GroupIdentity: Hashable {
        let id: String
        let name: String
        let kind: ProcessGroup.Kind

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    /// Walks up the process tree: the nearest `.app` bundle names the group, unless an ancestor
    /// belongs to a simulator. Results are memoised per PID, so each ancestor chain is scanned once.
    private static func group(
        for record: ProcessRecord,
        identities: [Int32: Identity],
        memo: inout [Int32: GroupIdentity]
    ) -> GroupIdentity {
        if let known = memo[record.pid] { return known }
        let result = resolveGroup(for: record, identities: identities, memo: &memo)
        memo[record.pid] = result
        return result
    }

    private static func resolveGroup(
        for record: ProcessRecord,
        identities: [Int32: Identity],
        memo: inout [Int32: GroupIdentity]
    ) -> GroupIdentity {
        if record.name.hasPrefix("qemu-system-"), record.path?.contains("/emulator/") == true {
            return GroupIdentity(id: "android-emulator", name: "Android Emulator", kind: .androidEmulator)
        }

        var candidate: GroupIdentity?
        var current = record.pid
        var hops = 0  // guards against PID reuse creating a cycle
        while current > 1, hops < 64, let identity = identities[current] {
            hops += 1
            // An ancestor that is already resolved settles the rest of the chain.
            if current != record.pid, let known = memo[current] {
                switch known.kind {
                case .simulator: return known
                case .app: return candidate ?? known
                case .executable: current = 1; continue
                case .androidEmulator: break  // named after the process itself, not its chain
                }
            }
            switch identity.pathClass {
            case .simulator:
                return GroupIdentity(id: "simulator", name: "iOS Simulator", kind: .simulator)
            case let .app(bundlePath, name) where candidate == nil:
                candidate = GroupIdentity(id: bundlePath, name: name, kind: .app(bundlePath: bundlePath))
            default:
                break
            }
            current = identity.parent
        }

        if let candidate { return candidate }
        return GroupIdentity(
            id: record.path ?? "name:\(record.name)",
            name: record.name,
            kind: .executable(path: record.path)
        )
    }
}

enum SamplingError: LocalizedError {
    case noProcesses
    case commandFailed(String, Int32)

    var errorDescription: String? {
        switch self {
        case .noProcesses: "macOS не вернула показатели процессов."
        case let .commandFailed(command, status): "Системная команда \(command) завершилась с кодом \(status)."
        }
    }
}
