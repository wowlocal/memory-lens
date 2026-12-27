import LensSampling
import LensWire

/// What leases and attribution need to know about a process. Nothing here is kept or sent, apart
/// from the few variables named in `ProcessFacts`.
struct ProcessEntry {
    var key: ProcessKey
    var parent: Int32
    var user: uid_t
    var name: String
}

/// The command line and the marks coding agents leave in the environment of what they start.
struct ProcessFacts {
    /// No other variable is looked at: the environment is full of secrets.
    static let variables = ["CLAUDE_PID", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "AI_AGENT", "CLAUDECODE", "GEMINI_CLI"]

    var program = ""
    var arguments: [String] = []
    var marks: [String: String] = [:]

    init() {}

    /// NUL-terminated `NAME=value` pairs.
    mutating func readMarks(_ bytes: ArraySlice<UInt8>) {
        for pair in bytes.split(separator: 0) {
            // Most variables fail at the first letter.
            guard let first = pair.first, first == 65 || first == 67 || first == 71, let end = pair.firstIndex(of: 61) else { continue }
            let name = String(decoding: pair[..<end], as: UTF8.self)
            if Self.variables.contains(name) { marks[name] = String(decoding: pair[(end + 1)...].prefix(200), as: UTF8.self).singleLine() }
        }
    }
}

enum Processes {
    /// Bytes from and to the disk since the process started.
    struct Transfer {
        var read: UInt64, written: UInt64

        static func + (lhs: Self, rhs: Self) -> Self { .init(read: lhs.read + rhs.read, written: lhs.written + rhs.written) }
    }

    static func isAlive(_ key: ProcessKey) -> Bool { entry(key.pid)?.key == key }
    static func key(_ pid: Int32) -> ProcessKey? { entry(pid)?.key }

    /// The process and its ancestors, nearest first.
    static func chain(from pid: Int32) -> [ProcessEntry] {
        var chain: [ProcessEntry] = [], next = pid
        while next > 1, chain.count < 64, let entry = entry(next) {
            chain.append(entry)
            next = entry.parent
        }
        return chain
    }
}

#if os(macOS)
import CoreFoundation

extension Processes {
    /// Nil when there is no such process, or only its exit status is left. This one call works
    /// in the sandbox Codex runs commands in, where the others are refused.
    static func entry(_ pid: Int32) -> ProcessEntry? {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid], info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        guard pid > 0, sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return entry(&info)
    }

    static func all() -> [ProcessEntry] {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_ALL], size = 0
        for _ in 0..<4 {
            guard sysctl(&query, 3, nil, &size, nil, 0) == 0 else { return [] }
            var list = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 64)
            size = list.count * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&query, 3, &list, &size, nil, 0) == 0 else { continue }
            return (0..<size / MemoryLayout<kinfo_proc>.stride).compactMap { entry(&list[$0]) }
        }
        return []
    }

    private static func entry(_ info: inout kinfo_proc) -> ProcessEntry? {
        guard info.kp_proc.p_stat != CChar(SZOMB) else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let name = withUnsafeBytes(of: &info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return ProcessEntry(key: ProcessKey(pid: info.kp_proc.p_pid, started: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)),
                            parent: info.kp_eproc.e_ppid, user: info.kp_eproc.e_ucred.cr_uid, name: name)
    }

    /// Unix seconds.
    static func startTime(_ key: ProcessKey) -> UInt64 { key.started / 1_000_000 }

    static func facts(_ pid: Int32) -> ProcessFacts {
        var facts = ProcessFacts(), query = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 4 else { return facts }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0, size > 4, size <= bytes.count else { return facts }
        // The number of arguments, the program, zeros, the arguments, the environment.
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard let end = bytes[4..<size].firstIndex(of: 0) else { return facts }
        facts.program = String(decoding: bytes[4..<end], as: UTF8.self)
        var cursor = end
        while cursor < size, bytes[cursor] == 0 { cursor += 1 }
        while facts.arguments.count < count, let end = bytes[cursor..<size].firstIndex(of: 0) {
            facts.arguments.append(String(decoding: bytes[cursor..<end], as: UTF8.self))
            cursor = end + 1
        }
        facts.readMarks(bytes[cursor..<size])
        return facts
    }

    static func folder(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }

    static func transfer(_ pid: Int32) -> Transfer? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? Transfer(read: usage.ri_diskio_bytesread, written: usage.ri_diskio_byteswritten) : nil
    }

    /// TCP ports the process listens on.
    static func ports(_ pid: Int32) -> [UInt16] {
        let stride = MemoryLayout<proc_fdinfo>.stride, size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8), ports: [UInt16] = []
        let read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        for file in files.prefix(max(0, Int(read)) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.stride)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size, socket.psi.soi_kind == Int32(SOCKINFO_TCP),
                  socket.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            ports.append(UInt16(truncatingIfNeeded: socket.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport).byteSwapped)
        }
        return ports
    }

    /// The name of a simulator and its system, from the folder it lives in.
    static func simulatorName(_ folder: String) -> String? {
        guard let bytes = try? LeaseFiles.read(folder + "/device.plist"), let data = CFDataCreate(nil, bytes, bytes.count),
              let list = CFPropertyListCreateWithData(nil, data, 0, nil, nil)?.takeRetainedValue(), CFGetTypeID(list) == CFDictionaryGetTypeID() else { return nil }
        func value(_ name: String) -> String? {
            let key = name as CFString
            guard let value = CFDictionaryGetValue((list as! CFDictionary), Unmanaged.passUnretained(key).toOpaque()) else { return nil }
            let text = Unmanaged<CFTypeRef>.fromOpaque(value).takeUnretainedValue()
            return CFGetTypeID(text) == CFStringGetTypeID() ? text as! CFString as String : nil
        }
        guard let name = value("name") else { return nil }
        // com.apple.CoreSimulator.SimRuntime.iOS-27-1
        let system = value("runtime")?.split(separator: ".").last?.split(separator: "-") ?? []
        return system.count < 2 ? name : "\(name) · \(system[0]) \(system.dropFirst().joined(separator: "."))"
    }
}
#else
extension Processes {
    private static let ticks = UInt64(max(1, sysconf(Int32(_SC_CLK_TCK))))

    static func entry(_ pid: Int32) -> ProcessEntry? { pid > 0 ? entry(pid, FileReader()) : nil }

    static func all() -> [ProcessEntry] {
        let files = FileReader()
        return directory("/proc").compactMap { Int32($0).flatMap { entry($0, files) } }
    }

    private static func entry(_ pid: Int32, _ files: FileReader) -> ProcessEntry? {
        guard let text = files.read("/proc/\(pid)/stat"), let line = ProcText.stat(text), !line.isZombie else { return nil }
        var owner = stat()
        guard lstat("/proc/\(pid)", &owner) == 0 else { return nil }
        return ProcessEntry(key: ProcessKey(pid: pid, started: line.started), parent: line.parent, user: owner.st_uid, name: line.name)
    }

    static func startTime(_ key: ProcessKey) -> UInt64 {
        var uptime = timespec()
        clock_gettime(CLOCK_BOOTTIME, &uptime)
        return Clock.now() - min(Clock.now(), UInt64(uptime.tv_sec)) + key.started / ticks
    }

    static func facts(_ pid: Int32) -> ProcessFacts {
        var facts = ProcessFacts()
        let files = FileReader()
        // Programs may rewrite this into a title, so it is a hint and no more.
        if let line = files.read("/proc/\(pid)/cmdline") {
            facts.arguments = line.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        }
        facts.program = link("/proc/\(pid)/exe") ?? facts.arguments.first ?? ""
        if let environment = files.read("/proc/\(pid)/environ") { facts.readMarks(environment) }
        return facts
    }

    static func transfer(_ pid: Int32) -> Transfer? { FileReader().read("/proc/\(pid)/io").flatMap(transfer) }

    /// The lines `read_bytes: 4096` and `write_bytes: 0`.
    static func transfer(_ text: ArraySlice<UInt8>) -> Transfer? {
        var transfer = Transfer(read: 0, written: 0), found = 0
        for line in text.split(separator: 10) {
            guard let colon = line.firstIndex(of: 58), let value = UInt64(String(decoding: line[(colon + 1)...].drop { $0 == 32 }, as: UTF8.self)) else { continue }
            let name = line[..<colon]
            if name.elementsEqual("read_bytes".utf8) { (transfer.read, found) = (value, found + 1) }
            if name.elementsEqual("write_bytes".utf8) { (transfer.written, found) = (value, found + 1) }
        }
        return found == 2 ? transfer : nil
    }

    static func folder(_ pid: Int32) -> String? { link("/proc/\(pid)/cwd") }

    private static func link(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 4097)
        return readlink(path, &buffer, 4096) > 0 ? string(buffer) : nil
    }

    static func ports(_ pid: Int32) -> [UInt16] {
        let files = FileReader()
        var ports: [UInt16] = [], sockets: Set<String> = []
        for descriptor in directory("/proc/\(pid)/fd") {
            guard let target = link("/proc/\(pid)/fd/\(descriptor)"), target.hasPrefix("socket:[") else { continue }
            sockets.insert(String(target.dropFirst(8).dropLast()))
        }
        guard !sockets.isEmpty else { return [] }
        // The tables of the network the process lives in, which may be that of a container.
        for table in ["tcp", "tcp6"] {
            guard let text = files.read("/proc/\(pid)/net/\(table)") else { continue }
            ports += listeners(text).filter { sockets.contains($0.socket) }.map(\.port)
        }
        return ports
    }

    static func simulatorName(_ folder: String) -> String? { nil }
}
#endif

extension Processes {
    /// Listening sockets of `/proc/net/tcp`: `0: 0100007F:1F90 00000000:0000 0A … inode`.
    static func listeners(_ text: ArraySlice<UInt8>) -> [(socket: String, port: UInt16)] {
        text.split(separator: 10).dropFirst().compactMap { line in
            let fields = line.split(separator: 32)
            guard fields.count > 9, fields[3].elementsEqual("0A".utf8), let port = fields[1].split(separator: 58).last,
                  let number = UInt16(String(decoding: port, as: UTF8.self), radix: 16) else { return nil }
            return (String(decoding: fields[9], as: UTF8.self), number)
        }
    }
}
