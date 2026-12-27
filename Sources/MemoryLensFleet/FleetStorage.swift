import Foundation
import LensWire
#if os(iOS)
import Security
#endif

/// What the iPhones and iPads of one person tell each other: which machine keeps the list, and
/// where the machines are.
struct SharedFleet: Codable, Equatable {
    var home: MachineID
    var hosts: [FleetArchive.Host]

    /// Only what is the same on every device, so that they do not overwrite each other.
    init(home: MachineID, hosts: [FleetArchive.Host]) {
        self.home = home
        self.hosts = hosts.map { host in
            FleetArchive.Host(key: host.key, name: host.name, port: host.port, addresses: host.addresses.filter(Introduction.isTailnet))
        }.filter { !$0.addresses.isEmpty }.sorted { $0.key < $1.key }
    }

    /// Keeps machines this device has not met yet, unless somebody removed them.
    func adding(_ previous: SharedFleet?, except ignored: Set<MachineID>) -> SharedFleet {
        let known = Set(hosts.map(\.key)).union(ignored)
        return SharedFleet(home: home, hosts: hosts + (previous?.hosts ?? []).filter { !known.contains($0.key) })
    }
}

/// What a device remembers between launches.
struct FleetArchive: Codable, Equatable {
    struct Host: Codable, Equatable {
        var key: String
        var name: String
        var port: UInt16
        var addresses: [String]
        var lastAddress: String?
        /// Seen in the home's list. If it later disappears from there, another device removed it.
        var isShared = false
        /// `ssh://…`, when the machine is reached that way.
        var ssh: String?

        var record: HostRecord? {
            guard let key = Hex.decode(key), key.count == IdentityKey.length else { return nil }
            return HostRecord(key: key, name: name, port: port, addresses: addresses)
        }
    }

    var hosts: [Host] = []
    var home: MachineID?
    /// Machines removed here that the home does not know about yet.
    var removals: Set<MachineID> = []
    /// Devices to shut out, with the machines that have not confirmed it yet.
    var revocations: [String: Set<MachineID>] = [:]
    /// Machines somebody removed. Discovery must not bring them back. Optional, because lists
    /// saved by earlier versions do not have it.
    var ignored: Set<MachineID>?
}

package struct FleetStorage: Sendable {
    let directory: URL
    /// Off in tests, which must not touch the real keychain.
    let usesKeychain: Bool

    package static let standard = FleetStorage(
        directory: URL.applicationSupportDirectory.appending(path: "Memory Lens"), usesKeychain: true)

    package init(directory: URL, usesKeychain: Bool = false) {
        self.directory = directory
        self.usesKeychain = usesKeychain
    }

    private var archiveURL: URL { directory.appending(path: "machines.json") }
    private var identityURL: URL { directory.appending(path: "identity") }

    /// Nil when nothing was saved yet. A file that cannot be read is an error, so that a damaged
    /// list is never quietly replaced by an empty one.
    func load() throws -> FleetArchive? {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return nil }
        return try JSONDecoder().decode(FleetArchive.self, from: Data(contentsOf: archiveURL))
    }

    func save(_ archive: FleetArchive) throws {
        try prepareDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(archive).write(to: archiveURL, options: .atomic)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    // MARK: Identity

    /// This device's private key. On iPhone and iPad it stays in the keychain and never leaves the
    /// device. The Mac app has no signing team, so there the key is a file only its owner can
    /// read, like an SSH key.
    func identity() throws -> IdentityKey {
        #if os(iOS)
        if usesKeychain { return try keychainIdentity() }
        #endif
        if FileManager.default.fileExists(atPath: identityURL.path) {
            guard let key = IdentityKey(raw: [UInt8](try Data(contentsOf: identityURL))) else { throw CocoaError(.fileReadCorruptFile) }
            return key
        }
        try prepareDirectory()
        let key = IdentityKey()
        guard FileManager.default.createFile(atPath: identityURL.path, contents: Data(key.raw), attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        return key
    }

    #if os(iOS)
    private func keychainIdentity() throws -> IdentityKey {
        let item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "memory-lens", kSecAttrAccount: "identity",
        ]
        var result: CFTypeRef?
        let query = item.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, let key = IdentityKey(raw: [UInt8](data)) { return key }
        guard status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let key = IdentityKey()
        let added = SecItemAdd(item.merging([
            kSecValueData: Data(key.raw), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
        return key
    }

    // MARK: Other devices of the same person

    /// iOS does not tell an app what is on the tailnet. So the addresses of the machines go to
    /// the person's other iPhones and iPads through iCloud Keychain, encrypted end to end. They
    /// only say where to knock: each machine still asks Tailscale who is calling.
    private static var shared: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "memory-lens", kSecAttrAccount: "machines", kSecAttrSynchronizable: true]
    }

    func publish(_ fleet: SharedFleet) {
        guard usesKeychain, !fleet.hosts.isEmpty, fleet != published() else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(fleet) else { return }
        let status = SecItemUpdate(Self.shared as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard status == errSecItemNotFound else { return }
        SecItemAdd(Self.shared.merging([kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock]) { $1 } as CFDictionary, nil)
    }

    func published() -> SharedFleet? {
        guard usesKeychain else { return nil }
        var result: CFTypeRef?
        let query = Self.shared.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(SharedFleet.self, from: data)
    }
    #else
    // The Mac app has no signing team and so no iCloud Keychain. It asks Tailscale instead.
    func publish(_ fleet: SharedFleet) {}
    func published() -> SharedFleet? { nil }
    #endif
}
