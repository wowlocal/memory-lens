#if os(macOS)
import Foundation
#else
import FoundationEssentials
#endif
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
    var pairing: UInt64?
    var instance: String?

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
        let entries = try rawControls(now: now)
        guard !entries.isEmpty else { return [] }
        let paired = try devices()
        guard entries.count <= Self.maximumDevices * ControlScope.allCases.count,
              Set(entries.map(\.id)).count == entries.count else { throw ControlFailure.denied }
        return entries.filter { entry in
            guard entry.id.utf8.count == 12, Hex.decode(entry.id)?.count == 6,
                  entry.client.count == IdentityKey.length, entry.name == entry.name.singleLine(),
                  paired.contains(where: { $0.key == entry.client && $0.pairedAt == entry.pairing }) else { return false }
            switch entry.decision {
            case .pending, .denied:
                return entry.instance == nil && entry.root == nil && entry.until > now &&
                    entry.until - now <= (entry.decision == .pending ? 600 : 60)
            case .allowed:
                guard entry.until == 0 || (entry.until > now && entry.until - now <= 3600),
                      (entry.scope == .files) == (entry.root != nil),
                      let receipt = try? ApprovalReceipt(entry, directory: directory) else { return false }
                return approvals.matches(receipt)
            }
        }
    }

    private func rawControls(now: UInt64) throws -> [ControlEntry] {
        guard let bytes = try Files.read(path(Self.controlFile)) else { return [] }
        return try JSONDecoder().decode([ControlEntry].self, from: Data(bytes)).filter { $0.current(now) }
    }

    private func saveControls(_ entries: [ControlEntry]) throws {
        try replace(Self.controlFile, with: Array(try JSONEncoder().encode(entries)))
        #if os(macOS)
        if directory == (try? Self.defaultDirectory()) {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(Wire.controlChangeNotification), object: nil, userInfo: nil, deliverImmediately: true)
        }
        #endif
    }

    /// Called inside the same lock as revocation. A new pairing starts with no control.
    func forgetControls(_ client: [UInt8]) throws {
        try ApprovalReceipt.forget(client, in: directory)
        let entries = try rawControls(now: 0)
        if entries.contains(where: { $0.client == client }) { try saveControls(entries.filter { $0.client != client }) }
    }

    /// A duplicate request reuses the pending code without showing a second alert.
    func askForControl(_ scope: ControlScope, client: [UInt8], now: UInt64 = Clock.now()) throws -> ControlEntry? {
        try locked {
            guard let device = try devices().first(where: { $0.key == client }) else { throw ControlFailure.denied }
            for stale in try rawControls(now: 0) where !stale.current(now) && stale.decision == .allowed {
                try? ApprovalReceipt.end(stale, in: directory)
            }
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
                                     decision: .pending, until: now + 600, pairing: device.pairedAt)
            entries.append(entry)
            try saveControls(entries)
            return entry
        }
    }

    /// Never keep the state lock while waiting for a person. Recheck the exact request,
    /// pairing and deadline after authentication, including changes made from another terminal.
    func decideControl(id: String, allow: Bool, permanent: Bool = false, root: DeletionRoot? = nil,
                       now fixedTime: UInt64? = nil, channel: ApprovalChannel = .terminal,
                       expected: ControlEntry? = nil) throws {
        let now = fixedTime ?? Clock.now()
        guard let original = try controlEntries(now: now).first(where: { $0.id == id }),
              expected == nil || expected == original else { throw ControlFailure.expired }
        var entry = original
        if allow, permanent, entry.decision == .allowed {
            guard root == nil else { throw ControlFailure.denied }
            if entry.until == 0 { return }
            entry.until = 0
        } else if allow {
            guard entry.decision == .pending, (entry.scope == .files) == (root != nil) else { throw ControlFailure.denied }
            entry.decision = .allowed
            entry.until = permanent ? 0 : now + 3600
            entry.root = root
        } else {
            guard entry.decision != .denied else { throw ControlFailure.denied }
            entry.decision = .denied
            entry.until = now + 60
            entry.root = nil
        }
        var committed = false
        var receipt: ApprovalReceipt?
        defer {
            if !committed, receipt != nil { try? ApprovalReceipt.end(entry, in: directory) }
        }
        if allow {
            entry.instance = Hex.encode((0..<32).map { _ in UInt8.random(in: .min ... .max) })
            try ApprovalReceipt.begin(entry, in: directory)
            let proposed = try ApprovalReceipt(entry, directory: directory)
            receipt = proposed
            try approvals.confirm(proposed, entry: entry, channel: channel)
        } else {
            entry.instance = nil
        }
        try locked {
            var entries = try rawControls(now: fixedTime ?? Clock.now())
            guard let index = entries.firstIndex(of: original),
                  try devices().contains(where: { $0.key == entry.client && $0.pairedAt == entry.pairing })
            else { throw ControlFailure.expired }
            if let receipt {
                guard try ApprovalReceipt(entry, directory: directory) == receipt, approvals.matches(receipt) else {
                    throw ControlFailure.denied
                }
            }
            if original.decision == .allowed { try ApprovalReceipt.end(original, in: directory) }
            entries[index] = entry
            try saveControls(entries)
            committed = true
        }
    }

    /// Do not rely on the cached status shown by the client, including on an open connection.
    func controlGrant(_ scope: ControlScope, for client: [UInt8], now: UInt64 = Clock.now()) throws -> ControlEntry {
        guard geteuid() != 0,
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
