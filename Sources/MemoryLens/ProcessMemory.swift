import Foundation

struct ProcessMemory: Identifiable {
    let id: Int32
    let name: String
    let footprint: UInt64?
    let compressed: UInt64?
}

struct ProcessGroup: Identifiable {
    let id: String
    let name: String
    let processes: [ProcessMemory]
    let compressed: UInt64?
    let footprint: UInt64?

    init(id: String, name: String, processes: [ProcessMemory]) {
        self.id = id
        self.name = name
        self.processes = processes
        let compressed = processes.compactMap(\.compressed)
        let footprints = processes.compactMap(\.footprint)

        self.compressed = compressed.isEmpty ? nil : compressed.reduce(0, +)
        footprint = footprints.isEmpty ? nil : footprints.reduce(0, +)
    }
}

struct ProcessSnapshot {
    let date: Date
    let groups: [ProcessGroup]
    let compressedTotal: UInt64
    let missingCompressedCount: Int

    static func read() throws -> Self {
        let processList = try run("/bin/ps", ["-A", "-ww", "-o", "pid=,ppid=,comm="])
        let memoryList = try run("/usr/bin/top", [
            "-F", "-R", "-l", "1", "-n", "99999", "-o", "cmprs", "-stats", "pid,mem,cmprs,command"
        ])
        return try parse(top: memoryList, ps: processList)
    }

    static func parse(top: String, ps: String, date: Date = .now) throws -> Self {
        let identities = Identity.parse(ps)
        var groups: [GroupIdentity: [ProcessMemory]] = [:]
        var total: UInt64 = 0
        var missing = 0

        for line in top.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard fields.count == 4, let pid = Int32(fields[0]) else { continue }
            let reportedName = String(fields[3]).trimmingCharacters(in: .whitespaces)
            let executable = identities[pid]?.executable
            let name = executable.map { ($0 as NSString).lastPathComponent } ?? reportedName
            let row = ProcessMemory(
                id: pid,
                name: name,
                footprint: bytes(fields[1]),
                compressed: bytes(fields[2])
            )
            if let value = row.compressed {
                total += value
            } else {
                missing += 1
            }
            groups[group(for: pid, name: name, identities: identities), default: []].append(row)
        }
        guard !groups.isEmpty else { throw SamplingError.noProcesses }

        return Self(
            date: date,
            groups: groups.map { ProcessGroup(id: $0.key.id, name: $0.key.name, processes: $0.value) },
            compressedTotal: total,
            missingCompressedCount: missing
        )
    }

    private static func bytes(_ field: Substring) -> UInt64? {
        guard let suffix = field.last else { return nil }
        let multiplier: Double
        switch suffix {
        case "B": multiplier = 1
        case "K": multiplier = 1_024
        case "M": multiplier = 1_048_576
        case "G": multiplier = 1_073_741_824
        case "T": multiplier = 1_099_511_627_776
        default: return UInt64(field)
        }

        guard let value = Double(field.dropLast()) else { return nil }
        return UInt64(exactly: (value * multiplier).rounded())
    }

    private struct Identity {
        let parent: Int32
        let executable: String

        static func parse(_ output: String) -> [Int32: Self] {
            var processes: [Int32: Self] = [:]
            for line in output.split(whereSeparator: \.isNewline) {
                let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
                guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else {
                    continue
                }
                processes[pid] = Self(parent: parent, executable: String(fields[2]))
            }
            return processes
        }
    }

    private struct GroupIdentity: Hashable {
        let id: String
        let name: String
    }

    private static func group(for pid: Int32, name: String, identities: [Int32: Identity]) -> GroupIdentity {
        if name.hasPrefix("qemu-system-"),
           identities[pid]?.executable.contains("/emulator/") == true {
            return GroupIdentity(id: "android-emulator", name: "Android Emulator")
        }
        var candidate: GroupIdentity?
        var visited: Set<Int32> = []
        var current = pid
        while current > 1, visited.insert(current).inserted, let identity = identities[current] {
            let path = identity.executable
            if (path as NSString).lastPathComponent == "launchd_sim"
                || path.contains("/CoreSimulator/") || path.contains("/CoreSimulator.framework/")
                || path.contains("/Simulator.app/") {
                return GroupIdentity(id: "simulator", name: "iOS Simulator")
            }
            if candidate == nil, let end = path.range(of: ".app/") {
                let bundlePath = String(path[..<end.upperBound].dropLast())
                let label = (bundlePath as NSString).lastPathComponent.dropLast(4)
                candidate = GroupIdentity(id: bundlePath, name: String(label))
            }
            current = identity.parent
        }

        if let candidate { return candidate }
        return GroupIdentity(id: identities[pid]?.executable ?? name, name: name)
    }

    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SamplingError.commandFailed((path as NSString).lastPathComponent, process.terminationStatus)
        }
        return String(decoding: output, as: UTF8.self)
    }
}

private enum SamplingError: LocalizedError {
    case noProcesses
    case commandFailed(String, Int32)

    var errorDescription: String? {
        switch self {
        case .noProcesses: "macOS не вернула показатели процессов."
        case let .commandFailed(command, status): "Системная команда \(command) завершилась с кодом \(status)."
        }
    }
}
