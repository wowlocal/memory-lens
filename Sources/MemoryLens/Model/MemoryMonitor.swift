import Foundation
import MemoryLensCore

struct SwapPoint: Sendable {
    /// Rates are measured over the interval from startTime to time.
    let startTime: TimeInterval
    let time: TimeInterval
    let rates: SwapActivity
}

/// Where a window gets its readings: this Mac or an agent on another machine.
@MainActor
protocol MachineMonitor: AnyObject {
    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)? { get set }
    var onProcesses: ((Result<ProcessSnapshot, any Error>, _ privilegedError: String?) -> Void)? { get set }
    var system: SystemMemory? { get }
    var isActive: Bool { get set }
    var terms: MemoryTerms { get }
    /// Processes can be ended and files shown in Finder only on this Mac.
    var isLocal: Bool { get }
    func refreshNow()
    func inspect(_ pid: Int32) async -> ProcessInspection?
}

/// Turns running swap totals into rates for the chart.
@MainActor
struct SwapHistory {
    private(set) var points: [SwapPoint] = []
    private var previous: SystemMemory?

    mutating func add(_ sample: SystemMemory) {
        if let previous {
            let elapsed = sample.uptime - previous.uptime
            if elapsed >= 1 {
                // After a stall, start a new interval instead of averaging across the gap.
                if elapsed <= 3 * MemoryMonitor.systemInterval,
                   let rates = SwapActivity(previous: previous, current: sample) {
                    points.append(SwapPoint(startTime: previous.uptime, time: sample.uptime, rates: rates))
                }
                self.previous = sample
            }
        } else {
            previous = sample
        }
        let cutoff = sample.uptime - MemoryMonitor.swapHistoryDuration
        points.removeAll { $0.time < cutoff || $0.time > sample.uptime }
    }

    mutating func pause() { previous = nil }
}

/// Drives sampling. System counters are read on the main thread (a few microseconds);
/// process sampling runs on a background queue. Everything stops while the window is hidden.
@MainActor
final class MemoryMonitor: MachineMonitor {
    static let systemInterval: TimeInterval = 2
    static let processInterval: TimeInterval = 3
    static let privilegedInterval: TimeInterval = 20
    static let swapHistoryDuration: TimeInterval = 120

    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)?
    var onProcesses: ((Result<ProcessSnapshot, any Error>, _ privilegedError: String?) -> Void)?

    private(set) var system: SystemMemory?
    private var swapHistory = SwapHistory()
    let terms = MemoryTerms.mac
    let isLocal = true

    func inspect(_ pid: Int32) async -> ProcessInspection? {
        await Task.detached(priority: .utility) { ProcessInspection.read(pid: pid) }.value
    }

    private let samplingQueue = DispatchQueue(label: "memory-lens.processes", qos: .utility)
    private let privilegedQueue = DispatchQueue(label: "memory-lens.privileged", qos: .background)
    private let sampler = ProcessSampler()
    private var timers: [any DispatchSourceTimer] = []
    private var lastPrivilegedRun: Date = .distantPast
    /// Running `top` this often keeps it at one percent of a core, whatever the machine.
    private var privilegedPause = MemoryMonitor.privilegedInterval

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            isActive ? start() : stop()
        }
    }

    func refreshNow() {
        sampleSystem()
        sampleProcesses()
        samplePrivileged()
    }

    private func start() {
        timers = [
            makeTimer(queue: .main, interval: Self.systemInterval, leeway: .milliseconds(150)) { [weak self] in
                MainActor.assumeIsolated { self?.sampleSystem() }
            },
            makeTimer(queue: samplingQueue, interval: Self.processInterval, leeway: .milliseconds(400),
                      delay: Self.processInterval) { [weak self] in
                self?.sampleProcessesOnQueue(everything: false)
            },
        ]
        // What was on screen before may be old, so begin with a complete sample.
        sampleProcesses()
        // Privileged data changes slowly; only re-read it when it is stale.
        let sincePrivileged = Date().timeIntervalSince(lastPrivilegedRun)
        let firstPrivileged = max(0, Self.privilegedInterval - sincePrivileged)
        timers.append(makeTimer(
            queue: privilegedQueue, interval: Self.privilegedInterval,
            leeway: .seconds(2), delay: firstPrivileged
        ) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.samplePrivilegedIfDue() } }
        })
    }

    private func stop() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
        swapHistory.pause()
    }

    private nonisolated func makeTimer(
        queue: DispatchQueue, interval: TimeInterval, leeway: DispatchTimeInterval,
        delay: TimeInterval = 0, handler: @escaping @Sendable () -> Void
    ) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, repeating: interval, leeway: leeway)
        timer.setEventHandler(handler: handler)
        timer.resume()
        return timer
    }

    // MARK: System

    private func sampleSystem() {
        guard let sample = SystemMemory.read() else {
            onSystem?(nil, swapHistory.points)
            return
        }
        system = sample
        swapHistory.add(sample)
        onSystem?(sample, swapHistory.points)
    }

    // MARK: Processes

    private func sampleProcesses() {
        samplingQueue.async { [weak self] in self?.sampleProcessesOnQueue() }
    }

    private func samplePrivileged() {
        privilegedQueue.async { [weak self] in self?.samplePrivilegedOnQueue() }
    }

    private func samplePrivilegedIfDue() {
        guard isActive, Date().timeIntervalSince(lastPrivilegedRun) >= privilegedPause - 2 else { return }
        samplePrivileged()
    }

    private nonisolated func sampleProcessesOnQueue(everything: Bool = true) {
        let result = Result { try sampler.sample(everything: everything) }
        let privilegedError = sampler.privilegedError
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onProcesses?(result, privilegedError) }
        }
    }

    private nonisolated func samplePrivilegedOnQueue() {
        let before = PrivilegedReader.timeSpent()
        let result = Result { try PrivilegedReader.read() }
        let cost = PrivilegedReader.timeSpent() - before
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.lastPrivilegedRun = Date()
                self?.privilegedPause = max(Self.privilegedInterval, cost * 100)
            }
        }
        samplingQueue.async { [weak self] in
            guard let self else { return }
            sampler.updatePrivileged(result)
            sampleProcessesOnQueue()
        }
    }
}
