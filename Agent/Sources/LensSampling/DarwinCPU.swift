#if os(macOS)
import Darwin
import LensWire

/// Reconcile the process list with XNU's per-processor and expired-task counters.
/// Only used for a CPU screen. All the quantities below are cumulative nanoseconds.
struct DarwinCPU {
    struct Time {
        let total: UInt64
        let system: UInt64

        init(total: UInt64, system: UInt64) {
            self.total = total
            self.system = system
        }

        init(userTicks: UInt64, systemTicks: UInt64) {
            self.init(total: KernelProcesses.nanoseconds(userTicks &+ systemTicks),
                      system: KernelProcesses.nanoseconds(systemTicks))
        }
    }

    struct Task {
        let name: String
        let parent: Int32
        /// Microseconds since the epoch. Foreign processes often lack this.
        let birth: UInt64?
        let time: Time
        /// Lifetime CPU of children already reaped by this parent.
        let children: UInt64?
    }

    struct Sample {
        let time: UInt64
        let wall: UInt64
        let ticks: ProcText.CPUTicks
        let cores: Int
        let expired: Time
        let tasks: [Int32: Task]
    }

    struct Result {
        let rates: [Int32: UInt64]
        let attribution: CPUAttribution
    }

    private var previous: Sample?

    mutating func read(_ records: [KernelProcess], foreign: [Int32: UInt64], system: [Int32: UInt64]) -> Result? {
        let now = Clock.monotonic(), ticks = DarwinCounters.cpu()
        var date = timeval()
        guard ticks.count > 1, let expired = DarwinCounters.expiredCPU(), gettimeofday(&date, nil) == 0 else {
            previous = nil
            return nil
        }
        let wall = UInt64(date.tv_sec) * 1_000_000 + UInt64(date.tv_usec)
        var tasks: [Int32: Task] = [:]
        tasks.reserveCapacity(records.count)
        for entry in records where entry.pid > 0 {
            guard let all = entry.cpuNanoseconds ?? foreign[entry.pid],
                  let kernel = entry.systemNanoseconds ?? system[entry.pid] else { continue }
            tasks[entry.pid] = Task(name: entry.path ?? entry.name, parent: entry.parent, birth: entry.started,
                                    time: .init(total: all, system: kernel),
                                    children: entry.started == nil ? nil : KernelProcesses.childTime(entry.pid))
        }
        // A missing ps sample must not turn every foreign process into an exit.
        guard tasks[1] != nil, tasks.count * 100 >= records.count * 98 else { return nil }
        return update(Sample(time: now, wall: wall, ticks: ticks[0], cores: ticks.count - 1, expired: expired, tasks: tasks))
    }

    mutating func update(_ sample: Sample) -> Result? {
        defer { previous = sample }
        guard let old = previous, sample.time > old.time, sample.time - old.time <= CPURates.maximumAge,
              sample.cores == old.cores, sample.ticks.total > old.ticks.total,
              sample.ticks.busy >= old.ticks.busy, sample.ticks.system >= old.ticks.system,
              sample.expired.total >= old.expired.total, sample.expired.system >= old.expired.system else { return nil }
        let elapsed = sample.time - old.time
        let scale = Double(sample.cores) * 1000 / Double(sample.ticks.total - old.ticks.total)
        let busy = UInt64((Double(sample.ticks.busy - old.ticks.busy) * scale).rounded())
        let system = UInt64((Double(sample.ticks.system - old.ticks.system) * scale).rounded())
        func rate(_ nanos: UInt64) -> UInt64 { UInt64((Double(nanos) / (Double(elapsed) * 1000)).rounded()) }
        func minus(_ whole: UInt64, _ part: UInt64) -> UInt64 { whole - min(whole, part) }
        // Wall-clock corrections can make an old process look new.
        let stable = abs(Double(sample.wall) - Double(old.wall) - Double(elapsed) * 1000) < 100_000
        var rates: [Int32: UInt64] = [:], children: [Int32: UInt64] = [:]
        var liveSystem: UInt64 = 0
        for (pid, task) in sample.tasks {
            if let prior = old.tasks[pid], task.birth == prior.birth {
                guard task.time.total >= prior.time.total else { continue }
                rates[pid] = rate(task.time.total - prior.time.total)
                liveSystem += minus(task.time.system, prior.time.system)
                if let recent = task.children, let earlier = prior.children, recent > earlier {
                    children[pid] = recent - earlier
                }
            } else if stable, let born = task.birth, born >= old.wall, born <= sample.wall {
                // It started inside this window. All its CPU time belongs here.
                rates[pid] = rate(task.time.total)
                liveSystem += task.time.system
                if let reaped = task.children, reaped > 0 { children[pid] = reaped }
            }
        }

        var exits = sample.expired.total - old.expired.total
        var exitSystem = sample.expired.system - old.expired.system
        // The global counter gets the *whole lifetime* at exit. Remove the part we
        // had seen before this interval. A parent's child counter also includes descendants.
        for (pid, task) in old.tasks where sample.tasks[pid] == nil || sample.tasks[pid]?.birth != task.birth {
            exits = minus(exits, task.time.total)
            exitSystem = minus(exitSystem, task.time.system)
            guard !children.isEmpty else { continue }
            var ancestor = task.parent, hops = 0
            while ancestor > 1, hops < 64, let parent = old.tasks[ancestor] {
                if let current = sample.tasks[ancestor], current.birth == parent.birth {
                    if let delta = children[ancestor] {
                        children[ancestor] = minus(minus(delta, task.time.total), task.children ?? 0)
                    }
                    break
                }
                ancestor = parent.parent
                hops += 1
            }
        }
        let rest = minus(busy, rates.values.reduce(0, +))
        // ps deliberately skips PID 0. Only system-mode time outside the accounted
        // processes can be kernel work. This is an estimate, never a measured PID.
        let kernel = min(rest, minus(system, rate(liveSystem) + rate(exitSystem)))
        let exited = min(rest - kernel, rate(exits))
        let measured = children.mapValues(rate)
        // Large jumps from delayed reaping cannot reliably be assigned to this interval.
        let parents = measured.values.reduce(0, +) <= rate(exits) + 10
            ? ProgramNames.top(measured, sample.tasks.mapValues(\.name)) : []
        return Result(rates: rates, attribution: CPUAttribution(busy: busy, exited: exited, kernel: kernel, parents: parents))
    }
}
#endif
