/// Which coding agents work on a machine and what is theirs. It names only the roots of process
/// trees: the reader has the process list and adds the numbers up itself.
public struct WorkReport: Equatable, Sendable {
    /// One running coding agent, or what a finished one left behind.
    public struct Session: Equatable, Sendable {
        public enum State: UInt8, Sendable {
            case running = 0
            /// The agent is gone, but programs it started are still here.
            case ended = 1
            /// Programs say which agent started them, but not in which session.
            case unknown = 2
        }

        /// `CodingAgent`, or the name an unknown agent gives itself.
        public var kind: String
        public var state: State
        /// Zero when the agent is gone or was not found.
        public var pid: Int32
        /// Unix seconds, or zero.
        public var startedAt: UInt64
        /// Where the agent works. Empty when unknown.
        public var folder: String
        /// Programs that left the process tree of the agent, such as build daemons.
        public var detached: [Int32]
        /// TCP ports its programs listen on.
        public var ports: [UInt16]
        /// Details keyed by an observed socket, not a guess based on a conventional port.
        public var listeners: [Listener] = []
        /// Bytes per second of all its programs together. Nil until there are two readings.
        public var diskRead: UInt64?
        public var diskWritten: UInt64?
        public var traffic: Traffic? {
            guard let diskRead, let diskWritten else { return nil }
            return Traffic(read: diskRead, written: diskWritten)
        }
        /// The largest folders that builds left in the projects it works on, from the last scan.
        public var builds: [Build] = []
        /// All of them together.
        public var buildBytes: UInt64 = 0

        public init(kind: String, state: State = .running, pid: Int32 = 0, startedAt: UInt64 = 0, folder: String = "", detached: [Int32] = [], ports: [UInt16] = []) {
            self.kind = kind
            self.state = state
            self.pid = pid
            self.startedAt = startedAt
            self.folder = folder
            self.detached = detached
            self.ports = ports
        }
    }

    public struct Listener: Equatable, Sendable {
        public let port: UInt16
        public let pid: Int32
        /// Only the last component of the project directory, never command-line arguments.
        public let project: String

        public init(port: UInt16, pid: Int32, project: String) {
            self.port = port
            self.pid = pid
            self.project = project
        }
    }

    /// Bytes per second.
    public struct Traffic: Equatable, Sendable {
        public var read: UInt64
        public var written: UInt64
        public var total: UInt64 { read + min(written, UInt64.max - read) }

        public init(read: UInt64, written: UInt64) {
            self.read = read
            self.written = written
        }
    }

    public struct Build: Equatable, Sendable {
        public var path: String
        public var allocated: UInt64
        /// Unix seconds.
        public var scannedAt: UInt64

        public init(path: String, allocated: UInt64, scannedAt: UInt64) {
            self.path = path
            self.allocated = allocated
            self.scannedAt = scannedAt
        }
    }

    /// A running build driver observed in the process tree. This never reserves a slot.
    /// A worker may have a launcher (Rex or SSH) without a coding agent on that machine.
    public struct ActiveBuild: Equatable, Sendable {
        public let root: ProcessKey
        public let tool: String
        public let project: String
        public let launcher: String
        public let session: Int?
        public var traffic: Traffic?

        public init(root: ProcessKey, tool: String, project: String = "", launcher: String = "", session: Int? = nil) {
            self.root = root
            self.tool = tool
            self.project = project
            self.launcher = launcher
            self.session = session
        }
    }

    /// A running simulator or emulator. The system starts it, so its process tree names no owner.
    public struct Device: Equatable, Sendable {
        public var resource: ResourceName
        public var name: String
        public var pid: Int32
        /// Sessions that run a command naming this device.
        public var users: [Int]

        public init(resource: ResourceName, name: String, pid: Int32, users: [Int] = []) {
            self.resource = resource
            self.name = name
            self.pid = pid
            self.users = users
        }
    }

    public var sessions: [Session]
    public var devices: [Device]
    public var claims: [Claim]
    public var activeBuilds: [ActiveBuild] = []
    /// Disk traffic of commands and marked processes, by the number of the claim.
    public var traffic: [UInt64: Traffic] = [:]
    /// Some agents belong to another user of the machine, so their folders and leases are hidden.
    public var isLimited: Bool
    /// When true, an omitted GPU rate means no measured activity. Older servers leave it unknown.
    public var hasGraphicsRates = false

    public init(sessions: [Session] = [], devices: [Device] = [], claims: [Claim] = [], isLimited: Bool = false) {
        self.sessions = sessions
        self.devices = devices
        self.claims = claims
        self.isLimited = isLimited
    }

    /// The session a claim belongs to.
    public func session(of claim: Claim) -> Int? { claim.agent.flatMap { agent in sessions.firstIndex { $0.pid == agent.pid } } }

    /// What the agent of a session says it is doing: the name it gave, else its newest lease.
    public func task(of session: Int) -> String? {
        let own = claims.filter { $0.state == .held && self.session(of: $0) == session && !$0.task.isEmpty }
        return (own.last { $0.resources.isEmpty && !$0.isMark } ?? own.last(where: \.isMark) ?? own.max { $0.since < $1.since })?.task
    }

    /// A session can hold unrelated leases at the same time. Only use its explicit
    /// task label here, never the latest lease's task.
    public func task(ofBuild build: ActiveBuild) -> String? {
        guard let index = build.session else { return nil }
        return claims.last {
            $0.state == .held && $0.resources.isEmpty && !$0.isMark && !$0.task.isEmpty && session(of: $0) == index
        }?.task
    }

    // MARK: Wire

    public func write(to writer: inout WireWriter) {
        writer.byte((isLimited ? 1 : 0) | (hasGraphicsRates ? 2 : 0) | (activeBuilds.isEmpty ? 0 : 4))
        writer.varint(sessions.count)
        for session in sessions {
            var record = WireWriter()
            record.string(session.kind)
            record.byte(session.state.rawValue)
            record.varint(UInt64(UInt32(bitPattern: session.pid)))
            record.varint(session.startedAt)
            record.string(session.folder)
            record.varint(session.detached.count)
            session.detached.forEach { record.varint(UInt64(UInt32(bitPattern: $0))) }
            record.varint(session.ports.count)
            session.ports.forEach { record.varint(UInt64($0)) }
            record.optional(session.diskRead)
            record.optional(session.diskWritten)
            record.varint(session.buildBytes)
            record.varint(session.builds.count)
            for build in session.builds {
                record.string(build.path)
                record.varint(build.allocated)
                record.varint(build.scannedAt)
            }
            // Sessions are length-delimited. An older reader skips this optional tail.
            if !session.listeners.isEmpty {
                record.varint(session.listeners.count)
                for listener in session.listeners {
                    record.varint(UInt64(listener.port))
                    record.varint(UInt64(UInt32(bitPattern: listener.pid)))
                    record.string(listener.project)
                }
            }
            writer.data(record.bytes)
        }
        writer.varint(devices.count)
        for device in devices {
            var record = WireWriter()
            record.string(device.resource.text)
            record.string(device.name)
            record.varint(UInt64(UInt32(bitPattern: device.pid)))
            record.varint(device.users.count)
            device.users.forEach { record.varint($0) }
            writer.data(record.bytes)
        }
        writer.varint(claims.count)
        claims.forEach { $0.write(to: &writer) }
        writer.varint(traffic.count)
        for (id, rate) in traffic.sorted(by: { $0.key < $1.key }) { [id, rate.read, rate.written].forEach { writer.varint($0) } }
        // Old readers stop after traffic. Keep quiet frames byte-for-byte unchanged.
        if !activeBuilds.isEmpty {
            writer.varint(activeBuilds.count)
            for build in activeBuilds {
                var record = WireWriter()
                record.varint(UInt64(UInt32(bitPattern: build.root.pid)))
                record.varint(build.root.started)
                record.string(build.tool)
                record.string(build.project)
                record.string(build.launcher)
                record.optional(build.session.flatMap { UInt64(exactly: $0) })
                record.optional(build.traffic?.read)
                record.optional(build.traffic?.written)
                writer.data(record.bytes)
            }
        }
    }

    public init(from reader: inout WireReader) throws {
        func pid(_ reader: inout WireReader) throws -> Int32 { Int32(bitPattern: try reader.integer(UInt32.self)) }
        let flags = try reader.byte()
        self.init(isLimited: flags & 1 != 0)
        hasGraphicsRates = flags & 2 != 0
        for _ in 0..<(try reader.count()) {
            var record = WireReader(try reader.data())
            var session = Session(kind: try record.string().singleLine(limit: 64))
            session.state = Session.State(rawValue: try record.byte()) ?? .unknown
            session.pid = try pid(&record)
            session.startedAt = try record.varint()
            session.folder = try record.string(limit: 16_384).singleLine(limit: 4096)
            for _ in 0..<(try record.count()) { session.detached.append(try pid(&record)) }
            for _ in 0..<(try record.count()) { session.ports.append(try record.integer()) }
            if record.remaining > 0 {
                session.diskRead = try record.optional()
                session.diskWritten = try record.optional()
                session.buildBytes = try record.varint()
                for _ in 0..<(try record.count(minimumSize: 3)) {
                    session.builds.append(.init(path: try record.string(limit: 16_384).singleLine(limit: 4096), allocated: try record.varint(), scannedAt: try record.varint()))
                }
            }
            if record.remaining > 0 {
                let ports = Set(session.ports)
                for _ in 0..<(try record.count(minimumSize: 3)) {
                    let port: UInt16 = try record.integer(), owner = try pid(&record)
                    let name = try record.string(limit: 1024).singleLine(limit: 180)
                    if owner > 1, ports.contains(port) {
                        session.listeners.append(.init(port: port, pid: owner, project: name))
                    }
                }
            }
            sessions.append(session)
        }
        for _ in 0..<(try reader.count()) {
            var record = WireReader(try reader.data())
            let resource = ResourceName(try record.string()), name = try record.string().singleLine()
            let root = try pid(&record)
            var users: [Int] = []
            for _ in 0..<(try record.count()) { users.append(try record.integer()) }
            guard let resource else { continue }
            devices.append(Device(resource: resource, name: name, pid: root, users: users.filter(sessions.indices.contains)))
        }
        for _ in 0..<(try reader.count()) { if let claim = try Claim.read(from: &reader) { claims.append(claim) } }
        for _ in 0..<(try reader.count(minimumSize: 3)) {
            let id = try reader.varint()
            traffic[id] = Traffic(read: try reader.varint(), written: try reader.varint())
        }
        if flags & 4 != 0 {
            var seen = Set<Int32>()
            for _ in 0..<(try reader.count(minimumSize: 9)) {
                var record = WireReader(try reader.data(limit: 1024))
                let key = ProcessKey(pid: try pid(&record), started: try record.varint())
                let tool = try record.string(limit: 64).singleLine(limit: 64)
                let project = try record.string(limit: 512).singleLine(limit: 180)
                let launcher = try record.string(limit: 64).singleLine(limit: 64)
                let index = try record.optional().flatMap { Int(exactly: $0) }
                guard key.pid > 1, !tool.isEmpty, seen.insert(key.pid).inserted else { continue }
                let session = index.flatMap { sessions.indices.contains($0) && sessions[$0].state == .running ? $0 : nil }
                var build = ActiveBuild(root: key, tool: tool, project: project, launcher: launcher, session: session)
                let reading = try record.optional(), writing = try record.optional()
                if let read = reading, let written = writing {
                    build.traffic = Traffic(read: read, written: written)
                }
                activeBuilds.append(build)
            }
        }
    }
}

/// How much each session, device and lease uses. Every process counts once, for the nearest
/// session or device above it.
public struct WorkUsage: Equatable, Sendable {
    public struct Process: Sendable {
        public var pid: Int32
        public var parent: Int32
        public var name: String
        public var startID: UInt64?
        public var memory: UInt64
        /// Share of one core.
        public var cpu: Double?
        /// Share of the GPU.
        public var gpu: Double?

        public init(pid: Int32, parent: Int32, name: String, memory: UInt64, cpu: Double?, gpu: Double? = nil, startID: UInt64? = nil) {
            self.gpu = gpu
            self.startID = startID
            self.pid = pid
            self.parent = parent
            self.name = name
            self.memory = memory
            self.cpu = cpu
        }
    }

    public struct Load: Equatable, Sendable {
        public var processes = 0
        public var memory: UInt64 = 0
        public var cpu: Double?
        public var gpu: Double?
        /// Memory by program name.
        public var programs: [String: UInt64] = [:]

        public init() {}

        mutating func add(_ process: Process) {
            processes += 1
            memory += process.memory
            if let load = process.cpu { cpu = (cpu ?? 0) + load }
            if let load = process.gpu { gpu = (gpu ?? 0) + load }
            programs[process.name, default: 0] += process.memory
        }
    }

    public var sessions: [Load]
    public var devices: [Load]
    /// Only for leases with something to measure: a command, marked processes, or a running simulator.
    public var claims: [UInt64: Load] = [:]
    /// A second view of a subtree, never added again to the agent totals.
    public var activeBuilds: [Int32: Load] = [:]

    private enum Root { case session(Int), device(Int) }

    /// A client can keep the exact rows behind each total. Report indices into the original
    /// arrays so that no second walk of the process tree or extra wire fields are needed.
    public init(_ report: WorkReport, processes: [Process], onMember: (_ session: Int, _ process: Int) -> Void = { _, _ in }) {
        sessions = report.sessions.map { _ in Load() }
        devices = report.devices.map { _ in Load() }
        var roots: [Int32: Root] = [:], commands: [Int32: [UInt64]] = [:]
        for (index, session) in report.sessions.enumerated() {
            for pid in session.detached + (session.pid > 0 ? [session.pid] : []) { roots[pid] = .session(index) }
        }
        for (index, device) in report.devices.enumerated() { roots[device.pid] = .device(index) }
        for claim in report.claims where claim.state == .held {
            for pid in (claim.isCommand ? [claim.owner.pid] : []) + claim.processes.map(\.pid) { commands[pid, default: []].append(claim.id) }
        }

        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }) { first, _ in first }
        // A process reading and the work reading can arrive separately. Check the
        // generation when provided. Read-only clients may have just the PID.
        var builds = Set<Int32>()
        if !report.activeBuilds.isEmpty {
            let starts = Dictionary(report.activeBuilds.map { ($0.root.pid, $0.root.started) }) { first, _ in first }
            for process in processes {
                guard let start = starts[process.pid], process.startID == nil || process.startID == start else { continue }
                builds.insert(process.pid)
            }
        }
        for (offset, process) in processes.enumerated() {
            var current = process.pid, isSettled = false, foundBuild = builds.isEmpty, hops = 0, counted: [UInt64] = []
            while current > 1, hops < 64 {
                hops += 1
                if !foundBuild, builds.contains(current) {
                    activeBuilds[current, default: Load()].add(process)
                    foundBuild = true
                }
                if !isSettled, let root = roots[current] {
                    isSettled = true
                    switch root {
                    case let .session(index):
                        sessions[index].add(process)
                        onMember(index, offset)
                    case let .device(index): devices[index].add(process)
                    }
                }
                for id in commands[current] ?? [] where !counted.contains(id) {
                    counted.append(id)
                    claims[id, default: Load()].add(process)
                }
                guard let parent = parents[current], parent != current else { break }
                current = parent
            }
        }
        for claim in report.claims where claim.state == .held && !claim.isCommand && claims[claim.id] == nil {
            if let index = report.devices.firstIndex(where: { claim.resources.contains($0.resource) }) { claims[claim.id] = devices[index] }
        }
    }
}
