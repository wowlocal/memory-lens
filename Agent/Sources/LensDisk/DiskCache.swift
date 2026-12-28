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

    func file(_ root: String, kind: String = "disk") -> String { "\(directory)/\(kind)-\(Hex.encode(Digest.sha256(Array(root.utf8)).prefix(8)))" }

    /// The newest scan that covers a path: of the folder itself or of one above it.
    public func load(covering path: String) -> DiskTree? {
        var root = path, best: DiskTree?
        var newest: UInt64 = 0
        while true {
            if let tree = read(root), let index = tree.index(of: path) {
                // A partial recount advances only the affected subtree.
                let time = tree.time(of: index)
                if best == nil || time > newest { (best, newest) = (tree, time) }
            }
            guard root != "/", let slash = root.utf8.lastIndex(of: 47) else { return best }
            root = slash == root.startIndex ? "/" : String(root[..<slash])
        }
    }

    public func save(_ tree: DiskTree) {
        var writer = WireWriter(capacity: tree.names.count + tree.folders.count * 12)
        writer.varint(5 as UInt64)
        writer.string(tree.root)
        writer.varint(tree.scannedAt)
        writer.byte(tree.isPartial ? 1 : 0)
        writer.varint(tree.folders.count)
        for index in tree.folders.indices {
            let folder = tree.folders[index]
            writer.varint(UInt64(folder.parent + 1))
            writer.varint(folder.allocated)
            writer.varint(UInt64(folder.files) << 2 | (folder.marks != 0 ? 2 : 0) | (folder.unreadable > 0 ? 1 : 0))
            if folder.marks != 0 { writer.byte(folder.marks) }
            if folder.unreadable > 0 { writer.varint(UInt64(folder.unreadable)) }
            writer.data(tree.name(index))
        }
        writer.varint(tree.recounted.count)
        for entry in tree.recounted {
            writer.varint(UInt64(entry.folder))
            writer.varint(entry.scannedAt)
        }
        writer.byte(tree.origin == nil ? 0 : 1)
        if let origin = tree.origin {
            writer.varint(origin.event)
            writer.string(origin.journal)
            writer.varint(origin.fullScanAt)
            writer.byte(origin.hadAccess ? 1 : 0)
        }
        writer.varint(tree.links.count)
        do {
            var last: UInt64 = 0
            for link in tree.links.sorted(by: { $0.inode < $1.inode }) {
                writer.varint(link.inode - last)
                writer.varint(UInt64(link.folder))
                last = link.inode
            }
        }
        store(writer.bytes, in: file(tree.root))
        saveBuilds(of: tree)
    }

    func store(_ bytes: [UInt8], in file: String) {
        mkdir(directory, 0o700)
        let temporary = "\(file).\(getpid())"
        // Folder names are private: only the owner may read them.
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return }
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if count < 0, errno != EINTR { break }
            offset += max(0, count)
        }
        if close(descriptor) == 0, offset == bytes.count { rename(temporary, file) } else { unlink(temporary) }
    }

    /// The places list needs only the header of a scan of this exact path.
    /// Avoid decoding the entire tree for every candidate on the start page.
    func rootSummary(_ root: String) -> (allocated: UInt64, scannedAt: UInt64)? {
        guard let bytes = readFile(root, limit: root.utf8.count + 128) else { return nil }
        var reader = WireReader(bytes)
        guard let version = try? reader.varint(), version == 4 || version == 5,
              (try? reader.string(limit: 1 << 16)) == root, let time = try? reader.varint(),
              (try? reader.byte()) != nil, let count = try? reader.varint(), count > 0,
              (try? reader.varint()) == 0, let allocated = try? reader.varint() else { return nil }
        return (allocated, time)
    }

    private func read(_ root: String) -> DiskTree? {
        guard let bytes = readFile(root) else { return nil }
        return try? Self.decode(bytes, root: root)
    }

    private func readFile(_ root: String, limit: Int = .max) -> [UInt8]? {
        let descriptor = open(file(root), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_size > 0, info.st_size < 1 << 30 else { return nil }
        var bytes = [UInt8](repeating: 0, count: min(limit, Int(info.st_size))), offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { LensDisk.readBytes(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            guard count > 0 else { return nil }
            offset += count
        }
        return bytes
    }

    private static func decode(_ bytes: [UInt8], root: String) throws -> DiskTree? {
        var reader = WireReader(bytes)
        // Scans before version 4 on macOS could contain other volumes mounted inside the folder.
        let version = try reader.varint()
        guard version == 4 || version == 5, try reader.string(limit: 1 << 16) == root else { return nil }
        var tree = DiskTree(root: root, scannedAt: try reader.varint(), folders: [], names: [])
        tree.isPartial = try reader.byte() != 0
        tree.knowsBuilds = version > 4
        let count = try reader.count(minimumSize: 4)
        tree.folders.reserveCapacity(count)
        for index in 0..<count {
            let parent = Int32(clamping: try reader.varint()) - 1
            guard index == 0 ? parent == -1 : parent >= 0 && parent < index else { return nil }
            let allocated = try reader.varint(), files = try reader.varint()
            let isPlain = files & 1 == 0, marks = version > 4 && files & 2 != 0 ? try reader.byte() : 0
            let unreadable: UInt32 = isPlain ? 0 : try reader.integer()
            let name = try reader.data(limit: 1 << 16 - 1)
            tree.folders.append(.init(parent: parent, nameStart: UInt32(tree.names.count), nameLength: UInt16(name.count), marks: marks,
                                      allocated: allocated, files: UInt32(truncatingIfNeeded: files >> (version > 4 ? 2 : 1)), unreadable: unreadable))
            tree.names.append(contentsOf: name)
        }
        guard count > 0 else { return nil }
        for _ in 0..<(try reader.count(minimumSize: 2)) {
            let folder = try reader.varint()
            guard folder < UInt64(count) else { return nil }
            tree.recounted.append(.init(folder: Int32(folder), scannedAt: try reader.varint()))
        }
        if try reader.byte() == 1 {
            tree.origin = .init(event: try reader.varint(), journal: try reader.string(limit: 256), fullScanAt: try reader.varint(), hadAccess: try reader.byte() != 0)
        }
        do {
            let links = try reader.count(minimumSize: 2)
            tree.links.reserveCapacity(links)
            var inode: UInt64 = 0
            for _ in 0..<links {
                inode &+= try reader.varint()
                let folder = try reader.varint()
                guard folder < UInt64(count) else { return nil }
                tree.links.append(.init(inode: inode, folder: Int32(folder)))
            }
        }
        return tree
    }
}

func readBytes(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(descriptor, buffer, count) }
