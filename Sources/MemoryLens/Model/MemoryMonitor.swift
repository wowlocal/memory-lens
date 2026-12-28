import AppKit
import LensDisk
import LensSampling
import LensWire
import LensWork
import MemoryLensCore
import MemoryLensFleet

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
    var onWork: (() -> Void)? { get set }
    /// Coding agents and leases, read while their section is open.
    var work: WorkReport? { get }
    func peak(for group: ProcessGroup.ID) -> UInt64?
    var system: SystemMemory? { get }
    var sample: SystemSample? { get }
    /// Percent by core, while the CPU section is open.
    var cores: [UInt8] { get }
    /// One resource in words, and its load over the last ten minutes, for the overview.
    func reading(_ section: MachineSection) -> ResourceReading
    func loadBars(_ section: MachineSection) -> LoadBars
    /// Load of the whole processor in cores.
    var coresUsed: Double? { get }
    var isActive: Bool { get set }
    /// What is on screen. Only its readings are taken.
    var section: MachineSection { get }
    func select(_ section: MachineSection, lastReading: Date?)
    var terms: MemoryTerms { get }
    /// Processes can be ended and files shown in Finder only on this Mac.
    var isLocal: Bool { get }
    /// Why there is no recorded history, if there is a reason to tell.
    var historyProblem: String? { get }
    /// Why nothing is known about coding agents, if there is a reason to tell.
    var workProblem: String? { get }
    func refreshNow()
    func inspect(_ pid: Int32) async -> ProcessInspection?
    func history(isLong: Bool) async -> History
    /// At least the last ten minutes of the record.
    func recentHistory() async -> History
    /// Lists a folder, or the volumes for an empty path. A new call takes the place of the
    /// previous one.
    func browse(_ path: String, refresh: Bool, handler: @escaping @MainActor (DiskReply) -> Void)
    /// Ends the scan under way.
    func cancelBrowsing()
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
                if elapsed <= 3 * MemoryMonitor.interval,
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

/// One owner for the sampler's mutable baselines. Reading the GPU registry
/// and the root filesystem must never stall AppKit or wait behind a process scan.
private actor SystemReader {
    private let sampler = HostSampler()
    func read() -> (SystemSample?, [UInt8]) { (sampler.system(), sampler.cores) }
}

/// Both readers stop scheduling work while the window is hidden.
@MainActor
final class MemoryMonitor: MachineMonitor {
    /// Counters and processes are read together, so that the Mac wakes up once for both.
    static let interval: TimeInterval = 3
    static let privilegedInterval: TimeInterval = 20
    static let swapHistoryDuration: TimeInterval = 120

    var onSystem: ((SystemMemory?, [SwapPoint]) -> Void)?
    var onProcesses: ((Result<ProcessSnapshot, any Error>, _ privilegedError: String?) -> Void)?

    var onWork: (() -> Void)?
    private(set) var work: WorkReport?
    private var peaks: [ProcessGroup.ID: UInt64] = [:]
    /// Only read and written on the serial sampling queue.
    private nonisolated(unsafe) var measuredPeaks: [ProcessGroup.ID: UInt64] = [:]
    func peak(for group: ProcessGroup.ID) -> UInt64? { peaks[group] }
    let workProblem: String? = nil

    private(set) var system: SystemMemory?
    private(set) var sample: SystemSample?
    private(set) var cores: [UInt8] = []
    var coresUsed: Double? { sample?.cpu.map { Double($0) / 1000 * Double(ProcessInfo.processInfo.activeProcessorCount) } }
    /// What the overview draws as bars: every reading of the last minutes, and the record of the
    /// agent for the time before.
    private var load: [(time: TimeInterval, cpu: Double?, gpu: Double?)] = []
    private var recorded: [HistoryPoint] = []
    private let host = SystemReader()
    private var systemRead: Task<Void, Never>?
    private var processRead: DispatchWorkItem?
    private var processRevision = 0
    private var space = DiskSpaceCache()
    private var isReadingSpace = false
    var onCapacity: (() -> Void)?
    private var swapHistory = SwapHistory()
    let terms = MemoryTerms.mac
    let isLocal = true

    private let samplingQueue = DispatchQueue(label: "memory-lens.processes", qos: .utility)
    private let privilegedQueue = DispatchQueue(label: "memory-lens.privileged", qos: .background)
    private let sampler = ProcessSampler()
    /// Lives only while its section is open. Touched on the sampling queue alone.
    private nonisolated(unsafe) var workWatch: WorkWatch?
    private var timers: [any DispatchSourceTimer] = []
    private var nextSample: Date = .distantPast
    private var lastPrivilegedRun: Date = .distantPast
    /// Running `top` this often keeps it at one percent of a core, whatever the machine.
    private var privilegedPause = MemoryMonitor.privilegedInterval
    private var worker: DiskProcess?

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            isActive ? start() : stop()
        }
    }

    private(set) var section = MachineSection.overview

    func select(_ next: MachineSection, lastReading: Date?) {
        guard next != section else { return }
        section = next
        guard isActive else { return }
        cancelProcessRead()
        if section == .overview || section == .disk { requestCapacity(refresh: true) }
        if section != .agents { work = nil }
        guard section != .disk else { return }
        // A quick trip through several tabs must not become several full
        // process walks or produce CPU percentages for a 50 ms interval.
        if !Self.canWaitForTimer(lastReading: lastReading, next: nextSample) { sampleProcesses() }
        samplePrivilegedIfDue()
    }

    /// The main timer samples the *current* section. If a usable reading
    /// is visible and a tick is due, do not insert a second, tiny interval.
    static func canWaitForTimer(lastReading: Date?, next: Date, now: Date = .now) -> Bool {
        guard let lastReading else { return false }
        let age = now.timeIntervalSince(lastReading)
        guard age >= 0, age < 2 * interval else { return false }
        return age < interval / 2 || (-0.3...0.6).contains(next.timeIntervalSince(now))
    }

    func reading(_ section: MachineSection) -> ResourceReading {
        sample?.reading(section, cores: ProcessInfo.processInfo.activeProcessorCount) ?? .unknown
    }

    func loadBars(_ section: MachineSection) -> LoadBars {
        let isGPU = section == .gpu, now = Date.now.timeIntervalSince1970
        return LoadBars(
            live: load.compactMap { point in (isGPU ? point.gpu : point.cpu).map { (point.time, $0) } }, until: now,
            recorded: recorded.compactMap { point in (isGPU ? point.gpu : point.cpu).map { (TimeInterval(point.minute) * 60, Double($0) / 1000) } },
            now: now)
    }

    func refreshNow() {
        sampleSystem(refresh: true, everything: true)
        if section != .disk { samplePrivileged() }
    }

    func inspect(_ pid: Int32) async -> ProcessInspection? {
        await Task.detached(priority: .utility) { ProcessInspection.read(pid: pid) }.value
    }

    private func start() {
        Task { recorded = await recentHistory().points.suffix(15) }
        var isFirst = true
        timers = [
            makeTimer(queue: .main, interval: Self.interval, leeway: .milliseconds(300)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isActive else { return }
                    self.nextSample = Date.now.addingTimeInterval(Self.interval)
                    self.sampleSystem(refresh: isFirst, everything: isFirst)
                    isFirst = false
                }
            },
        ]
        // Privileged data changes slowly; only re-read it when it is stale.
        let sincePrivileged = Date().timeIntervalSince(lastPrivilegedRun)
        let firstPrivileged = max(0, Self.privilegedInterval - sincePrivileged)
        timers.append(makeTimer(
            queue: .main, interval: Self.privilegedInterval, leeway: .seconds(2), delay: firstPrivileged
        ) { [weak self] in
            MainActor.assumeIsolated { self?.samplePrivilegedIfDue() }
        })
    }

    private func stop() {
        timers.forEach { $0.cancel() }
        timers.removeAll()
        nextSample = .distantPast
        systemRead?.cancel()
        systemRead = nil
        cancelProcessRead()
        swapHistory.pause()
    }

    private func makeTimer(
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

    private func sampleSystem(refresh: Bool, everything: Bool) {
        systemRead?.cancel()
        systemRead = Task { [weak self, host] in
            guard !Task.isCancelled else { return }
            let (sample, cores) = await host.read()
            guard let self, !Task.isCancelled else { return }
            self.cores = cores
            acceptSystem(sample, refresh: refresh)
            // Attribute RAM and CPU against this interval, never the preceding one.
            if section != .disk { sampleProcesses(everything: everything) }
        }
    }

    private func acceptSystem(_ reading: SystemSample?, refresh: Bool) {
        guard var sample = reading, let memory = SystemMemory(sample) else {
            publishSystem(nil)
            return
        }
        sample.diskReclaimable = space.reclaimable(for: sample, at: sample.uptimeMilliseconds)
        self.sample = sample
        requestCapacity(refresh: refresh)
        system = memory
        let now = Date.now.timeIntervalSince1970
        load.removeAll { $0.time < now - RemoteMachine.historyDuration || $0.time > now }
        load.append((now, sample.cpuUse, sample.gpuUse))
        swapHistory.add(memory)
        publishSystem(memory)
    }

    private func requestCapacity(refresh: Bool) {
        guard isActive, section == .overview || section == .disk, !isReadingSpace, let sample,
              space.beginIfDue(at: Clock.monotonic(), sample: sample, refresh: refresh) else { return }
        isReadingSpace = true
        Task { [weak self] in
            let volume = await Task.detached(priority: .utility) { DiskVolumes.root() }.value
            guard let self else { return }
            isReadingSpace = false
            if let volume { acceptCapacity(volume) }
        }
    }

    /// Completing an estimate is not a new CPU/GPU sample.
    private func acceptCapacity(_ volume: DiskReply.Volume) {
        let now = Clock.monotonic()
        space.update(volume, at: now)
        guard var current = sample, volume.total == current.diskTotal else { return }
        current.diskFree = volume.free
        current.diskReclaimable = space.reclaimable(for: current, at: now)
        guard current != sample else { return }
        sample = current
        StillGate.shared.perform(key: "local disk capacity") { [weak self] in
            guard let self, isActive else { return }
            onCapacity?()
        }
    }

    private func publishSystem(_ memory: SystemMemory?) {
        StillGate.shared.perform(key: "local system") { [weak self] in
            guard let self, isActive else { return }
            onSystem?(memory, swapHistory.points)
        }
    }

    // MARK: Processes

    private func cancelProcessRead() {
        processRead?.cancel()
        processRead = nil
        processRevision &+= 1
    }

    private func sampleProcesses(everything: Bool = true, followUp: Bool = false) {
        cancelProcessRead()
        let revision = processRevision
        let withGraphics = section == .gpu || section == .agents, withWork = section == .agents
        let withOthers = section == .cpu || section == .overview || withWork
        let memory = system?.physical, load = coresUsed, accountCPU = section == .cpu
        let task = DispatchWorkItem { @Sendable [weak self] in
            self?.sampleProcessesOnQueue(everything: everything, withGraphics: withGraphics, withOthers: withOthers,
                                         withWork: withWork, accountCPU: accountCPU, memory: memory, load: load,
                                         revision: revision, followUp: followUp)
        }
        processRead = task
        if followUp {
            samplingQueue.asyncAfter(deadline: .now() + .milliseconds(260), execute: task)
        } else {
            samplingQueue.async(execute: task)
        }
    }

    private func samplePrivileged() {
        privilegedQueue.async { [weak self] in self?.samplePrivilegedOnQueue() }
    }

    private func samplePrivilegedIfDue() {
        // Only memory of other users' processes comes from there.
        guard isActive, section == .memory, Date().timeIntervalSince(lastPrivilegedRun) >= privilegedPause - 2 else { return }
        samplePrivileged()
    }

    private nonisolated func sampleProcessesOnQueue(everything: Bool, withGraphics: Bool, withOthers: Bool, withWork: Bool,
                                                   accountCPU: Bool, memory: PhysicalMemory?, load: Double?, revision: Int, followUp: Bool) {
        let graphics = withGraphics ? sampler.graphicsSample() : nil
        // The first graphics counter is only a baseline. Publishing it as
        // zero would flash an empty list. Take one cancellable follow-up.
        if withGraphics, !withWork, !followUp, graphics == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, revision == self.processRevision, self.isActive else { return }
                self.sampleProcesses(everything: everything, followUp: true)
            }
            return
        }
        // Dividing the RAM among thousands of processes is no work for the main thread.
        let result = Result { () throws -> ProcessSnapshot in
            let raw = try sampler.sample(everything: everything, graphics: graphics ?? [:], withOthers: withOthers, accountCPU: accountCPU)
            return memory.map { raw.reconciled(with: $0, load: load) } ?? raw
        }
        if case let .success(snapshot) = result {
            for group in snapshot.groups {
                if let size = group.physical, size > (measuredPeaks[group.id] ?? 0) { measuredPeaks[group.id] = size }
            }
        }
        let peaks = measuredPeaks
        let work = sampleWorkOnQueue(isWanted: withWork)
        let privilegedError = sampler.privilegedError
        DispatchQueue.main.async { [weak self] in
            // The process callback also redraws the agents. Publish one consistent pair.
            MainActor.assumeIsolated {
                guard let self, revision == self.processRevision else { return }
                self.processRead = nil
                self.peaks = peaks
                StillGate.shared.perform(key: "processes") { [weak self] in
                    guard let self, revision == self.processRevision else { return }
                    self.work = work
                    self.onProcesses?(result, privilegedError)
                }
            }
        }
    }

    private nonisolated func sampleWorkOnQueue(isWanted: Bool) -> WorkReport? {
        guard isWanted else {
            workWatch = nil
            return nil
        }
        let watch = workWatch ?? WorkWatch()
        workWatch = watch
        var report = watch.report()
        report.hasGraphicsRates = sampler.hasGraphicsRates
        return report
    }

    private nonisolated func samplePrivilegedOnQueue() {
        let before = PrivilegedReader.timeSpent()
        let result = Result { try PrivilegedReader.read() }
        let cost = PrivilegedReader.timeSpent() - before
        samplingQueue.async { [weak self] in
            self?.sampler.updatePrivileged(result)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.lastPrivilegedRun = Date()
                    self?.privilegedPause = max(Self.privilegedInterval, cost * 100)
                    if let self, self.isActive, self.section == .memory { self.sampleProcesses(everything: false) }
                }
            }
        }
    }

    // MARK: History and disks

    /// The agent on this Mac records history. Without it there is nothing but the present.
    private var historyFile: URL {
        URL.applicationSupportDirectory.appending(path: "memory-lens-agent/history")
    }

    var historyProblem: String? {
        FileManager.default.fileExists(atPath: historyFile.path) ? nil
            : "Историю записывает агент. Добавьте этот Mac в окне «Компьютеры» (⌘0), и она начнёт копиться."
    }

    /// The agent saves every ten minutes, so the newest points may be missing.
    func history(isLong: Bool) async -> History {
        let file = historyFile
        return await Task.detached(priority: .utility) {
            let empty = History(minutesPerPoint: isLong ? 15 : 1)
            guard let data = try? Data(contentsOf: file), let plain = try? Compression.unpack([UInt8](data), limit: 16 << 20) else { return empty }
            var reader = WireReader(plain)
            guard let day = try? History(from: &reader), let month = try? History(from: &reader) else { return empty }
            return isLong ? month : day
        }.value
    }

    func recentHistory() async -> History { await history(isLong: false) }

    func browse(_ path: String, refresh: Bool, handler: @escaping @MainActor (DiskReply) -> Void) {
        worker?.cancel()
        worker = DiskProcess(path: path, refresh: refresh) { [weak self] reply in
            if case let .volumes(mounts, _, _, _) = reply, let root = mounts.first(where: { $0.path == "/" }) {
                self?.acceptCapacity(root)
            }
            handler(reply)
        }
    }

    func cancelBrowsing() {
        worker?.cancel()
        worker = nil
    }
}

/// Runs the disk worker of the bundled agent. The same program serves other machines.
@MainActor
final class DiskProcess {
    private let process = Process()
    private var buffer: [UInt8] = []
    private var handler: (@MainActor (DiskReply) -> Void)?

    init(path: String, refresh: Bool, handler: @escaping @MainActor (DiskReply) -> Void) {
        self.handler = handler
        let output = Pipe()
        process.executableURL = LocalAgent.program
        process.arguments = DiskWorker.arguments(path: path, limit: 500, refresh: refresh)
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil }
            Task { @MainActor in self?.receive([UInt8](data)) }
        }
        do { try process.run() } catch { finish(.failed) }
    }

    func cancel() {
        handler = nil
        if process.isRunning { process.terminate() }
    }

    private func receive(_ bytes: [UInt8]) {
        guard handler != nil else { return }
        guard !bytes.isEmpty else { return finish(.failed) }
        buffer += bytes
        guard let replies = try? DiskWorker.replies(from: &buffer) else { return finish(.failed) }
        for reply in replies {
            if case .scanning = reply { handler?(reply) } else { finish(reply) }
        }
    }

    private func finish(_ reply: DiskReply) {
        let handler = handler
        self.handler = nil
        handler?(reply)
    }
}
