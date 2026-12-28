import Foundation
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// Feeds a window from an agent. The fleet owns the connection; this only says what is needed.
@MainActor
final class RemoteMonitor: MachineMonitor {
    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)?
    var onProcesses: ((Result<ProcessSnapshot, any Error>, String?) -> Void)?
    var onWork: (() -> Void)?
    let isLocal = false

    private let machine: RemoteMachine
    private let fleet: Fleet
    private var swapHistory = SwapHistory()

    init(machine: RemoteMachine, fleet: Fleet) {
        self.machine = machine
        self.fleet = fleet
        machine.onSystem = { [weak self] in
            guard let self, isActive, let memory = self.machine.memory else { return }
            swapHistory.add(memory)
            onSystem?(memory, swapHistory.points)
        }
        machine.onProcesses = { [weak self] in
            guard let self, isActive, let snapshot = self.machine.snapshot else { return }
            onProcesses?(.success(snapshot), nil)
        }
        machine.onWork = { [weak self] in
            guard let self, isActive else { return }
            onWork?()
        }
        machine.onState = { [weak self] in
            guard let self, isActive, let problem = self.machine.problem else { return }
            swapHistory.pause()
            onSystem?(nil, swapHistory.points)
            onProcesses?(.failure(RemoteError(message: problem)), nil)
        }
    }

    var system: SystemMemory? { machine.memory }
    var sample: SystemSample? { machine.sample }
    var cores: [UInt8] { machine.cores }
    var coresUsed: Double? { machine.coresUsed }
    var terms: MemoryTerms { machine.terms }

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            fleet.opened[machine.id] = isActive ? section : nil
            if isActive {
                machine.onSystem?()
                machine.onProcesses?()
                machine.onState?()
            } else {
                swapHistory.pause()
            }
        }
    }

    private(set) var section = MachineSection.overview

    func select(_ next: MachineSection, lastReading: Date?) {
        guard next != section else { return }
        section = next
        if isActive { fleet.opened[machine.id] = section }
    }

    var historyProblem: String? {
        machine.isOutdated ? "Агент на этом компьютере нужно обновить: история и диски появились в версии 2.1." : nil
    }

    func reading(_ section: MachineSection) -> ResourceReading { machine.reading(section) }
    func loadBars(_ section: MachineSection) -> LoadBars { machine.loadBars(section) }

    var work: WorkReport? { machine.work }
    func peak(for group: ProcessGroup.ID) -> UInt64? { machine.peaks[group] }
    var workProblem: String? { machine.workProblem }

    func history(isLong: Bool) async -> History {
        await machine.updateHistory(isLong: isLong)
        return isLong ? machine.month : machine.day
    }

    func recentHistory() async -> History {
        await machine.updateRecent()
        return machine.recent
    }

    func browse(_ path: String, refresh: Bool, handler: @escaping @MainActor (DiskReply) -> Void) {
        machine.browse(path, refresh: refresh, handler: handler)
    }

    func cancelBrowsing() { machine.cancelBrowsing() }

    func refreshNow() { fleet.refresh(machine) }

    func inspect(_ pid: Int32) async -> ProcessInspection? { await machine.inspect(pid).map(ProcessInspection.init) }
}

private struct RemoteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
