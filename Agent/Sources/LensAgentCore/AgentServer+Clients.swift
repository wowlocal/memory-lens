import LensSampling
import LensWire

extension AgentServer {
    // MARK: Accepting

    func accept(on listener: Int32, now: UInt64) {
        let descriptor = systemAccept(listener)
        guard descriptor >= 0 else {
            // Out of descriptors: the pending connection keeps the listener readable, so pause
            // instead of spinning.
            if errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM { pauseAccepting(until: now + 1000) }
            return
        }
        Sockets.configure(descriptor)
        let strangers = connections.filter { $0.phase != .open }
        if strangers.count >= Self.maximumStrangers || connections.count >= Self.maximumConnections {
            guard let oldest = strangers.first else {
                close(descriptor)
                return
            }
            drop(oldest)
        }
        connections.append(Connection(descriptor: descriptor, now: now))
    }

    // MARK: Reading

    func read(_ connection: Connection, now: UInt64) {
        guard connection.phase != .closing else {
            if connection.receive() == nil { drop(connection) }
            return
        }
        guard let bytes = connection.receive() else { return drop(connection) }
        guard !bytes.isEmpty else { return }
        do {
            if connection.phase == .greeting {
                try greet(connection, bytes, now: now)
                return
            }
            connection.channel?.receive(bytes)
            while connection.phase != .closing, let message = try connection.channel?.next(limit: Wire.clientMessageLimit) {
                try handle(try ClientMessage(message), from: connection, now: now)
            }
        } catch {
            // Say nothing: a peer that cannot follow the protocol learns only that it failed.
            drop(connection)
        }
    }

    private func greet(_ connection: Connection, _ bytes: [UInt8], now: UInt64) throws {
        guard let greeting = try connection.takeGreeting(bytes) else { return }
        guard allowHandshake(now: now) else { return drop(connection) }
        var responder = NoiseResponder(identity: identity)
        connection.client = try responder.receive(greeting).client
        let (answer, channel) = try responder.answer()
        connection.channel = channel
        connection.phase = .hello
        connection.queue(answer, now: now)
    }

    private func handle(_ message: ClientMessage, from connection: Connection, now: UInt64) throws {
        if connection.phase == .hello {
            // An unknown client may say hello and nothing else.
            guard case let .hello(_, name, token) = message else { throw WireError.malformed }
            return try admit(connection, name: name, token: token, now: now)
        }
        refreshLists(now: now)
        guard connection.phase == .open else { return }
        switch message {
        case .hello, .unknown: break
        case let .subscribe(subscription):
            connection.subscription = subscription
            connection.due = subscription.intervals.mapValues { _ in now }
            connection.encoder.reset()
        case let .inspect(request, pid):
            try connection.send(.details(request: request, sampler.details(of: pid)), now: now)
        default: try change(message, for: connection, now: now)
        }
    }

    private func admit(_ connection: Connection, name: String, token: [UInt8]?, now: UInt64) throws {
        let device = DeviceRecord(key: connection.client, name: name.isEmpty ? "Device" : name, pairedAt: Clock.now())
        let known = try store.devices().first { $0.key == device.key }
        // A device that is let in already still spends the token, so the link stops working.
        let redeemed = try token.map { try store.redeem($0, for: device) } ?? false
        guard known != nil || redeemed else {
            try connection.send(.rejected(token == nil ? .notPaired : .badToken), now: now)
            connection.phase = .closing
            return
        }
        if known == nil {
            log("paired with \(device.name)")
        } else if known?.name != device.name {
            try store.authorize(device)
        }
        // Reconnecting after a network change can leave dead connections behind.
        let others = connections.filter { $0 !== connection && $0.phase == .open && $0.client == device.key }
        others.dropLast(Self.maximumPerDevice - 1).forEach(drop)

        connection.phase = .open
        try connection.send(.welcome(sampler.describe(name: self.name, version: Self.version, port: port)), now: now)
        refreshLists(now: now)
    }

    private func change(_ message: ClientMessage, for connection: Connection, now: UInt64) throws {
        let request: UInt64
        var payload: [UInt8] = []
        var succeeded = false
        switch message {
        case let .invite(id):
            request = id
            payload = try store.invite().token
            succeeded = true
        case let .authorize(id, device):
            request = id
            succeeded = try store.authorize(DeviceRecord(key: device.key, name: device.name, pairedAt: Clock.now()))
            if succeeded { log("\(device.name) was let in by another device") }
        case let .revoke(id, key):
            request = id
            try store.revoke(key)
            succeeded = true  // already gone is what the caller wanted
        case let .putHost(id, host):
            request = id
            succeeded = try store.put(host)
        case let .removeHost(id, key):
            request = id
            succeeded = try store.removeHost(key)
        default: return
        }
        try connection.send(.result(request: request, succeeded: succeeded, payload: payload), now: now)
        refreshLists(now: now)
    }
}

private func systemAccept(_ listener: Int32) -> Int32 { accept(listener, nil, nil) }
