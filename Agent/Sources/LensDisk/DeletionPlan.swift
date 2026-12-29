#if os(macOS) || os(Linux)
import LensSampling
import LensWire
#if os(Linux)
import CLensControl
#endif

private func openDirectoryAt(_ parent: Int32, _ path: String, root: Bool = false) -> Int32 {
    #if os(Linux)
    return lens_open_directory(parent, path, root ? 1 : 0)
    #else
    return openat(parent, path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (root ? O_NOFOLLOW_ANY : O_NOFOLLOW))
    #endif
}

#if os(Linux)
private extension stat {
    var st_mtimespec: timespec { st_mtim }
    var st_ctimespec: timespec { st_ctim }
}
#endif

/// The folder chosen on the host. A path alone must not grant access to a replacement folder.
public struct DeletionRoot: Codable, Equatable, Sendable {
    public let path: String
    private let device: dev_t
    private let inode: ino_t

    public init(path: String, home: String) throws {
        guard ControlStatus.isAbsolutePath(path), ControlStatus.isAbsolutePath(home),
              path.utf8.starts(with: (home + "/").utf8) else { throw ControlFailure.protected }
        let parts = path.utf8.dropFirst(home.utf8.count + 1).split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
        // A grant can never cover the whole home, hidden configuration or the agent's own state.
        guard let first = parts.first, !first.hasPrefix("."),
              first.lowercased() != "library" || (parts.count >= 2 && ["caches", "logs", "developer"].contains(parts[1].lowercased()))
        else { throw ControlFailure.protected }
        let fd = openDirectoryAt(AT_FDCWD, path, root: true)
        guard fd >= 0 else { throw ControlFailure.protected }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), geteuid() != 0 else { throw ControlFailure.protected }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }

    /// Resolve components with respect to the approved directory, without following a symlink.
    fileprivate func withParent<T>(_ target: String, _ body: (Int32, String) throws -> T) throws -> T {
        guard ControlStatus.isAbsolutePath(target), target.utf8.starts(with: (path + "/").utf8) else { throw ControlFailure.protected }
        var fd = openDirectoryAt(AT_FDCWD, path, root: true)
        guard fd >= 0 else { throw ControlFailure.changed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode, info.st_uid == geteuid(),
              geteuid() != 0 else { throw ControlFailure.changed }
        // A combining character can form a grapheme with '/'. Only the UTF-8 byte is a
        // POSIX separator. Never pass more than one component at a time to openat.
        let parts = target.utf8.dropFirst(path.utf8.count + 1).split(separator: 47)
        guard let leaf = parts.last, parts.count <= 128 else { throw ControlFailure.protected }
        for part in parts.dropLast() {
            let child = openDirectoryAt(fd, String(decoding: part, as: UTF8.self))
            guard child >= 0 else { throw ControlFailure.protected }
            close(fd)
            fd = child
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_uid == geteuid() else { throw ControlFailure.protected }
        }
        return try body(fd, String(decoding: leaf, as: UTF8.self))
    }

    fileprivate func owns(_ info: stat) -> Bool { info.st_dev == device && info.st_uid == geteuid() }
}

/// Snapshot the selected entry and its contents before displaying the confirmation.
/// A commit validates the entire snapshot before the first unlink. No deletion by a raw path.
public struct DeletionPlan: Sendable {
    private struct Entry: Equatable, Sendable {
        let name: String
        let device: dev_t
        let inode: ino_t
        let modified: timespec
        let changed: timespec
        let directory: Bool
        let size: off_t
        var children: [Entry] = []

        init(parent: Int32, name: String, root: DeletionRoot) throws {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ControlFailure.changed }
            guard root.owns(info), info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else {
                throw ControlFailure.protected
            }
            self.name = name
            device = info.st_dev
            inode = info.st_ino
            directory = info.st_mode & S_IFMT == S_IFDIR
            modified = info.st_mtimespec
            changed = info.st_ctimespec
            size = info.st_size
        }

        func matches(_ info: stat) -> Bool {
            info.st_dev == device && info.st_ino == inode && info.st_uid == geteuid()
                && info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
                && info.st_size == size && info.st_mtimespec.tv_sec == modified.tv_sec
                && info.st_mtimespec.tv_nsec == modified.tv_nsec && info.st_ctimespec.tv_sec == changed.tv_sec
                && info.st_ctimespec.tv_nsec == changed.tv_nsec
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.inode == rhs.inode && lhs.device == rhs.device && lhs.directory == rhs.directory
                && lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
                && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
                && lhs.children == rhs.children
        }

        func openDirectory(_ parent: Int32) throws -> Int32 {
            let fd = openDirectoryAt(parent, name)
            guard fd >= 0 else { throw ControlFailure.changed }
            var info = stat()
            guard fstat(fd, &info) == 0, matches(info) else {
                close(fd)
                throw ControlFailure.changed
            }
            return fd
        }

        mutating func scan(parent: Int32, root: DeletionRoot, depth: Int, count: inout UInt64, bytes: inout UInt64) throws {
            guard depth <= 64, count < 100_000 else { throw ControlFailure.tooLarge }
            count += 1
            if !directory {
                let (total, overflow) = bytes.addingReportingOverflow(UInt64(clamping: size))
                guard !overflow else { throw ControlFailure.tooLarge }
                bytes = total
                return
            }
            let fd = try openDirectory(parent)
            guard let stream = fdopendir(fd) else { close(fd); throw ControlFailure.failed }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let item = readdir(stream) else {
                    if errno != 0 { throw ControlFailure.failed }
                    break
                }
                #if os(Linux)
                let length = withUnsafeBytes(of: &item.pointee.d_name) { $0.prefix(while: { $0 != 0 }).count }
                #else
                let length = Int(item.pointee.d_namlen)
                #endif
                let name = withUnsafeBytes(of: &item.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
                if name == "." || name == ".." { continue }
                guard withUnsafeBytes(of: &item.pointee.d_name, { name.utf8.elementsEqual($0.prefix(length)) }) else {
                    throw ControlFailure.protected
                }
                var child = try Entry(parent: fd, name: name, root: root)
                try child.scan(parent: fd, root: root, depth: depth + 1, count: &count, bytes: &bytes)
                children.append(child)
            }
            children.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        }

        func remove(parent: Int32, removed: inout Int, check: (Bool) throws -> Void) throws {
            try check(directory || removed == 0)
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, matches(info) else { throw ControlFailure.changed }
            if directory {
                let fd = try openDirectory(parent)
                defer { close(fd) }
                for child in children { try child.remove(parent: fd, removed: &removed, check: check) }
                // Our own unlinks have changed the timestamps. Check identity again.
                try check(removed == 0)
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_ino == inode,
                      info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR else { throw ControlFailure.changed }
            }
            guard unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) == 0 else { throw ControlFailure.failed }
            removed += 1
        }
    }

    public let root: DeletionRoot
    public let path: String
    public let preview: DeletionPreview
    private let entry: Entry

    public init(root: DeletionRoot, path: String) throws {
        var count: UInt64 = 0, bytes: UInt64 = 0
        entry = try root.withParent(path) { parent, name in
            var item = try Entry(parent: parent, name: name, root: root)
            try item.scan(parent: parent, root: root, depth: 0, count: &count, bytes: &bytes)
            return item
        }
        self.root = root
        self.path = path
        preview = DeletionPreview(ticket: UInt64.random(in: 1...UInt64.max), folder: entry.directory,
                                  bytes: bytes, items: count)
    }

    public func commit(authorized: () -> Bool) throws {
        guard authorized() else { throw ControlFailure.denied }
        try root.withParent(path) { parent, name in
            var count: UInt64 = 0, bytes: UInt64 = 0
            var current = try Entry(parent: parent, name: name, root: root)
            try current.scan(parent: parent, root: root, depth: 0, count: &count, bytes: &bytes)
            guard current == entry else { throw ControlFailure.changed }
        }
        // The second scan can take time. Resolve the approved root and its parent afresh
        // before any destructive operation, even if a directory was moved during the scan.
        try root.withParent(path) { parent, _ in
            var removed = 0, budget = 0
            var next: UInt64 = 0
            func check(_ force: Bool) throws {
                let now = Clock.monotonic()
                if force || budget == 0 || now >= next {
                    guard authorized() else { throw ControlFailure.denied }
                    next = now + 20
                    budget = 16
                }
                budget -= 1
            }
            do { try entry.remove(parent: parent, removed: &removed, check: check) }
            catch { throw removed > 0 ? ControlFailure.partial : error }
        }
    }
}
#endif
