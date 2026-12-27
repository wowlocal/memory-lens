import LensSampling
import LensWire

public struct AgentError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }

    static func system(_ action: String) -> AgentError {
        AgentError("\(action): \(String(cString: strerror(errno)))")
    }
}

/// `write` and `read` that survive signals, and files that are never seen half-written.
enum Files {
    static func read(_ path: String, limit: Int = 1 << 20) throws -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw AgentError.system("Cannot read \(path)")
        }
        defer { close(descriptor) }
        var result: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while result.count < limit {
            let count = systemRead(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AgentError.system("Cannot read \(path)")
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[..<count])
        }
        return result
    }

    static func write(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { systemWrite(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += count
        }
        return true
    }

    /// Writes a temporary file, flushes it and renames it over the old one, so a crash or a full
    /// disk leaves the previous contents. The owner is kept when root edits another user's files.
    static func replace(_ path: String, with bytes: [UInt8], mode: mode_t, owner: (uid_t, gid_t)? = nil) throws {
        let temporary = "\(path).\(getpid()).tmp"
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard descriptor >= 0 else { throw AgentError.system("Cannot create \(temporary)") }
        var succeeded = write(bytes, to: descriptor) && fchmod(descriptor, mode) == 0
        if succeeded, let owner, geteuid() == 0 { succeeded = fchown(descriptor, owner.0, owner.1) == 0 }
        succeeded = succeeded && fsync(descriptor) == 0
        succeeded = close(descriptor) == 0 && succeeded
        guard succeeded, rename(temporary, path) == 0 else {
            let error = AgentError.system("Cannot write \(path)")
            unlink(temporary)
            throw error
        }
    }

    static func makeDirectory(_ path: String, mode: mode_t) throws {
        var built = ""
        for part in path.split(separator: "/") {
            built += "/" + part
            guard mkdir(built, mode) == 0 || errno == EEXIST || access(built, F_OK) == 0 else {
                throw AgentError.system("Cannot create \(built)")
            }
        }
    }
}

private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}

private func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, buffer, count)
}
