import Foundation
import LensWire

/// `ssh://[user@]host[:port]`: a machine reached through the `ssh` of this Mac, with the keys and
/// the configuration already in use there. The host may be a name from `~/.ssh/config`.
package struct SSHAddress: Codable, Equatable, Sendable {
    package let user: String?
    package let host: String
    package let port: UInt16?

    package init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("ssh://") else { return nil }
        var rest = text.dropFirst(6)
        if rest.last == "/" { rest = rest.dropLast() }
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        } else {
            user = nil
        }
        var number: Substring?
        if rest.first == "[", let end = rest.firstIndex(of: "]") {
            let after = rest[rest.index(after: end)...]
            guard after.isEmpty || after.first == ":" else { return nil }
            if !after.isEmpty { number = after.dropFirst() }
            rest = rest[rest.index(after: rest.startIndex)..<end]
        } else if let colon = rest.firstIndex(of: ":") {
            number = rest[rest.index(after: colon)...]
            rest = rest[..<colon]
        }
        host = String(rest)
        port = number.flatMap { UInt16($0) }
        guard number == nil || (port ?? 0) > 0 else { return nil }
        // Neither may look like an option of ssh.
        guard HostRecord.isAddress(host), !host.hasPrefix("-") else { return nil }
        if let user { guard HostRecord.isAddress(user), !user.contains(":"), !user.hasPrefix("-") else { return nil } }
    }

    package var text: String {
        "ssh://" + (user.map { $0 + "@" } ?? "") + (host.contains(":") ? "[\(host)]" : host) + (port.map { ":\($0)" } ?? "")
    }

    /// Never asks anything: there is no terminal to answer in. Compression would only cost time,
    /// the agent has compressed and encrypted everything already.
    ///
    /// A login takes about 12 KB, as much as some minutes of readings. So connections share one,
    /// and it stays for a minute after the last of them. The probes are sent only in silence and
    /// let a login that died with the network go.
    func arguments(running command: String) -> [String] {
        ["-T", "-o", "ControlMaster=auto", "-o", "ControlPersist=60", "-o", "ServerAliveInterval=20", "-o", "ServerAliveCountMax=2"] + control
            + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "LogLevel=ERROR", "-o", "Compression=no", "-o", "ClearAllForwardings=yes"]
            + (port.map { ["-p", String($0)] } ?? []) + (user.map { ["-l", $0] } ?? [])
            + ["--", host, "sh -c 'PATH=\"$PATH:$HOME/.local/bin:/usr/local/bin\"; if command -v tyto-agent >/dev/null; then exec tyto-agent \(command); fi; exec memory-lens-agent \(command)'"]
    }

    /// Ends the shared login.
    var closingArguments: [String] { ["-O", "exit"] + control + (user.map { ["-l", $0] } ?? []) + ["--", host] }

    /// The socket of the shared login, in this user's private temporary folder. A socket path may
    /// have 104 characters, which the hash of ssh itself would exceed there.
    private var control: [String] {
        let name = Hex.encode(Digest.sha256(Array(text.utf8)).prefix(6))
        return ["-o", "ControlPath=\(FileManager.default.temporaryDirectory.path)/lens-\(name)"]
    }
}
