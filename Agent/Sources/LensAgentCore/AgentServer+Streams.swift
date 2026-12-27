import LensSampling
import LensWire

extension AgentServer {
    static let nvidiaInterval: UInt64 = 4_000
    static let topInterval: UInt64 = 20_000
    /// Readings older than this describe a time nobody was watching.
    static let helperLifetime: UInt64 = 60_000

    // MARK: Lists

    /// Applies changes made to the lists by a client or by a command in a terminal: closes
    /// connections of revoked devices and sends the new lists to the others.
    func refreshLists(now: UInt64) {
        let current = store.fingerprint()
        if current != fingerprint {
            do {
                roster = try store.roster()
                fingerprint = current
            } catch {
                // Without a readable access list nobody can be trusted.
                log("\(error)")
                connections.removeAll()
                return
            }
        }
        let allowed = Set(roster.devices.map(\.key))
        for connection in connections where connection.phase == .open {
            if !allowed.contains(connection.client) {
                connection.phase = .closing
            } else if connection.rosterSeen != roster {
                connection.rosterSeen = roster
                if (try? connection.send(.roster(roster), now: now)) == nil { drop(connection) }
            }
        }
    }

    // MARK: Streams

    func serve(now: UInt64) {
        // Updates due within a moment of each other share one wake-up.
        let horizon = now + 20
        func isDue(_ connection: Connection) -> Bool {
            connection.phase == .open && !connection.hasOutput && connection.due.values.contains { $0 <= horizon }
        }
        guard connections.contains(where: isDue) else { return }
        refreshLists(now: now)
        startHelpers(now: now)
        for connection in connections where isDue(connection) {
            for topic in Topic.allCases {
                guard let due = connection.due[topic], due <= horizon, let interval = connection.subscription[topic] else { continue }
                do {
                    let warm = try send(topic, to: connection, now: now)
                    let wait = UInt64(max(interval, Wire.minimumInterval))
                    // The first sample after a pause has no CPU load yet, so follow up soon.
                    connection.due[topic] = now + (warm ? wait : min(wait, 1_000))
                } catch {
                    drop(connection)
                    break
                }
            }
        }
    }

    /// Returns false when CPU rates still need a second sample.
    private func send(_ topic: Topic, to connection: Connection, now: UInt64) throws -> Bool {
        switch topic {
        case .system:
            if systemCache.map({ now - $0.time > Self.sampleLifetime }) ?? true {
                systemCache = sampler.system().map { (now, $0) }
            }
            guard let sample = systemCache?.sample else { return true }
            try connection.send(.system(sample), now: now)
            return sample.cpu != nil
        case .processes:
            let hadBaseline = processCache.map { now - $0.time < CPUBaseline.lifetime } ?? false
            if processCache.map({ now - $0.time > Self.sampleLifetime }) ?? true {
                processCache = (now, Clock.monotonic(), sampler.processes())
            }
            guard let cache = processCache else { return true }
            try connection.send(.processes(connection.encoder.encode(cache.list, uptimeMilliseconds: cache.uptime)), now: now)
            return hadBaseline
        }
    }

    // MARK: Helpers

    private func startHelpers(now: UInt64) {
        func start(_ helper: Helper?, for topic: Topic, every interval: UInt64) {
            guard let helper, !helper.isRunning, connections.contains(where: { $0.due[topic] != nil }) else { return }
            if let last = helper.lastStart, now < last + interval { return }
            if let last = helper.lastStart, now > last + Self.helperLifetime { forget(helper) }
            helper.start(now: now)
        }
        start(nvidia, for: .system, every: Self.nvidiaInterval)
        start(top, for: .processes, every: Self.topInterval)
    }

    private func forget(_ helper: Helper) {
        if helper === nvidia { sampler.helpers.nvidia = [] } else { sampler.helpers.otherUsers = [:] }
    }

    func finish(_ helper: Helper, now: UInt64) {
        guard let output = helper.collect() else { return }
        let topic: Topic, isFirst: Bool
        if helper === nvidia {
            (topic, isFirst) = (.system, sampler.helpers.nvidia.isEmpty)
            sampler.helpers.nvidia = HelperReadings.parseNvidia(output)
        } else {
            (topic, isFirst) = (.processes, sampler.helpers.otherUsers.isEmpty)
            sampler.helpers.otherUsers = TopText.parse(String(decoding: output, as: UTF8.self))
        }
        // Later readings go out with the next update; the first ones fill a visible gap at once.
        guard isFirst else { return }
        if topic == .system { systemCache = nil } else { processCache = nil }
        for connection in connections where connection.due[topic] != nil { connection.due[topic] = now }
    }
}

enum CPUBaseline {
    static let lifetime: UInt64 = 60_000
}
