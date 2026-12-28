import LensSampling
import LensWire
#if os(macOS)
import struct Foundation.URL
#endif

/// Mounted disks worth looking into.
public enum DiskVolumes {
    public static func list() -> [DiskReply.Volume] {
        #if canImport(Darwin)
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&table, MNT_NOWAIT)
        guard count > 0, let table else { return [] }
        // NOWAIT enumerates mounts without contacting network drives. Its
        // space counters can be stale, so query each local volume directly.
        let paths: [String] = (0..<Int(count)).compactMap { index in
            var info = table[index]
            // Network disks are slow to scan and belong to the machine that serves them.
            guard info.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            let path = withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard path == "/" || (path.hasPrefix("/Volumes/") && info.f_flags & UInt32(MNT_DONTBROWSE) == 0) else { return nil }
            return path
        }
        return paths.compactMap { path in
            volume(path: path, name: path == "/" ? "" : String(path.dropFirst(9)))
        }
        #else
        guard let bytes = readWhole("/proc/self/mounts") else { return [] }
        var seen = Set<Substring>(), volumes: [DiskReply.Volume] = []
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count > 2, fields[0].hasPrefix("/dev/") || fields[2] == "zfs" || fields[2] == "overlay" && fields[1] == "/",
                  !fields[0].hasPrefix("/dev/loop"), fields[2] != "squashfs" else { continue }
            let path = unescape(fields[1])
            // One device can be mounted in several places; the first is the main one. On Btrfs
            // the home folders are often a part of their own, which a scan of `/` does not enter.
            guard seen.insert(fields[0]).inserted || (fields[2] == "btrfs" && path == "/home") else { continue }
            if let disk = volume(path: path, name: path == "/" ? "" : path) { volumes.append(disk) }
        }
        return volumes
        #endif
    }

    /// Reads only the startup volume. The Foundation query can block for
    /// tens of milliseconds. Call on a worker, never on a UI or socket loop.
    public static func root() -> DiskReply.Volume? { volume(path: "/", name: "") }

    private static func volume(path: String, name: String) -> DiskReply.Volume? {
        var info = statvfs()
        guard statvfs(path, &info) == 0, info.f_frsize > 0, info.f_blocks > 0 else { return nil }
        let unit = UInt64(info.f_frsize)
        let total = UInt64(info.f_blocks) * unit, free = min(UInt64(info.f_bavail), UInt64(info.f_blocks)) * unit
        var disk = DiskReply.Volume(path: path, name: name, total: total, free: free)
        #if os(macOS)
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, available >= 0, UInt64(available) <= total {
            disk.availableForImportantUsage = UInt64(available)
        }
        #endif
        return disk
    }

    #if !canImport(Darwin)
    private static func readWhole(_ path: String) -> [UInt8]? {
        guard let file = fopen(path, "r") else { return nil }
        defer { fclose(file) }
        var bytes: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 16_384)
        while case let count = fread(&chunk, 1, chunk.count, file), count > 0 { bytes += chunk[..<count] }
        return bytes
    }

    /// Spaces and a few others are written as octal codes, such as `\040`.
    private static func unescape(_ text: Substring) -> String {
        let bytes = Array(text.utf8)
        var result: [UInt8] = [], index = 0
        while index < bytes.count {
            if bytes[index] == 92, index + 3 < bytes.count, let code = UInt8(String(decoding: bytes[index + 1...index + 3], as: UTF8.self), radix: 8) {
                result.append(code)
                index += 4
            } else {
                result.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
    #endif
}

#if os(macOS)
/// Per host, shared by every live subscriber. The slow estimate is the
/// difference between available and free, so ordinary writes still show
/// up at the rate of the cheap statvfs counter. No timer runs in idle.
public struct DiskSpaceCache: Sendable {
    private var reading: (time: UInt64, total: UInt64, free: UInt64, extra: UInt64)?
    private var lastAttempt: UInt64?
    private static let largeChange: UInt64 = 256 << 20

    public init() {}

    public mutating func beginIfDue(at now: UInt64, sample: SystemSample, refresh: Bool) -> Bool {
        guard let total = sample.diskTotal, total > 0, let free = sample.diskFree else { return false }
        if let lastAttempt {
            let changed = reading.map {
                total != $0.total || max($0.free, free) - min($0.free, free) >= Self.largeChange
            } ?? false
            // A burst of subscriptions, including a manual pull, gets one lookup.
            guard now >= lastAttempt + (refresh || changed ? 3_000 : 60_000) else { return false }
        }
        lastAttempt = now
        return true
    }

    public mutating func update(_ volume: DiskReply.Volume, at now: UInt64) {
        guard volume.path == "/", volume.free <= volume.total,
              let available = volume.availableForImportantUsage, available <= volume.total else { return }
        reading = (now, volume.total, volume.free, available - min(available, volume.free))
        lastAttempt = now
    }

    public func reclaimable(for sample: SystemSample, at now: UInt64) -> UInt64? {
        guard let reading, reading.total == sample.diskTotal, let free = sample.diskFree,
              free <= reading.total, now <= reading.time + 120_000 else { return nil }
        // A sudden rise can be reclaimed blocks becoming physically free.
        // Don't add them twice while awaiting a new estimate.
        let increase = free - min(free, reading.free)
        if increase >= Self.largeChange { return reading.extra - min(increase, reading.extra) }
        return min(reading.extra, reading.total - free)
    }
}
#endif

/// macOS asks the person at the Mac before a program may read certain folders. A scan started
/// from another device must not make such questions pop up there, so without Full Disk Access
/// these folders are passed over and the result says so.
public enum ProtectedFolders {
    public static var isLimited: Bool { !list().isEmpty }

    static func list() -> Set<String> {
        #if canImport(Darwin)
        guard let home = getenv("HOME").map({ String(cString: $0) }) else { return [] }
        // Files that only Full Disk Access opens. Without it macOS refuses them and asks nobody.
        // The database of the user is gone since macOS 27.2.1, so it cannot be the only one.
        let database = "/Library/Application Support/com.apple.TCC/TCC.db"
        if isOpen([database, home + database, home + "/Library/Safari"]) { return [] }
        return Set(["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Library/Containers", "Library/Group Containers",
                    "Library/Mobile Documents", "Library/CloudStorage", "Library/Calendars", "Library/Reminders",
                    "Library/Application Support/AddressBook", "Library/Caches/com.apple.Music", "Library/Caches/com.apple.TV"].map { "\(home)/\($0)" })
        #else
        return []
        #endif
    }

    /// The first one that exists tells. A missing file says nothing about the access.
    static func isOpen(_ probes: [String]) -> Bool {
        for path in probes {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                close(descriptor)
                return true
            }
            if errno != ENOENT { return false }
        }
        return false
    }
}

#if canImport(Darwin)
/// A file looked up by its number.
struct VolumeFile {
    /// One of its names.
    let path: String
    let allocated: UInt64

    init?(device: dev_t, inode: UInt64) {
        let place = "/.vol/\(device)/\(inode)"
        var info = stat()
        guard lstat(place, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { return nil }
        allocated = UInt64(max(0, info.st_blocks)) * 512
        var query = attrlist()
        query.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        query.commonattr = attrgroup_t(ATTR_CMN_FULLPATH)
        // The length of everything, then where the path lies, counted from there, and its length.
        var bytes = [UInt8](repeating: 0, count: 12 + 4096)
        guard getattrlist(place, &query, &bytes, bytes.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        let (offset, length) = bytes.withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: 4, as: Int32.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
        let start = 4 + Int(offset), end = start + Int(length)
        guard start >= 12, length > 1, end <= bytes.count else { return nil }
        path = String(decoding: bytes[start..<end].prefix { $0 != 0 }, as: UTF8.self)
    }
}
#endif
