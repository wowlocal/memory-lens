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
    /// Included in the signed record for externally confirmed requests. A missing
    /// value keeps receipts from 2.9.2 byte-for-byte compatible.
    var confirmBefore: UInt64?
    var proposal: ControlProposal?

    func candidate(now: UInt64, checkingReceipt: Bool = false) -> ControlEntry? {
        guard let proposal, proposal.deadline > 0 else { return nil }
        // A disconnected viewer may return later. Only the receipt verifier can
        // consider an expired request, and only for a grant that has not expired.
        let at = checkingReceipt ? min(now, proposal.deadline - 1) : now
        guard current(at), decision != .denied,
              proposal.deadline > at, proposal.deadline - at <= 600,
              proposal.deadline <= until, proposal.instance != instance,
              proposal.instance.utf8.count == 64, Hex.decode(proposal.instance)?.count == 32,
              proposal.until == 0 || (proposal.until > now && proposal.until - now <= 3600),
              (scope == .files) == (proposal.root != nil) else { return nil }
        if decision == .allowed {
            guard until != 0, proposal.until == 0, root == proposal.root else { return nil }
        }
        if let root = proposal.root {
            guard let user = try? User.current(),
                  let fresh = try? DeletionRoot(path: root.path, home: user.home),
                  fresh == root, fresh.path.utf8.elementsEqual(root.path.utf8) else { return nil }
        }
        var result = self
        result.proposal = nil
        result.instance = proposal.instance
        result.root = proposal.root
        result.decision = .allowed
        result.until = proposal.until
        result.confirmBefore = proposal.deadline
        return result
    }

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

/// An unsigned plan is never a grant. Only its corresponding system receipt can activate it.
struct ControlProposal: Codable, Equatable, Sendable {
    let instance: String
    let deadline: UInt64
    let until: UInt64
    let root: DeletionRoot?
}

extension StateStore {
    private static let controlFile = "control.json"

    func controlEntries(now: UInt64 = Clock.now()) throws -> [ControlEntry] {
        let entries = try rawControls(now: now)
        if entries.contains(where: { $0.proposal != nil }) {
            return try locked { try checkedControls(now: now, entries: rawControls(now: now)) }
        }
        return try checkedControls(now: now, entries: entries)
    }

    /// Call with the store lock held whenever proposals may be present.
    private func checkedControls(now: UInt64, entries input: [ControlEntry]) throws -> [ControlEntry] {
        var entries = input
        guard !entries.isEmpty else { return [] }
        let paired = try devices()
        guard entries.count <= Self.maximumDevices * ControlScope.allCases.count,
              Set(entries.map(\.id)).count == entries.count else { throw ControlFailure.denied }
        var updated = false
        for index in entries.indices where entries[index].proposal != nil {
            let item = entries[index]
            guard let grant = item.candidate(now: now, checkingReceipt: true),
                  paired.contains(where: { $0.key == item.client && $0.pairedAt == item.pairing }),
                  let receipt = try? ApprovalReceipt(grant, directory: directory) else {
                try? discardProposal(item)
                entries[index].proposal = nil
                updated = true
                continue
            }
            guard approvals.matches(receipt) else {
                if receipt.confirmBefore.map({ $0 <= now }) == true {
                    try? discardProposal(item)
                    entries[index].proposal = nil
                    updated = true
                }
                continue
            }
            if item.decision == .allowed { try ApprovalReceipt.end(item, in: directory) }
            entries[index] = grant
            updated = true
        }
        if updated { try saveControls(entries.filter { $0.current(now) }) }
        return entries.filter { entry in
            guard entry.current(now), entry.id.utf8.count == 12, Hex.decode(entry.id)?.count == 6,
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

    private func discardProposal(_ item: ControlEntry) throws {
        guard let id = item.proposal?.instance, id != item.instance else { return }
        var marker = item
        marker.instance = id
        try ApprovalReceipt.end(marker, in: directory)
    }

    /// Called only on the managed computer. A planner, including a noninteractive
    /// coding agent, can choose a folder but cannot make the owner decision.
    func prepareControl(_ expected: ControlEntry, permanent: Bool, root: DeletionRoot?,
                        now: UInt64 = Clock.now()) throws -> ControlEntry {
        try locked {
            var entries = try checkedControls(now: now, entries: rawControls(now: now))
            guard let index = entries.firstIndex(of: expected),
                  expected.decision == .pending || (expected.decision == .allowed && permanent && expected.until > 0),
                  expected.decision != .allowed || root == nil else { throw ControlFailure.expired }
            let folder = expected.decision == .allowed ? expected.root : root
            guard (expected.scope == .files) == (folder != nil) else { throw ControlFailure.denied }
            if let existing = expected.candidate(now: now), existing.root == folder, (existing.until == 0) == permanent {
                return expected
            }
            let proposal = ControlProposal(instance: Hex.encode((0..<32).map { _ in UInt8.random(in: .min ... .max) }),
                                           deadline: min(now + 600, expected.until), until: permanent ? 0 : now + 3600,
                                           root: folder)
            entries[index].proposal = proposal
            guard let candidate = entries[index].candidate(now: now) else { throw ControlFailure.denied }
            try ApprovalReceipt.begin(candidate, in: directory)
            do {
                try discardProposal(expected)
                try saveControls(entries)
                return entries[index]
            } catch {
                try? ApprovalReceipt.end(candidate, in: directory)
                throw error
            }
        }
    }

    private func rawControls(now: UInt64) throws -> [ControlEntry] {
        guard let bytes = try Files.read(path(Self.controlFile)) else { return [] }
        return try JSONDecoder().decode([ControlEntry].self, from: Data(bytes)).filter { $0.current(now) || $0.proposal != nil }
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
            var entries = try checkedControls(now: now, entries: rawControls(now: now))
            for stale in try rawControls(now: 0) where !stale.current(now) {
                try? discardProposal(stale)
                if stale.decision == .allowed { try? ApprovalReceipt.end(stale, in: directory) }
            }
            let existing = entries.firstIndex { $0.client == client && $0.scope == scope }
            if let existing, entries[existing].decision != .denied { return nil }
            let silent = existing != nil
            if let existing { entries.remove(at: existing) }
            guard entries.count < Self.maximumDevices * ControlScope.allCases.count else { throw ControlFailure.busy }
            var code: String
            repeat { code = Hex.encode((0..<6).map { _ in UInt8.random(in: .min ... .max) }) }
            while entries.contains { $0.id == code }
            let entry = ControlEntry(id: code, client: client, name: device.name.singleLine(), scope: scope,
                                     decision: .pending, until: now + 600, pairing: device.pairedAt)
            entries.append(entry)
            try saveControls(entries)
            return silent ? nil : entry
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
        entry.proposal = nil
        entry.confirmBefore = nil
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
            guard original.current(fixedTime ?? Clock.now()), let index = entries.firstIndex(of: original),
                  try devices().contains(where: { $0.key == entry.client && $0.pairedAt == entry.pairing })
            else { throw ControlFailure.expired }
            if let receipt {
                if let proposal = original.proposal, proposal.deadline <= (fixedTime ?? Clock.now()) {
                    throw ControlFailure.expired
                }
                if let folder = entry.root {
                    let actual = try DeletionRoot(path: folder.path, home: User.current().home)
                    guard folder == actual else { throw ControlFailure.changed }
                }
                guard try ApprovalReceipt(entry, directory: directory) == receipt, approvals.matches(receipt) else {
                    throw ControlFailure.denied
                }
            }
            if original.decision == .allowed { try ApprovalReceipt.end(original, in: directory) }
            try discardProposal(original)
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
