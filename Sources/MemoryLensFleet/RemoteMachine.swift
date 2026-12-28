import Foundation
import LensWire
import MemoryLensCore
import Observation

/// Names a machine for as long as it keeps its key, whatever its name and addresses are.
package typealias MachineID = String

/// What a machine should be streaming, depending on what is on screen.
struct Demand: Equatable {
    var intervals: [Topic: Duration] = [:]
    /// Only an overview is on screen, so tiny changes need not travel.
    var isCoarse = false

    static func overview(every interval: Duration) -> Demand { Demand(intervals: [.system: interval], isCoarse: true) }

    /// Everything a section shows has one interval, so that it arrives in one packet.
    static func opened(_ section: MachineSection) -> Demand {
        let topics: [Topic] = switch section {
        case .overview, .memory: [.system, .processes]
        case .cpu: [.system, .processes, .cores]
        case .gpu: [.system, .processes, .graphics]
        case .disk: []
        case .agents: [.system, .processes, .graphics, .work]
        }
        guard !topics.isEmpty else { return overview(every: .seconds(15)) }
        return Demand(intervals: Dictionary(uniqueKeysWithValues: topics.map { ($0, .seconds(3)) }))
    }

    var subscription: Subscription { Subscription(intervals.mapValues(\.milliseconds), isCoarse: isCoarse) }

    /// Silence longer than this means the connection is dead.
    var patience: Duration? {
        intervals.values.min().map { interval in
            // An agent with nothing new to say in an overview is silent up to the heartbeat.
            (isCoarse ? max(interval, .milliseconds(Int(Wire.heartbeat))) * 1.5 : interval * 2.5) + .seconds(5)
        }
    }
}

private extension Duration {
    var milliseconds: UInt32 { UInt32(clamping: components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000) }
}

/// Another computer as seen from here: how to reach it, whether it answers and its last readings.
@MainActor @Observable
package final class RemoteMachine: Identifiable {
    package enum State: Equatable, Sendable {
        case paused
        case connecting
        case online
        case offline(LinkError)
    }

    /// One reading kept for the charts.
    package struct HistoryPoint: Sendable {
        /// Seconds on the machine's own clock.
        package let time: TimeInterval
        package let memory: Double
        package let cpu: Double?
        package let gpu: Double?
    }

    package static let historyDuration: TimeInterval = 600

    package nonisolated let id: MachineID
    package internal(set) var host: HostRecord
    package internal(set) var state = State.paused
    package internal(set) var info: MachineInfo?
    package internal(set) var sample: SystemSample?
    package internal(set) var memory: SystemMemory?
    package internal(set) var sampledAt: Date?
    package internal(set) var history: [HistoryPoint] = []
    package internal(set) var snapshot: ProcessSnapshot?
    /// Coding agents and what they hold. Filled while their section is open.
    package internal(set) var work: WorkReport?
    /// Percent by processor core. Filled while the CPU section is open.
    package internal(set) var cores: [UInt8] = []
    /// The recorded past, by minutes and by quarters of an hour.
    package internal(set) var day = History(minutesPerPoint: 1)
    package internal(set) var month = History(minutesPerPoint: 15)
    /// Only the last minutes of the record, for the time when nobody here was watching.
    package internal(set) var recent = History(minutesPerPoint: 1)
    @ObservationIgnored var recentRead: Task<Void, Never>?
    @ObservationIgnored var recentCheckedMinute: UInt32?
    /// The most RAM each program took since connecting.
    @ObservationIgnored package internal(set) var peaks: [ProcessGroup.ID: UInt64] = [:]
    /// The address that worked last. Tried first next time.
    package internal(set) var address: String?
    var roster: Roster?
    /// What the agent said when greeting last time, so that it need not repeat it.
    @ObservationIgnored var greeting: (digest: [UInt8], info: MachineInfo, roster: Roster)?

    /// Called after each reading, for views that are not SwiftUI.
    @ObservationIgnored package var onSystem: (() -> Void)?
    @ObservationIgnored package var onProcesses: (() -> Void)?
    @ObservationIgnored package var onWork: (() -> Void)?
    @ObservationIgnored package var onState: (() -> Void)?

    @ObservationIgnored var link: AgentLink?
    @ObservationIgnored var demand = Demand() { didSet { if demand != oldValue { subscribe() } } }
    @ObservationIgnored var fillsGaps = false { didSet { if fillsGaps != oldValue { fillGap() } } }
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var accessRequest: Task<Void, Never>?
    @ObservationIgnored var lastMessage = ContinuousClock.now
    @ObservationIgnored var requests: [UInt64: CheckedContinuation<AgentMessage, any Error>] = [:]
    @ObservationIgnored var nextRequest: UInt64 = 1
    /// The folder being looked at. Replies to earlier requests are dropped.
    /// Grows when sizes of folders were counted again.
    @ObservationIgnored package var diskStamp = 0
    /// The folder on its way. It survives a lost connection: the scan goes on over there, and
    /// the same question asked again joins it.
    struct Browsing {
        var request: UInt64
        var path: String
        var limit: UInt32
        var refresh: Bool
        var handler: @MainActor (DiskReply) -> Void
    }
    @ObservationIgnored var browsing: Browsing?

    /// Set when this Mac reaches the machine through ssh. Such a machine stays in the list of
    /// this Mac only: other devices have neither its keys nor its configuration.
    package internal(set) var ssh: SSHAddress?

    init(host: HostRecord, address: String? = nil, ssh: SSHAddress? = nil) {
        self.ssh = ssh
        id = Hex.encode(host.key)
        self.host = host
        self.address = address
    }

    package var name: String { host.name.isEmpty ? host.addresses.first ?? "" : host.name }
    package var system: MachineInfo.System { info?.system ?? .other }
    package var isOnline: Bool { state == .online }

    /// Share of RAM that is really taken, file cache not counted.
    package var memoryUse: Double? { memory.map { Double($0.physical.used) / Double($0.physical.total) } }
    /// Agents before 2.1 know neither history nor folders.
    package var isOutdated: Bool { info.map { $0.revision < Wire.diskRevision } ?? false }
    /// Whether the agent there can tell about coding agents. Nil before it answers.
    package var knowsWork: Bool? { info.map { $0.revision >= Wire.workRevision } }
    /// Load of the processor in cores.
    package var coresUsed: Double? { info.flatMap { info in cpuUse.map { $0 * Double(info.cores) } } }
    package var cpuUse: Double? { sample?.cpuUse }
    package var gpuUse: Double? { sample?.gpuUse }

    func subscribe() {
        guard state == .online else { return }
        lastMessage = .now
        link?.send(.subscribe(demand.subscription))
    }

    package func refresh() { subscribe() }

    func record(_ sample: SystemSample) {
        self.sample = sample
        memory = SystemMemory(sample)
        sampledAt = .now
        if let memory, let use = memoryUse {
            // The machine restarted: its clock starts over.
            if let last = history.last, last.time > memory.uptime { history = [] }
            history.append(HistoryPoint(time: memory.uptime, memory: use, cpu: cpuUse, gpu: gpuUse))
            let cutoff = memory.uptime - Self.historyDuration
            if let first = history.firstIndex(where: { $0.time >= cutoff }), first > 0 { history.removeFirst(first) }
        }
        onSystem?()
    }

    /// Dividing the RAM among thousands of processes was done on the way here, off the main thread.
    func record(_ snapshot: ProcessSnapshot, gate: StillGate = .shared) {
        // A peak may be in a reading that never reaches the screen during a long drag.
        for group in snapshot.groups {
            if let size = group.physical { peaks[group.id] = max(peaks[group.id] ?? 0, size) }
        }
        gate.perform(key: "processes " + id) { [weak self] in
            self?.snapshot = snapshot
            self?.onProcesses?()
        }
    }

    func change(to state: State) {
        guard state != self.state else { return }
        self.state = state
        onState?()
    }
}
