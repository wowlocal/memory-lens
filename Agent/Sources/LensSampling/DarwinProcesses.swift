#if os(macOS)
import Darwin

/// One process as the kernel reports it. Shared by the agent and the Mac app.
public struct KernelProcess: Sendable {
    public let pid: Int32
    public let parent: Int32
    /// Absolute executable path, when the kernel reveals it.
    public let path: String?
    public let name: String
    public let footprint: UInt64?
    public let compressed: UInt64?
    /// CPU time used since the process started. Own processes only.
    public let cpuNanoseconds: UInt64?
}

/// Reads every process straight from the kernel: no subprocesses, ~10 ms for 1 500 processes.
///
/// `task_name_for_pid` + `TASK_VM_INFO` gives the footprint and the compressed size of every
/// process the user may inspect. Processes of other users (mostly root daemons) only reveal
/// their tree and path; `top` fills their memory in.
public enum KernelProcesses {
    private static let timebase: mach_timebase_info = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return info
    }()

    public static func read() -> [KernelProcess] {
        let pids = allPIDs()
        var records: [KernelProcess] = []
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
                name = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 ? string(nameBuffer) : "PID \(pid)"
            }
            let memory = memory(of: pid)
            records.append(KernelProcess(
                pid: pid, parent: hasInfo ? Int32(bitPattern: info.pbsi_ppid) : 0, path: path, name: name,
                footprint: memory.footprint, compressed: memory.compressed,
                cpuNanoseconds: taskInfo(of: pid).map(cpuNanoseconds)
            ))
        }
        return records
    }

    public static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return executablePath(for: pid, buffer: &buffer)
    }

    private static func executablePath(for pid: Int32, buffer: inout [CChar]) -> String? {
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func taskInfo(of pid: Int32) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? info : nil
    }

    private static func cpuNanoseconds(_ info: proc_taskinfo) -> UInt64 {
        // Reported in Mach ticks, which are not nanoseconds on Apple silicon.
        let ticks = Double(info.pti_total_user) + Double(info.pti_total_system)
        return UInt64(ticks * Double(timebase.numer) / Double(max(1, timebase.denom)))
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
}
#endif
