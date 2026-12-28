/// The answer to a disk request. A long scan first sends some progress.
public enum DiskReply: Equatable, Sendable {
    /// Where the contents of a folder or file come from, when that is known.
    public enum Origin: UInt8, Sendable {
        /// Made by a build tool, which can make it again.
        case rebuildable = 1
        /// Ignored by git. Often made by a build as well, but maybe the only copy.
        case untracked

        /// Before the path of a folder, asks for everything of this origin inside it, however
        /// deep. The items of the answer are named by their paths from that folder.
        public var prefix: String { self == .rebuildable ? "builds:" : "untracked:" }

        /// Takes such a request apart. Nil for the path of a folder.
        public static func list(_ path: String) -> (origin: Origin, folder: String)? {
            for origin in [rebuildable, untracked] where path.hasPrefix(origin.prefix + "/") { return (origin, String(path.dropFirst(origin.prefix.count))) }
            return nil
        }
    }

    public struct Item: Equatable, Sendable {
        public var name: String
        public var isFolder: Bool
        /// Bytes on the disk.
        public var allocated: UInt64
        public var files: UInt64
        public var origin: Origin?
        /// The largest things inside, for the few folders big enough to show them.
        public var inside: [Item]

        public init(name: String, isFolder: Bool, allocated: UInt64, files: UInt64, origin: Origin? = nil, inside: [Item] = []) {
            self.origin = origin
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

    /// Items one after the other, each followed by what is inside it.
    private static func origins(_ items: [Item]) -> [UInt8] { items.flatMap { [$0.origin?.rawValue ?? 0] + origins($0.inside) } }

    private static func setOrigins(_ items: inout [Item], from bytes: inout ArraySlice<UInt8>) {
        for index in items.indices {
            items[index].origin = bytes.popFirst().flatMap(Origin.init)
            setOrigins(&items[index].inside, from: &bytes)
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
        /// A separate OS estimate for important writes, including reclaimable space.
        public var availableForImportantUsage: UInt64?

        public init(path: String, name: String, total: UInt64, free: UInt64, availableForImportantUsage: UInt64? = nil) {
            self.path = path
            self.name = name
            self.total = total
            self.free = free
            self.availableForImportantUsage = availableForImportantUsage
        }
    }

    /// A folder that often grows large, such as a build cache, and is there on this machine.
    public struct Place: Equatable, Sendable {
        public enum Kind: UInt8, CaseIterable, Sendable {
            case xcodeBuilds = 1, simulators, simulatorImages, deviceSupport, xcodeArchives, appCaches, toolCaches, gradle, maven, docker, orbstack,
                 androidSDK, androidEmulators, npm, pnpm, bun, cargo, rust, go, homebrew, ollama, lmStudio, huggingFace, phoneBackups,
                 downloads, trash, applications, serviceCaches, logs,
                 // The main places too, when their size is known from an earlier scan.
                 home, wholeDisk,
                 // Not one folder but many: see `Origin.prefix`.
                 projectBuilds, untracked
        }

        public var kind: Kind
        public var path: String
        /// From the last scan. Nil when none covers the folder.
        public var allocated: UInt64?
        /// Unix seconds of that scan.
        public var scannedAt: UInt64

        public init(kind: Kind, path: String, allocated: UInt64?, scannedAt: UInt64 = 0) {
            self.scannedAt = scannedAt
            self.kind = kind
            self.path = path
            self.allocated = allocated
        }
    }

    /// With the folders of the first level as far as they are counted, the largest first. Agents
    /// before 2.3 send none.
    case scanning(files: UInt64, allocated: UInt64, soFar: [Item] = [])
    case folder(Folder)
    /// The home folder of the agent's user is where a look usually starts. `lacksAccess` is the
    /// path of the program that macOS keeps out of some folders, or empty.
    case volumes([Volume], home: String, places: [Place], lacksAccess: String = "")
    case failed

    public func write(to writer: inout WireWriter) {
        switch self {
        case let .scanning(files, allocated, soFar):
            writer.byte(0)
            writer.varint(files)
            writer.varint(allocated)
            guard !soFar.isEmpty else { return }
            writer.varint(soFar.count)
            soFar.forEach { $0.write(to: &writer) }
        case let .folder(folder):
            writer.byte(1)
            writer.string(folder.path)
            for value in [folder.scannedAt, folder.allocated, folder.files, folder.unreadable, folder.omitted, folder.omittedBytes] {
                writer.varint(value)
            }
            writer.byte(folder.isPartial ? 1 : 0)
            writer.varint(folder.items.count)
            folder.items.forEach { $0.write(to: &writer) }
            // Apps before 3.3 stop reading here.
            let origins = Self.origins(folder.items)
            if origins.contains(where: { $0 != 0 }) { writer.data(origins) }
        case let .volumes(volumes, home, places, lacksAccess):
            writer.byte(2)
            writer.string(home)
            writer.varint(volumes.count)
            for volume in volumes {
                writer.string(volume.path)
                writer.string(volume.name)
                writer.varint(volume.total >> 12)
                writer.varint(volume.free >> 12)
            }
            // Apps before 3.2 stop reading here.
            writer.varint(places.count)
            for place in places {
                writer.byte(place.kind.rawValue)
                writer.string(place.path.hasPrefix(home + "/") ? "~" + place.path.dropFirst(home.count) : place.path)
                writer.varint(place.allocated.map { ($0 >> 12) + 1 } ?? 0)
                if place.allocated != nil { writer.varint(place.scannedAt) }
            }
            // Older clients stop after the access string. Keep the original
            // per-volume records and all place offsets intact.
            let hasEstimates = volumes.contains { $0.availableForImportantUsage != nil }
            if hasEstimates || !lacksAccess.isEmpty { writer.string(lacksAccess) }
            if hasEstimates {
                for volume in volumes {
                    writer.varint(volume.availableForImportantUsage.map { ($0 >> 12) + 1 } ?? 0)
                }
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
        case 0:
            let files = try reader.varint(), allocated = try reader.varint()
            var soFar: [Item] = []
            if reader.remaining > 0 { for _ in 0..<(try reader.count(minimumSize: 3)) { soFar.append(try Item(from: &reader)) } }
            self = .scanning(files: files, allocated: allocated, soFar: soFar)
        case 1:
            let path = try reader.string(limit: 16_384)
            let values = try (0..<6).map { _ in try reader.varint() }
            let isPartial = try reader.byte() != 0
            var items: [Item] = []
            for _ in 0..<(try reader.count(minimumSize: 3)) {
                items.append(try Item(from: &reader))
            }
            if reader.remaining > 0 {
                var origins = try reader.data(limit: 1 << 20)[...]
                Self.setOrigins(&items, from: &origins)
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
            var places: [Place] = []
            if reader.remaining > 0 {  // agents before 2.3 send no places
                for _ in 0..<(try reader.count(minimumSize: 3)) {
                    let kind = Place.Kind(rawValue: try reader.byte()), path = try reader.string(limit: 16_384), size = try pages(&reader)
                    let scannedAt = size > 0 ? try reader.varint() : 0
                    // A newer agent may know places this app has no name for.
                    guard let kind else { continue }
                    places.append(Place(kind: kind, path: path.hasPrefix("~") ? home + path.dropFirst() : path, allocated: size == 0 ? nil : size - 4096, scannedAt: scannedAt))
                }
            }
            let access = reader.remaining > 0 ? try reader.string(limit: 16_384).singleLine() : ""
            if reader.remaining > 0 {
                for index in volumes.indices {
                    let size = try pages(&reader)
                    if size > 0 { volumes[index].availableForImportantUsage = size - 4096 }
                }
            }
            self = .volumes(volumes, home: home, places: places, lacksAccess: access)
        default: self = .failed
        }
    }
}
