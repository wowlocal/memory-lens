import LensDisk
import LensSampling
import LensWire

/// Bound to the authenticated connection and to the exact grant that prepared it.
struct PendingDeletion {
    let plan: DeletionPlan
    let grant: String
    let prepared: UInt64

    func valid(_ ticket: UInt64, grant: String, now: UInt64) -> Bool {
        ticket == plan.preview.ticket && self.grant == grant && now >= prepared + UInt64(DeletionPreview.countdown * 1000)
            && now < prepared + 120_000
    }
}

/// A scan, an unlink or waiting for exit must not hold up the sampler. Only one
/// operation runs at a time. The poll loop owns all connection state.
final class ControlJob: @unchecked Sendable {
    enum Result: Sendable { case answer(ControlReply), prepared(DeletionPlan, String) }
    let request: UInt64
    private var lock = pthread_mutex_t()
    private func synchronized<T>(_ operation: () -> T) -> T {
        pthread_mutex_lock(&lock)
        defer { pthread_mutex_unlock(&lock) }
        return operation()
    }

    deinit { pthread_mutex_destroy(&lock) }
    private var completion: Result?
    private var cancelled = false
    var result: Result? { synchronized { completion } }

    init(request: UInt64, grant: ControlEntry, store: StateStore,
         run: @escaping @Sendable (_ authorized: () -> Bool) throws -> Result) {
        self.request = request
        pthread_mutex_init(&lock, nil)
        if let thread = Threads.start({ [self] in
            let result: Result
            do {
                result = try run {
                    guard !self.synchronized({ self.cancelled }) else { return false }
                    guard let current = try? store.controlGrant(grant.scope, for: grant.client) else { return false }
                    return current.instance != nil && current.instance == grant.instance && current.root == grant.root
                }
            } catch let reason as ControlFailure {
                result = .answer(.failure(reason))
            } catch {
                result = .answer(.failure(.failed))
            }
            synchronized { completion = result }
        }) {
            pthread_detach(thread)
        } else {
            completion = .answer(.failure(.failed))
        }
    }

    func cancel() { synchronized { cancelled = true } }
}

extension AgentServer {
    /// A disconnected client must not keep an old ticket or capability after reconnecting.
    func publishControl(now: UInt64) {
        let clients = connections.filter { $0.phase == .open && $0.supportsControl }
        guard !clients.isEmpty else { nextControlCheck = nil; return }
        let entries = (try? store.controlEntries()) ?? []
        nextControlCheck = entries.contains(where: { $0.proposal != nil }) ? now + 500 : nil
        for connection in clients {
            let status = entries.status(for: connection.client)
            let pending = ControlScope.allCases.contains { if case .pending = status[$0] { return true }; return false }
            if pending { nextControlCheck = now + 500 }
            if let deletion = connection.deletion {
                let active = entries.first { $0.client == connection.client && $0.scope == .files && $0.decision == .allowed }
                if now >= deletion.prepared + 120_000 || active?.instance != deletion.grant {
                    connection.deletion = nil
                }
            }
            guard status != connection.controlStatus else { continue }
            if status.processes.granted != (connection.controlStatus?.processes.granted ?? false) {
                connection.processes.reset()
                if connection.due[.processes] != nil { connection.due[.processes] = now }
            }
            connection.controlStatus = status
            connection.send(.controlStatus(status), now: now)
        }
    }

    func control(_ command: ControlCommand, request: UInt64, from connection: Connection, now: UInt64) {
        func answer(_ reply: ControlReply) { connection.send(.control(request: request, reply), now: now) }
        guard connection.phase == .open, connection.supportsControl, geteuid() != 0 else { return answer(.failure(.denied)) }
        let client = connection.client
        do {
            if case let .ask(scope) = command {
                // Throttle pop-ups only. A retry after denial gets one fresh, silent
                // request that the owner can still review in the menu.
                if let entry = try store.askForControl(scope, client: client), controlPrompts.take(now: now) {
                    promptControl?(entry.id)
                }
                publishControl(now: now)
                return answer(.done)
            }
            guard controlJob == nil, controlActions.take(now: now) else { return answer(.failure(.busy)) }
            let job: ControlJob
            switch command {
            case .ask: return
            case let .terminate(targets, force):
                let grant = try store.controlGrant(.processes, for: client)
                guard connection.subscription[.processes] != nil else { return answer(.failure(.changed)) }
                let paths = connection.processes.executables(for: targets)
                job = ControlJob(request: request, grant: grant, store: store) { authorized in
                    .answer(ProcessControl.terminate(targets, paths: paths, force: force, authorized: authorized))
                }
            case let .preview(path):
                connection.deletion = nil
                let grant = try store.controlGrant(.files, for: client)
                guard let root = grant.root, let instance = grant.instance else { return answer(.failure(.denied)) }
                guard connections.filter({ $0.deletion != nil }).count < 2 else { return answer(.failure(.busy)) }
                job = ControlJob(request: request, grant: grant, store: store) { authorized in
                    guard authorized() else { throw ControlFailure.denied }
                    let plan = try DeletionPlan(root: root, path: path)
                    guard authorized() else { throw ControlFailure.denied }
                    return .prepared(plan, instance)
                }
            case let .delete(ticket):
                let pending = connection.deletion
                connection.deletion = nil
                let grant = try store.controlGrant(.files, for: client)
                guard let pending, let instance = grant.instance,
                      pending.valid(ticket, grant: instance, now: now), grant.root == pending.plan.root else {
                    return answer(.failure(.expired))
                }
                job = ControlJob(request: request, grant: grant, store: store) { authorized in
                    try pending.plan.commit(authorized: authorized)
                    return .answer(.done)
                }
            }
            controlJob = (connection, job)
        } catch let reason as ControlFailure { answer(.failure(reason)) }
        catch { answer(.failure(.denied)) }
    }

    func finishControl(now: UInt64) {
        if let deadline = nextControlCheck, now >= deadline { refreshLists(now: now) }
        guard let (connection, job) = controlJob, let result = job.result else { return }
        controlJob = nil
        guard connection.phase == .open, connections.contains(where: { $0 === connection }) else { return }
        let reply: ControlReply
        switch result {
        case let .prepared(plan, grant):
            connection.deletion = PendingDeletion(plan: plan, grant: grant, prepared: now)
            reply = .preview(plan.preview)
        case let .answer(answer):
            reply = answer
            processCache = nil
            systemCache = nil
            unheardDisks.removeAll()
            if case let .processes(results) = answer {
                log("remote process request: \(results.count) targets, \(results.values.filter { $0 == .exited }.count) exited")
            } else if case .done = answer {
                log("remote deletion completed")
            }
        }
        connection.send(.control(request: job.request, reply), now: now)
    }
}
