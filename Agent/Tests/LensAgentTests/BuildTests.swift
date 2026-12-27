import Foundation
import LensWire
import Testing
@testable import LensDisk

private func makeFolder() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lens-builds-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return URL(fileURLWithPath: String(cString: realpath(url.path, nil)))
}

private func fill(_ root: URL, _ files: [String: String]) throws {
    for (path, text) in files {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Two megabytes where the size matters, so that the folder is kept.
        try (text == "*big" ? Data((0..<2 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31) }) : Data(text.utf8)).write(to: url)
    }
}

private let tag = "Signature: 8a477f597d28d172789f06886806bc55\n"

private func builds(_ tree: DiskTree, _ root: URL) -> [String: DiskReply.Origin] {
    let items = [DiskReply.Origin.rebuildable, .untracked].flatMap { DiskReport(tree, all: $0, in: root.path, limit: 100)?.items ?? [] }
    return Dictionary(uniqueKeysWithValues: items.compactMap { item in item.origin.map { (item.name, $0) } })
}

private func makeProjects() throws -> URL {
    let root = try makeFolder()
    try fill(root, [
        // Rust, with the tag cargo writes, in a folder nobody would guess.
        "rust/.git/HEAD": "", "rust/.gitignore": "/out-of-tree\n", "rust/Cargo.toml": "", "rust/out-of-tree/CACHEDIR.TAG": tag, "rust/out-of-tree/a": "*big",
        "rust/src/main.rs": "*big",
        // An old target without a tag and without git.
        "old/Cargo.toml": "", "old/target/a": "*big",
        // The name alone says nothing.
        "photos/target/a": "*big", "fake/x/CACHEDIR.TAG": "no signature", "fake/x/a": "*big",
        // Ignored by git: made by a tool, or perhaps not.
        "web/.git/HEAD": "", "web/.gitignore": "node_modules/\n/data\n", "web/app/package.json": "", "web/app/node_modules/x/a": "*big", "web/data/a": "*big",
        "web/app/data/a": "*big",
        // Committed on purpose.
        "web/build/a": "*big", "web/CMakeLists.txt": "",
        // Other repositories inside an ignored folder are somebody's work. What they build is not.
        "web/trees/one/.git": "gitdir: x", "web/trees/one/a": "*big", "web/trees/one/Cargo.toml": "", "web/trees/one/.gitignore": "target\n",
        "web/trees/one/target/a": "*big", "web/trees/loose/a": "*big", "web/.git/info/exclude": "trees\n",
        // A small one counts too, though it is not kept.
        "web/more/tiny/.git/HEAD": "", "web/more/a": "*big", "web/app/.gitignore": "../nothing\n!keep\n",
        // The tool ignores its own folder.
        "py/.git/HEAD": "", "py/env/.gitignore": "*\n", "py/env/a": "*big",
        "web/big.bin": "*big",
    ])
    try Data("node_modules/\n/data\n/more\n*.bin\n".utf8).write(to: root.appendingPathComponent("web/.gitignore"))
    return root
}

private let expected: [String: DiskReply.Origin] = [
    "rust/out-of-tree": .rebuildable, "old/target": .rebuildable, "web/app/node_modules": .rebuildable, "web/data": .untracked,
    "web/trees/one/target": .rebuildable, "web/trees/loose": .untracked, "py/env": .untracked,
]

@Test func buildsAreToldFromWork() throws {
    let root = try makeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let tree = try #require(DiskScanner(root.path)?.run(threads: 2))
    #expect(builds(tree, root) == expected)

    // Files are judged when their folder is opened, and so is everything inside a build.
    let web = try #require(DiskReport(tree, path: root.path + "/web", limit: 50))
    #expect(web.items.first { $0.name == "big.bin" }?.origin == .untracked)
    #expect(web.items.first { $0.name == "build" }?.origin == nil)
    let inside = try #require(DiskReport(tree, path: root.path + "/web/app/node_modules/x", limit: 50))
    #expect(inside.items.first?.origin == .rebuildable)

    // A scan that starts inside of a repository knows its rules.
    let part = try #require(DiskScanner(root.path + "/web/app")?.run(threads: 2))
    #expect(builds(part, root.appendingPathComponent("web/app")) == ["node_modules": .rebuildable])

    // Saved, loaded and sent, it is all still there.
    let cache = DiskCache(directory: root.path + "/cache")
    cache.save(tree)
    let loaded = try #require(cache.load(covering: root.path + "/web"))
    #expect(builds(loaded, root) == expected)
    let reply = DiskReply.folder(try #require(DiskReport(loaded, all: .rebuildable, in: root.path, limit: 100, previews: true)).message)
    var writer = WireWriter()
    reply.write(to: &writer)
    var reader = WireReader(writer.bytes)
    #expect(try DiskReply(from: &reader) == reply)
}

@Test func buildsFollowTheRulesAfterAnUpdate() throws {
    let root = try makeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = try #require(DiskScanner(root.path)?.run(threads: 2))
    try Data("node_modules/\n".utf8).write(to: root.appendingPathComponent("web/.gitignore"))
    try FileManager.default.removeItem(at: root.appendingPathComponent("old/Cargo.toml"))
    let updated = try #require(DiskScanner(root.path)?.update(old, changed: [root.path + "/web", root.path + "/old"], whole: [], threads: 2))
    let whole = try #require(DiskScanner(root.path)?.run(threads: 2))
    #expect(builds(updated, root) == builds(whole, root))
    #expect(builds(updated, root)["web/data"] == nil && builds(updated, root)["old/target"] == nil)
}

/// Threads of the first walk are still around when the second begins.
@Test func manyUpdatesFindEveryNewFolder() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try fill(root, ["a": "x"])
    let old = try #require(DiskScanner(root.path)?.run(threads: 2))
    try fill(root, ["new/a": "*big"])
    for _ in 0..<1500 {
        let tree = DiskScanner(root.path)?.update(old, changed: [root.path], whole: [], threads: 4)
        guard tree?.folderCount == 2, tree?.files == 2 else { Issue.record("\(tree?.folderCount ?? 0) folders"); break }
    }
}

/// The judge is git itself.
@Test func patternsMeanWhatTheyMeanToGit() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    func git(_ arguments: [String], input: String = "") throws -> String {
        let process = Process(), output = Pipe(), entry = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "core.excludesFile=/dev/null"] + arguments
        process.standardOutput = output
        process.standardInput = entry
        try process.run()
        try entry.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try entry.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    _ = try git(["init", "-q"])
    let rules = ["target", "/build", "*.log", "!keep.log", "docs/out", "**/deep", "a/**/z", "tmp/**", "sp ace ", "tail\\ ", "\\#hash", "\\!bang", "#comment", "v[0-9]*",
                 "[!a-c]x", "q?z", "only/", "star*mid*end", "a/*/c", "x[", "crlf\r", "!", "/", "Upper", "**", "!**", "]b", "[]]c", "e[a-", "**/m/**/n", "/top/*"]
    let names = ["target", "sub/target", "build", "sub/build", "a.log", "keep.log", "sub/b.log", "docs/out", "sub/docs/out", "deep", "x/y/deep", "a/z", "a/b/z", "a/b/c/z", "a/c",
                 "tmp", "tmp/a", "tmp/a/b", "sp ace", "tail ", "tail", "#hash", "!bang", "#comment", "v1", "v12x", "vx", "dx", "ax", "qaz", "qz", "only", "starXmidYend", "starmid",
                 "a/b/c", "x[", "crlf", "upper", "UPPER", "]b", "]c", "m/n", "k/m/l/n", "top", "top/a", "top/a/b", "ea"]
    for name in names { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
    // Each rule alone, and all of them together but the two that hide everything.
    for rule in rules.map({ [$0] }) + [rules.filter { !$0.contains("**") || $0.count > 3 }] {
        let text = rule.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: root.appendingPathComponent(".gitignore"))
        let ignored = Set(try git(["check-ignore", "-z", "--stdin"], input: names.joined(separator: "\0")).split(separator: "\0").map(String.init))
        let own = IgnoreRules(Array(text.utf8), depth: 0)
        for name in names {
            // What is inside of an ignored folder is ignored.
            let parts = name.utf8.split(separator: 47).map { Array($0)[...] }
            let isIgnored = (1...parts.count).contains { own.verdict(Array(parts.prefix($0)), isFolder: true) == true }
            #expect(isIgnored == ignored.contains(name), "\(rule) \(name)")
        }
    }
}

@Test func hostilePatternsEnd() {
    let rules = IgnoreRules(Array(String(repeating: "a*", count: 2000).utf8) + Array("b\n**/a/**/a/**/a/**/a/**/a/**/b".utf8), depth: 0)
    let name = [UInt8](repeating: 97, count: 255)[...]
    #expect(rules.verdict([ArraySlice<UInt8>](repeating: name, count: 60), isFolder: true) == nil)
}

/// A build is taken by whoever works in its repository or worktree, and by nobody else.
@Test func buildsBelongToThoseWhoWorkOnTheirProject() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let xcode = root.path + "/Library/DerivedData/App-abc"
    try fill(root, [
        "app/.git/HEAD": "x", "app/.gitignore": "target/", "app/Cargo.toml": "x", "app/target/a": "*big", "app/src/main.rs": "x",
        "app/worktrees/fix/.git": "gitdir: x", "app/worktrees/fix/.gitignore": "target/", "app/worktrees/fix/Cargo.toml": "x", "app/worktrees/fix/target/a": "*big",
        "plain/package.json": "{}", "plain/node_modules/a": "*big", "plain/lib/b.js": "x",
        "Library/DerivedData/App-abc/Build/a": "*big", "Library/DerivedData/ModuleCache.noindex/a": "*big",
        "Library/DerivedData/App-abc/info.plist": "<plist><dict><key>LastAccessedDate</key><date>x</date><key>WorkspacePath</key>\n\t<string>\(root.path)/app/A&amp;B.xcodeproj</string></dict></plist>",
    ])
    let cache = DiskCache(directory: root.path + "/cache")
    let tree = try #require(DiskScanner(root.path)?.run(threads: 2))
    cache.save(tree)
    let index = BuildIndex(cache: cache)
    func found(_ places: String...) -> Set<String> { Set(index.builds(around: Set(places.map { root.path + $0 })).map { String($0.path.dropFirst(root.path.count)) }) }
    #expect(found("/app/src") == ["/app/target", "/Library/DerivedData/App-abc"])
    #expect(found("/app/worktrees/fix") == ["/app/worktrees/fix/target"])
    #expect(found("/plain/lib") == ["/plain/node_modules"])
    #expect(found("/Library/DerivedData/App-abc/Build") == ["/Library/DerivedData/App-abc"])
    #expect(found("/elsewhere").isEmpty && found("").isEmpty)

    #expect(index.isWork(in: [root.path + "/app/src"], on: root.path + "/app/target/a") && index.isWork(in: [root.path + "/app"], on: xcode))
    #expect(!index.isWork(in: [root.path + "/app/worktrees/fix"], on: root.path + "/app/target"))
    #expect(index.isWork(in: [root.path + "/app/src"], on: root.path + "/app"))

    // A folder named by an agent is its with everything inside.
    #expect(Set(index.builds(around: [], inside: [root.path + "/app/worktrees"]).map(\.path)).isSuperset(of: [root.path + "/app/worktrees/fix/target"]))
    #expect(index.isWork(in: [], inside: [root.path + "/plain"], on: root.path + "/plain/lib/b.js") && !index.isWork(in: [], inside: [root.path + "/plain"], on: root.path + "/elsewhere"))

    // What was deleted since the scan is not listed any more.
    try FileManager.default.removeItem(at: root.appendingPathComponent("app/target"))
    #expect(found("/app/src") == ["/Library/DerivedData/App-abc"])
    #expect(Projects.value("WorkspacePath", in: Array("<key>WorkspacePath</key><string>/a&amp;b".utf8)) == nil)
}

@Test func theListOfBuildsNamesTheirUsers() throws {
    let root = try makeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let tree = try #require(DiskScanner(root.path)?.run(threads: 2))
    let report = try #require(DiskReport(tree, all: .rebuildable, in: root.path, limit: 100))
    let name = try #require(report.items.first?.name)
    #expect(DiskCommand.text(report, [name: [.init(text: "Codex (Search)", json: "{}")]]).contains("in use: Codex (Search)"))
    let codex = DiskCommand.User(text: "Codex", json: "{}")
    #expect(DiskCommand.text(report, [name: [codex, codex, .init(text: "Aider", json: "{}")]]).contains("in use: Codex ×2, Aider"))
    let json = try JSONSerialization.jsonObject(with: Data(DiskCommand.json(report, [name: [.init(text: "", json: #"{"pid":1}"#)]]).utf8)) as? [String: Any]
    let items = try #require(json?["items"] as? [[String: Any]])
    #expect((items[0]["usedBy"] as? [[String: Int]]) == [["pid": 1]])
}
