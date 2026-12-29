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
        // A live capacity counter needs only the system topic. Older agents
        // apply a multi-GiB threshold to coarse overview updates.
        guard !topics.isEmpty else { return Demand(intervals: [.system: .seconds(5)]) }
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
    /// Specific to this connection and device. An older or read-only agent sends no status.
    package internal(set) var control: ControlStatus? {
        didSet { if oldValue != control { onControl?() } }
    }
    package internal(set) var sample: SystemSample?
    /// Keep a dimmed reading through a disconnect, but never count it as
    /// live just because the next handshake has already completed.
    private var receivedSample = false
    package var hasLiveReading: Bool { isOnline && receivedSample }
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
    @ObservationIgnored package var onControl: (() -> Void)?

    @ObservationIgnored var link: AgentLink?
    @ObservationIgnored var demand = Demand() {
        didSet {
            guard demand != oldValue else { return }
            if demand.intervals.isEmpty { invalidatePendingReadings() }
            subscribe()
        }
    }
    @ObservationIgnored var fillsGaps = false { didSet { if fillsGaps != oldValue { fillGap() } } }
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var accessRequest: Task<Void, Never>?
    @ObservationIgnored var lastMessage = ContinuousClock.now
    @ObservationIgnored var requests: [UInt64: CheckedContinuation<AgentMessage, any Error>] = [:]
    @ObservationIgnored var nextRequest: UInt64 = 1
    /// Grows when sizes of folders were counted again.
    @ObservationIgnored package var diskStamp = 0
    /// A manual refresh or a new connection invalidates view-specific data
    /// such as the mount list, which is not part of the system stream.
    package internal(set) var refreshID = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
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
    package var hasPendingDiskRequest: Bool { browsing != nil }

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

    package func refresh() {
        guard isOnline, !demand.intervals.isEmpty else { return }
        subscribe()
        refreshID &+= 1
    }

    /// Keep a pull-to-refresh visible until the agent answers. A pull can
    /// itself hold the drawing gate, so acknowledge receipt before rendering.
    func refreshAndWait() async {
        guard isOnline, !demand.intervals.isEmpty, link != nil, !Task.isCancelled else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(3))
            self?.refreshWaiters.removeValue(forKey: id)?.resume()
        }
        defer { timeout.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { completion in
                let first = refreshWaiters.isEmpty
                refreshWaiters[id] = completion
                if first { refresh() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.refreshWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    func finishRefresh() {
        guard !refreshWaiters.isEmpty else { return }
        let waiting = refreshWaiters.values
        refreshWaiters = [:]
        waiting.forEach { $0.resume() }
    }

    func invalidatePendingReadings() {
        generation &+= 1
        receivedSample = false
        finishRefresh()
    }

    /// A paused scroll can outlive a session. Discard delayed values from
    /// the previous connection, even if the same host is already back online.
    func publish(key: String? = nil, gate: StillGate = .shared, _ apply: @escaping (RemoteMachine) -> Void) {
        let session = generation
        gate.perform(key: key) { [weak self] in
            guard let self, self.generation == session else { return }
            apply(self)
        }
    }

    func record(_ sample: SystemSample) {
        self.sample = sample
        if !receivedSample { receivedSample = true }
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
        publish(key: "processes " + id, gate: gate) { machine in
            machine.snapshot = snapshot
            machine.onProcesses?()
        }
    }

    func change(to state: State) {
        guard state != self.state else { return }
        self.state = state
        if state != .online { control = nil }
        onState?()
    }
}
