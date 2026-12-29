import Foundation
import Testing
@testable import LensDisk
@testable import LensWire

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("disk-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return URL(fileURLWithPath: String(cString: realpath(url.path, nil)))
}

private func write(_ megabytes: Int, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((0..<megabytes << 20).map { UInt8(truncatingIfNeeded: $0 &* 7 ^ $0 >> 9) }).write(to: url)
}

@Test func scanAddsUpFoldersAndCountsLinkedFilesOnce() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(3, root.appendingPathComponent("a/deep/er/big"))
    try write(2, root.appendingPathComponent("Имя с пробелом/file"))
    try write(1, root.appendingPathComponent("top"))
    try write(0, root.appendingPathComponent("tiny/x/y/z"))
    // Two names of one file, side by side: either may be met first.
    try write(1, root.appendingPathComponent("linked/one"))
    try FileManager.default.linkItem(at: root.appendingPathComponent("linked/one"), to: root.appendingPathComponent("linked/two"))
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)

    for threads in [1, 4] {
        let tree = try #require(DiskScanner(root.path)?.run(threads: threads))
        #expect((7 << 20)..<(8 << 20) ~= Int(tree.allocated))
        #expect(tree.files == 6)  // five files and the symbolic link
        let report = try #require(DiskReport(tree, path: root.path, limit: 10, depth: 3))
        // Small folders are not kept, so `tiny` counts only in the total.
        #expect(report.items.map(\.name) == ["a", "Имя с пробелом", "linked", "top", "loop"] || report.items.map(\.name) == ["a", "Имя с пробелом", "top", "linked", "loop"])
        #expect(report.items[0].items.map(\.name).contains("deep"))
        let inside = try #require(DiskReport(tree, path: root.path + "/a/deep/er", limit: 10))
        #expect(inside.items.map(\.name) == ["big"] && !inside.items[0].isFolder)
        #expect(DiskReport(tree, path: "/nowhere", limit: 1) == nil)
        let short = try #require(DiskReport(tree, path: root.path, limit: 1))
        #expect(short.omitted == 4)
    }
}

#if canImport(Darwin)
/// `getattrlistbulk` gives a mount point the device of the folder below it, so the device alone
/// would lead a scan into network disks.
@Test func otherVolumesAreRecognized() {
    var mounted: [String: Bool] = [:]
    for folder in ["/", "/System/Volumes"] {
        _ = DirectoryReader().read(folder) { mounted[String(decoding: $0.name, as: UTF8.self)] = $0.isMountPoint }
    }
    #expect(mounted["Data"] == true && mounted["dev"] == true)
    // Joined to the data volume by firmlinks, and part of the same disk.
    #expect(mounted["Users"] == false && mounted["Applications"] == false)
}
#endif

@Test func scanMatchesDu() throws {
    let path = "/usr/lib"
    let tree = try #require(DiskScanner(path)?.run())
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/du")
    process.arguments = ["-skx", path]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let expected = try #require(Double(text.split(separator: "\t")[0])) * 1024
    #expect(abs(Double(tree.allocated) - expected) <= expected * 0.02 + 65_536)
}

@Test func cachedScansAnswerForFoldersInside() throws {
    let root = try makeFolder(), store = try makeFolder()
    defer { [root, store].forEach { try? FileManager.default.removeItem(at: $0) } }
    try write(2, root.appendingPathComponent("one/two/file"))
    let cache = DiskCache(directory: store.path)
    #expect(cache.load(covering: root.path) == nil)
    let tree = try #require(DiskScanner(root.path)?.run())
    cache.save(tree)
    let loaded = try #require(cache.load(covering: root.path + "/one/two"))
    #expect(loaded.root == root.path && loaded.allocated == tree.allocated && loaded.folderCount == tree.folderCount)
    // A damaged file is ignored.
    let files = try FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)
    let file = try #require(files.first { $0.lastPathComponent.hasPrefix("disk-") })
    try Data(Data(contentsOf: file).dropLast(3)).write(to: file)
    #expect(cache.load(covering: root.path) == nil)
}

@Test func jsonSurvivesStrangeNames() throws {
    let item = DiskReport.Item(name: "a\"\\\n\u{1B}[2J😀", isFolder: true, allocated: 5, files: 1)
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let tree = try #require(DiskScanner(root.path)?.run())
    var report = try #require(DiskReport(tree, path: root.path, limit: 5))
    report.items = [item]
    let parsed = try JSONSerialization.jsonObject(with: Data(DiskCommand.json(report).utf8))
    let object = try #require(parsed as? [String: Any])
    #expect(((object["items"] as? [[String: Any]])?.first?["name"] as? String) == item.name)
    #expect(!DiskCommand.text(report).contains("\u{1B}"))
}

@Test func workerRepliesSurviveAnyPieces() throws {
    let folder = DiskReply.Folder(path: "/a", scannedAt: 5, allocated: 1 << 40, files: 9, unreadable: 1, isPartial: true,
                                  items: [.init(name: "б", isFolder: true, allocated: 8192, files: 3, inside: [.init(name: "in", isFolder: false, allocated: 4096, files: 0)]), .init(name: "f", isFolder: false, allocated: 4096, files: 0)],
                                  omitted: 2, omittedBytes: 77)
    let replies: [DiskReply] = [.scanning(files: 1, allocated: 2), .scanning(files: 3, allocated: 8192, soFar: folder.items), .folder(folder),
                                .volumes([.init(path: "/", name: "", total: 1 << 40, free: 1 << 30)], home: "/Users/x", places: [
                                    .init(kind: .gradle, path: "/Users/x/.gradle", allocated: 8192), .init(kind: .npm, path: "/Users/x/.npm", allocated: 0),
                                    .init(kind: .homebrew, path: "/opt/homebrew", allocated: nil)]),
                                .volumes([], home: "/h", places: [], lacksAccess: "/bin/agent"), .failed]
    var bytes: [UInt8] = []
    for reply in replies {
        var writer = WireWriter()
        reply.write(to: &writer)
        bytes += [0, 0, UInt8(writer.bytes.count >> 8), UInt8(writer.bytes.count & 255)] + writer.bytes
    }
    var buffer: [UInt8] = [], received: [DiskReply] = []
    for byte in bytes {
        buffer.append(byte)
        received += try DiskWorker.replies(from: &buffer)
    }
    #expect(received == replies && buffer.isEmpty)
    #expect(DiskVolumes.list().contains { $0.path == "/" && $0.total > $0.free })
}

/// macOS holds a call until somebody allows it, and a lost network disk for ever.
@Test func aFolderThatNeverAnswersIsPassedOver() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(2, root.appendingPathComponent("good/file"))
    try write(3, root.appendingPathComponent("stuck/file"))
    let scanner = try #require(DiskScanner(root.path)), gate = DispatchSemaphore(value: 0)
    scanner.patience = 1
    scanner.willRead = { if String(cString: $0).hasSuffix("/stuck") { gate.wait() } }
    let tree = try #require(scanner.run(threads: 2))
    #expect(tree.unreadable == 1 && tree.allocated >= 2 << 20 && tree.allocated < 3 << 20)
    gate.signal()
}

@Test func sizesGrowDuringAScan() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(2, root.appendingPathComponent("a/b/c/d/file"))
    try write(1, root.appendingPathComponent("a/file"))
    let scanner = try #require(DiskScanner(root.path)), gate = DispatchSemaphore(value: 0), reached = DispatchSemaphore(value: 0)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b/c/d/last"), withIntermediateDirectories: true)
    scanner.willRead = { if String(cString: $0).hasSuffix("/last") { reached.signal(); gate.wait() } }
    let ended = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var tree: DiskTree?
    Thread.detachNewThread { tree = scanner.run(threads: 1); ended.signal() }
    reached.wait()
    let soFar = scanner.soFar()
    gate.signal()
    ended.wait()
    #expect(soFar.map(\.name) == ["a"] && soFar[0].files == 2 && soFar[0].allocated >= 3 << 20)
    #expect(soFar[0].inside.map(\.name) == ["b"] && soFar[0].inside[0].allocated < soFar[0].allocated)
    #expect(tree?.allocated ?? 0 >= soFar[0].allocated && scanner.soFar().isEmpty)
}

@Test func placesAreReadFromOldAndNewerAgents() throws {
    var writer = WireWriter()
    DiskReply.volumes([.init(path: "/", name: "", total: 1 << 40, free: 1 << 30)], home: "/h", places: [.init(kind: .npm, path: "/h/.npm", allocated: nil)])
        .write(to: &writer)
    var bytes = writer.bytes
    let place = 1 + 1 + 6 + 1  // kind, length, "~/.npm", size
    // An agent before 2.3 ends after the volumes.
    var old = WireReader(Array(bytes.dropLast(place + 1)))
    guard case let .volumes(volumes, _, places, _) = try DiskReply(from: &old) else { Issue.record("not volumes"); return }
    #expect(volumes.count == 1 && places.isEmpty)
    // A kind this version has never heard of.
    bytes[bytes.count - place] = 250
    var newer = WireReader(bytes)
    guard case let .volumes(_, _, unknown, _) = try DiskReply(from: &newer) else { Issue.record("not volumes"); return }
    #expect(unknown.isEmpty && newer.remaining == 0)
}

@Test func volumesReportSeparateFreeAndAvailableCapacityWithoutMovingOldFields() throws {
    let old = [DiskReply.Volume(path: "/", name: "", total: 4 << 40, free: 48 << 30),
               DiskReply.Volume(path: "/Volumes/USB", name: "USB", total: 256 << 30, free: 0)]
    var modern = old
    modern[0].availableForImportantUsage = 1400 << 30
    let places = [DiskReply.Place(kind: .home, path: "/h", allocated: 2100 << 30, scannedAt: 12)]
    for path in ["", "/Applications/Tyto Agent.app"] {
        var before = WireWriter(), after = WireWriter()
        let legacy = DiskReply.volumes(old, home: "/h", places: places, lacksAccess: path)
        let latest = DiskReply.volumes(modern, home: "/h", places: places, lacksAccess: path)
        legacy.write(to: &before)
        latest.write(to: &after)
        #expect(after.bytes.starts(with: before.bytes))
        var reader = WireReader(before.bytes)
        #expect(try DiskReply(from: &reader) == legacy)
        reader = WireReader(after.bytes)
        #expect(try DiskReply(from: &reader) == latest)
        #expect(reader.remaining == 0)
    }
}

@Test func capacityOfRootVolumeIsARealFileSystemReading() throws {
    let root = try #require(DiskVolumes.list().first { $0.path == "/" })
    #expect(root.total > 0 && root.free <= root.total)
    if let available = root.availableForImportantUsage {
        #expect(available <= root.total)
    }
}

#if os(macOS)
@Test func capacityLookupsAreSharedBoundedAndNeverDoubleCountReleasedBlocks() {
    let gb: UInt64 = 1 << 30
    var cache = DiskSpaceCache()
    var sample = SystemSample(uptimeMilliseconds: 0, total: gb, anonymous: 0, compressed: 0, wired: 0, files: 0,
                              free: gb, diskTotal: 3722 * gb, diskFree: 41 * gb)
    let first = cache.beginIfDue(at: 0, sample: sample, refresh: false)
    let second = cache.beginIfDue(at: 1, sample: sample, refresh: true)
    #expect(first && !second)
    cache.update(.init(path: "/", name: "", total: 3722 * gb, free: 41 * gb, availableForImportantUsage: 1448 * gb), at: 100)
    let quiet = cache.beginIfDue(at: 30_000, sample: sample, refresh: false)
    #expect(!quiet)
    sample.diskFree = 41 * gb - (32 << 20)
    #expect(cache.reclaimable(for: sample, at: 30_000) == 1407 * gb)
    sample.diskFree = (41 + 1024) * gb
    let changed = cache.beginIfDue(at: 31_000, sample: sample, refresh: false)
    #expect(changed)
    #expect(cache.reclaimable(for: sample, at: 31_000) == (1407 - 1024) * gb)
    #expect(cache.reclaimable(for: sample, at: 120_101) == nil)
    sample.diskTotal = 2 * gb
    #expect(cache.reclaimable(for: sample, at: 35_000) == nil)
}
#endif

@Test func placesExistAndTheLargestComeFirst() throws {
    let home = try makeFolder(), store = try makeFolder()
    defer { [home, store].forEach { try? FileManager.default.removeItem(at: $0) } }
    for name in [".gradle", ".npm", ".cargo"] { try write(1, home.appendingPathComponent("\(name)/file")) }
    let cache = DiskCache(directory: store.path)
    let before = DiskPlaces.list(home: home.path, cache: cache).filter { $0.path.hasPrefix(home.path) }
    #expect(before.map(\.kind) == [.gradle, .npm, .cargo] && before.allSatisfy { $0.allocated == nil })
    // After a scan the sizes are known, and these are too small to mention.
    cache.save(try #require(DiskScanner(home.path)?.run()))
    let after = DiskPlaces.list(home: home.path, cache: cache).filter { $0.path.hasPrefix(home.path) }
    #expect(after.map(\.kind) == [.home] && after[0].allocated ?? 0 > 0 && after[0].scannedAt > 0)
    let arranged = DiskPlaces.arrange([.init(kind: .npm, path: "/a", allocated: nil), .init(kind: .go, path: "/b", allocated: 1 << 30),
                                       .init(kind: .rust, path: "/c", allocated: 1 << 40), .init(kind: .bun, path: "/d", allocated: 1)])
    #expect(arranged.map(\.path) == ["/c", "/b", "/a"])
}

@Test func diskPlacesUseTheMostRecentCountOfTheRequestedDirectory() throws {
    let home = try makeFolder(), store = try makeFolder()
    defer { [home, store].forEach { try? FileManager.default.removeItem(at: $0) } }
    let nested = home.appendingPathComponent(".gradle")
    try write(2, nested.appendingPathComponent("sample"))
    let cache = DiskCache(directory: store.path)
    var child = try #require(DiskScanner(nested.path)?.run())
    child.scannedAt = 200
    child.folders[0].allocated = 96 << 20
    cache.save(child)
    func place() -> DiskReply.Place? {
        DiskPlaces.list(home: home.path, cache: cache).first { $0.kind == .gradle }
    }
    // A user opened just this directory before ever scanning the home folder.
    #expect(place()?.allocated == 96 << 20)
    var parent = try #require(DiskScanner(home.path)?.run())
    let index = try #require(parent.index(of: nested.path))
    parent.scannedAt = 100
    parent.folders[index].allocated = 80 << 20
    cache.save(parent)
    #expect(place()?.allocated == 96 << 20)
    // A partial recount updates the specific folder, not the age of the entire tree.
    parent.recounted = [.init(folder: Int32(index), scannedAt: 300)]
    parent.folders[index].allocated = 128 << 20
    cache.save(parent)
    #expect(cache.load(covering: nested.path)?.root == home.path)
    #expect(place()?.allocated == 128 << 20 && place()?.scannedAt == 300)
}

/// Everything an update must notice, compared with a scan from nothing.
private func change(_ root: URL) throws {
    let files = FileManager.default
    try write(3, root.appendingPathComponent("same/deep/new"))
    try files.removeItem(at: root.appendingPathComponent("gone"))
    try files.moveItem(at: root.appendingPathComponent("moved"), to: root.appendingPathComponent("same/arrived"))
    try write(5, root.appendingPathComponent("added/one/two/file"))
    try files.removeItem(at: root.appendingPathComponent("links/a"))
    try write(4, root.appendingPathComponent("small/x/y/file"))
}

private func makeTree() throws -> URL {
    let root = URL(fileURLWithPath: try #require(realpath(try makeFolder().path, nil).map { String(cString: $0) }))
    for (size, name) in [(2, "same/deep/file"), (2, "gone/inside/file"), (3, "moved/inside/file"), (2, "moved/inside/more"), (2, "links/a"), (6, "untouched/file"), (2, "links/other/b")] {
        try write(size, root.appendingPathComponent(name))
    }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("small/x/y"), withIntermediateDirectories: true)
    try FileManager.default.linkItem(at: root.appendingPathComponent("moved/inside/file"), to: root.appendingPathComponent("links/other/same"))
    return root
}

private func summary(_ tree: DiskTree, _ root: String) -> [String: [UInt64]] {
    var paths = [root], result: [String: [UInt64]] = [:]
    for index in tree.folders.indices {
        if index > 0 { paths.append(paths[Int(tree.folders[index].parent)] + "/" + String(decoding: tree.name(index), as: UTF8.self)) }
        // Which of its folders a file with two names counts for depends on the order.
        result[paths[index]] = [tree.folders[index].allocated, UInt64(tree.folders[index].files)]
    }
    return result
}

@Test func anUpdateEqualsAFullScan() throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = try #require(DiskScanner(root.path)?.run())
    try change(root)
    let changed = Set(["", "/same", "/same/deep", "/gone", "/gone/inside", "/moved", "/added", "/added/one/two", "/links", "/small/x/y"].map { root.path + $0 })
    let new = try #require(DiskScanner(root.path)?.update(old, changed: changed, whole: []))
    let full = try #require(DiskScanner(root.path)?.run())
    #expect(new.allocated == full.allocated && new.files == full.files)
    let (left, right) = (summary(new, root.path), summary(full, root.path))
    #expect(Set(left.keys) == Set(right.keys))
    for name in ["/same/deep", "/added", "/small", "/untouched"] { #expect(left[root.path + name] == right[root.path + name]) }
    // Again without any change.
    let again = try #require(DiskScanner(root.path)?.update(new, changed: [], whole: []))
    #expect(summary(again, root.path) == left)
}

@Test func oneFolderCanBeCountedAgain() throws {
    let root = try makeTree(), store = try makeFolder()
    defer { [root, store].forEach { try? FileManager.default.removeItem(at: $0) } }
    var old = try #require(DiskScanner(root.path)?.run())
    old.scannedAt = 1000
    try change(root)
    let new = try #require(DiskScanner(root.path)?.recount(root.path + "/same", in: old))
    let same = try #require(new.index(of: root.path + "/same"))
    #expect(new.folders[same].allocated >= 5 << 20 && new.time(of: same) > 1000 && new.time(of: 0) == 1000)
    // The others stay as they were, even those that are gone.
    #expect(new.index(of: root.path + "/gone") != nil && new.index(of: root.path + "/added") == nil)
    let cache = DiskCache(directory: store.path)
    cache.save(new)
    let loaded = try #require(cache.load(covering: root.path))
    #expect(loaded.recounted == new.recounted && loaded.origin == new.origin && summary(loaded, root.path) == summary(new, root.path))
    #expect(Set(loaded.links.map(\.inode)) == Set(new.links.map(\.inode)))
}

/// macOS 27.2.1 has no privacy database in the home folder any more, which was taken for a refusal.
@Test func aMissingFileSaysNothingAboutTheAccess() throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let there = folder.path + "/there", closed = folder.path + "/closed", missing = folder.path + "/none/TCC.db"
    try Data().write(to: URL(fileURLWithPath: there))
    #expect(ProtectedFolders.isOpen([missing, there]) && ProtectedFolders.isOpen([folder.path]))
    #expect(!ProtectedFolders.isOpen([missing]) && !ProtectedFolders.isOpen([]))
    guard geteuid() != 0 else { return }  // nothing is closed to root
    try Data().write(to: URL(fileURLWithPath: closed))
    chmod(closed, 0)
    #expect(!ProtectedFolders.isOpen([missing, closed, there]) && ProtectedFolders.isOpen([there, closed]))
}

#if os(macOS)
/// Whichever name the file was counted under, it is still there after that one is gone.
@Test(arguments: ["a", "b"]) func aFileStaysCountedUnderItsOtherName(gone: String) throws {
    let root = URL(fileURLWithPath: try #require(realpath(try makeFolder().path, nil).map { String(cString: $0) })), files = FileManager.default
    defer { try? files.removeItem(at: root) }
    try write(3, root.appendingPathComponent("a/in/file"))
    try write(2, root.appendingPathComponent("a/in/own"))
    try write(2, root.appendingPathComponent("b/in/own"))
    try files.linkItem(at: root.appendingPathComponent("a/in/file"), to: root.appendingPathComponent("b/in/other"))
    let old = try #require(DiskScanner(root.path)?.run())
    try files.removeItem(at: root.appendingPathComponent(gone))
    let new = try #require(DiskScanner(root.path)?.update(old, changed: [root.path], whole: []))
    let full = try #require(DiskScanner(root.path)?.run())
    #expect(new.allocated == full.allocated && new.files == full.files)
    // The same when only the name went.
    let left = gone == "a" ? "b/in" : "a/in"
    try files.linkItem(at: root.appendingPathComponent(left + (gone == "a" ? "/other" : "/file")), to: root.appendingPathComponent("third"))
    let more = try #require(DiskScanner(root.path)?.update(new, changed: [root.path], whole: []))
    #expect(more.allocated == full.allocated)
    try files.removeItem(at: root.appendingPathComponent(left + (gone == "a" ? "/other" : "/file")))
    let last = try #require(DiskScanner(root.path)?.update(more, changed: [root.path + "/" + left], whole: []))
    #expect(last.allocated == full.allocated && last.files == full.files)
}

@Test func theJournalTellsWhatChanged() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try await Task.sleep(nanoseconds: 2_000_000_000)
    let old = try #require(DiskScanner(root.path)?.run())
    try #require(old.origin != nil)
    try change(root)
    try await Task.sleep(nanoseconds: 2_000_000_000)
    // One folder alone: the others stay as they were.
    let part = try #require(DiskScanner(root.path)?.update(old, only: root.path + "/same"))
    let same = try #require(part.index(of: root.path + "/same"))
    #expect(part.folders[same].allocated >= 5 << 20 && part.time(of: same) >= old.scannedAt && part.origin == old.origin)
    #expect(part.index(of: root.path + "/gone") != nil && part.index(of: root.path + "/added") == nil)
    // What it left out is still found afterwards.
    let later = try #require(DiskScanner(root.path)?.update(part))
    let new = try #require(DiskScanner(root.path)?.update(old))
    #expect(later.allocated == new.allocated && later.files == new.files)
    let full = try #require(DiskScanner(root.path)?.run())
    #expect(new.allocated == full.allocated && new.files == full.files)
    #expect(new.origin?.fullScanAt == old.origin?.fullScanAt)
}
#endif
