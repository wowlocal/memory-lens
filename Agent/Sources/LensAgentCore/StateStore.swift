import LensSampling
import LensWire

/// The agent's folder: its private key, who may read it, open invitations and the host list.
///
/// Plain text, one record per line. The running agent and the `pair`, `clients` and `revoke`
/// commands share it through a lock, so a change made in a terminal takes effect at once.
public final class StateStore: Sendable {
    public let directory: String
    private let owner: (uid_t, gid_t)
    let approvals: any OwnerApprovals

    public static let maximumDevices = 64
    public static let maximumHosts = 256
    static let maximumInvitations = 16
    static let maximumBlocked = 256

    public convenience init(directory: String) throws {
        try self.init(directory: directory, approvals: SystemApprovals())
    }

    init(directory: String, approvals: any OwnerApprovals) throws {
        self.approvals = approvals
        self.directory = directory
        try Files.makeDirectory(directory, mode: 0o700)
        var info = stat()
        guard stat(directory, &info) == 0 else { throw AgentError.system("Cannot open \(directory)") }
        owner = (info.st_uid, info.st_gid)
        // Whoever can write here can let themselves in.
        if info.st_mode & 0o077 != 0, info.st_uid == geteuid() { chmod(directory, 0o700) }
    }

    func path(_ name: String) -> String { "\(directory)/\(name)" }

    // MARK: Access to files

    func locked<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(path("lock"), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AgentError.system("Cannot open \(path("lock"))") }
        defer { close(descriptor) }
        if geteuid() == 0 { _ = fchown(descriptor, owner.0, owner.1) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw AgentError.system("Cannot lock \(directory)") }
        }
        return try body()
    }

    func lines(_ name: String) throws -> [[Substring]] {
        guard let bytes = try Files.read(path(name)) else { return [] }
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n").map {
            $0.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        }
    }

    func write(_ lines: [String], to name: String) throws {
        let text = lines.map { $0 + "\n" }.joined()
        try Files.replace(path(name), with: Array(text.utf8), mode: 0o600, owner: owner)
    }

    func replace(_ name: String, with bytes: [UInt8]) throws { try Files.replace(path(name), with: bytes, mode: 0o600, owner: owner) }

    // MARK: Identity

    /// The agent's key, created on first use. A damaged file is an error, never a silent new
    /// identity: every paired device would stop recognizing the machine.
    public func identity() throws -> IdentityKey {
        try locked {
            if let bytes = try Files.read(path("identity")) {
                let text = String(decoding: bytes, as: UTF8.self).filter { !$0.isWhitespace }
                guard let raw = Hex.decode(text), let key = IdentityKey(raw: raw) else {
                    throw AgentError("\(path("identity")) is damaged. Restore it from a backup, or delete it and pair every device again.")
                }
                return key
            }
            let key = IdentityKey()
            try write([Hex.encode(key.raw)], to: "identity")
            return key
        }
    }

    /// The port the agent last listened on, so that `pair` prints a working link.
    public var port: UInt16? {
        get { (try? lines("port"))?.first?.first.flatMap { UInt16($0) } }
        set { if let newValue { try? locked { try write([String(newValue)], to: "port") } } }
    }

    /// "full" or "limited", as the running agent found when it was last asked. Nil before that.
    var access: String? {
        get { (try? lines("access"))?.first?.first.map(String.init) }
        set { try? locked { try write(newValue.map { [$0] } ?? [], to: "access") } }
    }
}
