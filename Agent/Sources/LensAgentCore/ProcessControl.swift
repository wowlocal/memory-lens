#if os(Linux)
import CLensControl
#endif
import LensSampling
import LensWire

/// Only acts on the exact processes in a confirmed snapshot. In particular there
/// is no signal number, process group, executable pattern or shell command on the wire.
enum ProcessControl {
    #if os(macOS)
    private static func info(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func isSame(_ info: proc_bsdinfo, _ target: ProcessTarget) -> Bool {
        info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec == target.startID
    }

    private typealias SendSignal = @convention(c) (UnsafeMutablePointer<audit_token_t>, Int32) -> Int32

    /// A newer libproc checks the process generation in the kernel. Monterey lacks this API.
    private static let sendSignal: SendSignal? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_signal_with_audittoken") else { return nil }
        return unsafeBitCast(symbol, to: SendSignal.self)
    }()

    private static func token(for pid: Int32) -> audit_token_t? {
        var port: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, token.val.5 == UInt32(pid), token.val.1 == geteuid() else { return nil }
        return token
    }

    private static func signal(_ target: ProcessTarget, executable: String?, force: Bool) -> ControlReply.Outcome {
        let pid = target.pid
        guard pid > 1, pid != getpid(), geteuid() != 0, target.startID > 0 else { return .protected }
        guard let executable, executable.hasPrefix("/") else { return .changed }
        let name = String(executable.split(separator: "/").last ?? "")
        guard !["memory-lens-agent", "tyto-agent", "Tyto", "launchd", "loginwindow"].contains(name)
        else { return .protected }
        let token = sendSignal == nil ? nil : Self.token(for: pid)
        guard let path = KernelProcesses.executablePath(for: pid), path.utf8.elementsEqual(executable.utf8),
              let current = info(pid), isSame(current, target) else { return .changed }
        guard current.pbi_uid == geteuid(), current.pbi_ruid == getuid() else { return .protected }
        let signal = force ? SIGKILL : SIGTERM
        let error: Int32
        if let sendSignal {
            guard var token else { return .protected }
            error = sendSignal(&token, signal)
        } else {
            // On older systems use the freshly checked start time, UID and executable.
            error = kill(pid, signal) == 0 ? 0 : errno
        }
        switch error {
        case 0: return .running
        case ESRCH: return .exited
        case EPERM, EACCES: return .protected
        default: return .failed
        }
    }

    private static func running(_ target: ProcessTarget) -> Bool {
        guard let current = info(target.pid) else { return false }
        return isSame(current, target) && current.pbi_status != UInt32(SZOMB)
    }
    #else
    private static func running(_ target: ProcessTarget) -> Bool {
        guard let bytes = try? Files.read("/proc/\(target.pid)/stat", limit: 8192),
              let info = ProcText.stat(bytes[...]) else { return false }
        return info.started == target.startID && !info.isZombie
    }

    private static func signal(_ target: ProcessTarget, executable: String?, force: Bool) -> ControlReply.Outcome {
        let pid = target.pid, uid = geteuid()
        guard uid != 0, getuid() == uid, pid > 1, pid != getpid(), target.startID != 0 else { return .protected }
        guard let executable, executable.hasPrefix("/"), let name = executable.split(separator: "/").last else { return .changed }
        guard !["memory-lens-agent", "tyto-agent", "systemd", "init"].contains(name) else { return .protected }
        // Pin the process first. A recycled PID can never receive the signal.
        let fd = lens_pidfd_open(pid)
        guard fd >= 0 else { return errno == ESRCH ? .exited : .protected }
        defer { close(fd) }
        guard let status = try? Files.read("/proc/\(pid)/status", limit: 65536),
              let ids = status.split(separator: 10).first(where: { $0.starts(with: "Uid:".utf8) }) else { return .protected }
        let owners = ids.dropFirst(4).split { $0 == 9 || $0 == 32 }
        guard owners.count == 4, owners.allSatisfy({ $0.elementsEqual(String(uid).utf8) }) else { return .protected }
        var path = [UInt8](repeating: 0, count: 4096)
        let length = readlink("/proc/\(pid)/exe", &path, path.count)
        guard length > 0, length < path.count, path.prefix(length).elementsEqual(executable.utf8), running(target) else {
            return .changed
        }
        guard lens_pidfd_signal(fd, force ? SIGKILL : SIGTERM) != 0 else { return .running }
        return errno == ESRCH ? .exited : .protected
    }
    #endif

    static func terminate(_ targets: [ProcessTarget], paths: [Int32: String], force: Bool,
                          authorized: () -> Bool) -> ControlReply {
        guard !targets.isEmpty, targets.count <= ControlCommand.maximumTargets else { return .failure(.tooLarge) }
        var results: [Int32: ControlReply.Outcome] = [:]
        for (index, target) in targets.enumerated() {
            if !authorized() { return .failure(index == 0 ? .denied : .partial) }
            results[target.pid] = signal(target, executable: paths[target.pid], force: force)
        }
        let deadline = Clock.monotonic() + (force ? 2_000 : 5_000)
        while results.values.contains(.running), Clock.monotonic() < deadline {
            usleep(100_000)
            for target in targets where results[target.pid] == .running {
                if running(target) { continue }
                results[target.pid] = .exited
            }
        }
        return .processes(results)
    }
}
