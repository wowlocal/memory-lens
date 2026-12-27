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

    /// The upper two levels during a first scan, to show sizes while they grow. Every folder
    /// knows its place here, so adding to it takes one step however deep the folder is.
    private struct Place { var folder: Int32, parent: Int32, allocated: UInt64 = 0, files: UInt32 = 0 }
    private var places: [Place] = []
    private var placeOf: [Int32] = []

    /// What each worker reads and since which second of the walk. Opening a folder can take for ever: a disk of the
    /// network is gone, or macOS waits for somebody to allow the access.
    private var reading: [Int: (folder: Int32, since: Int)] = [:]
    /// Counted instead of read from a clock, which may go on while the machine sleeps.
    private var second = 0
    private var lastWorker = 0
    private var over = pthread_cond_t()
    /// In seconds. Longer than a sleeping disk needs to wake up.
    var patience = 15
    /// Lets a test hold up a folder.
    var willRead: (([CChar]) -> Void)?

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
        pthread_cond_init(&over, nil)
    }

    deinit {
        pthread_mutex_destroy(&mutex)
        pthread_cond_destroy(&wake)
        pthread_cond_destroy(&over)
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
            pthread_cond_broadcast(&over)
        }
    }

    /// Half of the processors, four at most: more threads mostly wait for the disk and for each
    /// other, and the machine has other work to do.
    public static var defaultThreads: Int { max(1, min(4, Int(sysconf(Int32(_SC_NPROCESSORS_ONLN))) / 2)) }

    /// Blocks until the walk ends. Nil when it was cancelled.
    public func run(threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        locked { (places, placeOf) = ([Place(folder: 0, parent: -1)], [0]) }
        walk(threads)
        return locked {
            (places, placeOf) = ([], [])
            guard !isCancelled else { return nil }
            tree.links = links.map { .init(inode: $0.key, folder: $0.value) }
            tree.finish()
            return tree
        }
    }

    private func walk(_ threads: Int) {
        for _ in 0..<threads { startWorker() }
        locked {
            while working > 0 || !waiting.isEmpty, !isCancelled {
                var time = timespec()
                clock_gettime(CLOCK_REALTIME, &time)
                time.tv_sec += 1
                if pthread_cond_timedwait(&over, &mutex, &time) == ETIMEDOUT { second += 1 }
                giveUpOnStuckFolders()
            }
        }
    }

    private func startWorker() {
        let id = locked {
            lastWorker += 1
            return lastWorker
        }
        if Threads.start({ self.work(id) }) == nil { work(id) }
    }

    /// The thread stays behind until its call returns; another one takes over.
    private func giveUpOnStuckFolders() {
        for (worker, job) in reading where second - job.since > patience {
            reading[worker] = nil
            tree.folders[Int(job.folder)].unreadable += 1
            working -= 1
            lastWorker += 1
            let id = lastWorker
            Threads.start { self.work(id) }
            pthread_cond_broadcast(&wake)
        }
    }

    /// The largest folders of the first level with what is counted so far, and the largest things
    /// inside them. Empty outside of a first scan.
    func soFar(limit: Int = 40) -> [DiskReply.Item] {
        locked {
            guard places.count > 1 else { return [] }
            var inside: [Int32: [Int]] = [:], sums = places
            for index in places.indices.dropFirst().reversed() where places[index].parent > 0 {
                let parent = places[index].parent
                sums[Int(parent)].allocated += places[index].allocated
                sums[Int(parent)].files = sums[Int(parent)].files &+ places[index].files
                if places[index].allocated > 0 { inside[parent, default: []].append(index) }
            }
            func item(_ index: Int) -> DiskReply.Item {
                .init(name: String(decoding: tree.name(Int(places[index].folder)), as: UTF8.self), isFolder: true,
                      allocated: sums[index].allocated, files: UInt64(sums[index].files))
            }
            let top = places.indices.dropFirst().filter { places[$0].parent == 0 && sums[$0].allocated > 0 }
                .sorted { sums[$0].allocated > sums[$1].allocated }.prefix(limit)
            return top.enumerated().map { rank, index in
                var result = item(index)
                if rank < 12, sums[index].allocated * 40 >= progressValue.allocated {
                    result.inside = (inside[Int32(index)] ?? []).sorted { sums[$0].allocated > sums[$1].allocated }.prefix(8).map(item)
                }
                return result
            }
        }
    }

    // MARK: Update

    /// Errors of updates must not add up for ever.
    static let longestWithoutFullScan: UInt64 = 7 * 86_400
    /// The journal hears of a file when it is closed. Disk images and databases stay open and
    /// grow, so folders with this much in their own files are always read again.
    static let alwaysRead: UInt64 = 1 << 30

    /// Brings an earlier scan of the same folder up to date: reads only the folders that changed
    /// since. Nil when that is impossible and `run` has to read everything.
    ///
    /// With `path`, only inside that folder. The rest keeps its sizes and its age.
    public func update(_ old: DiskTree, only path: String? = nil, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        #if canImport(Darwin)
        guard old.root == root, let before = old.origin, let now = tree.origin, before.journal == now.journal, before.hadAccess == now.hadAccess,
              tree.scannedAt < before.fullScanAt + Self.longestWithoutFullScan,
              let changes = DiskChanges.since(.init(event: before.event, journal: before.journal), in: path ?? root) else { return nil }
        guard let path, path != root else { return update(old, changed: changes.folders, whole: changes.whole, threads: threads) }
        guard let index = old.index(of: path), changes.whole.allSatisfy({ $0.hasPrefix(path + "/") }) else { return nil }
        return update(old, changed: changes.folders.filter { $0 == path || $0.hasPrefix(path + "/") }, whole: changes.whole, part: index, threads: threads)
        #else
        return nil
        #endif
    }

    /// Scans one folder again and leaves the rest as it was. Works on every system.
    func recount(_ path: String, in old: DiskTree, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        guard old.root == root, path != root, let index = old.index(of: path) else { return nil }
        return update(old, changed: [], whole: [path], part: index, threads: threads)
    }

    func update(_ old: DiskTree, changed: Set<String>, whole: Set<String>, part: Int? = nil, threads: Int = DiskScanner.defaultThreads) -> DiskTree? {
        let whole = old.nearest(whole)
        guard !whole.contains(0) else { return nil }
        var dirty = old.nearest(changed).union(whole)
        locked {
            var origin = tree.origin
            origin?.fullScanAt = old.origin?.fullScanAt ?? 0
            let scannedAt = tree.scannedAt
            tree = old
            // The rest of a tree is still as old as before, so the journal will be asked from the same moment.
            if let part {
                tree.recounted = old.recounted.filter { $0.folder != Int32(part) }.suffix(63) + [.init(folder: Int32(part), scannedAt: scannedAt)]
            } else {
                (tree.scannedAt, tree.origin, tree.recounted) = (scannedAt, origin, [])
            }
            var isInside = [Bool](repeating: part == nil, count: tree.folders.count)
            if let part { isInside[part] = true }
            tree.undoSums()
            var known: [Int32: [[UInt8]: Int32]] = [:]
            for index in tree.folders.indices {
                let parent = tree.folders[index].parent
                if parent >= 0, isInside[Int(parent)] { isInside[index] = true }
                if isInside[index], tree.folders[index].allocated >= Self.alwaysRead { dirty.insert(index) }
                guard index > 0 else { continue }
                if whole.contains(Int(parent)) || removed.contains(parent) {
                    removed.insert(Int32(index))
                } else if dirty.contains(Int(parent)) {
                    known[parent, default: [:]][Array(tree.name(index))] = Int32(index)
                }
            }
            dirty = dirty.filter { !removed.contains(Int32($0)) }
            for index in dirty { (tree.folders[index].allocated, tree.folders[index].files, tree.folders[index].unreadable, tree.folders[index].marks) = (0, 0, 0, 0) }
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
        // A thread left from the first walk may already have taken the only one.
        if locked({ (!waiting.isEmpty || working > 0) && !isCancelled }) { walk(threads) }
        return locked {
            guard !isCancelled else { return nil }
            #if canImport(Darwin)
            findOrphans(old, read: dirty)
            #endif
            tree.links = links.map { .init(inode: $0.key, folder: $0.value) }
            tree.finish()
            return tree
        }
    }

    #if canImport(Darwin)
    /// A file with several names was counted in one folder. If that name is gone and the folder with
    /// another one was not read this time, nobody has counted the file: the system knows where it is.
    private func findOrphans(_ old: DiskTree, read: Set<Int>) {
        var info = stat()
        let data = "/System/Volumes/Data"
        guard lstat(root == "/" ? data : root, &info) == 0 else { return }
        let device = info.st_dev
        var inside: [Int32: [ArraySlice<UInt8>: Int32]]?
        for link in old.links where links[link.inode] == nil {
            guard let file = VolumeFile(device: device, inode: link.inode) else { continue }
            let path = root == "/" && file.path.hasPrefix(data + "/") ? String(file.path.dropFirst(data.count)) : file.path
            guard Projects.isInside(path, root) else { continue }
            if inside == nil {
                inside = [:]
                for index in tree.folders.indices.dropFirst() where !removed.contains(Int32(index)) {
                    inside?[tree.folders[index].parent, default: [:]][Array(tree.name(index))[...]] = Int32(index)
                }
            }
            var folder: Int32 = 0
            for part in Array(path.utf8).dropFirst(root == "/" ? 0 : root.utf8.count).split(separator: 47).dropLast() {
                guard let next = inside?[folder]?[part] else { break }
                folder = next
            }
            // A folder that was read has counted it already, if only as a file with one name.
            guard Int(folder) < old.folders.count, !read.contains(Int(folder)) else { continue }
            _ = count(link.inode, file.allocated, in: folder)
        }
    }
    #endif

    /// A file with several names takes space once.
    private func count(_ inode: UInt64, _ allocated: UInt64, in folder: Int32) -> Bool {
        guard links.updateValue(links[inode] ?? folder, forKey: inode) == nil else { return false }
        add(allocated, files: 1, to: folder)
        return true
    }

    private func add(_ allocated: UInt64, files: UInt32, to folder: Int32) {
        tree.folders[Int(folder)].allocated += allocated
        tree.folders[Int(folder)].files += files
        guard !places.isEmpty else { return }
        let place = Int(placeOf[Int(folder)])
        places[place].allocated += allocated
        places[place].files = places[place].files &+ files
    }

    // MARK: Worker

    private func work(_ id: Int) {
        lowerPriority()
        let reader = DirectoryReader()
        var path: [CChar] = []
        var found: [(name: [UInt8], entry: DiskEntry)] = [], linked: [DiskEntry] = []
        while let folder = next(&path, for: id) {
            var allocated: UInt64 = 0, files: UInt32 = 0, marks: UInt8 = 0
            found.removeAll(keepingCapacity: true)
            linked.removeAll(keepingCapacity: true)
            willRead?(path)
            // A folder with a million files takes its time, but answers.
            let isReadable = reader.read(path, progress: { self.locked { if self.reading[id] != nil { self.reading[id]?.since = self.second } } }) { entry in
                marks |= DiskTree.Folder.mark(for: entry.name)
                if entry.isDirectory {
                    allocated += entry.allocated
                    if !entry.isDataless, !entry.isMountPoint, devices.contains(entry.device & 0xFFFF_FFFF) { found.append((entry.name, entry)) }
                } else if entry.links > 1 {
                    linked.append(entry)
                } else {
                    allocated += entry.allocated
                    files += 1
                }
            }
            if !skipped.isEmpty, !found.isEmpty { skipPrivate(&found, in: path) }
            guard finish(folder, for: id, isReadable: isReadable, allocated: allocated, files: files, marks: marks, found: found, linked: linked) else { return }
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
    private func next(_ path: inout [CChar], for id: Int) -> Int32? {
        locked {
            while waiting.isEmpty, working > 0, !isCancelled { pthread_cond_wait(&wake, &mutex) }
            guard !isCancelled, let folder = waiting.popLast() else {
                pthread_cond_broadcast(&wake)
                return nil
            }
            working += 1
            reading[id] = (folder, second)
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

    /// False when the folder was given up meanwhile, and this worker with it.
    private func finish(_ folder: Int32, for id: Int, isReadable: Bool, allocated: UInt64, files: UInt32, marks: UInt8,
                        found: [(name: [UInt8], entry: DiskEntry)], linked: [DiskEntry]) -> Bool {
        locked {
            guard reading.removeValue(forKey: id) != nil else { return false }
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
            add(allocated, files: files, to: folder)
            tree.folders[Int(folder)].marks = marks
            if !isReadable { tree.folders[Int(folder)].unreadable += 1 }
            for (name, _) in found {
                if known == nil { waiting.append(Int32(tree.folders.count)) } else { fresh.append(Int32(tree.folders.count)) }
                tree.folders.append(.init(parent: folder, nameStart: UInt32(tree.names.count), nameLength: UInt16(name.count),
                                          allocated: 0, files: 0))
                tree.names.append(contentsOf: name)
                guard !places.isEmpty else { continue }
                let place = placeOf[Int(folder)], isUpper = places[Int(place)].folder == folder && places[Int(place)].parent <= 0
                placeOf.append(isUpper ? Int32(places.count) : place)
                if isUpper { places.append(Place(folder: Int32(tree.folders.count - 1), parent: place)) }
            }
            progressValue.folders += 1
            progressValue.files += Int(files)
            progressValue.allocated += allocated
            working -= 1
            if found.count > 1 || (working == 0 && waiting.isEmpty) { pthread_cond_broadcast(&wake) } else if found.count == 1 { pthread_cond_signal(&wake) }
            if working == 0, waiting.isEmpty { pthread_cond_signal(&over) }
            return true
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
