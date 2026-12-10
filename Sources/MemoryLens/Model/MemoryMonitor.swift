import Foundation
import MemoryLensCore

struct SwapPoint: Sendable {
    /// Rates are measured over the interval from startTime to time.
    let startTime: TimeInterval
    let time: TimeInterval
    let rates: SwapActivity
}

/// Drives sampling. System counters are read on the main thread (a few microseconds);
/// process sampling runs on a background queue. Everything stops while the window is hidden.
@MainActor
final class MemoryMonitor {
    static let systemInterval: TimeInterval = 2
    static let processInterval: TimeInterval = 3
    static let privilegedInterval: TimeInterval = 20
    static let swapHistoryDuration: TimeInterval = 120

    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)?
    var onProcesses: ((Result<ProcessSnapshot, any Error>, _ privilegedError: String?) -> Void)?

    private(set) var system: SystemMemory?
    private(set) var swapHistory: [SwapPoint] = []
    private var previousSwapSample: SystemMemory?

    private let samplingQueue = DispatchQueue(label: "memory-lens.processes", qos: .utility)
    private let privilegedQueue = DispatchQueue(label: "memory-lens.privileged", qos: .background)
    private let sampler = ProcessSampler()
    private var timers: [any DispatchSourceTimer] = []
    private var lastPrivilegedRun: Date = .distantPast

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
            makeTimer(queue: samplingQueue, interval: Self.processInterval, leeway: .milliseconds(400)) { [weak self] in
                self?.sampleProcessesOnQueue()
            },
        ]
        // Privileged data changes slowly; only re-read it when it is stale.
        let sincePrivileged = Date().timeIntervalSince(lastPrivilegedRun)
        let firstPrivileged = max(0, Self.privilegedInterval - sincePrivileged)
        timers.append(makeTimer(
            queue: privilegedQueue, interval: Self.privilegedInterval,
            leeway: .seconds(2), delay: firstPrivileged
        ) { [weak self] in
            self?.samplePrivilegedOnQueue()
        })
    }

    private func stop() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
        previousSwapSample = nil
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
            onSystem?(nil, swapHistory)
            return
        }
        system = sample
        if let previous = previousSwapSample {
            let elapsed = sample.uptime - previous.uptime
            if elapsed >= 1 {
                // After a stall, start a new interval instead of averaging across the gap.
                if elapsed <= 3 * Self.systemInterval,
                   let rates = SwapActivity(previous: previous, current: sample) {
                    swapHistory.append(SwapPoint(startTime: previous.uptime, time: sample.uptime, rates: rates))
                }
                previousSwapSample = sample
            }
        } else {
            previousSwapSample = sample
        }
        let cutoff = sample.uptime - Self.swapHistoryDuration
        swapHistory.removeAll { $0.time < cutoff }
        onSystem?(sample, swapHistory)
    }

    // MARK: Processes

    private func sampleProcesses() {
        samplingQueue.async { [weak self] in self?.sampleProcessesOnQueue() }
    }

    private func samplePrivileged() {
        privilegedQueue.async { [weak self] in self?.samplePrivilegedOnQueue() }
    }

    private nonisolated func sampleProcessesOnQueue() {
        let result = Result { try sampler.sample() }
        let privilegedError = sampler.privilegedError
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onProcesses?(result, privilegedError) }
        }
    }

    private nonisolated func samplePrivilegedOnQueue() {
        let result = Result { try PrivilegedReader.read() }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.lastPrivilegedRun = Date() }
        }
        samplingQueue.async { [weak self] in
            guard let self else { return }
            sampler.updatePrivileged(result)
            sampleProcessesOnQueue()
        }
    }
}
