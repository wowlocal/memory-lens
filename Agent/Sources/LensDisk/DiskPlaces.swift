import LensSampling
import LensWire

/// Folders that often grow large without anybody noticing: build caches, simulators, images.
enum DiskPlaces {
    typealias Kind = DiskReply.Place.Kind

    static let limit = 12
    private static let smallest: UInt64 = 64 << 20

    /// The likeliest to be large come first. `~` is the home folder.
    private static let known: [(Kind, String)] = {
        #if canImport(Darwin)
        [(.xcodeBuilds, "~/Library/Developer/Xcode/DerivedData"), (.simulators, "~/Library/Developer/CoreSimulator"),
         (.docker, "~/Library/Containers/com.docker.docker"), (.orbstack, "~/Library/Group Containers/HUAQ24HBR6.dev.orbstack"),
         (.appCaches, "~/Library/Caches"), (.gradle, "~/.gradle"), (.androidSDK, "~/Library/Android/sdk"), (.toolCaches, "~/.cache"),
         (.androidEmulators, "~/.android"), (.simulatorImages, "/Library/Developer/CoreSimulator"),
         (.deviceSupport, "~/Library/Developer/Xcode/iOS DeviceSupport"), (.ollama, "~/.ollama"), (.lmStudio, "~/.lmstudio"),
         (.phoneBackups, "~/Library/Application Support/MobileSync"), (.homebrew, "/opt/homebrew"), (.homebrew, "/usr/local/Cellar"),
         (.npm, "~/.npm"), (.pnpm, "~/Library/pnpm"), (.cargo, "~/.cargo"), (.rust, "~/.rustup"), (.go, "~/go/pkg"), (.maven, "~/.m2"),
         (.bun, "~/.bun"), (.xcodeArchives, "~/Library/Developer/Xcode/Archives"), (.huggingFace, "~/.cache/huggingface"),
         (.downloads, "~/Downloads"), (.trash, "~/.Trash"), (.applications, "/Applications")]
        #else
        [(.docker, "/var/lib/docker"), (.docker, "~/.local/share/docker"), (.toolCaches, "~/.cache"), (.gradle, "~/.gradle"),
         (.androidSDK, "~/Android/Sdk"), (.androidEmulators, "~/.android"), (.ollama, "~/.ollama"), (.ollama, "/usr/share/ollama"),
         (.lmStudio, "~/.lmstudio"), (.npm, "~/.npm"), (.pnpm, "~/.local/share/pnpm"), (.cargo, "~/.cargo"), (.rust, "~/.rustup"),
         (.go, "~/go/pkg"), (.maven, "~/.m2"), (.bun, "~/.bun"), (.homebrew, "/home/linuxbrew/.linuxbrew"),
         (.huggingFace, "~/.cache/huggingface"), (.serviceCaches, "/var/cache"), (.logs, "/var/log"), (.downloads, "~/Downloads"),
         (.trash, "~/.local/share/Trash")]
        #endif
    }()

    /// Those that exist, with their sizes when a saved scan knows them. Scans nothing.
    static func list(home: String, cache: DiskCache?) -> [DiskReply.Place] {
        // Opening a private folder would make macOS ask the person at that Mac.
        var closed = ProtectedFolders.list()
        if !closed.isEmpty { closed.formUnion(["\(home)/.Trash", "\(home)/Library/Application Support/MobileSync"]) }
        let found = known.map { ($0.0, $0.1.hasPrefix("~") ? home + $0.1.dropFirst() : $0.1) }.filter { _, path in
            !closed.contains { path == $0 || path.hasPrefix($0 + "/") } && isFolder(path)
        }
        var scans = [cache?.load(covering: home)].compactMap { $0 }
        if scans.first?.root != "/", let whole = cache?.load(covering: "/") { scans.append(whole) }
        func place(_ kind: Kind, _ path: String) -> DiskReply.Place {
            var result = DiskReply.Place(kind: kind, path: path, allocated: nil)
            for scan in scans {
                if let index = scan.index(of: path), scan.time(of: index) > result.scannedAt {
                    result = .init(kind: kind, path: path, allocated: scan.folders[index].allocated, scannedAt: scan.time(of: index))
                }
            }
            if kind != .home, kind != .wholeDisk, let own = cache?.rootSummary(path), own.scannedAt >= result.scannedAt {
                return .init(kind: kind, path: path, allocated: own.allocated, scannedAt: own.scannedAt)
            }
            return result
        }
        return [all(.rebuildable, home, scans), all(.untracked, home, scans)].compactMap { $0 } + arrange(found.map(place)) + [place(.home, home), place(.wholeDisk, "/")].filter { $0.allocated != nil }
    }

    /// The sum of many folders. While it is unknown, builds are offered to be counted.
    private static func all(_ origin: DiskReply.Origin, _ home: String, _ scans: [DiskTree]) -> DiskReply.Place? {
        let kind: Kind = origin == .rebuildable ? .projectBuilds : .untracked
        for scan in scans where scan.knowsBuilds {
            guard let index = scan.index(of: home) else { continue }
            let sum = scan.all(origin, in: index).reduce(0) { $0 + scan.folders[$1].allocated }
            return sum < smallest ? nil : .init(kind: kind, path: origin.prefix + home, allocated: sum, scannedAt: scan.time(of: index))
        }
        return origin == .rebuildable ? .init(kind: kind, path: origin.prefix + home, allocated: nil) : nil
    }

    /// The largest first, then those of unknown size. What is known to be small is not worth a look.
    static func arrange(_ places: [DiskReply.Place]) -> [DiskReply.Place] {
        let large = places.filter { $0.allocated.map { $0 >= smallest } ?? false }.sorted { $0.allocated ?? 0 > $1.allocated ?? 0 }
        return Array((large + places.filter { $0.allocated == nil }).prefix(limit))
    }

    private static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}
