import LensSampling
import LensWire

extension DiskTree.Folder {
    /// Seen while the folder was read.
    static let isRepository: UInt8 = 1, hasIgnoreFile: UInt8 = 2, hasCacheTag: UInt8 = 4
    /// Folders too small to be kept held a repository.
    static let hadRepository: UInt8 = 8
    /// Concluded from the others.
    static let isRebuildable: UInt8 = 16, isUntracked: UInt8 = 32

    static func mark(for name: [UInt8]) -> UInt8 {
        // Called for every file of the disk, so the length decides first.
        switch name.count {
        case 4: name == gitName ? isRepository : 0
        case 10: name == ignoreName ? hasIgnoreFile : 0
        case 12: name == tagName ? hasCacheTag : 0
        default: 0
        }
    }

    private static let gitName = Array(".git".utf8), ignoreName = Array(".gitignore".utf8), tagName = Array("CACHEDIR.TAG".utf8)

    var origin: DiskReply.Origin? {
        get { marks & Self.isRebuildable != 0 ? .rebuildable : marks & Self.isUntracked != 0 ? .untracked : nil }
        set { marks = marks & ~(Self.isRebuildable | Self.isUntracked) | (newValue == .rebuildable ? Self.isRebuildable : newValue == .untracked ? Self.isUntracked : 0) }
    }
}

/// Finds what builds left behind. A folder can be made again when its tool says so with a
/// `CACHEDIR.TAG` (https://bford.info/cachedir/), as cargo does, or when it has the usual name
/// next to the file it is built from and git ignores it. Other ignored folders may hold the only
/// copy of something, so they are told apart.
extension DiskTree {
    /// Folders by name, with the files next to them that they are made from. Without files the
    /// name alone is enough.
    private static let made: [[UInt8]: [String]] = {
        let gradle = ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"]
        let python = ["pyproject.toml", "requirements.txt", "setup.py", "Pipfile"]
        let list: [String: [String]] = [
            "target": ["Cargo.toml", "pom.xml", "build.sbt"], "node_modules": ["package.json"], ".build": ["Package.swift"],
            "build": gradle + ["CMakeLists.txt", "pubspec.yaml", "setup.py", "pyproject.toml"], ".gradle": gradle, ".cxx": gradle,
            "Pods": ["Podfile"], ".venv": python, "venv": python, "_build": ["mix.exs", "dune-project"], "deps": ["mix.exs"],
            "zig-out": ["build.zig"], "elm-stuff": ["elm.json"], ".stack-work": ["stack.yaml"], "dist-newstyle": ["cabal.project"],
            "DerivedData": [], "__pycache__": [], ".next": [], ".nuxt": [], ".turbo": [], ".parcel-cache": [], ".svelte-kit": [], ".tox": [],
            ".mypy_cache": [], ".pytest_cache": [], ".ruff_cache": [], ".dart_tool": [], ".zig-cache": [], "zig-cache": [],
        ]
        return Dictionary(uniqueKeysWithValues: list.map { (Array($0.key.utf8), $0.value) })
    }()

    private static func isMade(_ name: ArraySlice<UInt8>, in parent: String) -> Bool {
        guard let files = made[Array(name)] else { return false }
        return files.isEmpty || files.contains { SmallFile.exists(parent + "/" + $0) }
    }

    private static let signature = Array("Signature: 8a477f597d28d172789f06886806bc55".utf8)

    func parts(_ index: Int) -> [ArraySlice<UInt8>] {
        var parts: [ArraySlice<UInt8>] = [], current = index
        while current > 0 {
            parts.append(name(current))
            current = Int(folders[current].parent)
        }
        return Array(root.utf8).split(separator: 47) + parts.reversed()
    }

    static func path(_ parts: [ArraySlice<UInt8>]) -> String { "/" + parts.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/") }

    /// Runs after every scan and update, over the folders that were kept.
    mutating func findBuilds() {
        #if canImport(Darwin)
        // Never download files that live only in the cloud.
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, policy) }
        #endif
        var holdsRepository = [Bool](repeating: false, count: folders.count)
        for index in folders.indices.reversed() {
            folders[index].origin = nil
            if folders[index].marks & Folder.hadRepository != 0 { holdsRepository[index] = true }
            if index > 0, holdsRepository[index] || folders[index].marks & Folder.isRepository != 0 { holdsRepository[Int(folders[index].parent)] = true }
        }
        /// The repository around the contents of each folder, by its place in `repositories`; -1 for
        /// none, -2 where nothing is looked for.
        var repositories: [Repository] = [], around = [Int32](repeating: -1, count: folders.count)
        if let outer = Repository(around: root) {
            repositories.append(outer)
            around[0] = 0
        }
        for index in folders.indices {
            let marks = folders[index].marks, outer = index == 0 ? around[0] : around[Int(folders[index].parent)]
            around[index] = outer
            guard outer != -2 else { continue }
            let name = name(index), isRepository = marks & Folder.isRepository != 0
            if index > 0 {
                if name.elementsEqual(".git".utf8) {
                    around[index] = -2
                    continue
                }
                // Outside of repositories only a few folders are worth a look at the disk.
                guard outer >= 0 || marks != 0 || Self.made[Array(name)] != nil else { continue }
                let parts = parts(index), path = Self.path(parts)
                var repository = outer >= 0 ? repositories[Int(outer)] : nil
                let isIgnored = !isRepository && repository?.enter(parts, path: path, hasRules: marks & Folder.hasIgnoreFile != 0) == true
                if marks & Folder.hasCacheTag != 0, SmallFile.read(path + "/CACHEDIR.TAG", limit: 64)?.starts(with: Self.signature) == true {
                    folders[index].origin = .rebuildable
                } else if !isRepository, isIgnored || outer < 0, Self.isMade(name, in: Self.path(parts.dropLast())) {
                    folders[index].origin = .rebuildable
                } else if isIgnored, !holdsRepository[index] {
                    folders[index].origin = .untracked
                }
                if folders[index].origin != nil {
                    around[index] = -2
                    continue
                }
                if !isRepository, let repository, isIgnored || marks & Folder.hasIgnoreFile != 0 {
                    around[index] = Int32(repositories.count)
                    repositories.append(repository)
                }
            }
            if isRepository, index > 0 || outer < 0 {
                around[index] = Int32(repositories.count)
                repositories.append(Repository(at: Self.path(parts(index))))
            }
        }
    }

    /// Of the folder itself or of the one around it that was recognized.
    func origin(of index: Int) -> DiskReply.Origin? {
        var current = index
        while current >= 0 {
            if let origin = folders[current].origin { return origin }
            current = Int(folders[current].parent)
        }
        return nil
    }

    /// All folders of an origin inside another one, the largest first.
    func all(_ origin: DiskReply.Origin, in top: Int) -> [Int] {
        var isInside = [Bool](repeating: false, count: folders.count), result: [Int] = []
        isInside[top] = true
        for index in folders.indices where index > top && isInside[Int(folders[index].parent)] {
            isInside[index] = true
            if folders[index].origin == origin { result.append(index) }
        }
        return result.sorted { folders[$0].allocated > folders[$1].allocated }
    }
}
