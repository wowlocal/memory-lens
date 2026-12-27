import LensSampling
import LensWire

/// Walks a directory tree with a few threads at low priority.
public final class DiskScanner: @unchecked Sendable {
    public struct Progress: Sendable {
        public var folders = 0
        public var files = 0
        public var allocated: UInt64 = 0
    }

    private struct Link: Hashable { let device, inode: UInt64 }

    private let root: String
    private let devices: Set<UInt64>
    /// Absolute paths of folders to pass over, as bytes.
    private let skipped: Set<[UInt8]>
    private var mutex = pthread_mutex_t()
    private var wake = pthread_cond_t()
    // Guarded by `mutex`.
    private var tree: DiskTree
    private var waiting: [Int32] = [0]
    private var working = 0
    private var links = Set<Link>()
    private var progressValue = Progress()
    private var isCancelled = false

    /// Nil when `path` is not a readable folder. It must be absolute.
    public init?(_ path: String) {
        guard path.utf8.first == 47, let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        root = String(cString: resolved)
        var info = stat()
        guard stat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var allowed: Set<UInt64> = [UInt64(truncatingIfNeeded: info.st_dev) & 0xFFFF_FFFF]
        #if canImport(Darwin)
        // macOS splits the startup disk into a system and a data volume joined by firmlinks.
        var system = stat(), data = stat()
        if stat("/", &system) == 0, stat("/System/Volumes/Data", &data) == 0 {
            let pair = [system, data].map { UInt64(UInt32(bitPattern: $0.st_dev)) }
            if !allowed.isDisjoint(with: pair) { allowed.formUnion(pair) }
        }
        #endif
        devices = allowed
        // Asking for a private folder by name means it may be read.
        let root = root
        skipped = Set(ProtectedFolders.list().filter { !(root + "/").hasPrefix($0 + "/") }.map { Array($0.utf8) })
        tree = DiskTree(root: root, scannedAt: Clock.now(), unreadable: 0,
                        folders: [.init(parent: -1, nameStart: 0, nameLength: 0, allocated: 0, files: 0)], names: [])
        pthread_mutex_init(&mutex, nil)
        pthread_cond_init(&wake, nil)
    }

    deinit {
        pthread_mutex_destroy(&mutex)
        pthread_cond_destroy(&wake)
    }

    private func locked<T>(_ body: () -> T) -> T {
        pthread_mutex_lock(&mutex)
        defer { pthread_mutex_unlock(&mutex) }
        return body()
    }

    public var progress: Progress { locked { progressValue } }

    public func cancel() {
        locked {
            isCancelled = true
            pthread_cond_broadcast(&wake)
        }
    }

    /// Half of the processors, four at most: more threads mostly wait for the disk and for each
    /// other, and the machine has other work to do.
    public static var defaultThreads: Int { max(1, min(4, Int(sysconf(Int32(_SC_NPROCESSORS_ONLN))) / 2)) }

    /// Blocks until the walk ends. Nil when it was cancelled.
    public func run(threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        let workers = (0..<threads).compactMap { _ in Threads.start { self.work() } }
        if workers.isEmpty { work() }
        for worker in workers { pthread_join(worker, nil) }
        return locked {
            guard !isCancelled else { return nil }
            tree.finish()
            return tree
        }
    }

    // MARK: Worker

    private func work() {
        lowerPriority()
        let reader = DirectoryReader()
        var path: [CChar] = []
        var found: [(name: [UInt8], entry: DiskEntry)] = [], linked: [DiskEntry] = []
        while let folder = next(&path) {
            var allocated: UInt64 = 0, files: UInt32 = 0
            found.removeAll(keepingCapacity: true)
            linked.removeAll(keepingCapacity: true)
            let isReadable = reader.read(path) { entry in
                if entry.isDirectory {
                    allocated += entry.allocated
                    if !entry.isDataless, devices.contains(entry.device & 0xFFFF_FFFF) { found.append((entry.name, entry)) }
                } else if entry.links > 1 {
                    linked.append(entry)
                } else {
                    allocated += entry.allocated
                    files += 1
                }
            }
            #if canImport(Darwin)
            // The data volume is reached through firmlinks already.
            if path.dropLast().elementsEqual("/System/Volumes".utf8.map { CChar(bitPattern: $0) }) { found = [] }
            #endif
            if !skipped.isEmpty, !found.isEmpty { skipPrivate(&found, in: path) }
            finish(folder, isReadable: isReadable, allocated: allocated, files: files, found: found, linked: linked)
        }
    }

    private func skipPrivate(_ found: inout [(name: [UInt8], entry: DiskEntry)], in path: [CChar]) {
        let base = path.dropLast().map { UInt8(bitPattern: $0) } + (path.count > 2 ? [47] : [])
        guard skipped.contains(where: { $0.starts(with: base) }) else { return }
        let count = found.count
        found.removeAll { skipped.contains(base + $0.name) }
        if found.count < count { locked { tree.isPartial = true } }
    }

    /// Takes a folder to read and writes its path. Nil when there is nothing left to do.
    private func next(_ path: inout [CChar]) -> Int32? {
        locked {
            while waiting.isEmpty, working > 0, !isCancelled { pthread_cond_wait(&wake, &mutex) }
            guard !isCancelled, let folder = waiting.popLast() else {
                pthread_cond_broadcast(&wake)
                return nil
            }
            working += 1
            var chain: [Int] = [], current = Int(folder)
            while current > 0 {
                chain.append(current)
                current = Int(tree.folders[current].parent)
            }
            path.removeAll(keepingCapacity: true)
            path.append(contentsOf: root.utf8.map { CChar(bitPattern: $0) })
            for index in chain.reversed() {
                if path.last != 47 { path.append(47) }
                path.append(contentsOf: tree.name(index).lazy.map { CChar(bitPattern: $0) })
            }
            path.append(0)
            return folder
        }
    }

    private func finish(_ folder: Int32, isReadable: Bool, allocated: UInt64, files: UInt32,
                        found: [(name: [UInt8], entry: DiskEntry)], linked: [DiskEntry]) {
        locked {
            var allocated = allocated, files = files
            // A file with several names takes space once.
            for entry in linked where links.insert(Link(device: entry.device, inode: entry.inode)).inserted {
                allocated += entry.allocated
                files += 1
            }
            tree.folders[Int(folder)].allocated += allocated
            tree.folders[Int(folder)].files += files
            if !isReadable { tree.unreadable += 1 }
            for (name, _) in found {
                waiting.append(Int32(tree.folders.count))
                tree.folders.append(.init(parent: folder, nameStart: UInt32(tree.names.count), nameLength: UInt16(name.count),
                                          allocated: 0, files: 0))
                tree.names.append(contentsOf: name)
            }
            progressValue.folders += 1
            progressValue.files += Int(files)
            progressValue.allocated += allocated
            working -= 1
            if found.count > 1 || (working == 0 && waiting.isEmpty) { pthread_cond_broadcast(&wake) } else if found.count == 1 { pthread_cond_signal(&wake) }
        }
    }

    private func lowerPriority() {
        #if canImport(Darwin)
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)
        // Never download files that live only in the cloud.
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #else
        _ = nice(10)  // on Linux this affects only the calling thread
        #endif
    }
}
