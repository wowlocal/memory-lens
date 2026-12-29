import Testing
@testable import LensWire
@testable import LensWork

private func tool(_ arguments: [String]) -> String? {
    var facts = ProcessFacts()
    facts.arguments = arguments
    return ActiveBuilds.tool(facts)
}

@Test func activeBuildsRecognizeDriversWithoutCopyingTheirArguments() {
    #expect(tool(["/x/swift-build", "--jobs", "4", "--product", "private-name"]) == "swift build")
    #expect(tool(["swift", "test", "--filter", "sensitive"]) == "swift test")
    #expect(tool(["xcodebuild", "-scheme", "Home", "build"]) == "xcodebuild")
    #expect(tool(["cargo-nextest", "nextest", "run"]) == "cargo nextest")
    #expect(tool(["cargo", "+nightly", "check", "--manifest-path", "/secret"]) == "cargo check")
    #expect(tool(["java", "-Dsecret=yes", "org.gradle.wrapper.GradleWrapperMain", ":app:assembleDebug"]) == "Gradle")
    #expect(tool(["cmake", "--build", "debug"]) == "cmake")
    #expect(tool(["go", "test", "./..."]) == "go test")
    #expect(tool(["/usr/bin/node", "/opt/npm/bin/npm-cli.js", "run", "build"]) == "npm build")
    #expect(tool(["pnpm", "test"]) == "pnpm test")
    #expect(tool(["node", "server.js", "run", "build"]) == nil)
    for args in [["cargo", "metadata"], ["cargo-nextest", "nextest", "list"], ["xcodebuild", "-scheme", "App", "-showBuildSettings"],
                 ["xcodebuild", "-list"], ["swift-build", "--show-bin-path"], ["swift-test", "list"], ["swift-build", "--version"],
                 ["java", "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "build"], ["gradlew", "tasks"],
                 ["swift-frontend", "-typecheck"], ["rustc", "--crate-name", "example"], ["clang", "-index-store-path", "cache"],
                 ["bash", "-c", "cargo test"], ["ninja", "-t", "targets"], ["just", "test"]] {
        #expect(tool(args) == nil)
    }
}

private func entry(_ pid: Int32, _ parent: Int32, _ name: String, start: UInt64? = nil) -> ProcessEntry {
    ProcessEntry(key: .init(pid: pid, started: start ?? UInt64(pid)), parent: parent, user: 501, name: name)
}

private let rexTree: [Int32: ProcessEntry] = [
    10: entry(10, 1, "rex"), 11: entry(11, 10, "bash"), 12: entry(12, 11, "just"),
    13: entry(13, 12, "cargo-nextest"), 14: entry(14, 13, "cargo"), 15: entry(15, 14, "rustc"), 16: entry(16, 14, "rustc"),
]

private func observe(_ tools: [Int32: String], entries: [Int32: ProcessEntry] = rexTree, claims: [Claim] = [],
                     owner: Int? = nil, path: String = "/projects/Shop") -> [WorkReport.ActiveBuild] {
    ActiveBuilds.observed(tools, entries: entries, claims: claims, owner: { _ in owner },
                          folder: { _ in path }, project: { $0.split(separator: "/").last.map(String.init) })
}

@Test func rexBuildCountsItsOwnSubtreeWithoutInventingAnAgentOrLease() throws {
    var report = WorkReport()
    report.activeBuilds = observe([13: "cargo nextest", 14: "cargo build"])
    #expect(report.activeBuilds == [.init(root: .init(pid: 13, started: 13), tool: "cargo nextest", project: "Shop", launcher: "Rex")])
    let rows = rexTree.values.map {
        WorkUsage.Process(pid: $0.key.pid, parent: $0.parent, name: $0.name, memory: 100, cpu: $0.name == "rustc" ? 1 : 0)
    }
    let usage = WorkUsage(report, processes: rows)
    let load = try #require(usage.activeBuilds[13])
    #expect(load.processes == 4 && load.memory == 400 && load.cpu == 2)
    #expect(usage.sessions.isEmpty && usage.claims.isEmpty)
    #expect(WorkUsage(report, processes: rows.filter { $0.pid != 13 }).activeBuilds.isEmpty)
    var changed = rows
    let driver = try #require(rows.firstIndex { $0.pid == 13 })
    changed[driver].startID = 42
    #expect(WorkUsage(report, processes: changed).activeBuilds.isEmpty)
    changed[driver].startID = 13
    #expect(WorkUsage(report, processes: changed).activeBuilds[13] == load)
    let json = AgentsCommand.json(report, usage)
    #expect(json["leases"]?.items?.isEmpty == true)
    let item = try #require(json["activeBuilds"]?.items?.first)
    #expect(item["pid"]?.unsigned == 13 && item["processes"]?.unsigned == 4)
    #expect(item["agent"]?.encoded == "null" && item["agentPid"]?.encoded == "null" && item["task"]?.encoded == "null")
    #expect(AgentsCommand.users(of: ResourceName("build")!, in: report).map(\.evidence) == ["observed-build"])
    let chain = [15, 14, 13, 12].compactMap { rexTree[$0]?.key }
    #expect(AgentsCommand.users(ofProcess: chain, in: report).map(\.pid) == [13])
    #expect(AgentsCommand.users(ofProcess: [.init(pid: 13, started: 42)], in: report).isEmpty)
}

@Test func separateRootsSurviveAndOnlyTheActualCommandLeaseTakesPrecedence() {
    var entries = rexTree
    entries[18] = entry(18, 11, "swift-test")
    let tools: [Int32: String] = [13: "cargo nextest", 14: "cargo build", 18: "swift test"]
    var claim = Claim(id: 1, resources: [ResourceName("build:checkout")!], task: "A", owner: .init(pid: 12, started: 12),
                      isCommand: true, since: 0, expiresAt: .max)
    #expect(observe(tools, entries: entries, claims: [claim]).map(\.root.pid) == [18])
    claim.owner.started = 2
    #expect(observe(tools, entries: entries, claims: [claim]).map(\.root.pid) == [13, 18])
    claim.owner = entries[18]!.key
    claim.state = .waiting
    #expect(observe(tools, entries: entries, claims: [claim]).count == 2)
    claim.state = .held
    claim.isCommand = false
    #expect(observe(tools, entries: entries, claims: [claim]).count == 2)
    let mojo = observe([18: "swift test"], entries: entries, path: "/Users/example/.local/share/mojo-offload/jobs/123/source")
    #expect(mojo.first?.launcher == "Mojo" && mojo.first?.project == "" && mojo.first?.session == nil)
}

@Test func observedBuildTrafficIsAnOptionalTailOfWorkReports() throws {
    var report = WorkReport(sessions: [.init(kind: "codex", pid: 7)])
    var old = WireWriter()
    report.write(to: &old)
    var legacy = WireReader(old.bytes)
    #expect(try WorkReport(from: &legacy) == report)
    report.activeBuilds = observe([13: "cargo nextest"], owner: 0)
    report.activeBuilds[0].traffic = .init(read: 0, written: 123)
    var new = WireWriter()
    report.write(to: &new)
    #expect(new.bytes.dropFirst().starts(with: old.bytes.dropFirst()))
    var before = new.bytes
    before[0] &= 3
    var oldReader = WireReader(before)
    #expect(try WorkReport(from: &oldReader).activeBuilds.isEmpty)
    #expect(oldReader.remaining > 0)
    var reader = WireReader(new.bytes)
    #expect(try WorkReport(from: &reader) == report)
    #expect(reader.remaining == 0)
    var truncated = WireReader(Array(new.bytes.dropLast()))
    #expect(throws: WireError.self) { try WorkReport(from: &truncated) }
}

@Test func anObservedBuildDoesNotTakeATaskNameFromAnUnrelatedLease() throws {
    let owner = ProcessKey(pid: 7, started: 7)
    var report = WorkReport(sessions: [.init(kind: "codex", pid: owner.pid)], claims: [
        .init(id: 1, resources: [ResourceName("port:3000")!], task: "Serve", owner: owner, agent: owner, since: 0, expiresAt: .max)
    ])
    report.activeBuilds = observe([13: "cargo nextest"], owner: 0)
    let job = try #require(report.activeBuilds.first)
    let chain = [job.root, owner]
    let seen = try #require(AgentsCommand.users(ofProcess: chain, in: report).first)
    #expect(seen.pid == owner.pid && seen.task == nil)
    report.claims.append(.init(id: 2, resources: [], task: "Cart", owner: owner, agent: owner, since: 0, expiresAt: .max))
    #expect(AgentsCommand.users(ofProcess: chain, in: report).first?.task == "Cart")
}
