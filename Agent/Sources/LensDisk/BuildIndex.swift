import LensSampling
import LensWire

/// A folder that a build left behind.
public struct BuildFolder: Equatable, Sendable {
    public var path: String
    /// The repository it was built from, or without one the folder around it.
    public var project: String
    public var allocated: UInt64
    /// Unix seconds.
    public var scannedAt: UInt64
}

/// Finds the repository around a folder. Answers are kept: the same folders come up all the time.
final class Projects {
    let home = getenv("HOME").map { String(cString: $0) } ?? ""
    /// Looking into these would make macOS ask the person at that Mac.
    private let closed = ProtectedFolders.list()
    private var known: [String: String?] = [:]

    static func parent(_ path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: 47), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/") }

    /// A home folder kept in git says nothing about the projects in it.
    func repository(around path: String) -> String? {
        guard path.hasPrefix("/"), path != "/", path != home else { return nil }
        if let answer = known[path] { return answer }
        let answer = !closed.contains { Self.isInside(path, $0) } && SmallFile.exists(path + "/.git") ? path : repository(around: Self.parent(path))
        known[path] = .some(answer)
        return answer
    }

    /// Xcode writes into every folder of its DerivedData what it was built from.
    func workspace(of folder: String) -> String? {
        guard let bytes = SmallFile.read(folder + "/info.plist", limit: 16_384), let path = Self.value("WorkspacePath", in: bytes), path.hasPrefix("/") else { return nil }
        return repository(around: path) ?? Self.parent(path)
    }

    static func value(_ key: String, in plist: [UInt8]) -> String? {
        func after(_ text: String, from start: Int) -> Int? {
            let word = Array(text.utf8)
            guard plist.count >= word.count else { return nil }
            return (start...max(start, plist.count - word.count)).first { plist[$0...].starts(with: word) }.map { $0 + word.count }
        }
        guard let end = after("<key>\(key)</key>", from: 0), let start = after("<string>", from: end), let stop = plist[start...].firstIndex(of: 60) else { return nil }
        var text = String(decoding: plist[start..<stop], as: UTF8.self)
        for (code, sign) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")] where text.utf8.contains(38) {
            text = Self.replace(code, sign, in: text)
        }
        return text
    }

    private static func replace(_ code: String, _ sign: String, in text: String) -> String {
        var result = "", rest = text[...]
        while !rest.isEmpty {
            if rest.hasPrefix(code) {
                result += sign
                rest = rest.dropFirst(code.count)
            } else {
                result.append(rest.removeFirst())
            }
        }
        return result
    }
}

extension DiskTree {
    private static let smallestBuild: UInt64 = 1 << 20

    /// Everything builds left behind, with the project each belongs to. Folders that Xcode shares
    /// between projects belong to none and are left out.
    func buildFolders(_ projects: Projects) -> [BuildFolder] {
        guard knowsBuilds else { return [] }
        var result: [BuildFolder] = []
        func add(_ index: Int, _ path: String, _ project: String) {
            result.append(BuildFolder(path: path, project: project, allocated: folders[index].allocated, scannedAt: time(of: index)))
        }
        for index in all(.rebuildable, in: 0) where folders[index].allocated >= Self.smallestBuild {
            let path = Self.path(parts(index)), parent = Projects.parent(path)
            if let project = projects.repository(around: parent) {
                add(index, path, project)
            } else if name(index).elementsEqual("DerivedData".utf8) {
                for child in children(of: index) where folders[child].allocated >= Self.smallestBuild {
                    let path = Self.path(parts(child))
                    if let project = projects.workspace(of: path) { add(child, path, project) }
                }
            } else {
                add(index, path, parent)
            }
        }
        return result
    }
}

/// What builds left behind on this machine, as of the last scans, and who works on it. Scans
/// nothing. Confined to one thread.
public final class BuildIndex {
    private let cache: DiskCache?
    private let projects = Projects()
    private var version: DiskCache.Version?
    private var folders: [BuildFolder] = []

    public convenience init() { self.init(cache: DiskCache()) }

    init(cache: DiskCache?) { self.cache = cache }

    /// Reuse the repository lookup for a listening server, even before a disk scan.
    public func projectName(at folder: String) -> String? {
        let path = projects.repository(around: folder) ?? folder
        guard path.hasPrefix("/"), !Projects.isInside(projects.home, path),
              let name = path.split(separator: "/").last, !name.hasPrefix(".") else { return nil }
        return String(name).singleLine(limit: 180)
    }

    private func all() -> [BuildFolder] {
        let new = cache?.version
        if new != version {
            version = new
            folders = cache?.builds() ?? []
        }
        return folders
    }

    /// Builds of the projects around some folders in which somebody works, and of all inside the
    /// folders somebody named as theirs, the largest first.
    public func builds(around places: Set<String>, inside scopes: [String] = []) -> [BuildFolder] {
        let all = all()
        guard !all.isEmpty else { return [] }
        let roots = roots(places.union(scopes))
        return all.filter { build in
            (roots.contains(build.project) || places.contains { Projects.isInside($0, build.path) } || scopes.contains { Projects.isInside(build.path, $0) || Projects.isInside($0, build.path) }) && SmallFile.exists(build.path)
        }.sorted { ($1.allocated, $0.path) < ($0.allocated, $1.path) }
    }

    /// Whether somebody who works in some folders works on what is at a path: on the project it
    /// belongs to, or on something inside it.
    public func isWork(in places: Set<String>, inside scopes: [String] = [], on path: String) -> Bool {
        if scopes.contains(where: { Projects.isInside(path, $0) || Projects.isInside($0, path) }) { return true }
        if places.contains(where: { Projects.isInside($0, path) && $0 != "/" && !Projects.isInside(projects.home, $0) }) { return true }
        return project(of: path).map { roots(places.union(scopes)).contains($0) } ?? false
    }

    private func project(of path: String) -> String? {
        if let build = all().first(where: { Projects.isInside(path, $0.path) }) { return build.project }
        if let repository = projects.repository(around: path) { return repository }
        var folder = path
        while folder != "/" {
            let parent = Projects.parent(folder)
            if parent.hasSuffix("/DerivedData") { return projects.workspace(of: folder) }
            folder = parent
        }
        return Projects.isInside(projects.home, path) ? nil : path
    }

    /// Repositories, and for folders outside of any the folders above them too, short of the home folder.
    private func roots(_ places: Set<String>) -> Set<String> {
        var roots: Set<String> = []
        for place in places {
            if let repository = projects.repository(around: place) {
                roots.insert(repository)
                continue
            }
            var folder = place
            while folder != "/", !Projects.isInside(projects.home, folder) {
                roots.insert(folder)
                folder = Projects.parent(folder)
            }
        }
        return roots
    }
}

extension DiskCache {
    struct Version: Equatable { var seconds: Int, nanoseconds: Int }

    /// Changes whenever a scan is saved.
    var version: Version? {
        var info = stat()
        guard stat(directory, &info) == 0 else { return nil }
        #if canImport(Darwin)
        return Version(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        #else
        return Version(seconds: Int(info.st_mtim.tv_sec), nanoseconds: Int(info.st_mtim.tv_nsec))
        #endif
    }

    /// Next to each scan lies a short list of the builds in it: reading that is a matter of
    /// microseconds, and reading the scan is not.
    func saveBuilds(of tree: DiskTree) {
        var writer = WireWriter()
        writer.byte(1)
        writer.string(tree.root)
        writer.varint(tree.scannedAt)
        let builds = tree.buildFolders(Projects())
        writer.varint(builds.count)
        for build in builds {
            writer.string(build.path)
            writer.string(build.project)
            writer.varint(build.allocated)
            writer.varint(build.scannedAt)
        }
        store(writer.bytes, in: file(tree.root, kind: "builds"))
    }

    /// The builds of all scans. Where scans overlap, the newest is right.
    func builds() -> [BuildFolder] {
        guard let handle = opendir(directory) else { return [] }
        defer { closedir(handle) }
        var lists: [(root: String, scannedAt: UInt64, builds: [BuildFolder])] = []
        while let entry = readdir(handle) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
            guard name.hasPrefix("builds-"), !name.utf8.contains(46), let bytes = SmallFile.read(directory + "/" + name, limit: 8 << 20) else { continue }
            var reader = WireReader(bytes)
            if let list = try? Self.decodeBuilds(&reader) { lists.append(list) }
        }
        lists.sort { $0.scannedAt > $1.scannedAt }
        return lists.enumerated().flatMap { place, list in
            list.builds.filter { build in !lists[..<place].contains { Projects.isInside(build.path, $0.root) } }
        }
    }

    private static func decodeBuilds(_ reader: inout WireReader) throws -> (String, UInt64, [BuildFolder])? {
        guard try reader.byte() == 1 else { return nil }
        let root = try reader.string(limit: 1 << 16), scannedAt = try reader.varint()
        var builds: [BuildFolder] = []
        for _ in 0..<(try reader.count(minimumSize: 4)) {
            builds.append(BuildFolder(path: try reader.string(limit: 1 << 16), project: try reader.string(limit: 1 << 16), allocated: try reader.varint(), scannedAt: try reader.varint()))
        }
        return (root, scannedAt, builds)
    }
}
