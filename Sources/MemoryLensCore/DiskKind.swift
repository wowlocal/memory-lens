import LensWire

/// What sort of data a file or folder holds, judged by its name and place. It only picks a color.
package enum DiskKind: Int, CaseIterable, Sendable {
    case code, archives, documents, caches, media, system, apps, other

    package var title: String {
        ["Код и инструменты", "Образы и архивы", "Документы", "Сборки и кэши", "Медиа", "Система", "Приложения", "Прочее"][rawValue]
    }

    /// An agent that knows what builds left behind is right about it, whatever the name says.
    package static func of(_ item: DiskReply.Item, at path: String) -> DiskKind {
        switch item.origin {
        case .rebuildable: .caches
        // Recordings inside of a project are no code. Only the last name can tell what it is.
        case .untracked: of("/x/" + (path.split(separator: "/").last ?? ""), isFolder: item.isFolder)
        case nil: of(path, isFolder: item.isFolder)
        }
    }

    /// `path` is absolute. The nearest telling part of it decides: a cache inside an app is a
    /// cache, and a photo inside a project is a photo.
    package static func of(_ path: String, isFolder: Bool) -> DiskKind {
        let parts = path.lowercased().split(separator: "/")
        guard let name = parts.last else { return .system }
        if !isFolder, let dot = name.lastIndex(of: "."), let kind = extensions[String(name[name.index(after: dot)...])] { return kind }
        for (index, part) in parts.enumerated().reversed() {
            if let kind = names[String(part)] { return kind }
            if part.hasSuffix(".app") { return .apps }
            if part.hasSuffix(".photoslibrary") || part.hasSuffix(".musiclibrary") { return .media }
            if part.hasSuffix(".framework") || part.hasSuffix(".xcodeproj") || part.hasSuffix(".git") { return .code }
            if part.contains("cache") { return .caches }
            if index == 0, let kind = roots[String(part)] { return kind }
        }
        return .other
    }

    /// Kinds of a folder's items by row, from the names and, for a folder whose name says nothing,
    /// from the largest part inside it.
    package static func all(in folder: DiskReply.Folder) -> [DiskKind] {
        return folder.items.map { item in
            let path = folder.path(of: item), kind = of(item, at: path)
            guard kind == .other || kind == .system, !item.inside.isEmpty else { return kind }
            var sums: [DiskKind: UInt64] = [:]
            for part in item.inside { sums[of(part, at: "\(path)/\(part.name)"), default: 0] += part.allocated }
            guard let main = sums.max(by: { $0.value < $1.value }), main.value * 2 > item.allocated else { return kind }
            return main.key == .other ? kind : main.key
        }
    }

    private static let extensions: [String: DiskKind] = {
        let lists: [DiskKind: String] = [
            .code: "swift c h m mm cpp hpp rs go py js ts jsx tsx java kt rb php cs sh json yml yaml toml xml html css o a so dylib rlib node wasm jar class pyc map pack idx",
            .archives: "zip gz tgz xz zst bz2 7z rar tar dmg iso img pkg deb rpm ipa apk xip qcow2 vmdk vdi raw sparseimage sparsebundle vmpal utm",
            .documents: "pdf doc docx pages xls xlsx numbers ppt pptx key txt md rtf epub csv sqlite db",
            .media: "jpg jpeg png heic gif webp tif tiff bmp svg psd raf cr2 cr3 nef arw dng mp4 mov mkv avi webm m4v mp3 m4a flac wav aac aiff ogg",
            .caches: "log tmp cache crash ips",
        ]
        return Dictionary(uniqueKeysWithValues: lists.flatMap { kind, list in list.split(separator: " ").map { (String($0), kind) } })
    }()

    private static let names: [String: DiskKind] = {
        let lists: [DiskKind: String] = [
            .code: "developer projects src source repos code workspace .git .rustup xcode toolchains platforms coresimulator go cellar homebrew android sdk site-packages vendor pyenv .pyenv nvm .nvm",
            .archives: "docker orbstack containers.raw .orbstack .docker virtualmachines libvirt images backups mobilesync overlay2 containerd",
            .documents: "documents desktop mail messages notes books",
            .caches: "builds: node_modules .cargo .gradle .m2 .npm .pnpm-store .swiftpm .build build target deriveddata venv .venv pods __pycache__ caches .cache cache tmp temp logs log .trash trash journal diagnosticreports",
            .media: "pictures photos movies music videos podcasts tv recordings",
            .apps: "applications snap flatpak steamapps",
        ]
        return Dictionary(lists.flatMap { kind, list in list.split(separator: " ").map { (String($0), kind) } }, uniquingKeysWith: { first, _ in first })
    }()

    /// Tell something only at the top of a disk.
    private static let roots: [String: DiskKind] = Dictionary(uniqueKeysWithValues:
        "system usr bin sbin lib lib64 private etc var boot opt library cores efi".split(separator: " ").map { (String($0), .system) })
}
