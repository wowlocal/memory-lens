import Foundation
import LensWire
import Network

/// The shared list: pairing, following the home and letting devices in.
extension Fleet {
    // MARK: Pairing

    /// Uses a pairing link. The first machine paired becomes the home.
    @discardableResult
    package func pair(_ link: PairingLink, over ssh: SSHAddress? = nil) async throws -> RemoteMachine {
        let hello = ClientMessage.hello(revision: Wire.revision, name: deviceName, token: link.token, known: [])
        let connection = try await AgentLink.open(link.host, over: ssh, preferring: nil, identity: identity, hello: hello)
        defer { connection.close() }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            connection.close(LinkError.timedOut)
        }
        defer { timeout.cancel() }
        for try await message in connection.messages {
            switch message {
            case let .welcome(info):
                var host = link.host
                host.name = info.name
                archive.removals.remove(Hex.encode(host.key))
                archive.ignored?.remove(Hex.encode(host.key))
                // Another device may have said who keeps the list. Then wait for that machine, or
                // the person would end up with two lists.
                if home == nil, ssh == nil, (expectedHome ?? Hex.encode(host.key)) == Hex.encode(host.key) { home = Hex.encode(host.key) }
                add(host, address: connection.address, isShared: false, ssh: ssh)
                // A home that is already connected can learn about the new machine right away.
                shareWithHome()
                return machine(Hex.encode(host.key))!
            case let .rejected(reason): throw LinkError.rejected(reason)
            default: continue
            }
        }
        throw LinkError.closed
    }

    #if os(macOS)
    /// Pairs with a machine this Mac can log in to. The login is the proof, so nobody has to
    /// carry a link over.
    @discardableResult
    package func pair(over ssh: SSHAddress) async throws -> RemoteMachine {
        let text = try await SSHTransport.output(of: "pair", at: ssh)
        guard let link = PairingLink.inOutput(text) else { throw LinkError.protocolViolation }
        return try await pair(link, over: ssh)
    }
    #endif

    /// A link that lets one more device follow this device's home.
    package func invitation() async throws -> PairingLink {
        guard let home, let machine = machine(home) else { throw LinkError.unreachable("") }
        guard case let .result(_, true, token) = try await machine.request({ .invite(request: $0) }),
              token.count == Wire.tokenLength else { throw LinkError.protocolViolation }
        return PairingLink(host: machine.host, token: token, expiresAt: UInt64(Date.now.timeIntervalSince1970) + 600)
    }

    /// Chooses another home. It receives the whole list the next time it answers.
    package func setHome(_ id: MachineID) {
        guard id != home, let machine = machine(id), machine.ssh == nil else { return }
        home = id
        sharing = []
        archive.removals = []
        save()
        publish(id)
        shareWithHome()
    }

    package func remove(_ id: MachineID) {
        if id != home, sharing.contains(id) { archive.removals.insert(id) }
        if id == home {
            // The list stays here and moves to the next home chosen.
            sharing = []
            archive.removals = []
        }
        drop(id)
        shareWithHome()
    }

    package func edit(_ id: MachineID, addresses: [String], port: UInt16) {
        guard let machine = machine(id) else { return }
        machine.host = HostRecord(key: machine.host.key, name: machine.host.name, port: port, addresses: addresses)
        sharing.remove(id)
        save()
        shareWithHome()
        reconnect()
    }

    // MARK: Devices

    /// Devices the home lets in, this one included. Empty until the home answers.
    package var devices: [DeviceRecord] { home.flatMap { machine($0)?.roster?.devices } ?? [] }

    /// Shuts a device out everywhere. Machines that are off now are told when they come back.
    package func revoke(_ device: DeviceRecord) {
        guard device.key != identity.publicKey else { return }
        archive.revocations[Hex.encode(device.key)] = Set(machines.map(\.id))
        save()
        machines.filter(\.isOnline).forEach(applyRevocations)
    }

    private func applyRevocations(to machine: RemoteMachine) {
        for (key, targets) in archive.revocations where targets.contains(machine.id) {
            guard let raw = Hex.decode(key) else { continue }
            Task {
                guard await machine.perform({ .revoke(request: $0, key: raw) }) else { return }
                archive.revocations[key]?.remove(machine.id)
                if archive.revocations[key]?.isEmpty == true { archive.revocations[key] = nil }
                save()
            }
        }
    }

    // MARK: Following the home

    /// Keeps addresses current: a machine that moved to another network says so when it answers.
    func update(_ machine: RemoteMachine, from info: MachineInfo) {
        // The agent knows its numeric addresses. Names were typed by a person, and the address in
        // use may be a forwarded port the agent cannot know about.
        let kept = machine.host.addresses.filter { address in
            address == machine.address || (IPv4Address(address) == nil && IPv6Address(address) == nil)
        }
        let addresses = info.addresses + kept.filter { !info.addresses.contains($0) }
        let host = HostRecord(key: machine.host.key, name: info.name, port: machine.host.port, addresses: addresses)
        if host != machine.host {
            machine.host = host
            sharing.remove(machine.id)
        }
        save()
        shareWithHome()
    }

    func synchronize(_ machine: RemoteMachine, _ roster: Roster) {
        applyRevocations(to: machine)
        if machine.id == home, !isChoosingHome { follow(roster) }
        machines.filter(\.isOnline).forEach(letDevicesIn)
    }

    private func follow(_ roster: Roster) {
        let listed = Dictionary(roster.hosts.map { (Hex.encode($0.key), $0) }, uniquingKeysWith: { $1 })
        for (id, host) in listed where !archive.removals.contains(id) {
            // What this device just learned about a machine is newer than the list.
            if machine(id) == nil || (sharing.contains(id) && machine(id)?.isOnline == false && machine(id)?.host != host) {
                add(host, isShared: true)
            } else if machine(id)?.host == host {
                sharing.insert(id)
            }
        }
        // Once shared and now gone: another device removed it. The home itself always stays.
        for id in sharing where listed[id] == nil && id != home { drop(id) }
        save()
        shareWithHome()
    }

    /// Sends the home what it does not have yet.
    func shareWithHome() {
        guard !isChoosingHome, let home, let target = machine(home), target.isOnline, target.roster != nil else { return }
        for id in archive.removals {
            guard let key = Hex.decode(id) else { continue }
            Task {
                guard await target.perform({ .removeHost(request: $0, key: key) }), self.home == home else { return }
                archive.removals.remove(id)
                save()
            }
        }
        for machine in machines where machine.ssh == nil && !sharing.contains(machine.id) && !sending.contains(machine.id) {
            let host = machine.host
            sending.insert(machine.id)
            Task {
                let succeeded = await target.perform { .putHost(request: $0, host) }
                sending.remove(machine.id)
                guard succeeded, self.home == home, self.machine(machine.id) != nil else { return }
                // It may have changed again while the message was on its way.
                guard machine.host == host else { return shareWithHome() }
                sharing.insert(machine.id)
                save()
            }
        }
    }

    /// Lets every device of the home into this machine. A phone paired only with the home gets
    /// access to the rest this way, from any device that already has it.
    private func letDevicesIn(_ machine: RemoteMachine) {
        guard let home, machine.id != home, machine.ssh == nil, let roster = machine.roster else { return }
        let known = Set(roster.devices.map(\.key))
        for device in devices where !known.contains(device.key) && archive.revocations[Hex.encode(device.key)] == nil {
            // Only a roster from the machine confirms access. Treating an
            // in-flight change as confirmed suppresses retries after a failure.
            guard pendingDeviceUpdates[machine.id, default: []].insert(device.key).inserted else { continue }
            Task {
                defer {
                    pendingDeviceUpdates[machine.id]?.remove(device.key)
                    if pendingDeviceUpdates[machine.id]?.isEmpty == true { pendingDeviceUpdates[machine.id] = nil }
                }
                guard isActive, self.home == home, self.machine(machine.id) === machine,
                      machine.isOnline, machine.ssh == nil, devices.contains(where: { $0.key == device.key }),
                      archive.revocations[Hex.encode(device.key)] == nil,
                      machine.roster?.devices.contains(where: { $0.key == device.key }) == false else { return }
                _ = await machine.perform { .authorize(request: $0, device) }
            }
        }
    }
}
