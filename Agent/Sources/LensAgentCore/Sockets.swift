import LensSampling
import LensWire

enum Sockets {
    /// Opens listening sockets: one that serves IPv4 and IPv6, or one per requested address.
    static func listen(on addresses: [String], port: UInt16) throws -> [Int32] {
        if addresses.isEmpty {
            if let both = try? listen(address: "::", port: port) { return [both] }
            return [try listen(address: "0.0.0.0", port: port)]  // IPv6 is turned off
        }
        return try addresses.map { try listen(address: $0, port: port) }
    }

    private static func listen(address: String, port: UInt16) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV | AI_PASSIVE
        hints.ai_socktype = streamType
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &result) == 0, let info = result?.pointee else {
            throw AgentError("\(address) is not a numeric IP address")
        }
        defer { freeaddrinfo(result) }
        let descriptor = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
        guard descriptor >= 0 else { throw AgentError.system("Cannot open a socket") }
        set(descriptor, SOL_SOCKET, SO_REUSEADDR, 1)
        if info.ai_family == AF_INET6 { set(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, address == "::" ? 0 : 1) }
        prepare(descriptor)
        guard bind(descriptor, info.ai_addr, info.ai_addrlen) == 0, systemListen(descriptor, 128) == 0 else {
            let error = AgentError.system("Cannot listen on \(address) port \(port)")
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// Whether something on this machine accepts connections at this address and port.
    static func isListening(address: String = "127.0.0.1", port: UInt16) -> Bool {
        guard let descriptor = connect(address: address, port: port) else { return false }
        close(descriptor)
        return true
    }

    /// A blocking connection to a numeric address.
    static func connect(address: String = "127.0.0.1", port: UInt16) -> Int32? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = streamType
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &result) == 0, let info = result?.pointee else { return nil }
        defer { freeaddrinfo(result) }
        let descriptor = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
        guard descriptor >= 0 else { return nil }
        guard systemConnect(descriptor, info.ai_addr, info.ai_addrlen) == 0 else {
            close(descriptor)
            return nil
        }
        set(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, 1)
        return descriptor
    }

    static func port(of descriptor: Int32) -> UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard getsockname(descriptor, address, &length) == 0 else { return 0 }
                // The port is at the same offset for IPv4 and IPv6.
                return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
    }

    /// Numeric addresses of the two ends of a connection.
    static func ends(of descriptor: Int32) -> (peer: String, local: String)? {
        func text(_ read: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) -> String? {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            return withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address -> String? in
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard read(address, &length) == 0,
                          getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                    let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    // A socket that serves both families shows IPv4 callers this way.
                    return text.hasPrefix("::ffff:") ? String(text.dropFirst(7)) : text
                }
            }
        }
        guard let peer = text({ getpeername(descriptor, $0, $1) }), let local = text({ getsockname(descriptor, $0, $1) }) else { return nil }
        return (peer, local)
    }

    private static let streamType: Int32 = {
        #if canImport(Glibc)
        Int32(SOCK_STREAM.rawValue)
        #else
        SOCK_STREAM
        #endif
    }()

    @discardableResult
    static func set(_ descriptor: Int32, _ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
        var value = value
        return setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private static func prepare(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    /// Settings for an accepted connection. The kernel notices a vanished client: within half a
    /// minute while data is flowing, and within two minutes on a silent connection.
    static func configure(_ descriptor: Int32) {
        prepare(descriptor)
        let tcp = Int32(IPPROTO_TCP)
        set(descriptor, tcp, TCP_NODELAY, 1)
        set(descriptor, SOL_SOCKET, SO_KEEPALIVE, 1)
        set(descriptor, tcp, TCP_KEEPINTVL, 15)
        set(descriptor, tcp, TCP_KEEPCNT, 4)
        #if canImport(Darwin)
        set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, 1)
        set(descriptor, tcp, TCP_KEEPALIVE, 60)
        set(descriptor, tcp, TCP_RXT_CONNDROPTIME, 30)
        #else
        set(descriptor, tcp, TCP_KEEPIDLE, 60)
        set(descriptor, tcp, TCP_USER_TIMEOUT, 30_000)
        #endif
    }
}

private func systemConnect(_ descriptor: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: socklen_t) -> Int32 { connect(descriptor, address, length) }
private func systemListen(_ descriptor: Int32, _ backlog: Int32) -> Int32 { listen(descriptor, backlog) }
