/// The folders of a scan. Files are only added up: their names are read from the disk when
/// somebody opens the folder. That keeps millions of files out of memory.
public struct DiskTree: Sendable {
    struct Folder: Sendable {
        var parent: Int32
        var nameStart: UInt32
        var nameLength: UInt16
        /// What the folder is, in bits. See `ProjectBuilds.swift`.
        var marks: UInt8 = 0
        /// Everything inside, however deep.
        var allocated: UInt64
        var files: UInt32
        /// Folders inside that could not be read, usually for lack of permission.
        var unreadable: UInt32 = 0
    }

    /// A file with several names, and the folder it was counted in.
    struct Link: Sendable, Equatable {
        var inode: UInt64
        var folder: Int32
    }

    struct Recount: Sendable, Equatable {
        var folder: Int32
        var scannedAt: UInt64
    }

    /// What it takes to bring the scan up to date later without reading everything again.
    struct Origin: Sendable, Equatable {
        /// Where the journal of the volume stood when the scan began.
        var event: UInt64
        var journal: String
        /// Unix seconds of the last scan that read every folder.
        var fullScanAt: UInt64
        /// Private folders were open to the scan.
        var hadAccess: Bool
    }

    public internal(set) var root: String
    /// Unix seconds.
    public internal(set) var scannedAt: UInt64
    /// Private folders were passed over.
    public internal(set) var isPartial = false
    /// False for scans of agents before 2.4, which did not look for builds.
    var knowsBuilds = true
    /// Parents come before their children.
    var folders: [Folder]
    var names: [UInt8]
    var links: [Link] = []
    var origin: Origin?
    /// Folders that were scanned again on their own after `scannedAt`.
    var recounted: [Recount] = []

    /// Subtrees smaller than this are not kept. Reading one again takes a moment.
    static let smallest: UInt64 = 1 << 20

    public var allocated: UInt64 { folders.first?.allocated ?? 0 }
    public var files: Int { Int(folders.first?.files ?? 0) }
    public var unreadable: Int { Int(folders.first?.unreadable ?? 0) }
    public var folderCount: Int { folders.count }

    func name(_ index: Int) -> ArraySlice<UInt8> {
        let folder = folders[index]
        return names[Int(folder.nameStart)..<Int(folder.nameStart) + Int(folder.nameLength)]
    }

    /// Adds every folder's contents to its parents, then drops what is too small to look at.
    mutating func finish() {
        for index in folders.indices.reversed() where folders[index].parent >= 0 {
            let parent = Int(folders[index].parent)
            folders[parent].allocated += folders[index].allocated
            folders[parent].files = folders[parent].files &+ folders[index].files
            folders[parent].unreadable = folders[parent].unreadable &+ folders[index].unreadable
            if folders[index].allocated < Self.smallest, folders[index].marks & (Folder.isRepository | Folder.hadRepository) != 0 {
                folders[parent].marks |= Folder.hadRepository
            }
        }
        var place = [Int32](repeating: -1, count: folders.count), kept: [Folder] = [], text: [UInt8] = []
        for index in folders.indices where index == 0 || folders[index].allocated >= Self.smallest {
            // A parent is at least as large, so it was kept.
            var folder = folders[index]
            let name = name(index)
            folder.parent = index == 0 ? -1 : place[Int(folder.parent)]
            folder.nameStart = UInt32(text.count)
            text.append(contentsOf: name)
            place[index] = Int32(kept.count)
            kept.append(folder)
        }
        // Links counted in a folder that was not kept belong to the nearest one that was.
        for index in links.indices {
            var folder = Int(links[index].folder)
            while place[folder] < 0 { folder = Int(folders[folder].parent) }
            links[index].folder = place[folder]
        }
        recounted = recounted.compactMap { place[Int($0.folder)] < 0 ? nil : .init(folder: place[Int($0.folder)], scannedAt: $0.scannedAt) }
        folders = kept
        names = text
        findBuilds()
    }

    /// Turns the sums back into what each folder holds itself, with the small folders that were
    /// not kept. `finish` adds it all up again.
    mutating func undoSums() {
        for index in folders.indices where folders[index].parent >= 0 {
            // Parents come first, so this one still has its whole sum.
            let parent = Int(folders[index].parent), child = folders[index]
            folders[parent].allocated -= min(folders[parent].allocated, child.allocated)
            folders[parent].files = folders[parent].files &- child.files
            folders[parent].unreadable = folders[parent].unreadable &- child.unreadable
        }
    }

    /// The folders at many paths, or the nearest ones above them that were kept. Paths outside
    /// the scan are left out.
    func nearest(_ paths: Set<String>) -> Set<Int> {
        guard !paths.isEmpty else { return [] }
        final class Node { var inside: [ArraySlice<UInt8>: Node] = [:]; var isAsked = false }
        // One pass over the tree finds them all: it is as long as the search for a single one.
        let top = Node(), base = root == "/" ? 0 : root.utf8.count
        for path in paths {
            let bytes = Array(path.utf8)
            guard base == 0 || path == root || path.hasPrefix(root + "/") else { continue }
            var node = top
            for part in bytes.dropFirst(base).split(separator: 47) {
                let next = node.inside[part] ?? Node()
                node.inside[part] = next
                node = next
            }
            node.isAsked = true
        }
        var nodes: [Int32: Node] = [0: top], result = Set<Int>(), matched = [Int32: Int]()
        for index in folders.indices.dropFirst() {
            guard let parent = nodes[folders[index].parent], !parent.inside.isEmpty, let node = parent.inside[name(index)] else { continue }
            nodes[Int32(index)] = node
            matched[folders[index].parent, default: 0] += 1
        }
        // Something asked for below a folder, but not kept, means reading that folder.
        for (index, node) in nodes where node.isAsked || node.inside.count > matched[index] ?? 0 { result.insert(Int(index)) }
        return result
    }

    /// The folder at an absolute path, or nil when it is outside the scan or too small.
    func index(of path: String) -> Int? {
        let base = root == "/" ? [] : root.utf8.split(separator: 47).map(Array.init)
        let parts = path.utf8.split(separator: 47).map(Array.init)
        guard parts.starts(with: base) else { return nil }
        var current = 0
        for part in parts.dropFirst(base.count) {
            guard let next = children(of: current).first(where: { name($0).elementsEqual(part) }) else { return nil }
            current = next
        }
        return current
    }

    /// Unix seconds when the folder was last scanned.
    func time(of index: Int) -> UInt64 {
        var current = Int32(index), latest = scannedAt
        while current >= 0 {
            for entry in recounted where entry.folder == current { latest = max(latest, entry.scannedAt) }
            current = folders[Int(current)].parent
        }
        return latest
    }

    func children(of index: Int) -> [Int] { folders.indices.filter { folders[$0].parent == Int32(index) } }
}
