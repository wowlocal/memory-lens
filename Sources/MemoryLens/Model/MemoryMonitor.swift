import Foundation
import MemoryLensCore

struct SwapPoint: Sendable {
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
    static let historyLength = 60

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
        if let previous = previousSwapSample, sample.uptime - previous.uptime >= 1 {
            if let rates = SwapActivity(previous: previous, current: sample) {
                swapHistory.append(SwapPoint(time: sample.uptime, rates: rates))
                if swapHistory.count > Self.historyLength {
                    swapHistory.removeFirst(swapHistory.count - Self.historyLength)
                }
            }
            previousSwapSample = sample
        } else if previousSwapSample == nil {
            previousSwapSample = sample
        }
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
