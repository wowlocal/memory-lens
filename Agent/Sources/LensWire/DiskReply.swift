/// The answer to a disk request. A long scan first sends some progress.
public enum DiskReply: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var name: String
        public var isFolder: Bool
        /// Bytes on the disk.
        public var allocated: UInt64
        public var files: UInt64
        /// The largest things inside, for the few folders big enough to show them.
        public var inside: [Item]

        public init(name: String, isFolder: Bool, allocated: UInt64, files: UInt64, inside: [Item] = []) {
            self.name = name
            self.isFolder = isFolder
            self.allocated = allocated
            self.files = files
            self.inside = inside
        }

        func write(to writer: inout WireWriter) {
            writer.string(name)
            writer.byte(isFolder ? 1 : 0)
            writer.varint(allocated >> 12)
            guard isFolder else { return }
            writer.varint(files)
            writer.varint(inside.count)
            inside.forEach { $0.write(to: &writer) }
        }

        init(from reader: inout WireReader, depth: Int = 0) throws {
            name = try reader.string(limit: 16_384)
            isFolder = try reader.byte() != 0
            let pages = try reader.varint()
            guard pages < 1 << 48, depth < 3 else { throw WireError.malformed }
            allocated = pages << 12
            files = isFolder ? try reader.varint() : 0
            inside = []
            if isFolder { for _ in 0..<(try reader.count(minimumSize: 3)) { inside.append(try Item(from: &reader, depth: depth + 1)) } }
        }
    }

    public struct Folder: Equatable, Sendable {
        public var path: String
        /// Unix seconds.
        public var scannedAt: UInt64
        public var allocated: UInt64
        public var files: UInt64
        /// Folders of the scan the agent may not read.
        public var unreadable: UInt64
        /// The scan passed over private folders, because the agent lacks Full Disk Access.
        public var isPartial: Bool
        /// Largest first.
        public var items: [Item]
        /// Left out by the limit.
        public var omitted: UInt64
        public var omittedBytes: UInt64

        public init(path: String, scannedAt: UInt64, allocated: UInt64, files: UInt64, unreadable: UInt64, isPartial: Bool,
                    items: [Item], omitted: UInt64, omittedBytes: UInt64) {
            self.path = path
            self.scannedAt = scannedAt
            self.allocated = allocated
            self.files = files
            self.unreadable = unreadable
            self.isPartial = isPartial
            self.items = items
            self.omitted = omitted
            self.omittedBytes = omittedBytes
        }
    }

    public struct Volume: Equatable, Sendable {
        public var path: String
        public var name: String
        public var total: UInt64
        public var free: UInt64

        public init(path: String, name: String, total: UInt64, free: UInt64) {
            self.path = path
            self.name = name
            self.total = total
            self.free = free
        }
    }

    case scanning(files: UInt64, allocated: UInt64)
    case folder(Folder)
    /// The home folder of the agent's user is where a look usually starts.
    case volumes([Volume], home: String)
    case failed

    public func write(to writer: inout WireWriter) {
        switch self {
        case let .scanning(files, allocated):
            writer.byte(0)
            writer.varint(files)
            writer.varint(allocated)
        case let .folder(folder):
            writer.byte(1)
            writer.string(folder.path)
            for value in [folder.scannedAt, folder.allocated, folder.files, folder.unreadable, folder.omitted, folder.omittedBytes] {
                writer.varint(value)
            }
            writer.byte(folder.isPartial ? 1 : 0)
            writer.varint(folder.items.count)
            folder.items.forEach { $0.write(to: &writer) }
        case let .volumes(volumes, home):
            writer.byte(2)
            writer.string(home)
            writer.varint(volumes.count)
            for volume in volumes {
                writer.string(volume.path)
                writer.string(volume.name)
                writer.varint(volume.total >> 12)
                writer.varint(volume.free >> 12)
            }
        case .failed: writer.byte(3)
        }
    }

    public init(from reader: inout WireReader) throws {
        func pages(_ reader: inout WireReader) throws -> UInt64 {
            let value = try reader.varint()
            guard value < 1 << 48 else { throw WireError.malformed }
            return value << 12
        }
        switch try reader.byte() {
        case 0: self = .scanning(files: try reader.varint(), allocated: try reader.varint())
        case 1:
            let path = try reader.string(limit: 16_384)
            let values = try (0..<6).map { _ in try reader.varint() }
            let isPartial = try reader.byte() != 0
            var items: [Item] = []
            for _ in 0..<(try reader.count(minimumSize: 3)) {
                items.append(try Item(from: &reader))
            }
            self = .folder(Folder(path: path, scannedAt: values[0], allocated: values[1], files: values[2], unreadable: values[3],
                                  isPartial: isPartial, items: items, omitted: values[4], omittedBytes: values[5]))
        case 2:
            let home = try reader.string(limit: 16_384)
            var volumes: [Volume] = []
            for _ in 0..<(try reader.count(minimumSize: 4)) {
                volumes.append(Volume(path: try reader.string(limit: 16_384), name: try reader.string(limit: 1024).singleLine(),
                                      total: try pages(&reader), free: try pages(&reader)))
            }
            self = .volumes(volumes, home: home)
        default: self = .failed
        }
    }
}
