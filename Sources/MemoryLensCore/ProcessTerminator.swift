#if os(macOS)
import AppKit
import Darwin

/// Ends processes: politely first (Quit for GUI apps so they can save, SIGTERM otherwise),
/// then with SIGKILL for whatever is still running after a timeout.
package enum ProcessTerminator {
    package enum Outcome: Sendable, Equatable {
        /// The process is gone.
        case exited
        /// It is still running (it ignored the request, or is waiting on a save dialog).
        case running
        /// It could not be signalled: protected, another user's process, or an error.
        case failed(String)

        package var id: String {
            switch self {
            case .exited: "exited"
            case .running: "running"
            case .failed: "failed"
            }
        }
    }

    package struct Result: Sendable {
        package let pid: Int32
        package let outcome: Outcome
        /// True when SIGKILL was sent.
        package let forced: Bool
    }

    /// Why a PID must not be touched, if it must not.
    package static func protectionReason(_ pid: Int32) -> String? {
        if pid <= 1 { return "PID \(pid) is the kernel or launchd" }
        if pid == getpid() { return "Memory Lens does not terminate itself" }
        return nil
    }

    /// Alive and not a zombie (a zombie has exited and only waits for its parent to reap it).
    package static func isRunning(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        if proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size, info.pbsi_status == UInt32(SZOMB) {
            return false
        }
        return true
    }

    /// Sends one round of signals. Returns failures per PID.
    package static func signal(_ pids: [Int32], force: Bool) -> [Int32: String] {
        var failures: [Int32: String] = [:]
        for pid in pids {
            if let reason = protectionReason(pid) { failures[pid] = reason; continue }
            if !force, let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited {
                if app.terminate() { continue }  // falls back to SIGTERM when the app refuses Apple events
            }
            if kill(pid, force ? SIGKILL : SIGTERM) != 0, errno != ESRCH {
                failures[pid] = errno == EPERM
                    ? "permission denied (another user's process)"
                    : String(cString: strerror(errno))
            }
        }
        return failures
    }

    /// Terminates and waits. With `force`, sends SIGKILL straight away. Otherwise asks politely and,
    /// when `escalateAfter` is set, sends SIGKILL to survivors once it passes.
    /// Blocks the calling thread: call it off the main thread in UI code.
    package static func terminate(_ pids: [Int32], force: Bool, escalateAfter timeout: TimeInterval?,
                                  wait: TimeInterval = 5) -> [Result] {
        let unique = Array(Set(pids)).sorted()
        var failures = signal(unique, force: force)
        var forced = Set(force ? unique : [])
        var pending = unique.filter { failures[$0] == nil }

        func waitForExit(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while !pending.isEmpty, Date() < deadline {
                usleep(100_000)
                pending.removeAll { !isRunning($0) }
            }
        }

        waitForExit(force ? 2 : (timeout ?? wait))
        if !force, timeout != nil, !pending.isEmpty {
            failures.merge(signal(pending, force: true)) { first, _ in first }
            forced.formUnion(pending)
            pending.removeAll { failures[$0] != nil }
            waitForExit(2)
        }

        return unique.map { pid in
            let outcome: Outcome = if let failure = failures[pid] { .failed(failure) }
                else if isRunning(pid) { .running }
                else { .exited }
            return Result(pid: pid, outcome: outcome, forced: forced.contains(pid))
        }
    }
}
#endif
