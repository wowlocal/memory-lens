#if os(macOS)
import Foundation
import LensDisk
import LensSampling
import LensWire

/// Local policy only. The shared roster can pair a viewer but cannot grant either right.
struct ControlEntry: Codable, Equatable, Sendable {
    enum Decision: String, Codable { case pending, allowed, denied }

    let id: String
    let client: [UInt8]
    let name: String
    let scope: ControlScope
    var decision: Decision
    var until: UInt64
    var root: DeletionRoot?

    func current(_ now: UInt64) -> Bool { until == 0 || until > now }

    var permission: ControlPermission {
        switch decision {
        case .pending: .pending(code: id)
        case .allowed: .allowed(until: until)
        case .denied: .denied
        }
    }

    var fingerprint: String { Hex.encode(client.prefix(8)) }
}

extension StateStore {
    private static let controlFile = "control.json"

    func controlEntries(now: UInt64 = Clock.now()) throws -> [ControlEntry] {
        guard let bytes = try Files.read(path(Self.controlFile)) else { return [] }
        return try JSONDecoder().decode([ControlEntry].self, from: Data(bytes)).filter { $0.current(now) }
    }

    private func saveControls(_ entries: [ControlEntry]) throws {
        try replace(Self.controlFile, with: Array(try JSONEncoder().encode(entries)))
    }

    /// Called inside the same lock as revocation. A new pairing starts with no control.
    func forgetControls(_ client: [UInt8]) throws {
        let entries = try controlEntries()
        if entries.contains(where: { $0.client == client }) {
            try saveControls(entries.filter { $0.client != client })
        }
    }

    /// A duplicate request reuses the pending code without showing a second alert.
    func askForControl(_ scope: ControlScope, client: [UInt8], now: UInt64 = Clock.now()) throws -> ControlEntry? {
        try locked {
            guard let device = try devices().first(where: { $0.key == client }) else { throw ControlFailure.denied }
            var entries = try controlEntries(now: now)
            if let existing = entries.first(where: { $0.client == client && $0.scope == scope }) {
                if existing.decision == .denied { throw ControlFailure.denied }
                return nil
            }
            guard entries.count < Self.maximumDevices * ControlScope.allCases.count else { throw ControlFailure.busy }
            var code: String
            repeat { code = Hex.encode((0..<6).map { _ in UInt8.random(in: .min ... .max) }) }
            while entries.contains { $0.id == code }
            let entry = ControlEntry(id: code, client: client, name: device.name.singleLine(), scope: scope,
                                     decision: .pending, until: now + 600)
            entries.append(entry)
            try saveControls(entries)
            return entry
        }
    }

    /// Only the local approval dialog and the command on this computer call this method.
    func decideControl(id: String, allow: Bool, permanent: Bool = false, root: DeletionRoot? = nil,
                       now: UInt64 = Clock.now()) throws {
        try locked {
            var entries = try controlEntries(now: now)
            guard let index = entries.firstIndex(where: { $0.id == id }),
                  try devices().contains(where: { $0.key == entries[index].client }) else { throw ControlFailure.expired }
            if allow, permanent, entries[index].decision == .allowed {
                // Changing the duration cannot change the approved folder or device.
                guard root == nil else { throw ControlFailure.denied }
                entries[index].until = 0
            } else if allow {
                guard entries[index].decision == .pending, (entries[index].scope == .files) == (root != nil) else {
                    throw ControlFailure.denied
                }
                entries[index].decision = .allowed
                entries[index].until = permanent ? 0 : now + 3600
                entries[index].root = root
            } else {
                // A short cooldown also prevents a denied client from repeating a dialog.
                entries[index].decision = .denied
                entries[index].until = now + 60
                entries[index].root = nil
            }
            try saveControls(entries)
        }
    }

    /// Do not rely on the cached status shown by the client, including on an open connection.
    func controlGrant(_ scope: ControlScope, for client: [UInt8], now: UInt64 = Clock.now()) throws -> ControlEntry {
        guard geteuid() != 0, try devices().contains(where: { $0.key == client }),
              let entry = try controlEntries(now: now).first(where: {
                  $0.client == client && $0.scope == scope && $0.decision == .allowed
              }) else { throw ControlFailure.denied }
        return entry
    }
}

extension Array where Element == ControlEntry {
    func status(for client: [UInt8], now: UInt64 = Clock.now()) -> ControlStatus {
        var result = ControlStatus()
        for entry in self where entry.client == client && entry.current(now) {
            result[entry.scope] = entry.permission
            if entry.scope == .files, entry.permission.granted { result.folder = entry.root?.path }
        }
        return result
    }
}
#endif
