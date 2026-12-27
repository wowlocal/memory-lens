#if os(Linux)
/// Reads small kernel files into one reused buffer.
package final class FileReader {
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)

    package init() {}

    /// The whole file, up to `limit` bytes, or nil when it cannot be opened or read.
    package func read(_ path: String, limit: Int = 4 * 1024 * 1024) -> ArraySlice<UInt8>? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var length = 0
        while true {
            if length == buffer.count {
                guard buffer.count < limit else { break }
                buffer.append(contentsOf: repeatElement(0, count: buffer.count))
            }
            let count = buffer.withUnsafeMutableBytes {
                systemRead(descriptor, $0.baseAddress! + length, $0.count - length)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            length += count
        }
        return buffer[..<length]
    }

    func number(_ path: String) -> UInt64? { read(path).flatMap(ProcText.number) }

    package func text(_ path: String) -> String? {
        guard let bytes = read(path) else { return nil }
        return String(decoding: bytes.prefix { $0 != 10 && $0 != 0 }, as: UTF8.self)
    }
}

/// `read` inside a type with a method of that name needs an unambiguous spelling.
private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}

package func directory(_ path: String) -> [String] {
    guard let handle = opendir(path) else { return [] }
    defer { closedir(handle) }
    var names: [String] = []
    while let entry = readdir(handle) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
        if name != ".", name != ".." { names.append(name) }
    }
    return names
}
#endif
