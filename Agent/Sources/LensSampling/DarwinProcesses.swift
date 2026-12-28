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
    var started: UInt64?
    var systemNanoseconds: UInt64?
}

/// Reads every process straight from the kernel, without helper programs.
///
/// `TASK_VM_INFO` gives the footprint and the compressed size of the processes this user may
/// inspect. Processes of other users, mostly root daemons, only reveal their tree and path;
/// `top` fills their memory in.
///
/// Keep one reader for as long as somebody is watching. It remembers names, paths and which
/// processes are out of reach, so a later sample costs one system call for a sleeping process.
/// Confined to one thread.
public final class KernelProcessReader {
    private struct Known {
        var started: UInt64
        var command: (UInt64, UInt64)
        var path: String?
        var name: String
        /// Another user's process: only its tree is visible, in the short form.
        var isForeign: Bool
        var parent: Int32
        var user: UInt32
        var generation: UInt8
    }

    private typealias Memory = (footprint: UInt64?, compressed: UInt64?)

    private var known: [Int32: Known] = [:]
    private var idle = IdleTracker<Memory>()
    private var generation: UInt8 = 0
    private var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))

    public init() {}

    /// With `everything`, reads the memory of sleeping processes too.
    public func read(everything: Bool) -> [KernelProcess] {
        let pids = KernelProcesses.allPIDs()
        var records: [KernelProcess] = []
        records.reserveCapacity(pids.count)
        generation &+= 1
        idle.begin(everything: everything)
        for pid in pids where pid >= 0 {
            if let record = read(pid) { records.append(record) }
        }
        idle.end()
        for (pid, entry) in known where entry.generation != generation { known[pid] = nil }
        return records
    }

    private func read(_ pid: Int32) -> KernelProcess? {
        var all = proc_taskallinfo()
        // Asking for the task of a process known to be out of reach would only fail again.
        guard known[pid]?.isForeign != true, Self.get(pid, PROC_PIDTASKALLINFO, &all) else { return readForeign(pid) }
        let started = all.pbsd.pbi_start_tvsec * 1_000_000 + all.pbsd.pbi_start_tvusec
        let command = withUnsafeBytes(of: &all.pbsd.pbi_comm) { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        let parent = Int32(bitPattern: all.pbsd.pbi_ppid)
        // `exec` keeps the PID and the start time but changes the command.
        let entry = entry(pid, parent: parent, user: all.pbsd.pbi_uid, isForeign: false) { $0.started == started && $0.command == command }
            make: { (started, command) }
        let ticks = all.ptinfo.pti_total_user &+ all.ptinfo.pti_total_system
        let memory = idle.reading(for: pid, started: started, cpu: ticks) { KernelProcesses.memory(of: pid) }
        return KernelProcess(pid: pid, parent: parent, path: entry.path, name: entry.name, footprint: memory.footprint,
                             compressed: memory.compressed, cpuNanoseconds: KernelProcesses.nanoseconds(ticks),
                             started: started, systemNanoseconds: KernelProcesses.nanoseconds(all.ptinfo.pti_total_system))
    }

    /// Processes of other users, `kernel_task` and processes on their way out answer only the
    /// short form. It has no start time, so parent, owner and command together tell a process
    /// from a later one with the same PID.
    private func readForeign(_ pid: Int32) -> KernelProcess? {
        var info = proc_bsdshortinfo()
        guard Self.get(pid, PROC_PIDT_SHORTBSDINFO, &info) else {
            guard let path = KernelProcesses.executablePath(for: pid, buffer: &pathBuffer) else { return nil }
            return KernelProcess(pid: pid, parent: 0, path: path, name: Self.name(path, pid), footprint: nil, compressed: nil,
                                 cpuNanoseconds: nil)
        }
        let command = withUnsafeBytes(of: &info.pbsi_comm) { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        let parent = Int32(bitPattern: info.pbsi_ppid)
        let isKnown = known[pid].map { $0.command == command && $0.parent == parent && $0.user == info.pbsi_uid } ?? false
        // A PID that changed hands may be within reach now. The next sample will see.
        let entry = entry(pid, parent: parent, user: info.pbsi_uid, isForeign: isKnown || known[pid] == nil) { _ in isKnown }
            make: { (0, command) }
        return KernelProcess(pid: pid, parent: parent, path: entry.path, name: entry.name, footprint: nil, compressed: nil,
                             cpuNanoseconds: nil)
    }

    private func entry(_ pid: Int32, parent: Int32, user: UInt32, isForeign: Bool, matches: (Known) -> Bool,
                       make: () -> (UInt64, (UInt64, UInt64))) -> Known {
        if var old = known[pid], matches(old) {
            old.generation = generation
            old.parent = parent
            known[pid] = old
            return old
        }
        let path = KernelProcesses.executablePath(for: pid, buffer: &pathBuffer)
        let (started, command) = make()
        let new = Known(started: started, command: command, path: path, name: Self.name(path, pid), isForeign: isForeign,
                        parent: parent, user: user, generation: generation)
        known[pid] = new
        return new
    }

    private static func get<T: BitwiseCopyable>(_ pid: Int32, _ flavor: Int32, _ value: inout T) -> Bool {
        let size = Int32(MemoryLayout<T>.stride)
        return proc_pidinfo(pid, flavor, 0, &value, size) == size
    }

    private static func name(_ path: String?, _ pid: Int32) -> String {
        if let path, let slash = path.utf8.lastIndex(of: 47) { return String(path[path.index(after: slash)...]) }
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? string(buffer) : "PID \(pid)"
    }
}

public enum KernelProcesses {
    private static let timebase: Double = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(max(1, info.denom))
    }()

    /// One complete sample.
    public static func read() -> [KernelProcess] { KernelProcessReader().read(everything: true) }

    public static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return executablePath(for: pid, buffer: &buffer)
    }

    fileprivate static func executablePath(for pid: Int32, buffer: inout [CChar]) -> String? {
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func taskInfo(of pid: Int32) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? info : nil
    }

    /// Mach ticks are not nanoseconds on Apple silicon.
    static func nanoseconds(_ ticks: UInt64) -> UInt64 { UInt64(Double(ticks) * timebase) }

    static func childTime(_ pid: Int32) -> UInt64? {
        var usage = rusage_info_v1()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V1, $0) }
        }
        guard status == 0 else { return nil }
        return nanoseconds(usage.ri_child_user_time &+ usage.ri_child_system_time)
    }

    fileprivate static func allPIDs() -> [Int32] {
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

    fileprivate static func memory(of pid: Int32) -> (footprint: UInt64?, compressed: UInt64?) {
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
