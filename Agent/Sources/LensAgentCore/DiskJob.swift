import LensDisk
import LensWire

/// A look at a folder. It belongs to the machine and not to the connection that asked: a phone
/// that locks its screen in the middle of a long scan finds it further along when it returns.
final class DiskJob {
    struct Listener {
        let connection: Connection
        let request: UInt64
        let limit: UInt32
    }

    let path: String
    let limit: UInt32
    let refresh: Bool
    let worker: Helper
    var listeners: [Listener]
    /// The newest progress. Nil as long as the answer may still come from an earlier scan.
    var progress: DiskReply?
    var buffer: [UInt8] = []

    init(path: String, limit: UInt32, refresh: Bool, worker: Helper, listeners: [Listener]) {
        self.path = path
        self.limit = limit
        self.refresh = refresh
        self.worker = worker
        self.listeners = listeners
    }
}

extension AgentServer {
    /// Without anybody waiting, a further scan takes the place of the oldest.
    private static let maximumDiskJobs = 3
    /// How long a count that finished with nobody listening answers a request for a new one.
    private static let unheardLifetime: UInt64 = 10 * 60_000

    func startDisk(_ connection: Connection, request: UInt64, path: String, limit: UInt32, refresh: Bool, now: UInt64) {
        let before = diskJobs.filter { $0.listeners.contains { $0.connection === connection } }
        leaveDisks(connection)
        if path.isEmpty, refresh {
            // Nobody can count the list of disks again, so this says: stop what I asked for.
            return diskJobs.removeAll { job in job.listeners.isEmpty && before.contains { $0 === job } }
        }
        let listener = DiskJob.Listener(connection: connection, request: request, limit: limit)
        // Sizes from before are there at once, so only a request for new ones waits for a recount.
        if !path.isEmpty, let job = diskJobs.first(where: { $0.path == path && $0.progress != nil && (refresh || !$0.refresh) }) {
            job.listeners.append(listener)
            if let progress = job.progress { connection.send(.disk(request: request, progress), now: now) }
            return
        }
        unheardDisks = unheardDisks.filter { now < $0.value + Self.unheardLifetime }
        let isDone = unheardDisks.removeValue(forKey: path) != nil
        run(path: path, limit: limit, refresh: refresh && !isDone, for: [listener], now: now)
    }

    /// The connection asked for something else, or is gone. Its scan goes on.
    func leaveDisks(_ connection: Connection) {
        for job in diskJobs { job.listeners.removeAll { $0.connection === connection } }
    }

    private func run(path: String, limit: UInt32, refresh: Bool, for listeners: [DiskJob.Listener], now: UInt64) {
        func fail() { for listener in listeners { listener.connection.send(.disk(request: listener.request, .failed), now: now) } }
        guard path.isEmpty || path.utf8.first == 47 || DiskReply.Origin.list(path) != nil, let program = diskProgram ?? (try? Service.programPath()) ?? nil else { return fail() }
        if diskJobs.count >= Self.maximumDiskJobs, let place = diskJobs.firstIndex(where: \.listeners.isEmpty) { diskJobs.remove(at: place) }
        let worker = Helper(path: program, arguments: DiskWorker.arguments(path: path, limit: limit, refresh: refresh), timeout: 3_600_000)
        worker.start(now: now)
        guard worker.isRunning else { return fail() }
        diskJobs.append(DiskJob(path: path, limit: limit, refresh: refresh, worker: worker, listeners: listeners))
    }

    func continueDisk(_ job: DiskJob, now: UInt64) {
        let (bytes, isOver) = job.worker.drain()
        job.buffer += bytes
        guard let replies = try? DiskWorker.replies(from: &job.buffer) else { return finish(job, with: .failed, now: now) }
        for reply in replies {
            guard case let .scanning(files, allocated, soFar) = reply else { return finish(job, with: reply, now: now) }
            for listener in job.listeners where !listener.connection.hasOutput {
                // A slow connection does without some of the progress.
                listener.connection.send(.disk(request: listener.request, reply), now: now)
            }
            // Not every reply names the folders, and who comes back should see them at once.
            var known = soFar
            if soFar.isEmpty, case let .scanning(_, _, before)? = job.progress { known = before }
            job.progress = .scanning(files: files, allocated: allocated, soFar: known)
        }
        if isOver { finish(job, with: .failed, now: now) }
    }

    func finish(_ job: DiskJob, with reply: DiskReply, now: UInt64) {
        diskJobs.removeAll { $0 === job }
        #if os(macOS)
        if job.path.isEmpty { acceptCapacity(reply, now: now) }
        #endif
        if case .folder = reply, job.progress != nil, job.listeners.isEmpty { unheardDisks[job.path] = now }
        var others: [DiskJob.Listener] = []
        for listener in job.listeners {
            if case .folder = reply, listener.limit != job.limit {
                others.append(listener)
            } else {
                listener.connection.send(.disk(request: listener.request, reply), now: now)
            }
        }
        // They want a longer or shorter list. The scan is kept, so that is quick.
        for listener in others { run(path: job.path, limit: listener.limit, refresh: false, for: [listener], now: now) }
    }
}
