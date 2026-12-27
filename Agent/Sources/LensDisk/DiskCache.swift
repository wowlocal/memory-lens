import LensSampling
import LensWire

/// Keeps finished scans, so that looking into one folder after another scans the disk once.
public struct DiskCache {
    let directory: String

    public init?() {
        func variable(_ name: String) -> String? { getenv(name).map { String(cString: $0) }.flatMap { $0.utf8.first == 47 ? $0 : nil } }
        #if canImport(Darwin)
        guard let home = variable("HOME") else { return nil }
        directory = home + "/Library/Caches/memory-lens"
        #else
        guard let base = variable("CACHE_DIRECTORY") ?? variable("XDG_CACHE_HOME") ?? variable("HOME").map({ $0 + "/.cache" }) else { return nil }
        directory = base + "/memory-lens"
        #endif
    }

    init(directory: String) { self.directory = directory }

    private func file(_ root: String) -> String { "\(directory)/disk-\(Hex.encode(Digest.sha256(Array(root.utf8)).prefix(8)))" }

    /// The newest scan that covers a path: of the folder itself or of one above it.
    public func load(covering path: String) -> DiskTree? {
        var root = path, best: DiskTree?
        while true {
            if let tree = read(root), tree.scannedAt > best?.scannedAt ?? 0, tree.index(of: path) != nil { best = tree }
            guard root != "/", let slash = root.utf8.lastIndex(of: 47) else { return best }
            root = slash == root.startIndex ? "/" : String(root[..<slash])
        }
    }

    public func save(_ tree: DiskTree) {
        var writer = WireWriter(capacity: tree.names.count + tree.folders.count * 12)
        writer.varint(2 as UInt64)
        writer.string(tree.root)
        writer.varint(tree.scannedAt)
        writer.varint(tree.unreadable)
        writer.byte(tree.isPartial ? 1 : 0)
        writer.varint(tree.folders.count)
        for index in tree.folders.indices {
            let folder = tree.folders[index]
            writer.varint(UInt64(folder.parent + 1))
            writer.varint(folder.allocated)
            writer.varint(UInt64(folder.files))
            writer.data(tree.name(index))
        }
        mkdir(directory, 0o700)
        let temporary = "\(file(tree.root)).\(getpid())"
        // Folder names are private: only the owner may read them.
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }
        var offset = 0
        while offset < writer.bytes.count {
            let count = writer.bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if count < 0, errno != EINTR { break }
            offset += max(0, count)
        }
        if close(descriptor) == 0, offset == writer.bytes.count { rename(temporary, file(tree.root)) } else { unlink(temporary) }
    }

    private func read(_ root: String) -> DiskTree? {
        let descriptor = open(file(root), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_size > 0, info.st_size < 1 << 30 else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size)), offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { LensDisk.readBytes(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            guard count > 0 else { return nil }
            offset += count
        }
        return try? Self.decode(bytes, root: root)
    }

    private static func decode(_ bytes: [UInt8], root: String) throws -> DiskTree? {
        var reader = WireReader(bytes)
        guard try reader.varint() == 2, try reader.string(limit: 1 << 16) == root else { return nil }
        var tree = DiskTree(root: root, scannedAt: try reader.varint(), unreadable: try reader.integer(), folders: [], names: [])
        tree.isPartial = try reader.byte() != 0
        let count = try reader.count(minimumSize: 4)
        tree.folders.reserveCapacity(count)
        for index in 0..<count {
            let parent = Int32(clamping: try reader.varint()) - 1
            guard index == 0 ? parent == -1 : parent >= 0 && parent < index else { return nil }
            let allocated = try reader.varint(), files: UInt32 = try reader.integer()
            let name = try reader.data(limit: 1 << 16 - 1)
            tree.folders.append(.init(parent: parent, nameStart: UInt32(tree.names.count), nameLength: UInt16(name.count),
                                      allocated: allocated, files: files))
            tree.names.append(contentsOf: name)
        }
        return count > 0 ? tree : nil
    }
}

private func readBytes(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(descriptor, buffer, count) }
