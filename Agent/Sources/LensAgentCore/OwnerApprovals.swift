#if os(macOS)
import Foundation
#else
import FoundationEssentials
#endif
import LensSampling
import LensWire
#if os(Linux)
import CLensControl
#endif

/// An entry in the user's state is a proposal. A separate, root-owned receipt must
/// match the whole grant, including the pairing, scope, folder identity and expiry.
struct ApprovalReceipt: Equatable, Sendable {
    let key: String
    let digest: String
    let confirmBefore: UInt64?
    let purpose: String

    init(_ entry: ControlEntry, directory: String) throws {
        confirmBefore = entry.confirmBefore
        purpose = (entry.scope == .files ? "files" : "processes") + (entry.until == 0 ? "-always" : "-hour")
        let subject = "\(geteuid())-\(entry.scope.rawValue)-\(Hex.encode(entry.client))-\(directory)"
        key = Hex.encode(Digest.sha256(Array(subject.utf8)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let stamp = try Self.stamp(entry, in: directory)
        // An unconfirmed extension is independent of the current, already signed grant.
        var signed = entry
        signed.proposal = nil
        digest = Hex.encode(Digest.sha256(Array((key + ":" + stamp).utf8) + Array(try encoder.encode(signed))))
    }

    /// The verifier binds the system receipt to the exact local file. Removing the
    /// marker invalidates a grant on unpairing, even if an old JSON backup is restored.
    /// No data from a pending request can be used as a path.
    static func marker(_ entry: ControlEntry, in directory: String) throws -> String {
        guard let id = entry.instance, id.utf8.count == 64, Hex.decode(id)?.count == 32 else {
            throw ControlFailure.denied
        }
        return directory + "/" + prefix(entry.client) + id
    }

    private static func prefix(_ client: [UInt8]) -> String {
        "approval-" + Hex.encode(Digest.sha256(client)) + "-"
    }

    /// Also used when the policy JSON has been corrupted or removed. Limit cleanup
    /// to our empty, single-link markers for this particular device.
    static func forget(_ client: [UInt8], in directory: String) throws {
        guard let stream = opendir(directory) else { throw AgentError.system("Cannot read approvals") }
        defer { closedir(stream) }
        let start = prefix(client), fd = dirfd(stream)
        while let item = readdir(stream) {
            let name = withUnsafeBytes(of: &item.pointee.d_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard name.hasPrefix(start), name.utf8.count == start.utf8.count + 64,
                  Hex.decode(name.dropFirst(start.count))?.count == 32 else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size == 0, info.st_nlink == 1 else { continue }
            if unlinkat(fd, name, 0) != 0 && errno != ENOENT { throw AgentError.system("Cannot remove approval") }
        }
    }

    static func begin(_ entry: ControlEntry, in directory: String) throws {
        let path = try marker(entry, in: directory)
        let fd = open(path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_EXCL | O_CREAT, 0o400)
        guard fd >= 0 else { throw AgentError.system("Cannot mark this approval") }
        close(fd)
    }

    static func end(_ entry: ControlEntry, in directory: String) throws {
        guard entry.instance != nil else { return }
        guard unlink(try marker(entry, in: directory)) == 0 || errno == ENOENT else {
            throw AgentError.system("Cannot invalidate this approval")
        }
    }

    private static func stamp(_ entry: ControlEntry, in directory: String) throws -> String {
        let file = try marker(entry, in: directory)
        var info = stat()
        guard lstat(file, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1, info.st_size == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw ControlFailure.denied }
        #if os(macOS)
        let timestamp = info.st_ctimespec
        #else
        let timestamp = info.st_ctim
        #endif
        return "\(info.st_dev):\(info.st_ino):\(timestamp.tv_sec):\(timestamp.tv_nsec)"
    }
}

enum ApprovalChannel: Sendable { case terminal, desktop }

/// Only the local review UI and terminal can ask for a decision. A running
/// server just verifies receipts. There is no wire message for approving.
protocol OwnerApprovals: Sendable {
    func matches(_ receipt: ApprovalReceipt) -> Bool
    func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws
}

struct SystemApprovals: OwnerApprovals {
    static var supported: Bool {
        guard geteuid() != 0, getuid() == geteuid() else { return false }
        #if os(Linux)
        // A systemd DynamicUser is an observer. Do not silently let it act as
        // the administrator who installed it, or use an unsafe PID fallback.
        guard getenv("STATE_DIRECTORY") == nil, access("/usr/bin/sudo", X_OK) == 0, access("/usr/bin/install", X_OK) == 0,
              let user = try? User.current(), user.home.hasPrefix("/"), user.home != "/" else { return false }
        var home = stat()
        guard lstat(user.home, &home) == 0, home.st_uid == geteuid(), home.st_mode & S_IFMT == S_IFDIR else { return false }
        let process = lens_pidfd_open(getpid())
        guard process >= 0 else { return false }
        close(process)
        let folder = lens_open_directory(AT_FDCWD, "/", 1)
        guard folder >= 0 else { return false }
        close(folder)
        #endif
        return true
    }

    #if os(macOS)
    static let base = "/private/var/db"
    #else
    static let base = "/var/lib"
    #endif

    // One fixed slot per user, state directory, peer key and scope. No caller path,
    // device name, permission code or folder name ever enters a privileged command.
    private func path(_ receipt: ApprovalReceipt) -> String {
        Self.base + "/tyto-approval-" + receipt.key
    }

    private func trustedParent() -> Bool {
        var info = stat()
        return lstat(Self.base, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == 0 && info.st_mode & 0o022 == 0
    }

    private func trusted(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == 0 && info.st_nlink == 1 && info.st_mode & 0o022 == 0
    }

    /// Each external approval has a unique, empty directory. Replaying a
    /// superseded command cannot overwrite the receipt for a more recent grant.
    private var registry: String { Self.base + "/tyto-approvals" }
    private func externalPath(_ receipt: ApprovalReceipt) -> String {
        registry + "/" + receipt.purpose + "-" + receipt.digest
    }

    private func protectedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == 0 && info.st_mode & 0o022 == 0
    }

    func matches(_ receipt: ApprovalReceipt) -> Bool {
        guard trustedParent() else { return false }
        if let deadline = receipt.confirmBefore {
            var info = stat()
            guard lstat(registry, &info) == 0, protectedDirectory(info),
                  lstat(externalPath(receipt), &info) == 0, protectedDirectory(info) else { return false }
            #if os(macOS)
            let modified = info.st_ctimespec.tv_sec
            #else
            let modified = info.st_ctim.tv_sec
            #endif
            return modified >= 0 && UInt64(modified) < deadline
        }
        let fd = open(path(receipt), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, trusted(info), info.st_size == 64 else { return false }
        var bytes = [UInt8](repeating: 0, count: 64)
        return read(fd, &bytes, 64) == 64 && bytes.elementsEqual(receipt.digest.utf8)
    }

    /// Text for the owner to inspect and run only after the CLI has exited.
    /// No user-supplied path, name, or raw request code is shell input.
    func terminalCommand(_ receipt: ApprovalReceipt) throws -> String {
        guard trustedParent(), receipt.confirmBefore != nil, receipt.digest.utf8.count == 64,
              Hex.decode(receipt.digest)?.count == 32, access("/usr/bin/install", X_OK) == 0 else {
            throw ControlFailure.denied
        }
        var info = stat()
        guard lstat(registry, &info) == 0 ? protectedDirectory(info) : errno == ENOENT else { throw ControlFailure.denied }
        guard lstat(externalPath(receipt), &info) != 0 && errno == ENOENT else { throw ControlFailure.denied }
        // There is no shell script, pipe, Tyto executable or user-controlled
        // string in this command. install -d creates directories only.
        return "/usr/bin/sudo -k -- /usr/bin/install -d -m 0755 \(registry) \(externalPath(receipt))"
    }

    func confirm(_ receipt: ApprovalReceipt, entry: ControlEntry, channel: ApprovalChannel) throws {
        guard geteuid() != 0, trustedParent() else { throw AgentError("No protected system location for Tyto approvals.") }
        let file = path(receipt)
        var info = stat()
        guard lstat(file, &info) == 0 ? trusted(info) : errno == ENOENT else {
            throw AgentError("Cannot safely update the Tyto approval.")
        }
        guard entry.decision == .allowed else { throw ControlFailure.denied }
        switch channel {
        case .terminal:
            // There is intentionally no sudo subprocess, terminal password prompt,
            // or password pipe. The owner performs the separate system step.
            throw AgentError("Prepare this request first, then confirm it outside Tyto.")
        case .desktop:
            #if os(macOS)
            // macOS owns the password dialog. Both interpolated values are either
            // fixed system paths or lowercase SHA-256 hex generated here.
            let command = "umask 022; /usr/bin/printf %s \(receipt.digest) > \(file)"
            let action = entry.until == 0 ? "разрешить до отзыва" : "разрешить на час"
            let scope = entry.scope == .files ? "удаление без Корзины" : "завершение процессов"
            let message = "Tyto Agent · \(action) — \(scope). Запрос \(entry.id), ключ \(entry.fingerprint)."
            let script = "do shell script \"\(command)\" with prompt \"\(message)\" with administrator privileges"
            // Run the system scripting addition in the signed agent. It presents
            // macOS authorization under this app's identity, never an app-owned form.
            guard Thread.isMainThread, let operation = NSAppleScript(source: script) else {
                throw AgentError("Системное подтверждение macOS недоступно.")
            }
            var failure: NSDictionary?
            _ = operation.executeAndReturnError(&failure)
            guard failure == nil else {
                throw AgentError("Изменения не внесены. Системное подтверждение отменено или недоступно.")
            }
            #else
            throw AgentError("Use tyto-agent control list in a terminal on this computer.")
            #endif
        }
        if !matches(receipt) {
            throw AgentError("The administrator approval was not saved. Access remains disabled.")
        }
    }
}
