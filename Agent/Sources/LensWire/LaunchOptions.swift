/// The few command-line switches worth showing. No other argument is kept, logged or sent.
public struct LaunchOptions: Equatable, Sendable {
    public enum Role: String, Sendable {
        case gpu = "gpu-process"
        case renderer
        case utility
    }

    public var role: Role?
    public var utilitySubtype: String?
    public var browserProfile: String?
    public var debuggingPort: UInt16?

    public init() {}

    /// Reads the buffer of macOS `KERN_PROCARGS2`: the argument count, the executable path, the
    /// arguments and then the environment. Path and environment use the same separator, so the
    /// count is the only boundary between arguments and environment.
    public static func parse(_ bytes: [UInt8]) -> Self {
        let headerSize = MemoryLayout<Int32>.size
        guard bytes.count >= headerSize else { return Self() }
        let argumentCount = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argumentCount > 0, argumentCount <= bytes.count - headerSize,
              let executableEnd = bytes[headerSize...].firstIndex(of: 0) else { return Self() }
        var cursor = executableEnd + 1
        while cursor < bytes.count, bytes[cursor] == 0 { cursor += 1 }
        return Self(arguments: bytes[cursor...], count: argumentCount)
    }

    /// Reads NUL-terminated arguments, the program name first, as in Linux `/proc/PID/cmdline`.
    public init(arguments bytes: ArraySlice<UInt8>, count: Int = .max) {
        var cursor = bytes.startIndex
        var index = 0
        while index < count, cursor < bytes.endIndex, let end = bytes[cursor...].firstIndex(of: 0) {
            let argument = bytes[cursor..<end]
            cursor = end + 1
            defer { index += 1 }
            // Chromium uses `--switch=value`.
            guard index > 0, argument.starts(with: "--".utf8),
                  let separator = argument.firstIndex(of: 61) else { continue }
            let key = String(decoding: argument[..<separator], as: UTF8.self)
            let value = argument[(separator + 1)...]
            switch key {
            case "--type": role = Role(rawValue: String(decoding: value, as: UTF8.self))
            case "--utility-sub-type":
                utilitySubtype = value.isEmpty ? nil : String(decoding: value.prefix(128), as: UTF8.self)
            case "--user-data-dir":
                if value.first == 47 { browserProfile = String(decoding: value, as: UTF8.self) }
            case "--remote-debugging-port": debuggingPort = UInt16(String(decoding: value, as: UTF8.self))
            default: break
            }
        }
    }
}
