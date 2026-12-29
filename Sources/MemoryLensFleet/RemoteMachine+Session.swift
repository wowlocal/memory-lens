import Foundation
import LensWire
import MemoryLensCore

/// Keeps one machine connected for as long as it is wanted.
extension RemoteMachine {
    /// Events the fleet reacts to.
    enum Event { case welcomed(MachineInfo), roster(Roster), refused }

    func start(identity: IdentityKey, deviceName: String, onEvent: @escaping @MainActor (RemoteMachine, Event) -> Void) {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                // A machine that keeps failing stays "offline" between attempts instead of blinking.
                if state == .paused { change(to: .connecting) }
                do {
                    try await session(identity: identity, deviceName: deviceName) { machine, event in
                        failures = 0
                        onEvent(machine, event)
                    }
                } catch {
                    if Task.isCancelled { return }
                    #if os(macOS)
                    // A connection left warm by a hidden window can simply go away.
                    if demand.intervals.isEmpty {
                        worker = nil
                        change(to: .paused)
                        return
                    }
                    #endif
                    change(to: .offline(error as? LinkError ?? .closed))
                    if error as? LinkError == .rejected(.notPaired) { onEvent(self, .refused) }
                    // The first failure is often only a changed network. After the second one say so.
                    if failures > 0 { failBrowsing() }
                }
                failures += 1
                // 1, 2, 4 … 30 s, spread out so that many machines do not reconnect in step.
                let seconds = min(30, pow(2, Double(min(failures, 6) - 1))) * Double.random(in: 0.8...1.2)
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        accessRequest?.cancel()
        accessRequest = nil
        disconnect(CancellationError())
        change(to: .paused)
    }

    private func disconnect(_ error: any Error) {
        control = nil
        invalidatePendingReadings()
        recentRead?.cancel()
        recentRead = nil
        recentCheckedMinute = nil
        link?.close()
        link = nil
        roster = nil
        let waiting = requests.values
        requests = [:]
        waiting.forEach { $0.resume(throwing: error) }
    }

    private func session(identity: IdentityKey, deviceName: String,
                         onEvent: @escaping @MainActor (RemoteMachine, Event) -> Void) async throws {
        let hello = ClientMessage.hello(revision: Wire.revision, name: deviceName, token: nil, known: greeting?.digest ?? [])
        let link = try await AgentLink.open(host, over: ssh, preferring: address, identity: identity, hello: hello)
        guard !Task.isCancelled else {
            link.close()
            throw CancellationError()
        }
        self.link = link
        lastMessage = .now
        let watchdog = Task { [weak self] in await self?.watch(link) }
        defer {
            watchdog.cancel()
            if self.link === link { disconnect(LinkError.closed) }
        }

        try await withTaskCancellationHandler {
            for try await update in Self.updates(from: link, cores: greeting?.info.cores) {
                try Task.checkCancellation()
                lastMessage = .now
                switch update {
                case let .message(.welcome(info)):
                    self.info = info
                    enter(link, info, onEvent)
                case .message(.unchanged):
                    guard let greeting else { throw LinkError.protocolViolation }
                    enter(link, greeting.info, onEvent)
                    roster = greeting.roster
                    onEvent(self, .roster(greeting.roster))
                case let .message(.rejected(reason)): throw LinkError.rejected(reason)
                case let .message(.roster(roster)):
                    self.roster = roster
                    if let info {
                        let messages = [AgentMessage.welcome(info).encoded(), AgentMessage.roster(roster).encoded()]
                        greeting = (Envelope.digest(messages), info, roster)
                    }
                    onEvent(self, .roster(roster))
                case let .system(sample):
                    guard demand.intervals[.system] != nil else { continue }
                    publish { $0.record(sample) }
                    finishRefresh()
                case let .snapshot(snapshot):
                    if demand.intervals[.processes] != nil { record(snapshot) }
                case let .message(message):
                    switch message {
                    case let .cores(loads):
                        if demand.intervals[.cores] != nil { publish(key: "cores " + id) { $0.cores = loads } }
                    case let .work(report):
                        guard demand.intervals[.work] != nil else { continue }
                        publish(key: "work " + id) { machine in
                            machine.work = report
                            machine.onWork?()
                        }
                    case let .disk(request, reply):
                        guard let browsing, browsing.request == request else { break }
                        if case .scanning = reply {
                            publish(key: "disk " + id) { machine in
                                if let browsing = machine.browsing, browsing.request == request { browsing.handler(reply) }
                            }
                        } else {
                            self.browsing = nil
                            browsing.handler(reply)
                        }
                    case let .controlStatus(status):
                        control = status
                    case let .details(request, _), let .result(request, _, _), let .history(request, _), let .control(request, _):
                        requests.removeValue(forKey: request)?.resume(returning: message)
                    default: break
                    }
                }
            }
        } onCancel: { link.close() }
        throw LinkError.closed
    }

    private func enter(_ link: AgentLink, _ info: MachineInfo, _ onEvent: @MainActor (RemoteMachine, Event) -> Void) {
        address = link.address
        change(to: .online)
        refreshID &+= 1
        subscribe()
        fillGap()
        if browsing != nil { sendBrowsing() }
        onEvent(self, .welcomed(info))
    }

    enum Update: Sendable { case message(AgentMessage), system(SystemSample), snapshot(ProcessSnapshot) }

    /// Rebuilds process lists away from the main thread.
    private nonisolated static func updates(from link: AgentLink, cores: Int?) -> AsyncThrowingStream<Update, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                var decoder = ProcessFrameDecoder(), system = SystemFrameDecoder()
                var paths: [String: ProcessSnapshot.PathClass] = [:]
                var graphics: [Int32: UInt64] = [:]
                var cores = cores, latest: SystemSample?
                do {
                    for try await message in link.messages {
                        do {
                            switch message {
                            case let .system(update):
                                let sample = try system.apply(update)
                                latest = sample
                                continuation.yield(.system(sample))
                                continue
                            case let .processes(update):
                                try decoder.apply(update)
                            case let .graphics(loads):
                                graphics = loads
                            default:
                                if case let .welcome(info) = message { cores = info.cores }
                                continuation.yield(.message(message))
                                continue
                            }
                        } catch {
                            throw LinkError.protocolViolation
                        }
                        let records = decoder.processes.map { ProcessRecord($0, graphics: graphics[$0.pid]) }
                        if var snapshot = try? ProcessSnapshot.build(records, pathCache: &paths) {
                            snapshot.attribution = decoder.attribution
                            continuation.yield(.snapshot(latest.map { snapshot.reconciled(with: $0, cores: cores) } ?? snapshot))
                        }
                    }
                    continuation.finish()
                } catch {
                    link.close()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Closes a connection that went silent, as after a phone moved to another network.
    private func watch(_ link: AgentLink) async {
        while !Task.isCancelled, self.link === link {
            // Before the welcome, and with nothing subscribed, only the handshake is timed.
            guard let patience = state == .online ? demand.patience : .seconds(10) else {
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            let silence = ContinuousClock.now - lastMessage
            if silence > patience { return link.close(LinkError.timedOut) }
            try? await Task.sleep(for: patience - silence + .milliseconds(50))
        }
    }

    // MARK: Requests

    func request(timeout: Duration = .seconds(10), _ make: (UInt64) -> ClientMessage) async throws -> AgentMessage {
        guard state == .online, let link else { throw LinkError.closed }
        let id = nextRequest
        nextRequest += 1
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.requests.removeValue(forKey: id)?.resume(throwing: LinkError.timedOut)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            requests[id] = continuation
            link.send(make(id))
        }
    }

    /// True when the agent made the change.
    func perform(_ make: (UInt64) -> ClientMessage) async -> Bool {
        guard case .result(_, true, _)? = try? await request(make) else { return false }
        return true
    }

    #if os(macOS)
    package func showSnapshotReview() async -> Bool {
        guard isOnline, system == .macOS, let info,
              info.agentVersion.compare("2.8", options: .numeric) != .orderedAscending else { return false }
        return await perform { .showSnapshotReview(request: $0) }
    }
    #endif

    /// Reads one process on request. Nil when it is gone or the machine does not answer.
    package func inspect(_ pid: Int32) async -> ProcessDetails? {
        guard case let .details(_, details)? = try? await request({ .inspect(request: $0, pid: pid) }) else { return nil }
        return details
    }

    // MARK: History and disks

    /// Fetches the points recorded since the last call.
    package func updateHistory(isLong: Bool) async {
        guard !isOutdated else { return }
        let last = (isLong ? month : day).points.last?.minute ?? 0
        guard case let .history(_, news)? = try? await request({ .history(request: $0, isLong: isLong, after: last) }), !news.points.isEmpty else { return }
        if isLong { month.append(news) } else { day.append(news) }
    }

    /// CPU and GPU share a minute record. Multiple windows can ask for the same
    /// gap at once, or switch between charts before the next point is due.
    package func updateRecent() async {
        guard isOnline, !isOutdated, let link else { return }
        if let recentRead { return await recentRead.value }
        // HistoryKeeper records just after the minute boundary.
        let minute = UInt32(max(0, (Date.now.timeIntervalSince1970 - 1) / 60))
        guard minute != recentCheckedMinute else { return }
        let read = Task { [weak self] in
            guard let self, self.link === link, !Task.isCancelled else { return }
            let start = minute - min(minute, 11)
            let last = max(start, recent.points.last?.minute ?? 0)
            guard case let .history(_, news)? = try? await request({ .history(request: $0, isLong: false, after: last) }),
                  self.link === link else { return }
            recentCheckedMinute = minute
            guard !news.points.isEmpty else { return }
            recent.points.removeAll { $0.minute < start }
            recent.append(news)
        }
        recentRead = read
        await read.value
        if self.link === link { recentRead = nil }
    }

    /// Asks what a folder holds, or for the volumes when the path is empty. The handler may hear
    /// several times how a scan goes before the answer. A new request takes the place of the
    /// previous one, whose scan goes on over there.
    package func browse(_ path: String, limit: UInt32 = 500, refresh: Bool = false, handler: @escaping @MainActor (DiskReply) -> Void) {
        #if DEBUG
        if Fleet.isDemo { return demoScan(path, limit: limit, refresh: refresh, handler) }
        #endif
        if case .offline = state { return handler(.failed) }
        browsing = Browsing(request: 0, path: path, limit: limit, refresh: refresh, handler: handler)
        // While connecting, the question waits for the welcome.
        if state == .online { sendBrowsing() }
    }

    private func sendBrowsing() {
        guard let link, !isOutdated else { return failBrowsing() }
        nextRequest += 1
        browsing?.request = nextRequest
        if let browsing { link.send(.disk(request: browsing.request, path: browsing.path, limit: browsing.limit, refresh: browsing.refresh)) }
        nextRequest += 1
    }

    private func failBrowsing() {
        let handler = browsing?.handler
        browsing = nil
        handler?(.failed)
    }

    /// Ends the scan this app is waiting for, unless another device waits for it too.
    package func cancelBrowsing() {
        browsing = nil
        guard state == .online, let link else { return }
        nextRequest += 1
        link.send(.disk(request: nextRequest, path: "", limit: 0, refresh: true))
        nextRequest += 1
    }
}

extension History {
    /// Adds newer points and forgets those beyond the length of the record.
    package mutating func append(_ news: History) {
        guard news.minutesPerPoint == minutesPerPoint else { return }
        let last = points.last?.minute ?? 0
        points += news.points.drop { $0.minute <= last }
        points.removeFirst(max(0, points.count - (minutesPerPoint == 1 ? 1440 : 2880)))
    }
}

extension ProcessSnapshot {
    func reconciled(with sample: SystemSample, cores: Int?) -> ProcessSnapshot {
        guard let memory = SystemMemory(sample)?.physical else { return self }
        return reconciled(with: memory, load: sample.cpuUse.flatMap { use in cores.map { use * Double($0) } })
    }
}
