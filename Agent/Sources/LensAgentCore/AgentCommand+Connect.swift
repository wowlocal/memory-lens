import LensDisk
import LensSampling
import LensWire

/// `connect`: joins standard input and output with the agent of this machine. `ssh` runs it, so
/// the machine needs no open port besides the one of sshd.
///
/// The bytes are the same encrypted protocol as on the network, passed on as they are. Whoever
/// may log in as this user may also run `pair`, so this gives nobody anything new.
extension AgentCommand {
    static func connect(_ options: Options) throws -> Never {
        let store = try store(options)
        signal(SIGPIPE, SIG_IGN)
        // The agent already running is the cheapest: one sampler for all who watch.
        if let port = options.port ?? store.port, let agent = Sockets.connect(address: options.bind.first ?? "127.0.0.1", port: port) {
            relay(agent)
        }
        // Without one, serve this connection alone and leave nothing behind.
        let server = try AgentServer(store: store, port: 0, addresses: ["127.0.0.1"], name: options.name,
                                     trustsTailnet: false, keepsHistory: false, isTemporary: true)
        guard let agent = Sockets.connect(port: server.port) else { throw AgentError.system("Cannot start a temporary agent") }
        guard Threads.start({ relay(agent) }) != nil else { throw AgentError.system("Cannot start a thread") }
        server.run()
    }

    /// Copies both ways and ends the process when either side closes. Sleeps in `poll` while
    /// there is nothing to pass on.
    private static func relay(_ agent: Int32) -> Never {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var ends = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0), pollfd(fd: agent, events: Int16(POLLIN), revents: 0)]
        while true {
            guard poll(&ends, 2, -1) > 0 else {
                if errno == EINTR { continue }
                exit(1)
            }
            for (index, target) in [agent, STDOUT_FILENO].enumerated() where ends[index].revents != 0 {
                let count = read(ends[index].fd, &buffer, buffer.count)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0, writeAll(buffer, count, to: target) else { exit(0) }
            }
        }
    }

    private static func writeAll(_ buffer: [UInt8], _ count: Int, to descriptor: Int32) -> Bool {
        buffer.withUnsafeBytes { bytes in
            var sent = 0
            while sent < count {
                let written = write(descriptor, bytes.baseAddress! + sent, count - sent)
                if written > 0 { sent += written } else if errno != EINTR { return false }
            }
            return true
        }
    }
}
