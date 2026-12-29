#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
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

    init(_ entry: ControlEntry, directory: String) throws {
        let subject = "\(geteuid())-\(entry.scope.rawValue)-\(Hex.encode(entry.client))-\(directory)"
        key = Hex.encode(Digest.sha256(Array(subject.utf8)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let stamp = try Self.stamp(entry, in: directory)
        digest = Hex.encode(Digest.sha256(Array((key + ":" + stamp).utf8) + Array(try encoder.encode(entry))))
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
        guard getenv("STATE_DIRECTORY") == nil, access("/usr/bin/sudo", X_OK) == 0,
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

    func matches(_ receipt: ApprovalReceipt) -> Bool {
        guard trustedParent() else { return false }
        let fd = open(path(receipt), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, trusted(info), info.st_size == 64 else { return false }
        var bytes = [UInt8](repeating: 0, count: 64)
        return read(fd, &bytes, 64) == 64 && bytes.elementsEqual(receipt.digest.utf8)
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
            // sudo reads its own password from the controlling terminal. Its stdin
            // contains only a digest. It never runs the user-installed agent as root.
            guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else {
                throw AgentError("Confirm in an interactive terminal on this computer. For SSH use ssh -t.")
            }
            // A passwordless validation cannot provide a fresh owner confirmation.
            guard Spawn.quiet("/usr/bin/sudo", ["-k", "-n", "-v"]) != 0 else {
                throw AgentError("Passwordless sudo cannot confirm the owner. Use an account that requires authentication.")
            }
            let action = entry.until == 0 ? "until revoked" : "for one hour"
            let scope = entry.scope == .files ? "permanent file deletion" : "process termination"
            let details = "Allow \(scope) \(action) for \(entry.name.singleLine()) [\(entry.fingerprint)]"
                + (entry.root.map { "\nFolder: \($0.path)" } ?? "") + "\n"
            guard Files.write(Array(details.utf8), to: STDERR_FILENO) else { throw ControlFailure.denied }
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw AgentError.system("Cannot prepare approval") }
            defer { close(fds[0]) }
            let count = receipt.digest.withCString { write(fds[1], $0, 64) }
            close(fds[1])
            guard count == 64 else { throw AgentError.system("Cannot prepare approval") }
            let prompt = "Tyto \(entry.id) · \(scope) \(action) · sudo password for %p: "
            let mask = umask(0o022)
            defer { umask(mask) }
            let result = Spawn.run("/usr/bin/sudo", ["-k", "-p", prompt, "--", "/usr/bin/tee", file], input: fds[0])
            guard result == 0 else { throw AgentError("Administrator confirmation failed or was cancelled.") }
        case .desktop:
            #if os(macOS)
            // macOS owns the password dialog. Both interpolated values are either
            // fixed system paths or lowercase SHA-256 hex generated here.
            let command = "umask 022; /usr/bin/printf %s \(receipt.digest) > \(file)"
            let action = entry.until == 0 ? "разрешить до отзыва" : "разрешить на час"
            let scope = entry.scope == .files ? "удаление без Корзины" : "завершение процессов"
            let message = "Tyto просит \(action) — \(scope). Ключ устройства \(entry.fingerprint)."
            let script = "do shell script \"\(command)\" with prompt \"\(message)\" with administrator privileges"
            guard Spawn.run("/usr/bin/osascript", ["-e", script], quiet: true) == 0 else {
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
