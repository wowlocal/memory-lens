#if os(Linux)
import LensWire

extension HostSampler {
    /// Every process: the footprint is its anonymous memory in RAM plus swap, the closest match to
    /// the macOS footprint. Shared memory is left out, because it would count again for every
    /// process that maps it. `compressed` carries the swapped part.
    /// With `everything`, sleeping processes are read again too.
    public func processes(everything: Bool, accountCPU: Bool = false) -> [WireProcess] {
        let now = Clock.monotonic()
        var result: [WireProcess] = []
        var used: [Int32: UInt64] = [:]
        var known: [Int32: (started: UInt64, name: String, identity: String)] = [:]
        idle.begin(everything: everything)
        for entry in directory("/proc") {
            guard let pid = Int32(entry), let text = files.read("/proc/\(entry)/stat"),
                  let stat = ProcText.stat(text) else { continue }
            // `exec` keeps the PID and start time but changes the name.
            var identity = identities[pid].flatMap { $0.started == stat.started && $0.name == stat.name ? $0.identity : nil }
            if identity == nil { identity = executable(pid) ?? stat.name }
            known[pid] = (stat.started, stat.name, identity!)
            used[pid] = stat.cpu * 1_000_000_000 / ticksPerSecond

            // Kernel threads have no memory of their own.
            let status = pid == 2 || stat.parent == 2 ? ProcText.Status() : idle.reading(for: pid, started: stat.started, cpu: stat.cpu) {
                files.read("/proc/\(entry)/status").map { ProcText.status($0) } ?? ProcText.Status()
            }
            result.append(WireProcess(
                pid: pid, parent: stat.parent, identity: identity!,
                footprint: status.anonymous.map { $0 + (status.swap ?? 0) }, compressed: status.swap,
                // In a PID namespace the real parent can have PID 2. Kernel threads
                // have no executable. Signalling rechecks /proc/PID/exe and all UIDs.
                startID: pid > 1 && pid != getpid() && identity!.hasPrefix("/") ? stat.started : nil
            ))
        }
        idle.end()
        identities = known
        let rates = processCPU.update(used, now: now)
        for index in result.indices { result[index].cpu = rates[result[index].pid] }
        return result
    }

    /// The path behind a process. For other users' processes the kernel hides the link, so fall
    /// back to the program name in the command line. No other argument is looked at.
    private func executable(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4097)
        let length = readlink("/proc/\(pid)/exe", &buffer, 4096)
        if length > 0 {
            let path = string(buffer)
            // The kernel marks a program that was replaced on disk, as after an upgrade.
            return path.hasSuffix(" (deleted)") ? String(path.dropLast(10)) : path
        }
        guard let command = files.read("/proc/\(pid)/cmdline"), command.first == 47 else { return nil }
        // Some daemons rewrite their title to `/path/to/program: state`.
        return String(decoding: command.prefix { $0 != 0 && $0 != 32 && $0 != 58 }, as: UTF8.self)
    }

    public func details(of pid: Int32) -> ProcessDetails? {
        guard pid > 0, let text = files.read("/proc/\(pid)/stat"), let stat = ProcText.stat(text) else { return nil }
        let status = files.read("/proc/\(pid)/status").map { ProcText.status($0) }
        var details = ProcessDetails(pid: pid, path: executable(pid), threads: stat.threads, user: status?.user,
                                     resident: status?.resident)
        if let command = files.read("/proc/\(pid)/cmdline") { details.options = LaunchOptions(arguments: command) }
        if let boot = bootTime() { details.startedAt = boot * 1000 + stat.started * 1000 / ticksPerSecond }
        if let rollup = files.read("/proc/\(pid)/smaps_rollup") {
            ProcText.fields(rollup) { if $0.elementsEqual("Pss".utf8) { details.proportional = $1 << 10 } }
        }
        // The PID may have been reused while the files were read one by one.
        guard let again = files.read("/proc/\(pid)/stat").flatMap({ ProcText.stat($0) }),
              again.started == stat.started else { return nil }
        return details
    }

    private func bootTime() -> UInt64? {
        guard let text = files.read("/proc/stat") else { return nil }
        for line in text.split(separator: 10) where line.starts(with: "btime ".utf8) {
            return ProcText.number(line.dropFirst(6))
        }
        return nil
    }
}
#endif
