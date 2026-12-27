#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import LensSampling
import LensWire

/// What `tailscale whois --json` says about an address.
struct TailnetOwner: Equatable {
    let user: Int64

    /// Nil for anything but a personal device: an unknown address, an error, or a tagged node,
    /// which belongs to no person.
    static func parse(_ output: [UInt8]) -> TailnetOwner? {
        struct Answer: Decodable {
            struct Node: Decodable {
                let User: Int64?
                let Tags: [String]?
            }
            struct Profile: Decodable { let ID: Int64? }
            let Node: Node
            let UserProfile: Profile
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(output)), answer.Node.Tags?.isEmpty ?? true,
              let user = answer.Node.User, user != 0, user == answer.UserProfile.ID else { return nil }
        return TailnetOwner(user: user)
    }

    static func tool() -> String? {
        ["/usr/bin/tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/usr/sbin/tailscale",
         "/Applications/Tailscale.app/Contents/MacOS/Tailscale"].first { (path: String) in access(path, X_OK) == 0 }
    }
}

/// Two questions to Tailscale: who is calling, and whose machine this is.
final class OwnerCheck {
    let helpers: [Helper]
    private var owners: [TailnetOwner?] = []

    init?(tool: String, peer: String, local: String, now: UInt64) {
        // Loopback, LAN and public callers do not belong to a tailnet.
        guard Machine.isOverlay(peer), Machine.isOverlay(local) else { return nil }
        helpers = [peer, local].map { Helper(path: tool, arguments: ["whois", "--json", $0.utf8.contains(58) ? "[\($0)]:1" : "\($0):1"]) }
        helpers.forEach { $0.start(now: now) }
    }

    enum Verdict { case waiting, sameOwner, refused }

    func finish(_ output: [UInt8]) -> Verdict {
        owners.append(TailnetOwner.parse(output))
        guard owners.count == helpers.count else { return .waiting }
        guard let first = owners[0], first == owners[1] else { return .refused }
        return .sameOwner
    }
}
