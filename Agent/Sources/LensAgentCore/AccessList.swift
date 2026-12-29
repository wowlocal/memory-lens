import LensSampling
import LensWire

/// Devices, invitations and hosts. Every change reads the file again under the lock.
extension StateStore {
    // MARK: Devices

    public func devices() throws -> [DeviceRecord] {
        try lines("clients").compactMap { fields in
            guard fields.count == 3 || fields.count == 4, let key = Hex.decode(fields[0]), key.count == IdentityKey.length,
                  let pairedAt = UInt64(fields[1]) else { return nil }
            return DeviceRecord(key: key, name: fields[2...].joined(separator: " "), pairedAt: pairedAt)
        }
    }

    private func write(_ devices: [DeviceRecord]) throws {
        try write(devices.map { "\(Hex.encode($0.key)) \($0.pairedAt) \($0.name)" }, to: "clients")
    }

    /// Adds a device, or renames one that is already there.
    @discardableResult
    public func authorize(_ device: DeviceRecord) throws -> Bool {
        try locked {
            try unblock(device.key)
            return try add(device)
        }
    }

    private func add(_ device: DeviceRecord) throws -> Bool {
        var devices = try devices()
        if let index = devices.firstIndex(where: { $0.key == device.key }) {
            guard devices[index].name != device.name else { return true }
            devices[index].name = device.name
        } else {
            guard devices.count < Self.maximumDevices else { return false }
            devices.append(device)
        }
        try write(devices)
        return true
    }

    @discardableResult
    public func revoke(_ key: [UInt8]) throws -> Bool {
        try locked {
            let devices = try devices()
            let kept = devices.filter { $0.key != key }
            // Remembered even for an unknown device, or it could walk back in over the tailnet.
            let blocked = try blockedKeys().filter { $0 != key }.suffix(Self.maximumBlocked - 1)
            try write((blocked + [key]).map(Hex.encode), to: "blocked")
            if kept.count < devices.count { try write(kept) }
            // A damaged policy file must never keep a client connected.
            do { try forgetControls(key) }
            catch { log("Could not clean the revoked device's control history: \(error)") }
            return kept.count < devices.count
        }
    }

    private func blockedKeys() throws -> [[UInt8]] { try lines("blocked").compactMap { $0.first.flatMap(Hex.decode) } }

    private func unblock(_ key: [UInt8]) throws {
        let blocked = try blockedKeys()
        if blocked.contains(key) { try write(blocked.filter { $0 != key }.map(Hex.encode), to: "blocked") }
    }

    // MARK: Invitations

    /// Creates a one-time token. The file keeps its hash, so reading the file lets nobody in.
    /// An automatic invitation is one no person made: it does not readmit a revoked device.
    public func invite(lifetime: UInt64 = 600, isAutomatic: Bool = false, now: UInt64 = Clock.now()) throws -> (token: [UInt8], expiresAt: UInt64) {
        var generator = SystemRandomNumberGenerator()
        let token = (0..<Wire.tokenLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let expiresAt = now + lifetime
        try locked {
            let open = try invitations(now: now).suffix(Self.maximumInvitations - 1)
            try write(open + ["\(Hex.encode(Digest.sha256(token))) \(expiresAt)\(isAutomatic ? " auto" : "")"], to: "invites")
        }
        return (token, expiresAt)
    }

    private func invitations(now: UInt64) throws -> [String] {
        try lines("invites").filter { $0.count >= 2 && (UInt64($0[1]) ?? 0) > now }.map { $0.joined(separator: " ") }
    }

    /// Trades a token for access. The token is spent before the device is added: an interrupted
    /// pairing needs a new link, and no link ever admits two devices.
    public func redeem(_ token: [UInt8], for device: DeviceRecord, now: UInt64 = Clock.now()) throws -> Bool {
        let hash = Hex.encode(Digest.sha256(token))
        return try locked {
            let open = try invitations(now: now)
            let rest = open.filter { !$0.hasPrefix(hash + " ") }
            guard let used = open.first(where: { $0.hasPrefix(hash + " ") }) else { return false }
            try write(rest, to: "invites")
            if used.hasSuffix(" auto") {
                guard try !blockedKeys().contains(device.key) else { return false }
            } else {
                try unblock(device.key)
            }
            return try add(device)
        }
    }

    // MARK: Hosts

    public func hosts() throws -> [HostRecord] {
        try lines("hosts").compactMap { fields in
            guard fields.count == 4, let key = Hex.decode(fields[0]), key.count == IdentityKey.length,
                  let port = UInt16(fields[1]) else { return nil }
            return HostRecord(key: key, name: String(fields[3]), port: port,
                              addresses: fields[2].split(separator: ",").map(String.init))
        }
    }

    private func write(_ hosts: [HostRecord]) throws {
        try write(hosts.map {
            "\(Hex.encode($0.key)) \($0.port) \($0.addresses.joined(separator: ",")) \($0.name)"
        }, to: "hosts")
    }

    @discardableResult
    public func put(_ host: HostRecord) throws -> Bool {
        try locked {
            var hosts = try hosts()
            if let index = hosts.firstIndex(where: { $0.key == host.key }) {
                guard hosts[index] != host else { return true }
                hosts[index] = host
            } else {
                guard hosts.count < Self.maximumHosts else { return false }
                hosts.append(host)
            }
            try write(hosts)
            return true
        }
    }

    @discardableResult
    public func removeHost(_ key: [UInt8]) throws -> Bool {
        try locked {
            let hosts = try hosts()
            let kept = hosts.filter { $0.key != key }
            guard kept.count < hosts.count else { return true }
            try write(kept)
            return true
        }
    }

    public func roster() throws -> Roster { Roster(hosts: try hosts(), devices: try devices()) }

    /// Changes whenever a list is rewritten. Costs two `stat` calls.
    func fingerprint() -> [Int64] {
        ["clients", "hosts"].flatMap { name -> [Int64] in
            var info = stat()
            guard stat(path(name), &info) == 0 else { return [0, 0, 0] }
            #if canImport(Darwin)
            let time = info.st_mtimespec
            #else
            let time = info.st_mtim
            #endif
            return [Int64(truncatingIfNeeded: info.st_ino), Int64(time.tv_sec), Int64(time.tv_nsec)]
        }
    }
}
