/// `tyto://pair/…`: everything a device needs to reach an agent and be let in once.
///
/// The link is a secret until it is used or expires. The agent keeps only a hash of the token.
public struct PairingLink: Equatable, Sendable {
    public static let scheme = "tyto"
    private static let prefix = scheme + "://pair/"
    private static let prefixes = [prefix, "memorylens://pair/"]

    public static func inOutput(_ output: String) -> Self? {
        output.split(separator: "\n").lazy.compactMap { Self(String($0)) }.first
    }

    public var host: HostRecord
    public var token: [UInt8]
    /// Unix seconds, by the agent's clock. Shown to people; only the agent enforces it.
    public var expiresAt: UInt64

    public init(host: HostRecord, token: [UInt8], expiresAt: UInt64) {
        self.host = host
        self.token = token
        self.expiresAt = expiresAt
    }

    public var text: String {
        var writer = WireWriter()
        writer.byte(1)
        host.write(to: &writer)
        writer.data(token)
        writer.varint(expiresAt)
        return Self.prefix + Base64URL.encode(writer.bytes)
    }

    /// Accepts a link copied from a terminal, with line breaks or spaces around and inside it.
    public init?(_ text: String) {
        let compact = String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
        guard compact.utf8.count < 8192,
              let prefix = Self.prefixes.first(where: { compact.lowercased().hasPrefix($0) }),
              let bytes = Base64URL.decode(compact.dropFirst(prefix.count)) else { return nil }
        var reader = WireReader(bytes)
        guard (try? reader.byte()) == 1,
              let host = try? HostRecord(from: &reader),
              let token = try? reader.data(limit: 64), token.count == Wire.tokenLength,
              let expiresAt = try? reader.varint(),
              host.port > 0, !host.addresses.isEmpty else { return nil }
        self.init(host: host, token: token, expiresAt: expiresAt)
    }
}
