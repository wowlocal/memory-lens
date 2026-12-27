import Foundation
import LensWire

/// Finding machines on the tailnet and connecting to them without a pairing link.
extension Fleet {
    /// Introduces this device to the agent at an address and pairs with it. Works when both are
    /// on one tailnet under one account. `memory-lens-agent` answers nobody else.
    @discardableResult
    package func introduce(to address: String, port: UInt16 = Wire.defaultPort) async throws -> RemoteMachine {
        let link = try await Introducer.introduce(to: address, port: port)
        return try await pair(link)
    }

    /// The shared list can name a machine that has not met this device yet. On a tailnet the
    /// device introduces itself, without waiting for another one to let it in.
    func requestAccess(to machine: RemoteMachine) {
        guard discoversMachines, machine.ssh == nil, unanswered[machine.id, default: .distantPast] < .now else { return }
        let addresses = machine.host.addresses.filter(Introduction.isTailnet)
        guard !addresses.isEmpty else { return }
        unanswered[machine.id] = .now + 600
        Task {
            for address in addresses {
                guard let link = try? await Introducer.introduce(to: address, port: machine.host.port) else { continue }
                // The address may have moved to another machine of the account.
                guard link.host.key == machine.host.key, isActive, self.machine(machine.id) != nil else { return }
                guard (try? await pair(link)) != nil else { return }
                return reconnect(machine)
            }
        }
    }

    /// An address on the tailnet where an agent may answer.
    struct Candidate: Equatable, Sendable {
        let address: String
        let port: UInt16
    }

    /// Machines another device of this person uses, without those already here or removed here.
    static func candidates(_ hosts: [FleetArchive.Host], known: Set<MachineID>, ignored: Set<MachineID>) -> [Candidate] {
        hosts.filter { !known.contains($0.key) && !ignored.contains($0.key) }.compactMap { host in
            let addresses = host.addresses.filter(Introduction.isTailnet)
            return (addresses.first { !$0.contains(":") } ?? addresses.first).map { Candidate(address: $0, port: host.port) }
        }
    }

    private func candidates() async -> [Candidate] {
        #if os(macOS)
        let known = Set(machines.flatMap(\.host.addresses))
        return await TailnetDirectory.devices().filter { known.isDisjoint(with: $0.addresses) }
            .map { Candidate(address: $0.addresses[0], port: Wire.defaultPort) }
        #else
        // With a home its list says everything.
        guard home == nil else { return [] }
        return Self.candidates(storage.published(), known: Set(machines.map(\.id)), ignored: archive.ignored ?? [])
        #endif
    }

    /// Tries the computers of this account that are not in the list yet. A Mac asks Tailscale
    /// for them, an iPhone or iPad the person's other devices. An address without an agent is
    /// left alone for a while, so a large tailnet stays quiet.
    package func discover(retryingAll: Bool = false) {
        guard isActive, discoversMachines, discovery == nil else { return }
        if retryingAll { unanswered = [:] }
        discovery = Task {
            defer { discovery = nil }
            let candidates = await candidates().filter { unanswered[$0.address, default: .distantPast] < .now }
            guard !Task.isCancelled, !candidates.isEmpty else { return }
            // On a new Mac some machine may already keep the list of the other devices. Decide
            // only after meeting them all, and share nothing until then.
            isChoosingHome = home == nil
            defer { isChoosingHome = false }
            await withTaskGroup(of: (String, PairingLink?).self) { group in
                for candidate in candidates {
                    group.addTask { (candidate.address, try? await Introducer.introduce(to: candidate.address, port: candidate.port)) }
                }
                // Pair with each as it answers: a silent computer must not hold up the others.
                for await (address, link) in group {
                    guard isActive, !Task.isCancelled else { return group.cancelAll() }
                    guard let link else {
                        unanswered[address] = .now + 600
                        continue
                    }
                    let id = Hex.encode(link.host.key)
                    if machine(id) == nil, archive.ignored?.contains(id) != true { _ = try? await pair(link) }
                }
            }
            if isChoosingHome {
                try? await Task.sleep(for: .seconds(3))  // the machines say hello
                guard isActive, !Task.isCancelled else { return }
                isChoosingHome = false
                settleHome()
            }
        }
    }

    private func settleHome() {
        let lists = machines.filter { $0.ssh == nil }.compactMap { machine in machine.roster.map { (machine.id, $0.hosts.count) } }
        if let best = Self.preferredHome(home, lists), best != home { setHome(best) }
        if let home, let machine = machine(home), let roster = machine.roster { synchronize(machine, roster) }
    }

    /// The machine with the longest list, or the current home when none is longer.
    static func preferredHome(_ home: MachineID?, _ lists: [(id: MachineID, hosts: Int)]) -> MachineID? {
        let current = lists.first { $0.id == home }?.hosts ?? 0
        guard let best = lists.max(by: { $0.hosts < $1.hosts }), best.hosts > current else { return home }
        return best.id
    }
}

#if os(macOS)
/// The device list of the Tailscale client, which serves Headscale networks too.
enum TailnetDirectory {
    struct Device: Equatable {
        let name: String
        /// IPv4 first.
        let addresses: [String]
    }

    private static let tools = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
    ]

    static func devices() async -> [Device] {
        guard let tool = tools.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        return await Task.detached(priority: .utility) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["status", "--json"]
            process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return [] }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return parse(data)
        }.value
    }

    /// Computers of this account that are on now, this one first. Phones cannot run an agent,
    /// and tagged nodes belong to no person, so their agents would not answer.
    static func parse(_ data: Data) -> [Device] {
        struct Status: Decodable {
            struct Node: Decodable {
                let HostName: String?
                let OS: String?
                let UserID: Int64?
                let Online: Bool?
                let TailscaleIPs: [String]?
                let Tags: [String]?
            }
            let `Self`: Node
            let Peer: [String: Node]?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data), let user = status.Self.UserID else { return [] }
        let peers = (status.Peer ?? [:]).values.filter {
            $0.Online == true && $0.UserID == user && ($0.Tags ?? []).isEmpty && !["iOS", "android", "tvOS"].contains($0.OS ?? "")
        }.sorted { ($0.HostName ?? "") < ($1.HostName ?? "") }
        return ([status.Self] + peers).compactMap { node in
            let addresses = (node.TailscaleIPs ?? []).sorted { !$0.contains(":") && $1.contains(":") }
            return addresses.isEmpty ? nil : Device(name: node.HostName ?? "", addresses: addresses)
        }
    }
}
#endif
