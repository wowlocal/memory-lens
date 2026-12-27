/// Decides which processes need their memory read again.
///
/// Most processes sleep, and one that has not run since the last sample has not allocated
/// anything. The system can still compress or swap its pages, so sleeping processes are read in
/// turn, a slice per sample, and none is older than `rounds` samples.
struct IdleTracker<Reading> {
    static var rounds: Int { 10 }

    struct Entry {
        /// Tells a process from a later one with the same PID.
        var started: UInt64
        var cpu: UInt64
        var reading: Reading
    }

    private(set) var entries: [Int32: Entry] = [:]
    private var next: [Int32: Entry] = [:]
    private var round = 0

    /// `everything` forces fresh readings, as for a client that has just started to watch.
    mutating func begin(everything: Bool) {
        round = (round + 1) % Self.rounds
        if everything { entries.removeAll(keepingCapacity: true) }
        next.removeAll(keepingCapacity: true)
        next.reserveCapacity(entries.count + 64)
    }

    mutating func reading(for pid: Int32, started: UInt64, cpu: UInt64, _ read: () -> Reading) -> Reading {
        if let known = entries[pid], known.started == started, known.cpu == cpu, Int(pid) % Self.rounds != round {
            next[pid] = known
            return known.reading
        }
        let reading = read()
        next[pid] = Entry(started: started, cpu: cpu, reading: reading)
        return reading
    }

    /// Forgets processes that are gone.
    mutating func end() { swap(&entries, &next) }
}
