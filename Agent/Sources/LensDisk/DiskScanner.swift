import LensSampling
import LensWire

/// Walks a directory tree with a few threads at low priority.
public final class DiskScanner: @unchecked Sendable {
    public struct Progress: Sendable {
        public var folders = 0
        public var files = 0
        public var allocated: UInt64 = 0
    }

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
    /// Files with several names by inode, and the folder each was counted in.
    private var links: [UInt64: Int32] = [:]
    /// While folders that changed are read again: the known folders inside them, and what was
    /// found there and has to wait until all of them are done.
    private var known: [Int32: [[UInt8]: Int32]]?
    private var removed = Set<Int32>()
    private var fresh: [Int32] = []
    private var held: [(folder: Int32, inode: UInt64, allocated: UInt64)] = []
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
        tree = DiskTree(root: root, scannedAt: Clock.now(),
                        folders: [.init(parent: -1, nameStart: 0, nameLength: 0, allocated: 0, files: 0)], names: [])
        #if canImport(Darwin)
        if let mark = DiskChanges.mark(root) {
            tree.origin = .init(event: mark.event, journal: mark.journal, fullScanAt: tree.scannedAt, hadAccess: skipped.isEmpty)
        }
        #endif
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
        walk(threads)
        return locked {
            guard !isCancelled else { return nil }
            tree.links = links.map { .init(inode: $0.key, folder: $0.value) }
            tree.finish()
            return tree
        }
    }

    private func walk(_ threads: Int) {
        let workers = (0..<threads).compactMap { _ in Threads.start { self.work() } }
        if workers.isEmpty { work() }
        for worker in workers { pthread_join(worker, nil) }
    }

    // MARK: Update

    /// Errors of updates must not add up for ever.
    static let longestWithoutFullScan: UInt64 = 7 * 86_400
    /// The journal hears of a file when it is closed. Disk images and databases stay open and
    /// grow, so folders with this much in their own files are always read again.
    static let alwaysRead: UInt64 = 1 << 30

    /// Brings an earlier scan of the same folder up to date: reads only the folders that changed
    /// since. Nil when that is impossible and `run` has to read everything.
    public func update(_ old: DiskTree, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        #if canImport(Darwin)
        guard old.root == root, let before = old.origin, let now = tree.origin, before.journal == now.journal, before.hadAccess == now.hadAccess,
              tree.scannedAt < before.fullScanAt + Self.longestWithoutFullScan,
              let changes = DiskChanges.since(.init(event: before.event, journal: before.journal), in: root) else { return nil }
        return update(old, changed: changes.folders, whole: changes.whole, threads: threads)
        #else
        return nil
        #endif
    }

    /// Scans one folder again and leaves the rest as it was. Works on every system.
    func recount(_ path: String, in old: DiskTree, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        guard old.root == root, path != root, let index = old.index(of: path) else { return nil }
        var old = old
        old.recounted = old.recounted.filter { $0.folder != Int32(index) }.suffix(63) + [.init(folder: Int32(index), scannedAt: tree.scannedAt)]
        // The rest is still as old as before, so the journal will be asked from the same moment.
        return update(old, changed: [], whole: [path], isPart: true, threads: threads)
    }

    func update(_ old: DiskTree, changed: Set<String>, whole: Set<String>, isPart: Bool = false, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        let whole = old.nearest(whole)
        guard !whole.contains(0) else { return nil }
        var dirty = old.nearest(changed).union(whole)
        locked {
            var origin = tree.origin
            origin?.fullScanAt = old.origin?.fullScanAt ?? 0
            let scannedAt = tree.scannedAt
            tree = old
            if !isPart { (tree.scannedAt, tree.origin, tree.recounted) = (scannedAt, origin, []) }
            tree.undoSums()
            var known: [Int32: [[UInt8]: Int32]] = [:]
            for index in tree.folders.indices {
                if !isPart, tree.folders[index].allocated >= Self.alwaysRead { dirty.insert(index) }
                let parent = tree.folders[index].parent
                guard index > 0 else { continue }
                if whole.contains(Int(parent)) || removed.contains(parent) {
                    removed.insert(Int32(index))
                } else if dirty.contains(Int(parent)) {
                    known[parent, default: [:]][Array(tree.name(index))] = Int32(index)
                }
            }
            dirty = dirty.filter { !removed.contains(Int32($0)) }
            for index in dirty { (tree.folders[index].allocated, tree.folders[index].files, tree.folders[index].unreadable) = (0, 0, 0) }
            waiting = dirty.map(Int32.init)
            self.known = known
        }
        // First the folders that changed, to learn what is gone and what is new.
        if !dirty.isEmpty { walk(threads) }
        locked {
            for index in tree.folders.indices where index > 0 && removed.contains(tree.folders[index].parent) { removed.insert(Int32(index)) }
            for index in removed { (tree.folders[Int(index)].allocated, tree.folders[Int(index)].files, tree.folders[Int(index)].unreadable) = (0, 0, 0) }
            for link in tree.links where !removed.contains(link.folder) && !dirty.contains(Int(link.folder)) { links[link.inode] = link.folder }
            for link in held where !removed.contains(link.folder) { _ = count(link.inode, link.allocated, in: link.folder) }
            waiting = fresh.filter { !removed.contains($0) }
            known = nil
        }
        // Then everything inside the new ones. A folder that moved is new in its new place.
        if locked({ !waiting.isEmpty && !isCancelled }) { walk(threads) }
        return locked {
            guard !isCancelled else { return nil }
            tree.links = links.map { .init(inode: $0.key, folder: $0.value) }
            tree.finish()
            return tree
        }
    }

    /// A file with several names takes space once.
    private func count(_ inode: UInt64, _ allocated: UInt64, in folder: Int32) -> Bool {
        guard links.updateValue(links[inode] ?? folder, forKey: inode) == nil else { return false }
        tree.folders[Int(folder)].allocated += allocated
        tree.folders[Int(folder)].files += 1
        return true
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
            var found = found
            if let known {
                held += linked.map { (folder, $0.inode, $0.allocated) }
                var missing = known[folder] ?? [:]
                // Folders known from before stay as they are.
                found.removeAll { missing.removeValue(forKey: $0.name) != nil }
                removed.formUnion(missing.values)
            } else {
                for entry in linked where count(entry.inode, entry.allocated, in: folder) {
                    progressValue.allocated += entry.allocated
                    progressValue.files += 1
                }
            }
            tree.folders[Int(folder)].allocated += allocated
            tree.folders[Int(folder)].files += files
            if !isReadable { tree.folders[Int(folder)].unreadable += 1 }
            for (name, _) in found {
                if known == nil { waiting.append(Int32(tree.folders.count)) } else { fresh.append(Int32(tree.folders.count)) }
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
