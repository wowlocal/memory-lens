import LensSampling
import LensWire

extension LeaseBook {
    /// Takes a lease, waiting for up to `patience` seconds. The process sleeps until the leases
    /// change, a holder ends or a lease runs out, and then looks once. First come, first served.
    ///
    /// `onWait` hears once who is in the way.
    public func take(_ request: LeaseRequest, for claimant: Claimant, patience: UInt64, onWait: ([Claim]) -> Void = { _ in }) throws -> (answer: LeaseTable.Answer, notices: [Claim]) {
        let deadline = Clock.monotonic() + patience * 1000
        var notices: [Claim] = [], ticket: UInt64?, hasTold = false
        // Watching starts before the first look, so that no change falls in between.
        let watch = patience > 0 ? LeaseWatch(folder: folder) : nil
        while true {
            var isOver = Clock.monotonic() >= deadline
            let answer = try change { table, now -> LeaseTable.Answer in
                // The person may take somebody out of the queue.
                if let ticket, let index = table.claims.firstIndex(where: { $0.id == ticket && $0.state == .revoked }) {
                    notices.append(table.claims.remove(at: index))
                    isOver = true
                }
                notices += table.takeNotices(for: claimant)
                let answer = table.take(request, for: claimant, now: now, id: Self.newID(), ticket: ticket)
                guard case .busy = answer else { return answer }
                if isOver {
                    if let ticket { table.claims.removeAll { $0.id == ticket } }
                } else if ticket == nil || !table.claims.contains(where: { $0.id == ticket }), let me = Processes.key(getpid()) {
                    let id = Self.newID()
                    table.wait(request, for: claimant, process: me, now: now, until: now + patience + 1, id: id)
                    ticket = id
                }
                return answer
            }
            guard case let .busy(blockers) = answer, !isOver, let watch else { return (answer, notices) }
            if !hasTold { onWait(blockers) }
            hasTold = true
            let now = Clock.now(), left = deadline - min(deadline, Clock.monotonic())
            let expiry = blockers.map { $0.expiresAt > now ? ($0.expiresAt - now) * 1000 + 50 : 50 }.min() ?? left
            watch.wait(for: Set(blockers.map(\.owner)), milliseconds: min(left, expiry))
        }
    }
}

/// Sleeps until something happens to the leases.
final class LeaseWatch {
    /// How often to look whether the holders still run, where the system does not report their end.
    static let fallback: UInt64 = 1_000
    /// And when it can, in case an event was lost.
    static let longest: UInt64 = 30_000

    private let folder: String
    private var descriptor: Int32 = -1
    private var watched: Int32 = -1

    init(folder: String) {
        self.folder = folder
        // The first lease ever makes the folder.
        mkdir(folder, 0o700)
        #if canImport(Darwin)
        descriptor = kqueue()
        watched = open(folder, O_EVTONLY | O_CLOEXEC)
        var event = kevent(ident: UInt(max(0, watched)), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: UInt32(NOTE_WRITE), data: 0, udata: nil)
        if watched >= 0 { kevent(descriptor, &event, 1, nil, 0, nil) }
        #else
        descriptor = inotify_init1(Int32(IN_NONBLOCK) | Int32(IN_CLOEXEC))
        watched = inotify_add_watch(descriptor, folder, UInt32(IN_MOVED_TO))
        #endif
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        #if canImport(Darwin)
        if watched >= 0 { close(watched) }
        #endif
    }

    func wait(for holders: Set<ProcessKey>, milliseconds: UInt64) {
        let end = Clock.monotonic() + min(milliseconds, Self.longest)
        let isReported = watch(holders)
        while true {
            // The end of a process may be reported a moment before the process list shows it.
            guard holders.allSatisfy(Processes.isAlive) else { return }
            let now = Clock.monotonic()
            guard now < end, !sleep(isReported ? end - now : min(end - now, Self.fallback)) else { return }
        }
    }

    /// Whether the system will wake us when any of these processes ends.
    private func watch(_ holders: Set<ProcessKey>) -> Bool {
        #if canImport(Darwin)
        holders.reduce(watched >= 0) { isReported, holder in
            var event = kevent(ident: UInt(holder.pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            // A sandbox may forbid it.
            return kevent(descriptor, &event, 1, nil, 0, nil) == 0 && isReported
        }
        #else
        false
        #endif
    }

    /// Whether something was reported.
    private func sleep(_ milliseconds: UInt64) -> Bool {
        #if canImport(Darwin)
        var time = timespec(tv_sec: Int(milliseconds / 1000), tv_nsec: Int(milliseconds % 1000) * 1_000_000), event = kevent()
        guard kevent(descriptor, nil, 0, &event, 1, &time) > 0 else { return false }
        if event.filter == Int16(EVFILT_PROC) { usleep(5_000) }
        return true
        #else
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, Int32(clamping: milliseconds)) > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while read(descriptor, &buffer, buffer.count) > 0 {}
        return true
        #endif
    }
}
