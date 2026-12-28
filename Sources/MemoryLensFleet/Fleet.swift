import Foundation
import LensWire
import MemoryLensCore
import Network
import Observation

/// Every machine this device watches.
///
/// The design follows Rex. Agents are equal and none is a server for the others. One of them is
/// this device's *home*: it keeps the shared list of machines, so a phone paired with the home
/// alone sees them all. Without the home everything still works from the list saved here, and
/// changes wait until the home answers.
@MainActor @Observable
package final class Fleet {
    package private(set) var machines: [RemoteMachine] = []
    package internal(set) var home: MachineID?
    /// Why the saved list could not be read or written, for the user to see.
    package private(set) var storageError: String?

    @ObservationIgnored let storage: FleetStorage
    @ObservationIgnored let identity: IdentityKey
    @ObservationIgnored package let deviceName: String
    @ObservationIgnored var archive = FleetArchive()
    /// Machines known to be in the home's list, and those on their way there.
    @ObservationIgnored var sharing: Set<MachineID> = []
    @ObservationIgnored var sending: Set<MachineID> = []
    @ObservationIgnored var pendingDeviceUpdates: [MachineID: Set<[UInt8]>] = [:]
    @ObservationIgnored var isChoosingHome = false
    /// What the person's other iPhones and iPads said.
    @ObservationIgnored lazy var readShared: () -> SharedFleet? = { [storage] in storage.published() }
    @ObservationIgnored var discovery: Task<Void, Never>?
    /// Addresses and machines that did not let us in, and when to try them again.
    @ObservationIgnored var unanswered: [String: Date] = [:]
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var knowsPath = false
    @ObservationIgnored private var canSave = true

    /// Seconds between updates of the overview.
    package var overviewInterval = 5 { didSet { if overviewInterval != oldValue { updateDemand() } } }
    /// Whether to look for agents on the tailnet.
    package var discoversMachines = true
    /// Whether the app is on screen. Everything disconnects while it is not.
    package var isActive = false { didSet { if isActive != oldValue { isActive ? resume() : suspend() } } }
    /// Whether all machines are visible, or only the ones opened in detail.
    package var showsOverview = true {
        didSet {
            guard showsOverview != oldValue else { return }
            updateDemand()
            #if os(macOS)
            if isActive { updateSearch() }
            #endif
        }
    }
    /// Whether the overview draws the load of the last minutes. Machines then tell once about the
    /// minutes nobody watched. Their streams stay the same.
    package var overviewShowsLoad = false { didSet { if overviewShowsLoad != oldValue { updateDemand() } } }
    /// Machines open in detail, and the section on screen.
    package var opened: [MachineID: MachineSection] = [:] { didSet { if opened != oldValue { updateDemand() } } }

    package init(storage: FleetStorage, deviceName: String) throws {
        self.storage = storage
        self.deviceName = deviceName
        identity = try storage.identity()
        do {
            archive = try storage.load() ?? FleetArchive()
        } catch {
            // Keep the damaged file for repair instead of overwriting it.
            canSave = false
            storageError = "Не удалось прочитать список компьютеров: \(error.localizedDescription)"
        }
        home = archive.home
        sharing = Set(archive.hosts.filter(\.isShared).map(\.key))
        machines = archive.hosts.compactMap { saved in saved.record.map { RemoteMachine(host: $0, address: saved.lastAddress, ssh: saved.ssh.flatMap(SSHAddress.init)) } }
        sort()
        #if DEBUG
        // A test machine must never reach the person's real list.
        let environment = ProcessInfo.processInfo.environment
        if environment["MEMORY_LENS_FLEET"] != nil || environment["MEMORY_LENS_PAIR"] != nil { discoversMachines = false }
        if Self.isDemo {
            canSave = false
            discoversMachines = false
            machines = Self.demoMachines()
            home = machines.first { $0.name == "home-server" }?.id
        }
        #endif
    }

    package var publicKey: [UInt8] { identity.publicKey }
    package func machine(_ id: MachineID) -> RemoteMachine? { machines.first { $0.id == id } }
    package var totals: FleetTotals { FleetTotals(machines.filter(\.hasLiveReading).compactMap { machine in machine.sample.map { ($0, machine.info?.cores ?? 0) } }) }

    // MARK: Activity

    private func resume() {
        #if DEBUG
        if Self.isDemo { return }
        #endif
        updateDemand()
        let monitor = NWPathMonitor()
        knowsPath = false
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self else { return }
                // The first report describes the network we already started on.
                if self.knowsPath {
                    self.reconnect()
                    // Tailscale may have just been turned on.
                    if !self.isSettled { self.discover(retryingAll: true) }
                }
                self.knowsPath = true
            }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
        updateSearch()
    }

    private func updateSearch() {
        search?.cancel()
        #if os(macOS)
        guard showsOverview else {
            discovery?.cancel()
            return
        }
        #endif
        guard discoversMachines else { return }
        search = Task { [weak self] in
            while !Task.isCancelled {
                if self?.showsOverview == true { self?.discover() }
                #if os(macOS)
                try? await Task.sleep(for: .seconds(300))
                #else
                // Reads the keychain on this device, and only until the home is found.
                guard self?.isSettled == false else { return }
                try? await Task.sleep(for: .seconds(5))
                #endif
            }
        }
    }

    private func suspend() {
        #if DEBUG
        if Self.isDemo { return }
        #endif
        monitor?.cancel()
        monitor = nil
        search?.cancel()
        discovery?.cancel()
        machines.forEach { $0.stop() }
        save()
    }

    /// Retries machines that do not answer now, without waiting for their next attempt.
    package func reconnect() {
        guard isActive else { return }
        machines.forEach(reconnect)
    }

    func reconnect(_ machine: RemoteMachine) {
        guard isActive, !machine.isOnline, wantsConnection(to: machine) else { return }
        machine.stop()
        start(machine)
    }

    package func refresh() {
        guard isActive else { return }
        machines.filter { $0.isOnline && wantsConnection(to: $0) }.forEach { $0.refresh() }
        reconnect()
        discover(retryingAll: true)
    }

    /// Pulling a single machine to refresh must not restart every visible
    /// subscription or run discovery across the fleet.
    package func refresh(_ machine: RemoteMachine) {
        guard isActive, wantsConnection(to: machine) else { return }
        if machine.isOnline { machine.refresh() } else { reconnect(machine) }
    }

    /// Phones and tablets have a refresh indicator. Let independent machines
    /// answer in parallel and keep unavailable hosts out of the wait.
    package func refreshAndWait(_ machine: RemoteMachine? = nil) async {
        guard isActive else { return }
        #if DEBUG
        if Self.isDemo { return }
        #endif
        if let machine {
            guard wantsConnection(to: machine) else { return }
            if machine.isOnline { await machine.refreshAndWait() } else { reconnect(machine) }
            return
        }
        let targets = machines.filter { $0.isOnline && wantsConnection(to: $0) && !$0.demand.intervals.isEmpty }
        reconnect()
        discover(retryingAll: true)
        await withTaskGroup(of: Void.self) { group in
            for target in targets { group.addTask { await target.refreshAndWait() } }
        }
    }

    private func wantsConnection(to machine: RemoteMachine) -> Bool {
        #if os(macOS)
        showsOverview || opened[machine.id] != nil
        #else
        true
        #endif
    }

    /// Keep a warm connection briefly after the last view of a machine disappears.
    /// An offline machine must not keep trying to connect in the meantime.
    package func closeIdleConnections() {
        #if DEBUG
        if Self.isDemo { return }
        #endif
        for machine in machines where !wantsConnection(to: machine) { machine.stop() }
    }

    private func start(_ machine: RemoteMachine) {
        guard isActive, wantsConnection(to: machine) else { return }
        machine.start(identity: identity, deviceName: deviceName) { [weak self] machine, event in
            switch event {
            case let .welcomed(info): self?.update(machine, from: info)
            case let .roster(roster): self?.synchronize(machine, roster)
            case .refused: self?.requestAccess(to: machine)
            }
        }
    }

    private func updateDemand() {
        #if DEBUG
        if Self.isDemo { return }
        #endif
        for machine in machines {
            machine.fillsGaps = showsOverview && overviewShowsLoad || opened[machine.id] == .overview
            if let section = opened[machine.id] {
                machine.demand = .opened(section)
            } else {
                machine.demand = showsOverview ? .overview(every: .seconds(overviewInterval)) : Demand()
            }
            guard isActive else { continue }
            if wantsConnection(to: machine) {
                if machine.worker == nil { start(machine) }
            } else if !machine.isOnline, machine.worker != nil {
                machine.stop()
            }
        }
    }

    // MARK: List

    func add(_ host: HostRecord, address: String? = nil, isShared: Bool, ssh: SSHAddress? = nil) {
        let id = Hex.encode(host.key)
        if let known = machine(id) {
            known.host = host
            known.address = address ?? known.address
            // A person chose the way when pairing. The shared list does not change it.
            if !isShared { known.ssh = ssh }
        } else {
            let machine = RemoteMachine(host: host, address: address, ssh: ssh)
            machines.append(machine)
        }
        if isShared { sharing.insert(id) }
        sort()
        updateDemand()
        save()
    }

    func drop(_ id: MachineID) {
        archive.ignored = (archive.ignored ?? []).union([id])
        machine(id)?.stop()
        machines.removeAll { $0.id == id }
        opened[id] = nil
        sharing.remove(id)
        if home == id { home = nil }
        save()
    }

    private func sort() {
        machines.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func save() {
        guard canSave else { return }
        archive.home = home
        archive.hosts = machines.map {
            FleetArchive.Host(key: $0.id, name: $0.host.name, port: $0.host.port, addresses: $0.host.addresses,
                              lastAddress: $0.address, isShared: sharing.contains($0.id), ssh: $0.ssh?.text)
        }
        do {
            try storage.save(archive)
            storageError = nil
            if let home, (readShared()?.home ?? home) == home { publish(home) }
        } catch {
            storageError = "Не удалось сохранить список компьютеров: \(error.localizedDescription)"
        }
    }

    /// Tells the person's other devices about this list.
    func publish(_ home: MachineID) {
        storage.publish(SharedFleet(home: home, hosts: archive.hosts).adding(readShared(), except: archive.ignored ?? []))
    }
}
