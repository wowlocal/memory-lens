import LensSampling

/// One entry of a directory.
struct DiskEntry {
    var name: [UInt8]
    var isDirectory: Bool
    /// Bytes on the disk, which is what deleting frees. Sparse and cloud-only files take less
    /// than their length.
    var allocated: UInt64
    var modified: Int64
    var device: UInt64
    var inode: UInt64
    var links: UInt32
    /// Contents live in the cloud. Opening such a folder would download it.
    var isDataless = false
    /// Another volume starts here, or would be mounted by opening the folder. It may be a network
    /// disk that no longer answers.
    var isMountPoint = false
}

/// Lists a directory with sizes, using the fewest system calls each system allows. One reader
/// belongs to one thread, because it reuses its buffer.
final class DirectoryReader {
    #if canImport(Darwin)
    // `getattrlistbulk` returns hundreds of entries with their attributes in one call, without a
    // `stat` for each. The approach follows disktree and DiskPrism, both under the MIT license.
    private let capacity = 128 * 1024
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 128 * 1024, alignment: 8)
    deinit { buffer.deallocate() }

    /// False when the directory cannot be opened or read to the end.
    func read(_ path: UnsafePointer<CChar>, progress: () -> Void = {}, _ body: (DiskEntry) -> Void) -> Bool {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        // The device of a mount point is that of the folder it covers, so ask for the mount itself.
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        while true {
            let count = getattrlistbulk(descriptor, &list, buffer, capacity, UInt64(FSOPT_NOFOLLOW))
            if count == 0 { return true }
            guard count > 0 else {
                if errno == EINTR { continue }
                return false
            }
            if count > 100 { progress() }
            var entry = buffer
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                if let parsed = Self.parse(UnsafeRawBufferPointer(start: entry, count: length)) { body(parsed) }
                entry += length
            }
        }
    }

    /// Attributes come in the order of their bits, each only if its bit was returned, except the
    /// error, which directly follows the returned set.
    private static func parse(_ entry: UnsafeRawBufferPointer) -> DiskEntry? {
        var cursor = 4
        func take<T: BitwiseCopyable>(_ type: T.Type) -> T? {
            guard cursor + MemoryLayout<T>.size <= entry.count else { return nil }
            defer { cursor += MemoryLayout<T>.size }
            return entry.loadUnaligned(fromByteOffset: cursor, as: T.self)
        }
        guard let returned = take(attribute_set_t.self) else { return nil }
        func has(_ bit: some BinaryInteger) -> Bool { returned.commonattr & attrgroup_t(truncatingIfNeeded: bit) != 0 }
        if has(ATTR_CMN_ERROR), let error = take(UInt32.self), error != 0 { return nil }
        var result = DiskEntry(name: [], isDirectory: false, allocated: 0, modified: 0, device: 0, inode: 0, links: 1)
        if has(ATTR_CMN_NAME) {
            let start = cursor
            guard let reference = take(attrreference_t.self) else { return nil }
            let offset = start + Int(reference.attr_dataoffset), length = Int(reference.attr_length) - 1
            guard offset >= 0, length > 0, offset + length <= entry.count else { return nil }
            result.name = Array(entry[offset..<offset + length])
        }
        if has(ATTR_CMN_DEVID), let value = take(Int32.self) { result.device = UInt64(UInt32(bitPattern: value)) }
        if has(ATTR_CMN_OBJTYPE), let value = take(UInt32.self) { result.isDirectory = value == VDIR.rawValue }
        if has(ATTR_CMN_MODTIME), let value = take(timespec.self) { result.modified = Int64(value.tv_sec) }
        if has(ATTR_CMN_FLAGS), let value = take(UInt32.self) { result.isDataless = value & UInt32(SF_DATALESS) != 0 }
        if has(ATTR_CMN_FILEID), let value = take(UInt64.self) { result.inode = value }
        if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0, let value = take(UInt32.self) {
            result.isMountPoint = value & UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0, let value = take(UInt32.self) { result.links = value }
        if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0, let value = take(Int64.self) { result.allocated = UInt64(max(0, value)) }
        return result.name.isEmpty ? nil : result
    }
    #else
    func read(_ path: UnsafePointer<CChar>, progress: () -> Void = {}, _ body: (DiskEntry) -> Void) -> Bool {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            return false
        }
        defer { closedir(stream) }
        var count = 0
        while let entry = readdir(stream) {
            count += 1
            if count % 4096 == 0 { progress() }
            withUnsafePointer(to: &entry.pointee.d_name) { field in
                field.withMemoryRebound(to: CChar.self, capacity: 256) { name in
                    let length = strlen(name)
                    if length <= 2, name[0] == 46, length == 1 || name[1] == 46 { return }
                    var info = stat()
                    // Relative to the open directory: the kernel need not walk the path again.
                    guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                    body(DiskEntry(
                        name: UnsafeBufferPointer(start: name, count: length).map { UInt8(bitPattern: $0) },
                        isDirectory: info.st_mode & S_IFMT == S_IFDIR, allocated: UInt64(info.st_blocks) * 512,
                        modified: Int64(info.st_mtim.tv_sec), device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
                        links: UInt32(truncatingIfNeeded: info.st_nlink)))
                }
            }
        }
        return true
    }
    #endif
}
