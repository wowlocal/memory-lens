import Darwin
import Foundation

/// Reads every process straight from the kernel: no subprocesses, ~10 ms for 1 500 processes.
///
/// `task_name_for_pid` + `TASK_VM_INFO` gives the footprint and the compressed size of every
/// process the user may inspect. Processes of other users (mostly root daemons) only reveal
/// their tree and path; `PrivilegedReader` fills their memory in.
package enum NativeProcessReader {
    package static func read() -> [ProcessRecord] {
        let pids = allPIDs()
        var records: [ProcessRecord] = []
        records.reserveCapacity(pids.count)

        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var nameBuffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let infoSize = Int32(MemoryLayout<proc_bsdshortinfo>.stride)

        for pid in pids where pid >= 0 {
            var info = proc_bsdshortinfo()
            let hasInfo = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, infoSize) == infoSize

            let path = executablePath(for: pid, buffer: &pathBuffer)
            guard hasInfo || path != nil else { continue }

            let name: String
            if let path, let slash = path.lastIndex(of: "/") {
                name = String(path[path.index(after: slash)...])
            } else {
                let length = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count))
                name = length > 0 ? string(nameBuffer, length: Int(length)) : "PID \(pid)"
            }

            let memory = memory(of: pid)
            records.append(ProcessRecord(
                pid: pid,
                parent: hasInfo ? Int32(bitPattern: info.pbsi_ppid) : 0,
                path: path,
                name: name,
                footprint: memory.footprint,
                compressed: memory.compressed
            ))
        }
        return records
    }

    package static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return executablePath(for: pid, buffer: &buffer)
    }

    private static func executablePath(for pid: Int32, buffer: inout [CChar]) -> String? {
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? string(buffer, length: Int(length)) : nil
    }

    private static func allPIDs() -> [Int32] {
        var capacity = Int(proc_listallpids(nil, 0)) + 256
        while true {
            var pids = [Int32](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBufferPointer {
                proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<Int32>.size))
            }
            guard count > 0 else { return [] }
            if Int(count) < capacity {
                pids.removeSubrange(Int(count)...)
                return pids
            }
            capacity *= 2
        }
    }

    private static func memory(of pid: Int32) -> (footprint: UInt64?, compressed: UInt64?) {
        let task = mach_task_self_
        var port = mach_port_name_t()
        if task_name_for_pid(task, pid, &port) == KERN_SUCCESS {
            defer { mach_port_deallocate(task, port) }
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(port, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            if status == KERN_SUCCESS { return (info.phys_footprint, info.compressed) }
        }

        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return (status == 0 ? usage.ri_phys_footprint : nil, nil)
    }

    private static func string(_ buffer: [CChar], length: Int) -> String {
        buffer.withUnsafeBufferPointer {
            $0.withMemoryRebound(to: UInt8.self) {
                String(decoding: UnsafeBufferPointer(rebasing: $0.prefix(length)), as: UTF8.self)
            }
        }
    }
}

/// `top` carries the `system-task-ports.read` entitlement, so it sees root daemons that an
/// unprivileged app cannot. It costs ~0.5 s of system time per run, so it runs rarely and only
/// fills in processes the native reader could not measure.
package enum PrivilegedReader {
    package struct Values: Sendable, Equatable {
        package let footprint: UInt64?
        package let compressed: UInt64?
    }

    package static func read() throws -> [Int32: Values] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        process.arguments = ["-F", "-R", "-l", "1", "-n", "99999", "-stats", "pid,mem,cmprs"]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SamplingError.commandFailed("top", process.terminationStatus)
        }
        return parse(String(decoding: output, as: UTF8.self))
    }

    package static func parse(_ output: String) -> [Int32: Values] {
        var values: [Int32: Values] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, let pid = Int32(fields[0]) else { continue }
            values[pid] = Values(footprint: bytes(fields[1]), compressed: bytes(fields[2]))
        }
        return values
    }

    package static func bytes(_ field: Substring) -> UInt64? {
        let field = field.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))[...]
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
}

/// Combines fresh native samples with the last privileged sample.
/// Confined to the monitor's sampling queue.
package final class ProcessSampler: @unchecked Sendable {
    package init() {}
    private var privileged: [Int32: PrivilegedReader.Values] = [:]
    package private(set) var privilegedError: String?
    private var pathCache: [String: ProcessSnapshot.PathClass] = [:]

    package func updatePrivileged(_ result: Result<[Int32: PrivilegedReader.Values], any Error>) {
        switch result {
        case let .success(values):
            privileged = values
            privilegedError = nil
        case let .failure(error):
            privilegedError = error.localizedDescription
        }
    }

    package func sample() throws -> ProcessSnapshot {
        if pathCache.count > 20_000 { pathCache.removeAll(keepingCapacity: true) }
        return try ProcessSnapshot.build(
            Self.merge(NativeProcessReader.read(), privileged: privileged), pathCache: &pathCache
        )
    }

    package static func merge(_ records: [ProcessRecord], privileged: [Int32: PrivilegedReader.Values]) -> [ProcessRecord] {
        guard !privileged.isEmpty else { return records }
        var records = records
        for index in records.indices where records[index].compressed == nil {
            guard let values = privileged[records[index].pid] else { continue }
            records[index].compressed = values.compressed
            if records[index].footprint == nil { records[index].footprint = values.footprint }
        }
        return records
    }
}
