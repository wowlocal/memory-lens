import LensSampling
import LensWire

/// One level of a scan: what a folder holds, the largest first.
public struct DiskReport: Sendable {
    public struct Item: Sendable {
        public var name: String
        public var isFolder: Bool
        public var allocated: UInt64
        /// Files inside, for a folder.
        public var files: Int
        /// Known for what builds left behind and what git ignores.
        public var origin: DiskReply.Origin?
        /// Filled when more than one level was asked for.
        public var items: [Item] = []
    }

    public var path: String
    public var scannedAt: UInt64
    public var allocated: UInt64
    public var files: Int
    public var unreadable: Int
    /// Private folders were passed over for lack of Full Disk Access.
    public var isPartial: Bool
    public var items: [Item]
    /// Items left out by the limit, and what they take together.
    public var omitted: Int
    public var omittedBytes: UInt64

    /// Folders come from the scan. Files are read from the disk now, for this folder alone.
    /// With `previews`, the folders that take the most also tell the largest things inside.
    public init?(_ tree: DiskTree, path: String, limit: Int, depth: Int = 1, previews: Bool = false) {
        guard let index = tree.index(of: path) else { return nil }
        self.path = path
        scannedAt = tree.time(of: index)
        unreadable = Int(tree.folders[index].unreadable)
        isPartial = tree.isPartial
        allocated = tree.folders[index].allocated
        files = Int(tree.folders[index].files)
        // Finding children by a pass over the tree is fast once, but not for every folder shown.
        var children: [Int32: [Int]] = [:]
        if depth > 1 { for (place, folder) in tree.folders.enumerated() { children[folder.parent, default: []].append(place) } }
        let level = Self.level(tree, index, path: path, limit: limit, depth: depth, children: depth > 1 ? children : nil)
        items = level.items
        omitted = level.omitted
        omittedBytes = 0
        if previews { preview(tree, in: path) }
        omittedBytes = allocated - min(allocated, items.reduce(0) { $0 + $1.allocated })
    }

    /// All folders of an origin below `path`, by their paths from there.
    public init?(_ tree: DiskTree, all origin: DiskReply.Origin, in path: String, limit: Int, previews: Bool = false) {
        guard tree.knowsBuilds, let index = tree.index(of: path) else { return nil }
        let builds = tree.all(origin, in: index), depth = tree.parts(index).count
        self.path = origin.prefix + path
        scannedAt = tree.time(of: index)
        isPartial = tree.isPartial
        unreadable = 0
        allocated = builds.reduce(0) { $0 + tree.folders[$1].allocated }
        files = builds.reduce(0) { $0 + Int(tree.folders[$1].files) }
        items = builds.prefix(limit).map { build in
            Item(name: String(DiskTree.path(Array(tree.parts(build).dropFirst(depth))).dropFirst()), isFolder: true, allocated: tree.folders[build].allocated,
                 files: Int(tree.folders[build].files), origin: origin)
        }
        omitted = builds.count - items.count
        omittedBytes = 0
        if previews { preview(tree, in: path) }
        omittedBytes = allocated - min(allocated, items.reduce(0) { $0 + $1.allocated })
    }

    private mutating func preview(_ tree: DiskTree, in path: String) {
        for place in items.indices.prefix(12) where items[place].isFolder && items[place].allocated * 40 >= allocated {
            let inside = (path == "/" ? "" : path) + "/" + items[place].name
            guard let child = tree.index(of: inside) else { continue }
            items[place].items = Self.level(tree, child, path: inside, limit: 16, depth: 1, children: nil).items
        }
    }

    private static func level(_ tree: DiskTree, _ index: Int, path: String, limit: Int, depth: Int,
                              children: [Int32: [Int]]?) -> (items: [Item], omitted: Int) {
        var items: [Item] = [], places: [String: Int] = [:]
        let origin = tree.origin(of: index)
        for child in children.map({ $0[Int32(index)] ?? [] }) ?? tree.children(of: index) {
            let name = String(decoding: tree.name(child), as: UTF8.self)
            places[name] = child
            items.append(Item(name: name, isFolder: true, allocated: tree.folders[child].allocated, files: Int(tree.folders[child].files), origin: origin ?? tree.folders[child].origin))
        }
        // Files are not part of the scan, so git's rules are read for the folder they are in.
        let repository = origin == nil && tree.knowsBuilds ? Repository(around: path) : nil, parts = tree.parts(index)
        path.withCString { path in
            _ = DirectoryReader().read(path) { entry in
                if !entry.isDirectory {
                    var item = Item(name: String(decoding: entry.name, as: UTF8.self), isFolder: false, allocated: entry.allocated, files: 0, origin: origin)
                    if let repository, entry.allocated >= DiskTree.smallest, repository.ignores(parts + [entry.name[...]], isFolder: false) { item.origin = .untracked }
                    items.append(item)
                }
            }
        }
        items.sort { $0.allocated != $1.allocated ? $0.allocated > $1.allocated : $0.name < $1.name }
        let omitted = max(0, items.count - limit)
        items = Array(items.prefix(limit))
        guard depth > 1 else { return (items, omitted) }
        for place in items.indices where items[place].isFolder {
            guard let child = places[items[place].name] else { continue }
            let inside = (path == "/" ? "" : path) + "/" + items[place].name
            items[place].items = level(tree, child, path: inside, limit: limit, depth: depth - 1, children: children).items
        }
        return (items, omitted)
    }
}
