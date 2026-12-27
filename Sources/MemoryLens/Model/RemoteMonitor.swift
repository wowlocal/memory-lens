import Foundation
import MemoryLensCore
import MemoryLensFleet

/// Feeds a window from an agent. The fleet owns the connection; this only says what is needed.
@MainActor
final class RemoteMonitor: MachineMonitor {
    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)?
    var onProcesses: ((Result<ProcessSnapshot, any Error>, String?) -> Void)?
    let isLocal = false

    private let machine: RemoteMachine
    private let fleet: Fleet
    private var swapHistory = SwapHistory()

    init(machine: RemoteMachine, fleet: Fleet) {
        self.machine = machine
        self.fleet = fleet
        machine.onSystem = { [weak self] in
            guard let self, let memory = self.machine.memory else { return }
            swapHistory.add(memory)
            onSystem?(memory, swapHistory.points)
        }
        machine.onProcesses = { [weak self] in
            guard let self, let snapshot = self.machine.snapshot else { return }
            onProcesses?(.success(snapshot), nil)
        }
        machine.onState = { [weak self] in
            guard let self, let problem = self.machine.problem else { return }
            swapHistory.pause()
            onSystem?(nil, swapHistory.points)
            onProcesses?(.failure(RemoteError(message: problem)), nil)
        }
    }

    var system: SystemMemory? { machine.memory }
    var terms: MemoryTerms { machine.terms }

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            fleet.opened[machine.id] = isActive ? true : nil
            if !isActive { swapHistory.pause() }
        }
    }

    func refreshNow() { machine.isOnline ? machine.refresh() : fleet.reconnect() }

    func inspect(_ pid: Int32) async -> ProcessInspection? { await machine.inspect(pid).map(ProcessInspection.init) }
}

private struct RemoteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
