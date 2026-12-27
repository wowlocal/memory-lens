/// The folders of a scan. Files are only added up: their names are read from the disk when
/// somebody opens the folder. That keeps millions of files out of memory.
public struct DiskTree: Sendable {
    struct Folder: Sendable {
        var parent: Int32
        var nameStart: UInt32
        var nameLength: UInt16
        /// Everything inside, however deep.
        var allocated: UInt64
        var files: UInt32
    }

    public internal(set) var root: String
    /// Unix seconds.
    public internal(set) var scannedAt: UInt64
    /// Folders that could not be read, usually for lack of permission.
    public internal(set) var unreadable: Int
    /// Private folders were passed over.
    public internal(set) var isPartial = false
    /// Parents come before their children.
    var folders: [Folder]
    var names: [UInt8]

    /// Subtrees smaller than this are not kept. Reading one again takes a moment.
    static let smallest: UInt64 = 1 << 20

    public var allocated: UInt64 { folders.first?.allocated ?? 0 }
    public var files: Int { Int(folders.first?.files ?? 0) }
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
        folders = kept
        names = text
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

    func children(of index: Int) -> [Int] { folders.indices.filter { folders[$0].parent == Int32(index) } }
}
