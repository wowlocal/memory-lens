import LensDisk
import LensSampling
import LensWire
import LensWork

extension AgentServer {
    static let nvidiaInterval: UInt64 = 4_000
    static let topInterval: UInt64 = 20_000
    static let clockInterval: UInt64 = 3_000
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
                nextControlCheck = nil
                for connection in connections {
                    connection.phase = .closing
                    drop(connection)
                }
                return
            }
        }
        let allowed = Set(roster.devices.map(\.key))
        for connection in connections where connection.phase == .open || connection.phase == .unconfirmed {
            if !allowed.contains(connection.client) {
                connection.phase = .closing
                if controlJob?.0 === connection { controlJob?.1.cancel() }
            } else if connection.phase == .open, connection.rosterSeen != roster {
                connection.rosterSeen = roster
                connection.send(.roster(roster), now: now)
            }
        }
        publishControl(now: now)
    }

    // MARK: Streams

    func serve(now: UInt64) {
        // Updates due within a moment of each other share one wake-up.
        let horizon = now + 20
        func isDue(_ connection: Connection) -> Bool {
            connection.phase == .open && !connection.hasOutput && (connection.awaitingHelperUntil ?? 0) <= now
                && connection.due.values.contains { $0 <= horizon }
        }
        if work != nil, !connections.contains(where: { $0.due[.work] != nil }) { (work, workCache) = (nil, nil) }
        guard connections.contains(where: isDue) else { return }
        refreshLists(now: now)
        startHelpers(now: now)
        // All subscribers share one process cache. A memory-only client due on the same
        // tick must not populate it before ps has supplied the CPU client's counters.
        let detailed = connections.contains { $0.subscription[.cores] != nil && $0.subscription[.processes] != nil }
        for connection in connections where isDue(connection) {
            connection.awaitingHelperUntil = nil
            #if os(macOS)
            if let capacity, let due = connection.due[.system], due <= horizon, let sample = freshSystemSample(now: now) {
                if !capacity.isRunning, space.beginIfDue(at: now, sample: sample, refresh: connection.needsCapacityRefresh) {
                    capacity.start(now: now)
                }
                // Avoid flashing a full drive when the first estimate is about
                // to arrive. A slow or failed OS call must not stall monitoring.
                if capacity.isRunning, let start = capacity.lastStart, now < start + 180,
                   connection.needsCapacityRefresh || space.reclaimable(for: sample, at: now) == nil {
                    connection.awaitingHelperUntil = start + 180
                    continue
                }
                connection.needsCapacityRefresh = false
            }
            #endif
            if detailed, let due = connection.due[.processes], due <= horizon,
               let clock, clock.isRunning, let start = clock.lastStart, now < start + 250 {
                connection.awaitingHelperUntil = start + 250
                continue
            }
            for topic in Topic.allCases {
                guard let due = connection.due[topic], due <= horizon, let interval = connection.subscription[topic] else { continue }
                let wait = UInt64(max(interval, Wire.minimumInterval))
                // The first sample after a pause has no CPU load yet, so follow up soon.
                connection.due[topic] = send(topic, to: connection, now: now) ? Self.next(after: now, every: wait) : now + min(wait, 1_000)
            }
        }
    }

    /// Updates fall on multiples of their interval, so that topics and clients with the same
    /// interval share a wake-up, a sample and a packet.
    static func next(after now: UInt64, every interval: UInt64) -> UInt64 {
        let next = (now / interval + 1) * interval
        return next - now < interval / 2 ? next + interval : next
    }

    /// Returns false when CPU rates still need a second sample.
    private func send(_ topic: Topic, to connection: Connection, now: UInt64) -> Bool {
        switch topic {
        case .system:
            guard var sample = freshSystemSample(now: now) else { return true }
            #if os(macOS)
            sample.diskReclaimable = space.reclaimable(for: sample, at: now)
            #endif
            // In detail every sample is a point of a chart. An overview hears only of changes.
            let isCoarse = connection.subscription.isCoarse
            let interval = UInt64(connection.subscription[.system] ?? 0)
            let isBeat = now + interval > connection.lastSent + UInt64(Wire.heartbeat)
            if let frame = connection.system.encode(sample, isCoarse: isCoarse, always: !isCoarse || isBeat) {
                connection.send(.system(frame), now: now)
            }
            return sample.cpu != nil
        case .cores:
            _ = freshSystemSample(now: now)
            guard !sampler.cores.isEmpty else { return false }
            connection.send(.cores(sampler.cores), now: now)
            return true
        case .graphics:
            let hadBaseline = graphicsCache.map { now - $0.time < CPUBaseline.lifetime } ?? false
            if graphicsCache.map({ now - $0.time > Self.sampleLifetime }) ?? true { graphicsCache = (now, sampler.graphicsLoads()) }
            connection.send(.graphics(graphicsCache?.loads ?? [:]), now: now)
            return hadBaseline
        case .processes:
            let hadBaseline = processCache.map { now - $0.time < CPUBaseline.lifetime } ?? false
            let isFresh = processCache.map { now - $0.time <= Self.sampleLifetime && ($0.isComplete || !connection.needsEverything) } ?? false
            if !isFresh {
                let detailed = connections.contains { $0.subscription[.cores] != nil && $0.subscription[.processes] != nil }
                processCache = (now, connection.needsEverything, sampler.processes(everything: connection.needsEverything, accountCPU: detailed))
            }
            guard let cache = processCache else { return true }
            connection.needsEverything = false
            let detail = connection.subscription[.cores] == nil ? nil : sampler.attribution
            if let frame = connection.processes.encode(cache.list, attribution: detail,
                                                       includeStartIDs: connection.controlStatus?.processes.granted == true) {
                connection.send(.processes(frame), now: now)
            }
            return hadBaseline
        case .work:
            if workCache.map({ now - $0.time > Self.sampleLifetime }) ?? true {
                let watch = work ?? WorkWatch()
                work = watch
                workCache = (now, watch.report())
            }
            guard var report = workCache?.report else { return true }
            report.hasGraphicsRates = connection.subscription[.graphics] != nil && sampler.hasGraphicsRates
            guard report != connection.workSeen else { return true }
            connection.workSeen = report
            connection.send(.work(report), now: now)
            return true
        }
    }

    private func freshSystemSample(now: UInt64) -> SystemSample? {
        if systemCache.map({ now - $0.time > Self.sampleLifetime }) ?? true { systemCache = sampler.system().map { (now, $0) } }
        return systemCache?.sample
    }

    // MARK: Helpers

    #if os(macOS)
    /// A volume inventory or a capacity-only worker can both supply the
    /// estimate. A change to it alone matters, even with no change in free blocks.
    func acceptCapacity(_ reply: DiskReply, now: UInt64) {
        guard case let .volumes(volumes, _, _, _) = reply,
              let root = volumes.first(where: { $0.path == "/" }) else { return }
        let previous = systemCache.flatMap { space.reclaimable(for: $0.sample, at: now) }
        space.update(root, at: now)
        guard let sample = systemCache?.sample, space.reclaimable(for: sample, at: now) != previous else { return }
        for connection in connections where connection.due[.system] != nil { connection.due[.system] = now }
    }
    #endif

    private func startHelpers(now: UInt64) {
        func start(_ helper: Helper?, for topic: Topic, every interval: UInt64) {
            guard let helper, !helper.isRunning, connections.contains(where: { $0.due[topic] != nil }) else { return }
            var minimum = max(interval, helper.fairInterval)
            if helper === clock, connections.contains(where: { $0.subscription[.cores] != nil }) {
                guard connections.contains(where: { ($0.due[.processes] ?? .max) <= now + 20 }) else { return }
                // Allow timer jitter and up to 1.5% of one core while inspecting CPU.
                minimum = max(interval - 100, helper.fairInterval * 2 / 3)
            }
            if let last = helper.lastStart, now < last + minimum { return }
            if let last = helper.lastStart, now > last + Self.helperLifetime { forget(helper) }
            helper.start(now: now)
        }
        start(nvidia, for: .system, every: Self.nvidiaInterval)
        start(top, for: .processes, every: Self.topInterval)
        start(clock, for: .processes, every: Self.clockInterval)
    }

    private func forget(_ helper: Helper) {
        #if os(macOS)
        if helper === clock { return sampler.forgetOthers() }
        #endif
        if helper === nvidia { sampler.helpers.nvidia = [] } else { sampler.helpers.otherUsers = [:] }
    }

    func finish(_ helper: Helper, now: UInt64) {
        guard let output = helper.collect() else { return }
        let topic: Topic, isFirst: Bool
        #if os(macOS)
        if helper === capacity {
            for connection in connections { connection.awaitingHelperUntil = nil }
            var bytes = output
            if let reply = try? DiskWorker.replies(from: &bytes).first { acceptCapacity(reply, now: now) }
            return
        }
        if helper === clock {
            for connection in connections { connection.awaitingHelperUntil = nil }
            return sampler.updateOthers(String(decoding: output, as: UTF8.self))
        }
        #endif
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
