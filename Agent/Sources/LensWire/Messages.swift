/// Constants both ends agree on.
///
/// Compatibility: new fields go at the end of a message and readers ignore what they do not know,
/// so a newer agent and an older client keep working together. `revision` tells a client which
/// calls it may make. Changing the meaning of an existing field needs a new `prologue`.
public enum Wire {
    public static let prologue = Array("memory-lens/2".utf8)
    public static let revision: UInt64 = 5
    public static let controlRevision: UInt64 = 5
    /// Agents before this one know neither the disk calls nor the core and graphics topics.
    public static let diskRevision: UInt64 = 3
    /// Agents before this one do not tell which coding agents work on their machine.
    public static let workRevision: UInt64 = 4
    #if os(macOS)
    /// No arguments or commands are forwarded to the console user.
    public static let controlChangeNotification = "local.macos.memory-lens.controlChanged"
    public static let snapshotReviewNotification = "local.macos.memory-lens.reviewSnapshots"
    #endif
    public static let defaultPort: UInt16 = 7717
    /// Handshake messages without a payload: `e`, an encrypted static key and tags. On the wire a
    /// two-byte length comes first.
    public static let greetingLength = 96
    public static let answerLength = 48
    /// A greeting carries only a hello. Strangers get no chance to send more.
    public static let greetingLimit = 1024
    public static let answerLimit = 65_535
    /// Nothing a client sends is large; the agent refuses anything bigger.
    public static let clientMessageLimit = 8 * 1024
    public static let agentMessageLimit = 16 * 1024 * 1024
    public static let tokenLength = 16
    /// Shortest update interval an agent serves.
    public static let minimumInterval: UInt32 = 500
    /// An agent with nothing new to say stays silent, but never longer than this.
    public static let heartbeat: UInt32 = 20_000
}

/// A machine running an agent. `key` is its identity; names and addresses may change.
public struct HostRecord: Equatable, Hashable, Sendable {
    public static let maximumAddresses = 12

    public var key: [UInt8]
    public var name: String
    public var port: UInt16
    public var addresses: [String]

    public init(key: [UInt8], name: String, port: UInt16, addresses: [String]) {
        self.key = key
        self.name = name.singleLine()
        self.port = port
        self.addresses = addresses.filter(Self.isAddress).prefix(Self.maximumAddresses).map { $0 }
    }

    /// Host names and numeric addresses only: no spaces, commas or control characters.
    public static func isAddress(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 253 && text.utf8.allSatisfy {
            switch $0 {
            case 48...58, 65...90, 97...122, 37, 45, 46, 95: true  // 0-9 : A-Z a-z % - . _
            default: false
            }
        }
    }

    func write(to writer: inout WireWriter) {
        writer.raw(key)
        writer.string(name)
        writer.varint(UInt64(port))
        writer.varint(addresses.count)
        addresses.forEach { writer.string($0) }
    }

    init(from reader: inout WireReader) throws {
        let key = try reader.raw(IdentityKey.length)
        let name = try reader.string(limit: 512)
        let port = try reader.integer(UInt16.self)
        let count = try reader.count()
        guard count <= Self.maximumAddresses else { throw WireError.tooLarge }
        self.init(key: key, name: name, port: port, addresses: try (0..<count).map { _ in try reader.string(limit: 253) })
    }
}

/// A phone, tablet or Mac allowed to read an agent.
public struct DeviceRecord: Equatable, Hashable, Sendable {
    public var key: [UInt8]
    public var name: String
    /// Unix seconds.
    public var pairedAt: UInt64

    public init(key: [UInt8], name: String, pairedAt: UInt64) {
        self.key = key
        self.name = name.singleLine()
        self.pairedAt = pairedAt
    }

    func write(to writer: inout WireWriter) {
        writer.raw(key)
        writer.string(name)
        writer.varint(pairedAt)
    }

    init(from reader: inout WireReader) throws {
        self.init(key: try reader.raw(IdentityKey.length), name: try reader.string(limit: 512), pairedAt: try reader.varint())
    }
}

/// What an agent can stream. New resources, such as per-volume disk activity or the processes
/// using a GPU, become new topics: they cost nothing until somebody subscribes.
public enum Topic: UInt8, CaseIterable, Sendable {
    /// Memory, swap, CPU, GPU and root volume totals.
    case system = 1
    case processes = 2
    /// GPU use per process, for those that use one.
    case graphics = 3
    /// Load of each processor core.
    case cores = 4
    /// Coding agents, their leases and what they started.
    case work = 5
}

public struct Subscription: Equatable, Sendable {
    /// Milliseconds between updates of each topic.
    public var intervals: [Topic: UInt32]
    /// For an overview: skip changes too small to notice there, and stay silent without others.
    public var isCoarse: Bool

    public init(_ intervals: [Topic: UInt32] = [:], isCoarse: Bool = false) {
        self.intervals = intervals
        self.isCoarse = isCoarse
    }

    public subscript(topic: Topic) -> UInt32? { intervals[topic] }
}

public enum ClientMessage: Equatable, Sendable {
    /// Travels inside the handshake. The token is needed once, to pair. `known` is the digest of
    /// the greeting this client got last time; an agent with the same one does not repeat it.
    case hello(revision: UInt64, name: String, token: [UInt8]?, known: [UInt8])
    /// Replaces the previous subscription and samples at once. An empty one stops all streams.
    case subscribe(Subscription)
    case inspect(request: UInt64, pid: Int32)
    /// Asks for a one-time pairing token for another device.
    case invite(request: UInt64)
    case authorize(request: UInt64, DeviceRecord)
    case revoke(request: UInt64, key: [UInt8])
    case putHost(request: UInt64, HostRecord)
    case removeHost(request: UInt64, key: [UInt8])
    /// What a folder holds. An empty path asks for the volumes. Scanning goes on until it is done
    /// or another folder is asked for.
    case disk(request: UInt64, path: String, limit: UInt32, refresh: Bool)
    /// A day by minutes, or a month by quarters of an hour; only points after the given minute.
    case history(request: UInt64, isLong: Bool, after: UInt32)
    case control(request: UInt64, ControlCommand)
    #if os(macOS)
    /// Ask an already running Mac app to show the local review sheet only.
    case showSnapshotReview(request: UInt64)
    #endif
    case unknown(UInt8)

    public func encoded() -> [UInt8] {
        var writer = WireWriter()
        switch self {
        case let .hello(revision, name, token, known):
            writer.byte(1)
            writer.varint(revision)
            writer.string(name)
            writer.data(token ?? [])
            writer.data(known)
        case let .subscribe(subscription):
            writer.byte(2)
            writer.byte(subscription.isCoarse ? 1 : 0)
            writer.varint(subscription.intervals.count)
            for (topic, interval) in subscription.intervals.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                writer.varint(UInt64(topic.rawValue))
                writer.varint(UInt64(interval))
            }
        case let .inspect(request, pid):
            writer.byte(3)
            writer.varint(request)
            writer.varint(UInt64(UInt32(bitPattern: pid)))
        case let .invite(request):
            writer.byte(4)
            writer.varint(request)
        case let .authorize(request, device):
            writer.byte(5)
            writer.varint(request)
            device.write(to: &writer)
        case let .revoke(request, key):
            writer.byte(6)
            writer.varint(request)
            writer.raw(key)
        case let .putHost(request, host):
            writer.byte(7)
            writer.varint(request)
            host.write(to: &writer)
        case let .removeHost(request, key):
            writer.byte(8)
            writer.varint(request)
            writer.raw(key)
        case let .disk(request, path, limit, refresh):
            writer.byte(9)
            writer.varint(request)
            writer.string(path)
            writer.varint(UInt64(limit))
            writer.byte(refresh ? 1 : 0)
        case let .history(request, isLong, after):
            writer.byte(10)
            writer.varint(request)
            writer.byte(isLong ? 1 : 0)
            writer.varint(UInt64(after))
        #if os(macOS)
        case let .showSnapshotReview(request):
            writer.byte(11)
            writer.varint(request)
        #endif
        case let .control(request, command):
            writer.byte(12)
            writer.varint(request)
            command.write(to: &writer)
        case let .unknown(type):
            writer.byte(type)
        }
        return writer.bytes
    }

    public init(_ bytes: [UInt8]) throws {
        var reader = WireReader(bytes)
        let type = try reader.byte()
        switch type {
        case 1:
            let revision = try reader.varint()
            let name = try reader.string(limit: 512).singleLine()
            let token = try reader.data(limit: 64)
            let known = try reader.data(limit: 32)
            self = .hello(revision: revision, name: name, token: token.isEmpty ? nil : token, known: known)
        case 2:
            var subscription = Subscription(isCoarse: try reader.byte() & 1 != 0)
            for _ in 0..<(try reader.count(minimumSize: 2)) {
                let topic: UInt8 = try reader.integer()
                let interval: UInt32 = try reader.integer()
                // A topic from a newer client is skipped, not refused.
                if let topic = Topic(rawValue: topic), interval > 0 { subscription.intervals[topic] = interval }
            }
            self = .subscribe(subscription)
        case 3: self = .inspect(request: try reader.varint(), pid: Int32(bitPattern: try reader.integer(UInt32.self)))
        case 4: self = .invite(request: try reader.varint())
        case 5: self = .authorize(request: try reader.varint(), try DeviceRecord(from: &reader))
        case 6: self = .revoke(request: try reader.varint(), key: try reader.raw(IdentityKey.length))
        case 7: self = .putHost(request: try reader.varint(), try HostRecord(from: &reader))
        case 8: self = .removeHost(request: try reader.varint(), key: try reader.raw(IdentityKey.length))
        case 9: self = .disk(request: try reader.varint(), path: try reader.string(), limit: try reader.integer(), refresh: try reader.byte() != 0)
        case 10: self = .history(request: try reader.varint(), isLong: try reader.byte() != 0, after: try reader.integer())
        #if os(macOS)
        case 11:
            self = .showSnapshotReview(request: try reader.varint())
            guard reader.remaining == 0 else { throw WireError.malformed }
        #endif
        case 12: self = .control(request: try reader.varint(), try ControlCommand(from: &reader))
        default: self = .unknown(type)
        }
    }
}

public enum AgentMessage: Sendable {
    public enum Rejection: UInt8, Sendable {
        /// This device is not on the agent's access list.
        case notPaired = 1
        /// The pairing link was used already, expired or belongs to another agent.
        case badToken = 2
    }

    case welcome(MachineInfo)
    case rejected(Rejection)
    /// Sent after the welcome, and again whenever a list changes.
    case roster(Roster)
    case system(SystemFrame)
    case processes(ProcessFrame)
    /// Nil when the process is gone.
    case details(request: UInt64, ProcessDetails?)
    /// Answers the calls that change a list. An invitation carries its token.
    case result(request: UInt64, succeeded: Bool, payload: [UInt8])
    /// Instead of the welcome and the roster: they are what the client already has.
    case unchanged
    /// Thousandths of one GPU by process.
    case graphics([Int32: UInt64])
    /// Percent by core.
    case cores([UInt8])
    case disk(request: UInt64, DiskReply)
    case history(request: UInt64, History)
    /// Sent when it changes.
    case work(WorkReport)
    case controlStatus(ControlStatus)
    case control(request: UInt64, ControlReply)
    case unknown(UInt8)

    public func encoded() -> [UInt8] {
        var writer = WireWriter()
        switch self {
        case let .welcome(info):
            writer.byte(1)
            info.write(to: &writer)
        case let .rejected(reason):
            writer.byte(2)
            writer.byte(reason.rawValue)
        case let .roster(roster):
            writer.byte(3)
            writer.varint(roster.hosts.count)
            roster.hosts.forEach { $0.write(to: &writer) }
            writer.varint(roster.devices.count)
            roster.devices.forEach { $0.write(to: &writer) }
        case let .system(frame):
            writer.byte(4)
            writer.raw(frame.bytes)
        case let .processes(frame):
            writer.byte(5)
            writer.raw(frame.bytes)
        case let .details(request, details):
            writer.byte(6)
            writer.varint(request)
            writer.byte(details == nil ? 0 : 1)
            details?.write(to: &writer)
        case let .result(request, succeeded, payload):
            writer.byte(7)
            writer.varint(request)
            writer.byte(succeeded ? 1 : 0)
            writer.data(payload)
        case .unchanged: writer.byte(8)
        case let .graphics(loads):
            writer.byte(9)
            writer.varint(loads.count)
            var last: Int64 = 0
            for (pid, load) in loads.sorted(by: { $0.key < $1.key }) {
                writer.varint(UInt64(Int64(pid) - last))
                writer.varint(load)
                last = Int64(pid)
            }
        case let .cores(loads):
            writer.byte(10)
            writer.data(loads)
        case let .disk(request, reply):
            writer.byte(11)
            writer.varint(request)
            reply.write(to: &writer)
        case let .history(request, history):
            writer.byte(12)
            writer.varint(request)
            history.write(to: &writer)
        case let .work(report):
            writer.byte(13)
            report.write(to: &writer)
        case let .controlStatus(status):
            writer.byte(14)
            status.write(to: &writer)
        case let .control(request, reply):
            writer.byte(15)
            writer.varint(request)
            reply.write(to: &writer)
        case let .unknown(type):
            writer.byte(type)
        }
        return writer.bytes
    }

    public init(_ bytes: [UInt8]) throws {
        var reader = WireReader(bytes)
        let type = try reader.byte()
        switch type {
        case 1: self = .welcome(try MachineInfo(from: &reader))
        case 2: self = .rejected(Rejection(rawValue: try reader.byte()) ?? .notPaired)
        case 3:
            let hosts = try (0..<reader.count(minimumSize: 35)).map { _ in try HostRecord(from: &reader) }
            let devices = try (0..<reader.count(minimumSize: 34)).map { _ in try DeviceRecord(from: &reader) }
            self = .roster(Roster(hosts: hosts, devices: devices))
        case 4: self = .system(SystemFrame(bytes: Array(bytes.dropFirst())))
        case 5: self = .processes(ProcessFrame(bytes: Array(bytes.dropFirst())))
        case 6:
            let request = try reader.varint()
            self = .details(request: request, try reader.byte() == 0 ? nil : try ProcessDetails(from: &reader))
        case 7: self = .result(request: try reader.varint(), succeeded: try reader.byte() == 1, payload: try reader.data())
        case 8: self = .unchanged
        case 9:
            var loads: [Int32: UInt64] = [:], last: Int64 = 0
            for _ in 0..<(try reader.count(minimumSize: 2)) {
                let step: UInt32 = try reader.integer()
                last += Int64(step)
                guard let pid = Int32(exactly: last) else { throw WireError.malformed }
                loads[pid] = min(try reader.varint(), 1_000_000)
            }
            self = .graphics(loads)
        case 10: self = .cores(try reader.data(limit: 4096))
        case 11: self = .disk(request: try reader.varint(), try DiskReply(from: &reader))
        case 12: self = .history(request: try reader.varint(), try History(from: &reader))
        case 13: self = .work(try WorkReport(from: &reader))
        case 14: self = .controlStatus(try ControlStatus(from: &reader))
        case 15: self = .control(request: try reader.varint(), try ControlReply(from: &reader))
        default: self = .unknown(type)
        }
    }
}

/// The lists an agent keeps. Every agent can hold a host list; a client treats the one it chose
/// as its home as the shared list of machines.
public struct Roster: Equatable, Sendable {
    public var hosts: [HostRecord]
    public var devices: [DeviceRecord]

    public init(hosts: [HostRecord], devices: [DeviceRecord]) {
        self.hosts = hosts
        self.devices = devices
    }
}

public struct MachineInfo: Equatable, Sendable {
    public enum System: UInt8, Sendable { case other = 0, macOS = 1, linux = 2 }

    public var revision: UInt64
    public var agentVersion: String
    public var name: String
    public var system: System
    public var systemVersion: String
    public var architecture: String
    public var processor: String
    public var cores: Int
    /// Bytes.
    public var memory: UInt64
    public var port: UInt16
    /// Where the agent believes it can be reached right now.
    public var addresses: [String]

    public init(revision: UInt64 = Wire.revision, agentVersion: String, name: String, system: System, systemVersion: String,
                architecture: String, processor: String, cores: Int, memory: UInt64, port: UInt16, addresses: [String]) {
        self.revision = revision
        self.agentVersion = agentVersion
        self.name = name
        self.system = system
        self.systemVersion = systemVersion
        self.architecture = architecture
        self.processor = processor
        self.cores = cores
        self.memory = memory
        self.port = port
        self.addresses = addresses
    }

    func write(to writer: inout WireWriter) {
        writer.varint(revision)
        writer.string(agentVersion)
        writer.string(name)
        writer.byte(system.rawValue)
        writer.string(systemVersion)
        writer.string(architecture)
        writer.string(processor)
        writer.varint(cores)
        writer.varint(memory)
        writer.varint(UInt64(port))
        writer.varint(addresses.count)
        addresses.forEach { writer.string($0) }
    }

    init(from reader: inout WireReader) throws {
        revision = try reader.varint()
        agentVersion = try reader.string().singleLine()
        name = try reader.string().singleLine()
        system = System(rawValue: try reader.byte()) ?? .other
        systemVersion = try reader.string().singleLine()
        architecture = try reader.string().singleLine()
        processor = try reader.string().singleLine()
        cores = try reader.integer()
        memory = try reader.varint()
        port = try reader.integer()
        addresses = try (0..<reader.count()).map { _ in try reader.string(limit: 253) }.filter(HostRecord.isAddress)
    }
}

public struct GPUSample: Equatable, Sendable {
    public var name: String
    /// Percent.
    public var utilization: UInt64?
    /// Bytes. On Apple silicon this is the part of the shared RAM the GPU uses, with no total.
    public var memoryUsed: UInt64?
    public var memoryTotal: UInt64?
    /// Degrees Celsius.
    public var temperature: UInt64?
    public var watts: UInt64?

    public init(name: String, utilization: UInt64? = nil, memoryUsed: UInt64? = nil, memoryTotal: UInt64? = nil,
                temperature: UInt64? = nil, watts: UInt64? = nil) {
        self.name = name
        self.utilization = utilization
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.temperature = temperature
        self.watts = watts
    }
}

/// System counters at one moment. Memory categories are disjoint and add up to `total`.
/// Sizes are bytes here and 4 KiB pages on the wire.
public struct SystemSample: Equatable, Sendable {
    public var uptimeMilliseconds: UInt64
    public var total: UInt64
    public var anonymous: UInt64
    public var compressed: UInt64
    public var wired: UInt64
    public var files: UInt64
    public var free: UInt64
    /// macOS detail counters already included in physical memory. Older agents omit both.
    public var purgeable: UInt64?
    public var reusable: UInt64?
    /// File pages and free pages are disjoint on the wire, on both macOS and Linux.
    public var memoryUsed: UInt64 {
        let resident = total - min(total, free)
        return resident - min(resident, files)
    }
    /// 1 normal, 2 elevated, 4 critical: the values macOS uses.
    public var pressure: UInt8?
    public var swapUsed: UInt64?
    public var swapTotal: UInt64?
    /// Pages since boot.
    public var swapIns: UInt64
    public var swapOuts: UInt64
    /// Tenths of a percent of all cores. Nil until two samples exist.
    public var cpu: UInt64?
    /// Hundredths.
    public var load: UInt64?
    public var diskTotal: UInt64?
    /// Blocks available now, without evicting any data.
    public var diskFree: UInt64?
    /// Additional space the OS estimates it can make available for important writes.
    /// Sent separately so older clients and scans keep the physical free-space counter.
    public var diskReclaimable: UInt64?
    public var gpus: [GPUSample]

    public init(uptimeMilliseconds: UInt64, total: UInt64, anonymous: UInt64, compressed: UInt64, wired: UInt64,
                files: UInt64, free: UInt64, purgeable: UInt64? = nil, reusable: UInt64? = nil,
                pressure: UInt8? = nil, swapUsed: UInt64? = nil, swapTotal: UInt64? = nil,
                swapIns: UInt64 = 0, swapOuts: UInt64 = 0, cpu: UInt64? = nil, load: UInt64? = nil,
                diskTotal: UInt64? = nil, diskFree: UInt64? = nil, diskReclaimable: UInt64? = nil, gpus: [GPUSample] = []) {
        self.uptimeMilliseconds = uptimeMilliseconds
        self.total = total
        self.anonymous = anonymous
        self.compressed = compressed
        self.wired = wired
        self.files = files
        self.free = free
        self.purgeable = purgeable
        self.reusable = reusable
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.swapIns = swapIns
        self.swapOuts = swapOuts
        self.cpu = cpu
        self.load = load
        self.diskTotal = diskTotal
        self.diskFree = diskFree
        self.diskReclaimable = diskReclaimable
        self.gpus = gpus
    }
}

extension WireReader {
    /// Sizes stay below an exbibyte, so that sums over thousands of processes cannot overflow.
    mutating func optionalKibibytes() throws -> UInt64? {
        guard let value = try optional() else { return nil }
        guard value < 1 << 50 else { throw WireError.malformed }
        return value << 10
    }
}

/// What the agent reveals about one process on request. Arguments can hold passwords and tokens,
/// so only the switches in `LaunchOptions` leave the machine, never the command line.
public struct ProcessDetails: Equatable, Sendable {
    public var pid: Int32
    public var path: String?
    /// Unix milliseconds.
    public var startedAt: UInt64?
    public var options: LaunchOptions
    public var threads: UInt64?
    public var user: UInt64?
    /// Bytes resident in RAM, shared pages included.
    public var resident: UInt64?
    /// Linux: resident bytes with shared pages divided among the processes that map them.
    public var proportional: UInt64?

    public init(pid: Int32, path: String? = nil, startedAt: UInt64? = nil, options: LaunchOptions = LaunchOptions(),
                threads: UInt64? = nil, user: UInt64? = nil, resident: UInt64? = nil, proportional: UInt64? = nil) {
        self.pid = pid
        self.path = path
        self.startedAt = startedAt
        self.options = options
        self.threads = threads
        self.user = user
        self.resident = resident
        self.proportional = proportional
    }

    func write(to writer: inout WireWriter) {
        writer.varint(UInt64(UInt32(bitPattern: pid)))
        writer.optional(path)
        writer.optional(startedAt)
        writer.optional(options.role?.rawValue)
        writer.optional(options.utilitySubtype)
        writer.optional(options.browserProfile)
        writer.optional(options.debuggingPort.map(UInt64.init))
        writer.optional(threads)
        writer.optional(user)
        writer.optional(resident.map { $0 >> 10 })
        writer.optional(proportional.map { $0 >> 10 })
    }

    init(from reader: inout WireReader) throws {
        pid = Int32(bitPattern: try reader.integer(UInt32.self))
        path = try reader.optionalString()?.singleLine(limit: 4096)
        startedAt = try reader.optional()
        options = LaunchOptions()
        options.role = try reader.optionalString().flatMap(LaunchOptions.Role.init(rawValue:))
        options.utilitySubtype = try reader.optionalString()?.singleLine()
        options.browserProfile = try reader.optionalString()?.singleLine(limit: 4096)
        options.debuggingPort = try reader.optional().flatMap(UInt16.init(exactly:))
        threads = try reader.optional()
        user = try reader.optional()
        resident = try reader.optionalKibibytes()
        proportional = try reader.optionalKibibytes()
    }
}
