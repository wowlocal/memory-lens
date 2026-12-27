#if os(macOS)
import SystemConfiguration
#endif
#if canImport(Darwin)
@_exported import Darwin
#elseif canImport(Musl)
@_exported import Musl
#elseif canImport(Glibc)
@_exported import Glibc
#endif

public enum Clock {
    /// Milliseconds on a clock that never jumps.
    public static func monotonic() -> UInt64 {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return UInt64(time.tv_sec) * 1000 + UInt64(time.tv_nsec) / 1_000_000
    }

    /// Unix seconds.
    public static func now() -> UInt64 {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return UInt64(max(0, time.tv_sec))
    }
}

/// Decodes a C string field, stopping at the first NUL.
func string(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

public enum Machine {
    public static func hostName() -> String {
        #if os(macOS)
        // The name from System Settings. The host name can be something the router made up.
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty { return name }
        #endif
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "unknown" }
        let name = string(buffer)
        return name.hasSuffix(".local") ? String(name.dropLast(6)) : name
    }

    /// Numeric addresses other devices could use, most direct first. Loopback, link-local and
    /// container bridges are left out.
    public static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var local: [String] = [], overlay: [String] = []
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr, UInt32(entry.ifa_flags) & UInt32(IFF_UP) != 0 else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            guard !isVirtual(String(cString: entry.ifa_name)) else { continue }
            let length = family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(length), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            switch reach(of: string(buffer)) {
            case .local: local.append(string(buffer))
            case .overlay: overlay.append(string(buffer))
            case .none: break
            }
        }
        return local + overlay
    }

    /// Whether an address belongs to a tailnet.
    public static func isOverlay(_ address: String) -> Bool { reach(of: address) == .overlay }

    enum Reach { case local, overlay, none }

    static func reach(of address: String) -> Reach {
        // Looking at bytes keeps Foundation, and 40 MB of ICU, out of the static Linux build.
        if address.utf8.contains(58) {
            // Tailscale's own IPv6 range. Other IPv6 addresses change too often to be worth keeping.
            return address.lowercased().hasPrefix("fd7a:115c:a1e0:") ? .overlay : .none
        }
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, parts[0] != 127, parts[0] != 0, !(parts[0] == 169 && parts[1] == 254) else { return .none }
        // 100.64.0.0/10: Tailscale and Headscale.
        return parts[0] == 100 && (64..<128).contains(parts[1]) ? .overlay : .local
    }

    static func isVirtual(_ interface: String) -> Bool {
        // `bridge0` is Thunderbolt on a Mac; `bridge100` and up belong to virtual machines.
        ["lo", "docker", "br-", "veth", "virbr", "cni", "flannel", "cali", "podman", "kube", "vmnet", "vmenet",
         "bridge1", "awdl", "llw", "ap"].contains { interface.hasPrefix($0) }
    }
}
