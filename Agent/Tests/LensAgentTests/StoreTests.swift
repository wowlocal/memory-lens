import Foundation
import Testing
@testable import LensAgentCore
@testable import LensSampling
@testable import LensWire


// Tests never ask for system credentials or write to the system approval store.
final class TestApprovals: OwnerApprovals, @unchecked Sendable {
    private let lock = NSLock()
    private var digests: [String: String] = [:]
    func matches(_ receipt: ApprovalReceipt) -> Bool {
        lock.withLock { digests[receipt.key] == receipt.digest }
    }
    func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws {
        lock.withLock { digests[receipt.key] = entry.decision == .allowed ? receipt.digest : nil }
    }
}

func temporaryStore() throws -> StateStore {
    var generator = SystemRandomNumberGenerator()
    let base = getenv("TMPDIR").map { String(cString: $0) } ?? "/tmp"
    return try StateStore(directory: "\(base)/memory-lens-test-\(UInt64.random(in: 0 ... .max, using: &generator))", approvals: TestApprovals())
}

private func device(_ seed: UInt8, _ name: String = "iPhone") -> DeviceRecord {
    DeviceRecord(key: [UInt8](repeating: seed, count: 32), name: name, pairedAt: 100)
}

@Test func identityIsKeptAndPrivate() throws {
    let store = try temporaryStore()
    let key = try store.identity().publicKey
    #expect(try StateStore(directory: store.directory).identity().publicKey == key)
    var info = stat()
    #expect(stat(store.path("identity"), &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(stat(store.directory, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o700)
    // A damaged key must not turn into a new identity.
    try store.write(["zz"], to: "identity")
    #expect(throws: AgentError.self) { try store.identity() }
}

@Test func tokensWorkOnceAndExpire() throws {
    let store = try temporaryStore()
    let first = try store.invite(lifetime: 600, now: 1_000).token
    let second = try store.invite(lifetime: 600, now: 1_000).token
    let file = String(decoding: try #require(try Files.read(store.path("invites"))), as: UTF8.self)
    #expect(!file.contains(Hex.encode(first)))
    #expect(try !store.redeem([UInt8](repeating: 0, count: 16), for: device(1), now: 1_001))
    #expect(try store.redeem(first, for: device(1), now: 1_001))
    #expect(try !store.redeem(first, for: device(2), now: 1_001))
    #expect(try !store.redeem(second, for: device(2), now: 1_600))
    #expect(try store.devices().map(\.key) == [device(1).key])
}

@Test func listsSurviveARoundTrip() throws {
    let store = try temporaryStore()
    try store.authorize(device(1, "Мой iPhone 17"))
    try store.authorize(device(2, ""))
    try store.authorize(device(1, "Новое  имя"))
    #expect(try store.devices().map(\.name) == ["Новое  имя", ""])
    let before = store.fingerprint()
    #expect(try store.revoke(device(1).key))
    #expect(try !store.revoke(device(1).key))
    #expect(store.fingerprint() != before)

    let host = HostRecord(key: device(3).key, name: "big box", port: 7717, addresses: ["10.0.0.2", "box.local"])
    let bare = HostRecord(key: device(4).key, name: "", port: 1, addresses: [])
    try store.put(host)
    try store.put(bare)
    #expect(try store.hosts() == [host, bare])
    try store.removeHost(host.key)
    #expect(try store.hosts() == [bare])
}

@Test func deviceListIsBounded() throws {
    let store = try temporaryStore()
    for index in 0..<StateStore.maximumDevices { #expect(try store.authorize(device(UInt8(index)))) }
    #expect(try !store.authorize(device(200)))
}

@Test func aRevokedDeviceReturnsOnlyByInvitationOfAPerson() throws {
    let store = try temporaryStore()
    #expect(try store.redeem(store.invite(isAutomatic: true).token, for: device(1)))
    try store.revoke(device(1).key)
    #expect(try !store.redeem(store.invite(isAutomatic: true).token, for: device(1)))
    #expect(try store.devices().isEmpty)
    // Other devices are not affected.
    #expect(try store.redeem(store.invite(isAutomatic: true).token, for: device(2)))
    #expect(try store.redeem(store.invite().token, for: device(1)))
    #expect(try store.devices().count == 2)
    // The link a person made also lifts the block.
    try store.revoke(device(2).key)
    try store.authorize(device(2))
    #expect(try store.redeem(store.invite(isAutomatic: true).token, for: device(2)))
}
