import LensDisk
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
        guard connection.phase != .closing, connection.phase != .introducing else {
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
            while connection.phase != .closing, let record = try connection.channel?.next(limit: Wire.clientMessageLimit) {
                if connection.phase == .unconfirmed { confirm(connection) }
                for message in try Envelope.open(record, limit: Wire.clientMessageLimit) {
                    try handle(try ClientMessage(message), from: connection, now: now)
                }
            }
        } catch {
            // Say nothing: a peer that cannot follow the protocol learns only that it failed.
            drop(connection)
        }
    }

    /// Answers a greeting. Whoever wrote it knows this agent's key, so it may learn why it is
    /// turned away; everybody else gets silence.
    private func greet(_ connection: Connection, _ bytes: [UInt8], now: UInt64) throws {
        guard let greeting = try connection.takeGreeting(bytes) else { return }
        guard allowHandshake(now: now) else { return drop(connection) }
        if greeting == Introduction.request { return introduce(connection, now: now) }
        var responder = NoiseResponder(identity: identity)
        let (payload, client) = try responder.receive(greeting)
        guard case let .hello(_, name, token, known) = try ClientMessage(payload) else { throw WireError.malformed }
        connection.client = client

        var messages: [[UInt8]]
        if let rejection = try admit(client, name: name, token: token) {
            messages = [AgentMessage.rejected(rejection).encoded()]
            connection.phase = .closing
        } else {
            connection.phase = .unconfirmed
            refreshLists(now: now)
            let info = sampler.describe(name: self.name, version: Self.version, port: port)
            messages = [AgentMessage.welcome(info).encoded(), AgentMessage.roster(roster).encoded()]
            connection.rosterSeen = roster
            if Envelope.digest(messages) == known { messages = [AgentMessage.unchanged.encoded()] }
        }
        var sealed = Envelope.seal(messages)
        if sealed.count > Wire.answerLimit - Wire.answerLength {
            // A huge roster follows as a message of its own.
            sealed = Envelope.seal([messages[0]])
            connection.rosterSeen = nil
        }
        let (answer, channel) = try responder.answer(payload: sealed)
        connection.channel = channel
        connection.answer(answer, now: now)
    }

    // MARK: Introductions

    private func introduce(_ connection: Connection, now: UInt64) {
        guard let tailscale, connections.count(where: { $0.phase == .introducing }) < 4,
              let ends = Sockets.ends(of: connection.descriptor),
              let check = OwnerCheck(tool: tailscale, peer: ends.peer, local: ends.local, now: now) else { return drop(connection) }
        connection.phase = .introducing
        connection.ownerCheck = check
    }

    func finishIntroduction(_ connection: Connection, _ output: [UInt8], now: UInt64) {
        switch connection.ownerCheck?.finish(output) {
        case .waiting: return
        case .sameOwner:
            guard let invitation = try? store.invite(lifetime: 60, isAutomatic: true) else { return drop(connection) }
            let host = HostRecord(key: identity.publicKey, name: name, port: port, addresses: Machine.addresses())
            connection.introduce(PairingLink(host: host, token: invitation.token, expiresAt: invitation.expiresAt), now: now)
            connection.phase = .closing
        case .refused, nil: drop(connection)
        }
    }

    /// Nil when the device is let in.
    private func admit(_ key: [UInt8], name: String, token: [UInt8]?) throws -> AgentMessage.Rejection? {
        let device = DeviceRecord(key: key, name: name.isEmpty ? "Device" : name, pairedAt: Clock.now())
        let known = try store.devices().first { $0.key == key }
        // A device that is let in already still spends the token, so the link stops working.
        let redeemed = try token.map { try store.redeem($0, for: device) } ?? false
        guard known != nil || redeemed else { return token == nil ? .notPaired : .badToken }
        if known == nil {
            log("paired with \(device.name)")
        } else if known?.name != device.name {
            try store.authorize(device)
        }
        return nil
    }

    private func confirm(_ connection: Connection) {
        connection.phase = .open
        // Reconnecting after a network change can leave dead connections behind.
        let others = connections.filter { $0 !== connection && $0.phase == .open && $0.client == connection.client }
        others.dropLast(Self.maximumPerDevice - 1).forEach(drop)
    }

    private func handle(_ message: ClientMessage, from connection: Connection, now: UInt64) throws {
        refreshLists(now: now)
        guard connection.phase == .open else { return }
        switch message {
        case .hello, .unknown: break
        case let .subscribe(subscription): connection.subscribe(subscription, now: now)
        case let .inspect(request, pid): connection.send(.details(request: request, sampler.details(of: pid)), now: now)
        case let .disk(request, path, limit, refresh):
            startDisk(connection, request: request, path: path, limit: min(limit, 2_000), refresh: refresh, now: now)
        case let .history(request, isLong, after):
            let points = history?.points(isLong: isLong, after: after) ?? History(minutesPerPoint: isLong ? HistoryKeeper.quarter : 1)
            connection.send(.history(request: request, points), now: now)
        default: try change(message, for: connection, now: now)
        }
    }

    // MARK: Disks

    private func startDisk(_ connection: Connection, request: UInt64, path: String, limit: UInt32, refresh: Bool, now: UInt64) {
        connection.disk = nil  // ends a scan nobody waits for any more
        guard path.isEmpty || path.utf8.first == 47, let program = (try? Service.programPath()) ?? nil else {
            return connection.send(.disk(request: request, .failed), now: now)
        }
        let worker = Helper(path: program, arguments: DiskWorker.arguments(path: path, limit: limit, refresh: refresh), timeout: 3_600_000)
        worker.start(now: now)
        guard worker.isRunning else { return connection.send(.disk(request: request, .failed), now: now) }
        connection.disk = (request, worker, [])
    }

    func continueDisk(_ connection: Connection, now: UInt64) {
        guard var disk = connection.disk else { return }
        let (bytes, isOver) = disk.worker.drain()
        disk.buffer += bytes
        guard let replies = try? DiskWorker.replies(from: &disk.buffer) else {
            connection.disk = nil
            return connection.send(.disk(request: disk.request, .failed), now: now)
        }
        var isAnswered = false
        for reply in replies {
            if case .scanning = reply {
                // A slow connection does without some of the progress.
                if connection.hasOutput { continue }
            } else {
                isAnswered = true
            }
            connection.send(.disk(request: disk.request, reply), now: now)
        }
        if isOver, !isAnswered { connection.send(.disk(request: disk.request, .failed), now: now) }
        connection.disk = isOver || isAnswered ? nil : disk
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
        connection.send(.result(request: request, succeeded: succeeded, payload: payload), now: now)
        refreshLists(now: now)
    }
}

private func systemAccept(_ listener: Int32) -> Int32 { accept(listener, nil, nil) }
