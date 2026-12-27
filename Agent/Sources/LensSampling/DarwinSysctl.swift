#if os(macOS)
import Darwin
import LensWire

extension DarwinCounters {
    static func read<T>(_ name: String, into value: inout T) -> Bool {
        withUnsafeMutableBytes(of: &value) { buffer in
            var size = buffer.count
            return sysctlbyname(name, buffer.baseAddress, &size, nil, 0) == 0 && size == buffer.count
        }
    }

    static func number<T: FixedWidthInteger>(_ name: String) -> T? {
        var value: T = 0
        return read(name, into: &value) ? value : nil
    }

    static func text(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        return sysctlbyname(name, &buffer, &size, nil, 0) == 0 ? string(buffer) : nil
    }

    /// Start time in Unix milliseconds, and the owner.
    public static func startTime(of pid: Int32) -> (milliseconds: UInt64, user: UInt32)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else { return nil }
        return (info.pbi_start_tvsec * 1000 + info.pbi_start_tvusec / 1000, info.pbi_uid)
    }

    public static func launchOptions(of pid: Int32) -> LaunchOptions {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 0 else { return LaunchOptions() }
        var bytes = [UInt8](repeating: 0, count: size)
        let status = bytes.withUnsafeMutableBytes { sysctl(&query, 3, $0.baseAddress, &size, nil, 0) }
        guard status == 0, size <= bytes.count else { return LaunchOptions() }
        bytes.removeLast(bytes.count - size)
        return LaunchOptions.parse(bytes)
    }
}
#endif
