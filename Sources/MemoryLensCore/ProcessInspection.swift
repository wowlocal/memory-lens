import Darwin
import Foundation

package struct ProcessInspection: Sendable {
    package struct LaunchOptions: Equatable, Sendable {
        package enum Role: String, Sendable {
            case gpu = "gpu-process"
            case renderer
            case utility
        }

        package var role: Role?
        package var utilitySubtype: String?
        package var browserProfile: String?
        package var debuggingPort: UInt16?

        /// Read only the argument list. The executable header and trailing environment use the
        /// same separator, so argv's count is the boundary between arguments and environment.
        package static func parse(_ bytes: [UInt8]) -> Self {
            var result = Self()
            let headerSize = MemoryLayout<Int32>.size
            guard bytes.count >= headerSize else { return result }
            let argumentCount = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
            guard argumentCount > 0, argumentCount <= bytes.count - headerSize,
                  let executableEnd = bytes[headerSize...].firstIndex(of: 0) else { return result }

            var cursor = executableEnd + 1
            while cursor < bytes.count, bytes[cursor] == 0 { cursor += 1 }
            for index in 0..<argumentCount {
                guard cursor < bytes.count, let end = bytes[cursor...].firstIndex(of: 0) else { break }
                let argument = bytes[cursor..<end]
                cursor = end + 1
                // Chromium uses `--switch=value`. No other arguments are retained.
                guard index > 0, argument.starts(with: "--".utf8),
                      let separator = argument.firstIndex(of: 61) else { continue }
                let key = String(decoding: argument[..<separator], as: UTF8.self)
                let value = argument[(separator + 1)...]
                switch key {
                case "--type":
                    result.role = Role(rawValue: String(decoding: value, as: UTF8.self))
                case "--utility-sub-type":
                    result.utilitySubtype = value.isEmpty ? nil : String(decoding: value.prefix(128), as: UTF8.self)
                case "--user-data-dir":
                    if value.first == 47 { result.browserProfile = String(decoding: value, as: UTF8.self) }
                case "--remote-debugging-port":
                    result.debuggingPort = UInt16(String(decoding: value, as: UTF8.self))
                default:
                    break
                }
            }
            return result
        }
    }

    package let executablePath: String?
    package let startedAt: Date?
    package let options: LaunchOptions

    package static func read(pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        let startedAt = startTime(for: pid)
        let executablePath = NativeProcessReader.executablePath(for: pid)
        guard startedAt != nil || executablePath != nil else { return nil }
        let options = launchOptions(for: pid)
        if let startedAt, startTime(for: pid) != startedAt { return nil }
        return Self(executablePath: executablePath, startedAt: startedAt, options: options)
    }

    private static func startTime(for pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    private static func launchOptions(for pid: Int32) -> LaunchOptions {
        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 0 else { return LaunchOptions() }
        var bytes = [UInt8](repeating: 0, count: size)
        let status = bytes.withUnsafeMutableBytes { buffer in
            sysctl(&query, 3, buffer.baseAddress, &size, nil, 0)
        }
        guard status == 0, size <= bytes.count else { return LaunchOptions() }
        bytes.removeLast(bytes.count - size)
        return LaunchOptions.parse(bytes)
    }
}
