import Foundation
import LensWire

/// One process as read from the kernel (or from `top` for processes we may not inspect).
package struct ProcessRecord: Sendable {
    package let pid: Int32
    package let parent: Int32
    /// Absolute executable path, when the kernel reveals it.
    package let path: String?
    package let name: String
    package var footprint: UInt64?
    package var compressed: UInt64?
    /// Share of one core, so a busy multithreaded process exceeds 1. Agents report it.
    package var cpu: Double?
    /// Share of the GPU's time. Missing for a program that does not use it.
    package var gpu: Double?

    package init(pid: Int32, parent: Int32, path: String?, name: String, footprint: UInt64?, compressed: UInt64?,
                 cpu: Double? = nil, gpu: Double? = nil) {
        self.pid = pid
        self.parent = parent
        self.path = path
        self.name = name
        self.footprint = footprint
        self.compressed = compressed
        self.cpu = cpu
        self.gpu = gpu
    }

    package init(_ process: WireProcess, graphics: UInt64? = nil) {
        self.init(pid: process.pid, parent: process.parent, path: process.path, name: process.name,
                  footprint: process.footprint, compressed: process.compressed, cpu: process.cpu.map { Double($0) / 1000 },
                  gpu: graphics.map { Double($0) / 1000 })
    }
}

package struct ProcessMemory: Identifiable, Sendable, Equatable {
    package let id: Int32
    package let name: String
    /// Keep the path from this reading, even if the process exits while its menu is open.
    package let executablePath: String?
    package let parentPID: Int32?
    package let parentName: String?
    package let footprint: UInt64?
    package let compressed: UInt64?
    package let cpu: Double?
    package let gpu: Double?
    /// Its part of the RAM in use. Known only next to a reading of the whole machine.
    package fileprivate(set) var physical: UInt64?
    /// The compressed part of `physical`: what the compressor needs for its pages, not their
    /// size before compression.
    package fileprivate(set) var packed: UInt64?
}

package struct ProcessGroup: Identifiable, Sendable {
    package enum Kind: Sendable {
        case app(bundlePath: String)
        case simulator
        case androidEmulator
        /// Threads of the Linux kernel, which the process list shows as processes without memory.
        case kernel
        /// RAM in use that no process owns: the kernel, drivers and shared memory.
        case system
        /// Files kept in RAM.
        case files
        case executable(path: String?)
    }

    package let id: String
    package let name: String
    package let kind: Kind
    package let processes: [ProcessMemory]
    package let compressed: UInt64?
    package let footprint: UInt64?
    package let cpu: Double?
    package let gpu: Double?
    package let physical: UInt64?
    package let packed: UInt64?
    /// What an accounting row represents when there is no longer a PID to inspect.
    package let explanation: String?

    package init(id: String, name: String, kind: Kind, processes: [ProcessMemory], physical: UInt64? = nil, cpu: Double? = nil,
                 explanation: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.processes = processes
        self.explanation = explanation
        let totals = ProcessTotals(processes)
        compressed = totals.compressed
        footprint = totals.footprint
        self.cpu = cpu ?? processes.reduce(nil) { sum, process in process.cpu.map { (sum ?? 0) + $0 } ?? sum }
        gpu = processes.reduce(nil) { sum, process in process.gpu.map { (sum ?? 0) + $0 } ?? sum }
        packed = processes.reduce(nil) { sum, process in process.packed.map { (sum ?? 0) + $0 } ?? sum }
        self.physical = physical ?? processes.reduce(nil) { sum, process in process.physical.map { (sum ?? 0) + $0 } ?? sum }
    }
}

package struct ProcessSnapshot: Sendable {
    package let date: Date
    package private(set) var groups: [ProcessGroup]
    package let processCount: Int
    package let compressedTotal: UInt64
    package let footprintTotal: UInt64
    package let missingCompressedCount: Int
    private let processLocations: [Int32: ProcessLocation]
    /// The reading of RAM the groups add up to. Nil before `reconciled`.
    package private(set) var memory: PhysicalMemory?
    package var attribution: CPUAttribution?

    package struct ChainNode: Equatable, Sendable {
        package let pid: Int32
        /// A missing name means the parent PID was reported but absent from this sample.
        package let name: String?
    }

    private struct ProcessLocation: Sendable {
        let process: ProcessMemory
        let groupID: ProcessGroup.ID
    }

    /// Divides the RAM in use among programs, the file cache and the system, so that the groups
    /// add up to exactly `total - free`.
    ///
    /// A process keeps its uncompressed pages in RAM as they are. Its compressed ones take less
    /// there, and part of them may be in swap, so each gets its share of what the compressor
    /// really occupies.
    ///
    /// `load` is the load of the whole processor in cores. What the programs do not explain gets a
    /// row too: the kernel, those that ended between two samples and, from an older agent for
    /// macOS, processes of other users.
    package func reconciled(with memory: PhysicalMemory, load: Double? = nil) -> Self {
        var result = self
        result.memory = memory
        let groups = groups.filter { !$0.processes.isEmpty }
        let taken = memory.total - memory.free - memory.files
        let ratio = compressedTotal > 0 ? min(1, Double(memory.compressed) / Double(compressedTotal)) : 0
        func share(_ process: ProcessMemory) -> (all: Double, packed: Double)? {
            guard let footprint = process.footprint else { return nil }
            let compressed = min(footprint, process.compressed ?? 0)
            let packed = Double(compressed) * ratio
            return (Double(footprint - compressed) + packed, packed)
        }
        let sum = groups.reduce(0.0) { $1.processes.reduce($0) { $0 + (share($1)?.all ?? 0) } }
        // Processes are read a moment after the counters, and a page they share counts for each.
        let scale = sum > Double(taken) ? Double(taken) / sum : 1
        var assigned: UInt64 = 0
        result.groups = groups.map { group in
            ProcessGroup(id: group.id, name: group.name, kind: group.kind, processes: group.processes.map { process in
                var process = process
                let share = share(process)
                process.physical = share.map { UInt64($0.all * scale) }
                process.packed = share.map { UInt64($0.packed * scale) }
                assigned += process.physical ?? 0
                return process
            })
        }
        result.groups.append(ProcessGroup(id: "ram.system", name: "Ядро и система", kind: .system, processes: [], physical: taken - min(taken, assigned)))
        result.groups.append(ProcessGroup(id: "ram.files", name: "Файловый кэш", kind: .files, processes: [], physical: memory.files))
        if let busy = attribution.map({ Double($0.busy) / 1000 }) ?? load, groups.contains(where: { $0.cpu != nil }) {
            var rest = max(0, busy - groups.reduce(0) { $0 + ($1.cpu ?? 0) })
            func account(_ key: String, _ name: String, _ note: String, _ value: Double) {
                let amount = min(rest, value)
                guard amount >= 0.0005 else { return }
                result.groups.append(ProcessGroup(id: key, name: name, kind: .system, processes: [], cpu: amount, explanation: note))
                rest -= amount
            }
            if let attribution {
                var exited = min(rest, Double(attribution.exited) / 1000)
                for (index, parent) in attribution.parents.enumerated() {
                    let amount = min(exited, Double(parent.load) / 1000)
                    account("cpu.children.\(index).\(parent.name)", "\(parent.name) · завершённые",
                            "Дочерние процессы за интервал", amount)
                    exited -= amount
                }
                account("cpu.exited", "Завершённые процессы", "Без известного родителя за интервал", exited)
                if let kernel = attribution.kernel {
                    account("cpu.kernel", "Ядро macOS", "Оценка по системному времени вне процессов", Double(kernel) / 1000)
                }
            }
            result.groups.append(ProcessGroup(id: "cpu.rest", name: "Не распределено", kind: .system, processes: [], cpu: max(0, rest),
                                              explanation: "Разница общего замера и учтённой нагрузки"))
        }
        return result
    }

    package func groupID(containing pid: Int32) -> ProcessGroup.ID? {
        processLocations[pid]?.groupID
    }

    /// Current parent chain in root-to-child order, using only this snapshot.
    package func processChain(for pid: Int32) -> [ChainNode] {
        guard processLocations[pid] != nil else { return [] }
        var chain: [ChainNode] = []
        var seen: Set<Int32> = []
        var next: Int32? = pid
        while let current = next, seen.insert(current).inserted {
            let process = processLocations[current]?.process
            chain.append(ChainNode(pid: current, name: process?.name))
            next = process?.parentPID
        }
        return chain.reversed()
    }

    /// What an executable path says about its group; computed once per path and cached across samples.
    package enum PathClass: Sendable {
        case simulator
        case app(bundlePath: String, name: String)
        case plain
    }

    package static func classify(_ path: String) -> PathClass {
        if path.hasSuffix("/launchd_sim")
            || path.contains("/CoreSimulator/") || path.contains("/CoreSimulator.framework/")
            || path.contains("/Simulator.app/") {
            return .simulator
        }
        // Python lives in an app of its own, often inside Xcode. What it runs has nothing to do with either.
        if path.hasSuffix("/Resources/Python.app/Contents/MacOS/Python") { return .plain }
        if let end = path.range(of: ".app/") {
            let bundlePath = String(path[..<end.upperBound].dropLast())
            return .app(bundlePath: bundlePath, name: String((bundlePath as NSString).lastPathComponent.dropLast(4)))
        }
        return .plain
    }

    package static func build(_ records: [ProcessRecord], date: Date = .now) throws -> Self {
        var cache: [String: PathClass] = [:]
        return try build(records, date: date, pathCache: &cache)
    }

    package static func build(_ records: [ProcessRecord], date: Date = .now, pathCache: inout [String: PathClass]) throws -> Self {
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
            identities[record.pid] = Identity(name: record.name, parent: record.parent, pathClass: pathClass)
        }

        var members: [GroupIdentity: [ProcessMemory]] = [:]
        var locations: [Int32: ProcessLocation] = [:]
        locations.reserveCapacity(records.count)
        var memo: [Int32: GroupIdentity] = [:]
        memo.reserveCapacity(records.count)
        var compressedTotal: UInt64 = 0, footprintTotal: UInt64 = 0
        var missing = 0

        for record in records {
            if let value = record.compressed { compressedTotal += value } else { missing += 1 }
            footprintTotal += record.footprint ?? 0
            let parent = record.parent > 0 && record.parent != record.pid ? record.parent : nil
            let row = ProcessMemory(
                id: record.pid, name: record.name, executablePath: record.path,
                parentPID: parent, parentName: parent.flatMap { identities[$0]?.name },
                footprint: record.footprint, compressed: record.compressed, cpu: record.cpu, gpu: record.gpu, physical: nil, packed: nil
            )
            let group = group(for: record, identities: identities, memo: &memo)
            members[group, default: []].append(row)
            locations[record.pid] = ProcessLocation(process: row, groupID: group.id)
        }

        return Self(
            date: date,
            groups: members.map { ProcessGroup(id: $0.key.id, name: $0.key.name, kind: $0.key.kind, processes: $0.value) },
            processCount: records.count,
            compressedTotal: compressedTotal,
            footprintTotal: footprintTotal,
            missingCompressedCount: missing,
            processLocations: locations
        )
    }

    private struct Identity {
        let name: String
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

        // On Linux PID 2 is `kthreadd`, the parent of every kernel thread.
        if record.path == nil, record.pid == 2 || record.parent == 2, identities[2]?.name == "kthreadd" {
            return GroupIdentity(id: "kernel", name: "Потоки ядра", kind: .kernel)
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
                case .androidEmulator, .kernel, .system, .files: break  // named after the process itself, not its chain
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

package enum SamplingError: LocalizedError {
    case noProcesses
    case commandFailed(String, Int32)

    package var errorDescription: String? {
        switch self {
        case .noProcesses: "Система не вернула показатели процессов."
        case let .commandFailed(command, status): "Системная команда \(command) завершилась с кодом \(status)."
        }
    }
}
