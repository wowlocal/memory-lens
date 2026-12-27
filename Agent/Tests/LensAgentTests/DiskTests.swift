import Foundation
import Testing
@testable import LensDisk
@testable import LensWire

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "disk-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return URL(filePath: String(cString: realpath(url.path, nil)))
}

private func write(_ megabytes: Int, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((0..<megabytes << 20).map { UInt8(truncatingIfNeeded: $0 &* 7 ^ $0 >> 9) }).write(to: url)
}

@Test func scanAddsUpFoldersAndCountsLinkedFilesOnce() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(3, root.appending(path: "a/deep/er/big"))
    try write(2, root.appending(path: "Имя с пробелом/file"))
    try write(1, root.appending(path: "top"))
    try write(0, root.appending(path: "tiny/x/y/z"))
    // Two names of one file, side by side: either may be met first.
    try write(1, root.appending(path: "linked/one"))
    try FileManager.default.linkItem(at: root.appending(path: "linked/one"), to: root.appending(path: "linked/two"))
    try FileManager.default.createSymbolicLink(at: root.appending(path: "loop"), withDestinationURL: root)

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

@Test func scanMatchesDu() throws {
    let path = "/usr/lib"
    let tree = try #require(DiskScanner(path)?.run())
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/du")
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
    try write(2, root.appending(path: "one/two/file"))
    let cache = DiskCache(directory: store.path)
    #expect(cache.load(covering: root.path) == nil)
    let tree = try #require(DiskScanner(root.path)?.run())
    cache.save(tree)
    let loaded = try #require(cache.load(covering: root.path + "/one/two"))
    #expect(loaded.root == root.path && loaded.allocated == tree.allocated && loaded.folderCount == tree.folderCount)
    // A damaged file is ignored.
    let files = try FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)
    let file = try #require(files.first)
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
    let replies: [DiskReply] = [.scanning(files: 1, allocated: 2), .folder(folder),
                                .volumes([.init(path: "/", name: "", total: 1 << 40, free: 1 << 30)], home: "/Users/x"), .failed]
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
