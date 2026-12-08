import Foundation
import Observation

@MainActor
@Observable
final class MemoryModel {
    struct SwapPoint: Identifiable {
        let id: TimeInterval
        let rates: SwapActivity
    }

    private(set) var system: SystemMemory?
    private(set) var swapHistory: [SwapPoint] = []
    private(set) var processes: ProcessSnapshot?
    private(set) var refreshingProcesses = false
    private(set) var systemUnavailable = false
    private(set) var processError: String?
    private var previousSwapSample: SystemMemory?

    func refreshSystem() {
        guard let sample = SystemMemory.read() else {
            systemUnavailable = true
            return
        }
        systemUnavailable = false
        system = sample
        if let previous = previousSwapSample {
            guard sample.uptime - previous.uptime >= 1 else { return }
            if let rates = SwapActivity(previous: previous, current: sample) {
                swapHistory.append(SwapPoint(id: sample.uptime, rates: rates))
                if swapHistory.count > 60 {
                    swapHistory.removeFirst(swapHistory.count - 60)
                }
            }
        }
        previousSwapSample = sample
    }

    func refreshProcesses() async {
        guard !refreshingProcesses else { return }
        refreshingProcesses = true
        defer { refreshingProcesses = false }

        do {
            processes = try await Task.detached(priority: .utility) {
                try ProcessSnapshot.read()
            }.value
            processError = nil
        } catch {
            processError = error.localizedDescription
        }
    }

    func monitorSystem() async {
        while !Task.isCancelled {
            refreshSystem()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func monitorProcesses() async {
        while !Task.isCancelled {
            await refreshProcesses()
            try? await Task.sleep(for: .seconds(15))
        }
    }
}
