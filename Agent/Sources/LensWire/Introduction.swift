/// How a device meets an agent on the same tailnet without a pairing link.
///
/// The device sends `request` instead of a greeting. The agent asks the local Tailscale client
/// who is calling, and answers only a device signed in to the same account as this machine. The
/// answer is an ordinary one-time pairing link, so everything after it works as usual. The
/// exchange itself is not encrypted here: WireGuard already protects it, and the agent checks
/// that it came through the tailnet. Headscale uses the same client and works the same way.
public enum Introduction {
    /// A length of zero can never start a real greeting.
    public static let request: [UInt8] = [0, 0] + Array("LENS1".utf8)
    public static let answerLimit = 4096

    /// 100.64.0.0/10 and the IPv6 range of Tailscale, which Headscale uses by default too.
    public static func isTailnet(_ address: String) -> Bool {
        if address.utf8.contains(58) { return address.lowercased().hasPrefix("fd7a:115c:a1e0:") }
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        return parts.count == 4 && parts[0] == 100 && (64..<128).contains(parts[1])
    }

    public static func answer(_ link: PairingLink) -> [UInt8] {
        let text = Array(link.text.utf8)
        return [UInt8(text.count >> 8), UInt8(text.count & 0xFF)] + text
    }

    /// Nil until the whole answer has arrived.
    public static func link(from bytes: [UInt8]) throws -> PairingLink? {
        guard bytes.count >= 2 else { return nil }
        let length = Int(bytes[0]) << 8 | Int(bytes[1])
        guard length > 0, length <= answerLimit, bytes.count <= length + 2 else { throw WireError.malformed }
        guard bytes.count == length + 2 else { return nil }
        guard let link = PairingLink(String(decoding: bytes[2...], as: UTF8.self)) else { throw WireError.malformed }
        return link
    }
}
