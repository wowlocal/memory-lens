import Foundation
import Testing
@testable import LensWire
#if os(macOS)
@testable import LensDisk
@testable import LensAgentCore
@testable import LensSampling
#endif

@Test func controlMessagesAreTypedAndBounded() throws {
    let target = ProcessTarget(pid: 79, startID: 1_234_567)
    for command in [ControlCommand.ask(.files), .ask(.processes), .terminate([target], force: false),
                    .terminate([target], force: true), .preview("/Users/test/file with spaces"), .delete(ticket: 55)] {
        let message = ClientMessage.control(request: 24, command)
        #expect(try ClientMessage(message.encoded()) == message)
        #expect(throws: WireError.self) { try ClientMessage(message.encoded() + [0]) }
        #expect(throws: WireError.self) { try ClientMessage(Array(message.encoded().dropLast())) }
    }
    for command in [ControlCommand.terminate([target, target], force: false), .terminate([], force: false),
                    .terminate([ProcessTarget(pid: -1, startID: 2)], force: true),
                    .terminate([ProcessTarget(pid: 1, startID: 2)], force: false),
                    .terminate([ProcessTarget(pid: 3, startID: 0)], force: true)] {
        #expect(throws: WireError.self) { try ClientMessage(ClientMessage.control(request: 1, command).encoded()) }
    }
    for path in ["", "/", "relative", "/a/..", "/a/../outside", "/a/./b", "/a/", "/a//b", "/a/b\0c", "/a/b\nc", "/a/\u{202e}txt"] {
        #expect(!ControlStatus.isAbsolutePath(path))
        #expect(throws: WireError.self) { try ClientMessage(ClientMessage.control(request: 1, .preview(path)).encoded()) }
    }
    var status = ControlStatus()
    status.processes = .pending(code: "aaaaaaaaaaaa")
    status.files = .allowed(until: 0)
    status.folder = "/Users/test/folder"
    #expect(status.permitsDeletion(of: "/Users/test/folder/name"))
    #expect(!status.permitsDeletion(of: "/Users/test/folder"))
    #expect(!status.permitsDeletion(of: "/Users/test/folder2/name"))
    if case let .controlStatus(read) = try AgentMessage(AgentMessage.controlStatus(status).encoded()) {
        #expect(read == status)
    } else { Issue.record("missing status") }
    for response in [ControlReply.done, .failure(.changed), .processes([82: .running, 79: .exited]),
                     .preview(.init(ticket: 4, folder: true, bytes: 890, items: 19))] {
        let message = AgentMessage.control(request: 3, response)
        guard case let .control(3, read) = try AgentMessage(message.encoded()) else { Issue.record("missing reply"); return }
        #expect(read == response)
    }
}

@Test func processGenerationChangesEvenWhenTheNameAndUsageDoNot() throws {
    var encoder = ProcessFrameEncoder(), decoder = ProcessFrameDecoder()
    func process(_ pid: Int32, _ start: UInt64?) -> WireProcess {
        WireProcess(pid: pid, parent: 1, identity: "/usr/bin/program", footprint: 4096, compressed: 0, startID: start)
    }
    let initial = [process(8, 151), process(12, 201)]
    let frame0 = encoder.encode(initial)
    try decoder.apply(#require(frame0))
    #expect(decoder.processes.allSatisfy { $0.startID == nil })
    encoder.reset()
    let frame1 = encoder.encode(initial, includeStartIDs: true)
    try decoder.apply(#require(frame1))
    #expect(decoder.processes == initial)
    let replaced = [process(8, 155), process(12, 201)]
    let frame2 = encoder.encode(replaced, includeStartIDs: true)
    try decoder.apply(#require(frame2))
    #expect(decoder.processes == replaced)
    let moved = [process(4, nil), process(8, 157), process(13, 521)]
    let frame3 = encoder.encode(moved, includeStartIDs: true)
    try decoder.apply(#require(frame3))
    #expect(decoder.processes == moved)
    #expect(encoder.executables(for: [.init(pid: 8, startID: 151)]).isEmpty)
    #expect(encoder.executables(for: [.init(pid: 8, startID: 157)])[8] == "/usr/bin/program")
}

#if os(macOS)
private func makeTree() throws -> (URL, DeletionRoot) {
    // macOS may spell the temporary directory through the /var symlink. The
    // production scope deliberately disallows symlinks in any path component.
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("TytoTests-\(UUID().uuidString)")
    let folder = home.appendingPathComponent("allowed")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do { return (home, try DeletionRoot(path: folder.path, home: home.path)) }
    catch { try? FileManager.default.removeItem(at: home); throw error }
}

@Test func grantsAreScopedByKeyAndActionAndDoNotSurviveRePairing() throws {
    let store = try temporaryStore()
    let (home, root) = try makeTree()
    defer { try? FileManager.default.removeItem(at: home) }
    let a = DeviceRecord(key: IdentityKey().publicKey, name: "Mac", pairedAt: 1)
    let b = DeviceRecord(key: IdentityKey().publicKey, name: "Mac", pairedAt: 1)
    #expect(throws: ControlFailure.denied) { try store.askForControl(.processes, client: a.key) }
    try store.authorize(a)
    try store.authorize(b)
    let now = Clock.now()
    let request = try #require(try store.askForControl(.processes, client: a.key, now: now))
    #expect(try store.askForControl(.processes, client: a.key) == nil)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: a.key) }
    try store.decideControl(id: request.id, allow: true, now: now)
    #expect(try store.controlGrant(.processes, for: a.key).id == request.id)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: a.key, now: now + 3600) }
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: b.key) }
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.files, for: a.key) }
    let files = try #require(try store.askForControl(.files, client: a.key))
    #expect(throws: ControlFailure.denied) { try store.decideControl(id: files.id, allow: true) }
    try store.decideControl(id: files.id, allow: true, permanent: true, root: root)
    try store.decideControl(id: request.id, allow: false)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: a.key) }
    #expect(try store.controlGrant(.files, for: a.key, now: now + 3601).root == root)
    try store.revoke(a.key)
    try store.authorize(a)
    #expect(try store.controlEntries().isEmpty)
    let pending = try #require(try store.askForControl(.files, client: a.key, now: now))
    #expect(throws: ControlFailure.expired) { try store.decideControl(id: pending.id, allow: true, root: root, now: now + 601) }
}

@Test func controlListOffersCopyableCommandsForNewAndActiveGrants() throws {
    let store = try temporaryStore()
    let (home, root) = try makeTree()
    defer { try? FileManager.default.removeItem(at: home) }
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test Mac", pairedAt: 1)
    try store.authorize(user)
    func run(_ words: [String]) throws {
        try AgentCommand.control(.init(["control"] + words + ["--state", store.directory, "--non-interactive"]), using: store)
    }
    func ownerAccepts(_ code: String) throws {
        let request = try #require(try store.controlEntries().first { $0.id == code })
        let candidate = try #require(request.candidate(now: Clock.now()))
        let receipt = try ApprovalReceipt(candidate, directory: store.directory)
        try store.approvals.confirm(receipt, entry: candidate, channel: .terminal)
        #expect(try store.controlEntries().contains(candidate))
    }
    for scope in ControlScope.allCases {
        let pending = try #require(try store.askForControl(scope, client: user.key))
        let listing = AgentCommand.controlListing(pending)
        let prefix = "tyto-agent control allow \(pending.id)"
        #expect(listing.contains(prefix + " --always"))
        #expect(listing.contains("tyto-agent control deny \(pending.id)"))
        #expect(listing.contains("--folder") == (scope == .files))
        try run(["allow", pending.id] + (scope == .files ? ["--folder", root.path] : []))
        #expect(throws: ControlFailure.denied) { try store.controlGrant(scope, for: user.key) }
        try ownerAccepts(pending.id)
        let hourly = try store.controlGrant(scope, for: user.key)
        #expect(hourly.until > 0)
        let active = AgentCommand.controlListing(hourly)
        #expect(active.contains(prefix + " --always"))
        #expect(!active.contains("--folder"))
        #expect(throws: AgentError.self) { try run(["allow", pending.id, "--always", "--folder", home.path]) }
        try run(["allow", pending.id, "--always"])
        try run(["allow", pending.id, "--always"])
        #expect(try store.controlGrant(scope, for: user.key).until == hourly.until)
        try ownerAccepts(pending.id)
        let forever = try store.controlGrant(scope, for: user.key, now: hourly.until + 1)
        #expect(forever.until == 0 && forever.root == hourly.root && forever.client == hourly.client)
        #expect(!AgentCommand.controlListing(forever).contains(" --always"))
        #expect(AgentCommand.controlListing(forever).contains("tyto-agent control revoke \(pending.id)"))
        try run(["revoke", pending.id])
        #expect(throws: AgentError.self) { try run(["allow", pending.id, "--always"]) }
    }
}

@Test func folderListOffersOnlyExistingOwnedRootsAndRetriesInvalidInput() throws {
    let (home, _) = try makeTree()
    defer { try? FileManager.default.removeItem(at: home) }
    let downloads = home.appendingPathComponent("Downloads")
    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Library"), withDestinationURL: downloads)
    let folders = ControlFolders(home: home.path)
    #expect(folders.choices.map(\.id) == ["downloads"])
    #expect(try folders.resolve("downloads").path == downloads.path)
    #expect(try folders.resolve("~/Downloads/").path == downloads.path)
    #expect(try folders.resolve("$HOME/Downloads").path == downloads.path)
    for path in ["~", "~/", "/", home.path, "$HOME/", "~/…", "~/...", "~/Library/Caches", "/tmp"] {
        #expect(throws: AgentError.self) { try folders.resolve(path) }
    }
    var lines = ["~/", "~/...", "999", "1"]
    var shown = ""
    let selected = try folders.select(read: { lines.removeFirst() }, display: { shown += $0 })
    #expect(lines.isEmpty && selected.path == downloads.path)
    #expect(shown.contains("1) Загрузки"))
    #expect(shown.contains("Весь диск"))
    #expect(shown.contains("Вместо многоточия"))
    #expect(throws: AgentError.self) { try folders.select(read: { "" }, display: { _ in }) }
}

@Test func deniedRetryCreatesOneSilentRequestWithoutGranting() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 1)
    try store.authorize(user)
    let first = try #require(try store.askForControl(.files, client: user.key))
    try store.decideControl(id: first.id, allow: false)
    #expect(try store.askForControl(.files, client: user.key) == nil)
    let second = try #require(try store.controlEntries().first)
    #expect(second.id != first.id && second.decision == .pending)
    #expect(try store.askForControl(.files, client: user.key) == nil)
    #expect(try store.controlEntries() == [second])
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.files, for: user.key) }
}

@Test func preparedGrantChecksTheExactFolderAndDeadline() throws {
    let store = try temporaryStore()
    let (home, root) = try makeTree()
    defer { try? FileManager.default.removeItem(at: home) }
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test ; example", pairedAt: 1)
    try store.authorize(user)
    let request = try #require(try store.askForControl(.files, client: user.key))
    let pending = try store.prepareControl(request, permanent: true, root: root)
    let candidate = try #require(pending.candidate(now: Clock.now()))
    let receipt = try ApprovalReceipt(candidate, directory: store.directory)
    let text = try SystemApprovals().terminalCommand(receipt)
    #expect(text.hasPrefix("/usr/bin/sudo -k -- /usr/bin/install -d -m 0755 "))
    #expect(!text.contains(user.name) && !text.contains(home.path) && !text.contains("tyto-agent"))
    #expect(text.allSatisfy { $0.isLetter || $0.isNumber || " /-".contains($0) })
    #expect(pending.candidate(now: request.until) == nil)
    #expect(try store.prepareControl(pending, permanent: true, root: root) == pending)
    try FileManager.default.moveItem(atPath: root.path, toPath: root.path + "-moved")
    try FileManager.default.createDirectory(atPath: root.path, withIntermediateDirectories: false)
    #expect(pending.candidate(now: Clock.now()) == nil)
    try store.approvals.confirm(receipt, entry: candidate, channel: .terminal)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.files, for: user.key) }
    #expect(try store.controlEntries().first?.proposal == nil)
}

@Test func ownerMustApproveTheLatestPlanAndCannotReviveCancelledOnes() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 1)
    try store.authorize(user)
    let request = try #require(try store.askForControl(.processes, client: user.key))
    let timed = try store.prepareControl(request, permanent: false, root: nil)
    let old = try #require(timed.candidate(now: Clock.now()))
    let stale = try ApprovalReceipt(old, directory: store.directory)
    let permanent = try store.prepareControl(timed, permanent: true, root: nil)
    let candidate = try #require(permanent.candidate(now: Clock.now()))
    let receipt = try ApprovalReceipt(candidate, directory: store.directory)
    #expect(try SystemApprovals().terminalCommand(stale) != SystemApprovals().terminalCommand(receipt))
    try store.approvals.confirm(stale, entry: old, channel: .terminal)
    #expect(try store.controlEntries() == [permanent])
    try store.decideControl(id: permanent.id, allow: false)
    try store.approvals.confirm(receipt, entry: candidate, channel: .terminal)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: user.key) }
}

@Test func disconnectDoesNotLoseAnOnTimeConfirmationOrApproveALateOne() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 27)
    try store.authorize(user)
    let now = Clock.now()
    let request = try #require(try store.askForControl(.processes, client: user.key, now: now))
    let entry = try store.prepareControl(request, permanent: false, root: nil, now: now)
    let grant = try #require(entry.candidate(now: now))
    let receipt = try ApprovalReceipt(grant, directory: store.directory)
    try store.approvals.confirm(receipt, entry: grant, channel: .terminal)
    #expect(entry.candidate(now: now + 602) == nil)
    #expect(try store.controlGrant(.processes, for: user.key, now: now + 602) == grant)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: user.key, now: now + 3601) }
    let second = try #require(try store.askForControl(.processes, client: user.key, now: now + 3601))
    let late = try store.prepareControl(second, permanent: true, root: nil, now: now + 3601)
    let delayed = try #require(late.candidate(now: now + 3602))
    let oldReceipt = try ApprovalReceipt(delayed, directory: store.directory)
    #expect(try store.controlEntries(now: second.until).isEmpty)
    try store.approvals.confirm(oldReceipt, entry: delayed, channel: .terminal)
    #expect(try store.controlEntries(now: second.until + 1).isEmpty)
}

@Test func tamperedFolderCanNeverBePresentedOrApproved() throws {
    let store = try temporaryStore()
    let (home, root) = try makeTree()
    defer { try? FileManager.default.removeItem(at: home) }
    let device = DeviceRecord(key: IdentityKey().publicKey, name: "Phone", pairedAt: 7)
    try store.authorize(device)
    let request = try #require(try store.askForControl(.files, client: device.key))
    let entry = try store.prepareControl(request, permanent: true, root: root)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let raw = String(decoding: try encoder.encode(entry), as: UTF8.self)
    for path in ["/", "/etc", home.path + "/other", home.path + "/bad\\ninput"] {
        let changed = raw.replacingOccurrences(of: root.path, with: path)
        let item = try JSONDecoder().decode(ControlEntry.self, from: Data(changed.utf8))
        #expect(item.candidate(now: Clock.now()) == nil)
        #expect(!AgentCommand.controlListing(item).contains(path + "\n"))
    }
}

@Test func editedLocalPolicyDoesNotGrantOrExtendAccess() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 123)
    try store.authorize(user)
    let request = try #require(try store.askForControl(.processes, client: user.key))
    let state = URL(fileURLWithPath: store.directory).appendingPathComponent("control.json")
    let pending = try Data(contentsOf: state)
    func write(_ value: ControlEntry) throws {
        try JSONEncoder().encode([value]).write(to: state, options: .atomic)
    }
    var forged = request
    forged.decision = .allowed
    forged.until = 0
    try write(forged)
    #expect(try store.controlEntries().isEmpty)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: user.key) }
    try pending.write(to: state, options: .atomic)
    try store.decideControl(id: request.id, allow: true)
    let timed = try store.controlGrant(.processes, for: user.key)
    let isolated = try StateStore(directory: store.directory)
    #expect(try isolated.controlEntries().isEmpty)
    try write(forged)
    #expect(try store.controlEntries().isEmpty)
    try write(timed)
    try store.decideControl(id: timed.id, allow: true, permanent: true, expected: timed)
    let granted = try store.controlGrant(.processes, for: user.key)
    #expect(granted.until == 0)
    try store.decideControl(id: granted.id, allow: false)
    try write(granted)
    #expect(try store.controlEntries().isEmpty)
}

@Test func stalePendingRequestsCannotAuthorizeDifferentRights() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 123)
    try store.authorize(user)
    let pending = try #require(try store.askForControl(.processes, client: user.key))
    try store.decideControl(id: pending.id, allow: false)
    #expect(throws: ControlFailure.expired) {
        try store.decideControl(id: pending.id, allow: true, expected: pending)
    }
}

@Test func restoringBackupsAfterUnpairingDoesNotRestoreTheGrant() throws {
    let store = try temporaryStore()
    let user = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 123)
    try store.authorize(user)
    let request = try #require(try store.askForControl(.processes, client: user.key))
    try store.decideControl(id: request.id, allow: true, permanent: true)
    let grant = try store.controlGrant(.processes, for: user.key)
    let state = URL(fileURLWithPath: store.directory).appendingPathComponent("control.json")
    let marker = URL(fileURLWithPath: try ApprovalReceipt.marker(grant, in: store.directory))
    let backup = try Data(contentsOf: state)
    try Data("damaged".utf8).write(to: state, options: .atomic)
    #expect(try store.revoke(user.key))
    #expect(try store.devices().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    try store.authorize(user)
    try backup.write(to: state, options: .atomic)
    #expect(try store.controlEntries().isEmpty)
    try Data().write(to: marker, options: .atomic)
    #expect(throws: ControlFailure.denied) { try store.controlGrant(.processes, for: user.key) }
}

@Test func revokingAPairDuringConfirmationCannotSaveAGrant() throws {
    final class Disconnect: OwnerApprovals, @unchecked Sendable {
        weak var store: StateStore?
        func matches(_ receipt: ApprovalReceipt) -> Bool { true }
        func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws {
            try store?.revoke(entry.client)
        }
    }
    let owner = Disconnect()
    let store = try StateStore(directory: temporaryStore().directory, approvals: owner)
    owner.store = store
    let device = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 123)
    try store.authorize(device)
    let request = try #require(try store.askForControl(.processes, client: device.key))
    #expect(throws: ControlFailure.expired) {
        try store.decideControl(id: request.id, allow: true, expected: request)
    }
    #expect(try store.controlEntries().isEmpty)
    let files = try FileManager.default.contentsOfDirectory(atPath: store.directory)
    #expect(files.filter { $0.hasPrefix("approval-") }.isEmpty)
}

@Test func noPrivilegeIsGrantedWhenAuthenticationIsCancelled() throws {
    struct Reject: OwnerApprovals {
        func matches(_ receipt: ApprovalReceipt) -> Bool { false }
        func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws {
            throw ControlFailure.denied
        }
    }
    let store = try StateStore(directory: temporaryStore().directory, approvals: Reject())
    let device = DeviceRecord(key: IdentityKey().publicKey, name: "Test", pairedAt: 99)
    try store.authorize(device)
    let request = try #require(try store.askForControl(.processes, client: device.key))
    for channel in [ApprovalChannel.desktop, .terminal] {
        #expect(throws: ControlFailure.denied) {
            try store.decideControl(id: request.id, allow: true, permanent: true, channel: channel)
        }
        #expect(try store.controlEntries() == [request])
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory)
        #expect(files.filter { $0.hasPrefix("approval-") }.isEmpty)
    }
}

@Test func deletionValidatesEveryEntryBeforeTheFirstUnlink() throws {
    let (home, root) = try makeTree()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: home) }
    let outside = home.appendingPathComponent("other")
    let folder = home.appendingPathComponent("allowed/target")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let a = folder.appendingPathComponent("first"), b = folder.appendingPathComponent("last")
    for item in [outside, a, b] { try Data([1, 2, 3]).write(to: item) }
    for path in [root.path, outside.path, root.path + "/../other", root.path + "/missing"] {
        #expect(throws: ControlFailure.self) { try DeletionPlan(root: root, path: path) }
    }
    #expect(throws: ControlFailure.self) { try DeletionRoot(path: home.path, home: home.path) }
    let preview = try DeletionPlan(root: root, path: folder.path)
    #expect(preview.preview.folder && preview.preview.items == 3 && preview.preview.bytes == 6)
    #expect(throws: ControlFailure.denied) { try preview.commit { false } }
    try Data([5, 6, 7]).write(to: b, options: .atomic)
    #expect(throws: ControlFailure.changed) { try preview.commit { true } }
    #expect(fm.fileExists(atPath: a.path))
    let bad = folder.appendingPathComponent("link")
    try fm.createSymbolicLink(at: bad, withDestinationURL: outside)
    #expect(throws: ControlFailure.protected) { try DeletionPlan(root: root, path: bad.path) }
    #expect(throws: ControlFailure.protected) { try DeletionPlan(root: root, path: folder.path) }
    try fm.removeItem(at: bad)
    let changed = try DeletionPlan(root: root, path: a.path)
    try fm.moveItem(at: folder, to: home.appendingPathComponent("moved"))
    try fm.createSymbolicLink(at: folder, withDestinationURL: home.appendingPathComponent("moved"))
    #expect(throws: ControlFailure.protected) { try changed.commit { true } }
    try fm.removeItem(at: folder)
    try fm.moveItem(at: home.appendingPathComponent("moved"), to: folder)
    let plan = try DeletionPlan(root: root, path: folder.path)
    let ticket = PendingDeletion(plan: plan, grant: "one", prepared: 100)
    #expect(!ticket.valid(plan.preview.ticket, grant: "one", now: 4099))
    #expect(ticket.valid(plan.preview.ticket, grant: "one", now: 4100))
    #expect(!ticket.valid(plan.preview.ticket, grant: "two", now: 4100))
    #expect(!ticket.valid(plan.preview.ticket, grant: "one", now: 120_101))
    try plan.commit { true }
    #expect(!fm.fileExists(atPath: folder.path))
    #expect(try Data(contentsOf: outside) == Data([1, 2, 3]))
}

@Test func cannotSignalARecycledPIDOrTheAgent() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
    let pid = child.processIdentifier
    let row = try #require(KernelProcesses.read().first(where: { $0.pid == pid }))
    let start = try #require(row.started)
    let path = try #require(row.path)
    let target = ProcessTarget(pid: pid, startID: start)
    #expect(ProcessControl.terminate([target], paths: [pid: path], force: false) { false } == .failure(.denied))
    let old = ProcessTarget(pid: pid, startID: start + 1)
    #expect(ProcessControl.terminate([old], paths: [pid: path], force: true) { true } == .processes([pid: .changed]))
    #expect(ProcessControl.terminate([target], paths: [pid: "/other"], force: true) { true } == .processes([pid: .changed]))
    #expect(ProcessControl.terminate([.init(pid: getpid(), startID: 1)], paths: [:], force: true) { true } == .processes([getpid(): .protected]))
    #expect(child.isRunning)
    #expect(ProcessControl.terminate([target], paths: [pid: path], force: false) { true } == .processes([pid: .exited]))
}
#endif
