import LensDisk
import LensSampling
import LensWire

/// Finds the coding agents on this machine, what they started and what they hold.
///
/// Keep one for as long as somebody is looking: command lines are read once per process. Confined
/// to one thread. It does nothing until `report` is called.
public final class WorkWatch {
    private struct Known {
        var started: UInt64
        var name: String
        var kind: CodingAgent?
        var origin: Origin?
        /// A program with windows. A person uses it, even if an agent opened it.
        var isApp = false
        var device: (resource: ResourceName, name: String)?
        var buildTool: String?
        /// Simulators named on the command line.
        var mentions: [String] = []
        var generation = 0
    }

    private enum Root: Equatable {
        case session(Int), device

        var sessionIndex: Int? {
            if case let .session(index) = self { return index }
            return nil
        }
    }

    private let book: LeaseBook
    private let home = getenv("HOME").map { String(cString: $0) } ?? ""
    private var known: [Int32: Known] = [:]
    private var generation = 0
    private let builds: BuildIndex
    /// Where the programs of each session of the last report work.
    private var places: [Set<String>] = []
    /// Folders the agent of each session named as its own.
    private var scopes: [[String]] = []
    /// Bytes read and written so far by the programs of agents.
    private var transfers: [Int32: (started: UInt64, bytes: Processes.Transfer)] = [:]
    /// Of the last report, in milliseconds since the start of the system and in Unix seconds.
    private var last: (time: UInt64, date: UInt64)?

    public init(book: LeaseBook = LeaseBook(), builds: BuildIndex = BuildIndex()) {
        self.book = book
        self.builds = builds
    }

    public func report() -> WorkReport {
        let user = getuid()
        var entries: [Int32: ProcessEntry] = [:]
        for entry in Processes.all() { entries[entry.key.pid] = entry }
        learn(entries, user: user)
        var report = WorkReport()

        // Running agents, oldest first, so that they keep their places.
        var roots: [Int32: Root] = [:]
        let agents = entries.values.filter { known[$0.key.pid]?.kind != nil }.sorted { ($0.key.started, $0.key.pid) < ($1.key.started, $1.key.pid) }
        for entry in agents {
            let pid = entry.key.pid, kind = known[pid]?.kind
            let folder = Processes.folder(pid)
            // A part of the agent above it rather than another one.
            if entry.parent > 1, known[entry.parent]?.kind == kind, Processes.folder(entry.parent) == folder { continue }
            if entry.user != user, user != 0 { report.isLimited = true }
            roots[pid] = .session(report.sessions.count)
            report.sessions.append(.init(kind: kind?.rawValue ?? "", pid: pid, startedAt: Processes.startTime(entry.key), folder: short(folder ?? "")))
        }
        var tools: [Int32: String] = [:]
        for (pid, item) in known.sorted(by: { $0.key < $1.key }) {
            if let tool = item.buildTool { tools[pid] = tool }
            guard let device = item.device else { continue }
            roots[pid] = .device
            report.devices.append(.init(resource: device.resource, name: device.name, pid: pid))
        }

        report.claims = book.read()
        // What an agent marked as its work is its, wherever the process tree puts it.
        for claim in report.claims where claim.isMark {
            guard let index = report.session(of: claim) else { continue }
            for key in claim.processes where entries[key.pid]?.key == key && roots[key.pid] == nil {
                roots[key.pid] = .session(index)
                report.sessions[index].detached.append(key.pid)
            }
        }

        // The nearest root above every process.
        var owners: [Int32: Root?] = [:]
        func owner(_ pid: Int32) -> Root? {
            if let root = roots[pid] { return root }
            if let known = owners[pid] { return known }
            owners[pid] = .some(nil)  // ends a circle
            let result = entries[pid].flatMap { $0.parent > 1 && $0.parent != pid ? owner($0.parent) : nil }
            owners[pid] = .some(result)
            return result
        }
        func isInApp(_ pid: Int32) -> Bool {
            var next = pid, hops = 0
            while next > 1, hops < 64, let entry = entries[next] {
                if known[next]?.isApp == true { return true }
                next = entry.parent
                hops += 1
            }
            return false
        }

        var sessions: [String: Int] = [:]
        for pid in entries.keys { if case let .session(index)? = owner(pid), let id = known[pid]?.origin?.session { sessions[id] = index } }
        /// The session a process outside of every tree says it comes from.
        func session(_ origin: Origin, of pid: Int32) -> Int {
            if let id = origin.pid, let entry = entries[id], let mine = entries[pid], entry.key.started <= mine.key.started, case let .session(index)? = roots[id] { return index }
            if let id = origin.session, let index = sessions[id] { return index }
            let key = origin.session ?? "\(origin.kind) \(origin.pid ?? 0)"
            if let index = sessions[key] { return index }
            sessions[key] = report.sessions.count
            report.sessions.append(.init(kind: origin.kind, state: origin.pid == nil ? .unknown : .ended, folder: short(Processes.folder(pid) ?? "")))
            return report.sessions.count - 1
        }
        for (pid, entry) in entries.sorted(by: { ($0.value.key.started, $0.key) < ($1.value.key.started, $1.key) }) {
            guard entry.user == user, let origin = known[pid]?.origin, owner(pid) == nil, !isInApp(pid), pid != getpid() else { continue }
            let index = session(origin, of: pid)
            report.sessions[index].detached.append(pid)
            roots[pid] = .session(index)
            owners.removeAll(keepingCapacity: true)
        }

        // A compiler running under Rex may have no coding agent on this computer.
        // Report the job without inventing a lease, an agent or a task for it.
        report.activeBuilds = ActiveBuilds.observed(tools, entries: entries, claims: report.claims, owner: { pid in
            guard let index = owner(pid)?.sessionIndex, report.sessions[index].state == .running else { return nil }
            return index
        }, folder: Processes.folder, project: builds.projectName(at:))
        let buildRoots = Dictionary(uniqueKeysWithValues: report.activeBuilds.indices.map { (report.activeBuilds[$0].root.pid, $0) })
        var movedByBuild: [Int: Processes.Transfer] = [:]
        places = report.sessions.map { _ in [] }
        scopes = places.indices.map { index in report.claims.filter { $0.isMark && report.session(of: $0) == index }.flatMap(\.folders) }
        let time = Clock.monotonic(), date = Clock.now()
        /// Commands and marked processes, with the claims they stand for.
        var tasks: [Int32: Set<UInt64>] = [:], movedByTask: [UInt64: Processes.Transfer] = [:]
        var commandsOutsideAgents = false
        for claim in report.claims where claim.state == .held {
            for key in (claim.isCommand ? [claim.owner] : []) + claim.processes where entries[key.pid]?.key == key {
                tasks[key.pid, default: []].insert(claim.id)
                // A job on another computer can run under Rex or SSH, without a local coding agent.
                if owner(key.pid)?.sessionIndex == nil { commandsOutsideAgents = true }
            }
        }
        func jobs(above pid: Int32) -> (Set<UInt64>, Int?) {
            guard !tasks.isEmpty || !buildRoots.isEmpty else { return ([], nil) }
            var found: Set<UInt64> = [], next = pid, hops = 0, build: Int?
            while next > 1, hops < 64, let entry = entries[next] {
                if let ids = tasks[next] { found.formUnion(ids) }
                if build == nil { build = buildRoots[next] }
                next = entry.parent
                hops += 1
            }
            return (found, build)
        }
        var moved = [Processes.Transfer?](repeating: nil, count: report.sessions.count), counted: [Int32: (started: UInt64, bytes: Processes.Transfer)] = [:]
        for (pid, entry) in entries where entry.user == user || user == 0 {
            let session = owner(pid)?.sessionIndex
            guard session != nil || commandsOutsideAgents || !buildRoots.isEmpty else { continue }
            let (ids, build) = jobs(above: pid)
            guard session != nil || !ids.isEmpty || build != nil else { continue }
            if let bytes = Processes.transfer(pid) {
                counted[pid] = (entry.key.started, bytes)
                var sum = Processes.Transfer(read: 0, written: 0)
                if let old = transfers[pid], old.started == entry.key.started {
                    sum = .init(read: bytes.read - min(bytes.read, old.bytes.read), written: bytes.written - min(bytes.written, old.bytes.written))
                } else if let last, Processes.startTime(entry.key) > last.date {
                    // Started since, so all of it is new.
                    sum = bytes
                }
                if let session { moved[session] = (moved[session] ?? .init(read: 0, written: 0)) + sum }
                if let build { movedByBuild[build] = (movedByBuild[build] ?? .init(read: 0, written: 0)) + sum }
                for id in ids { movedByTask[id] = (movedByTask[id] ?? .init(read: 0, written: 0)) + sum }
            }
            guard let index = session else { continue }
            let folder = Processes.folder(pid)
            if let folder { places[index].insert(folder) }
            // Higher ones are handed out by the system for a moment and tell nobody anything.
            let ports = Set(Processes.ports(pid).filter { $0 > 0 && $0 < 49152 })
            if !ports.isEmpty {
                let project = folder.flatMap { builds.projectName(at: $0) } ?? ""
                for port in ports {
                    report.sessions[index].listeners.append(.init(port: port, pid: pid, project: project))
                }
            }
            for name in known[pid]?.mentions ?? [] {
                guard let device = report.devices.firstIndex(where: { $0.resource.detail == name }), !report.devices[device].users.contains(index) else { continue }
                report.devices[device].users.append(index)
            }
        }
        transfers = counted
        if let last, time >= last.time + 100 {
            func rate(_ bytes: UInt64) -> UInt64 { Self.rate(bytes, milliseconds: time - last.time) }
            for index in report.sessions.indices { if let sum = moved[index] { (report.sessions[index].diskRead, report.sessions[index].diskWritten) = (rate(sum.read), rate(sum.written)) } }
            report.traffic = movedByTask.mapValues { .init(read: rate($0.read), written: rate($0.written)) }
            for (index, bytes) in movedByBuild {
                report.activeBuilds[index].traffic = .init(read: rate(bytes.read), written: rate(bytes.written))
            }
        }
        for index in report.sessions.indices {
            report.sessions[index].listeners.sort { ($0.port, $0.pid) < ($1.port, $1.pid) }
            report.sessions[index].ports = Set(report.sessions[index].listeners.map(\.port)).sorted()
            let found = builds.builds(around: places[index], inside: scopes[index])
            report.sessions[index].buildBytes = found.reduce(0) { $0 + $1.allocated }
            report.sessions[index].builds = found.prefix(5).map { .init(path: short($0.path), allocated: $0.allocated, scannedAt: $0.scannedAt) }
        }
        last = (time, date)
        for index in report.devices.indices { report.devices[index].users.sort() }
        report.claims = report.claims.map { claim in
            var claim = claim
            claim.folders = claim.folders.map(short)
            claim.folder = short(claim.folder)
            return claim
        }
        return report
    }

    /// Keep a few significant bits to suppress noise without rounding a small transfer to zero.
    static func rate(_ bytes: UInt64, milliseconds: UInt64) -> UInt64 {
        guard bytes > 0, milliseconds > 0 else { return 0 }
        let value = max(1, min(bytes, (UInt64.max - 65_536) / 1000) * 1000 / milliseconds)
        let step = UInt64(1) << min(16, max(0, UInt64.bitWidth - value.leadingZeroBitCount - 4))
        return (value + step / 2) / step * step
    }

    /// Sessions of the last report that work on the project a file or folder belongs to.
    public func sessions(workingOn path: String) -> [Int] { places.indices.filter { builds.isWork(in: places[$0], inside: scopes[$0], on: path) } }

    /// Who the process belongs to, for a question about a single one.
    public func session(of pid: Int32, in report: WorkReport) -> Int? {
        for entry in Processes.chain(from: pid) {
            if let index = report.sessions.firstIndex(where: { $0.pid == entry.key.pid || $0.detached.contains(entry.key.pid) }) { return index }
            if report.devices.contains(where: { $0.pid == entry.key.pid }) { return nil }
        }
        return nil
    }

    private func short(_ path: String) -> String { !home.isEmpty && (path == home || path.hasPrefix(home + "/")) ? "~" + path.dropFirst(home.count) : path }

    private func learn(_ entries: [Int32: ProcessEntry], user: uid_t) {
        generation += 1
        for (pid, entry) in entries {
            // `exec` keeps the number and the start time but changes the name.
            if var old = known[pid], old.started == entry.key.started, old.name == entry.name {
                old.generation = generation
                known[pid] = old
                continue
            }
            var item = Known(started: entry.key.started, name: entry.name, generation: generation)
            #if os(Linux)
            let isReadable = entry.parent != 2 && pid != 2
            #else
            let isReadable = entry.user == user || user == 0
            #endif
            if isReadable {
                let facts = Processes.facts(pid)
                item.kind = CodingAgent.recognize(name: entry.name, facts: facts)
                if entry.user == user { item.buildTool = ActiveBuilds.tool(facts) }
                item.origin = Origin(facts.marks)
                item.isApp = facts.program.includes(".app/Contents/MacOS/") && !facts.program.includes("/Python.app/") && item.kind == nil
                item.device = Self.device(entry.name, facts)
                if item.device == nil { item.mentions = Self.identifiers(facts.arguments) }
            } else {
                item.kind = CodingAgent.recognize(name: entry.name)
            }
            known[pid] = item
        }
        for (pid, item) in known where item.generation != generation { known[pid] = nil }
    }

    // MARK: Devices

    static func device(_ name: String, _ facts: ProcessFacts) -> (ResourceName, String)? {
        if name == "launchd_sim" {
            // launchd_sim …/CoreSimulator/Devices/UDID/data/var/run/launchd_bootstrap.plist
            for argument in facts.arguments.dropFirst() {
                let parts = argument.split(separator: "/", omittingEmptySubsequences: false)
                guard let index = parts.firstIndex(of: "Devices"), index + 1 < parts.count, let resource = ResourceName("simulator:\(parts[index + 1])") else { continue }
                return (resource, Processes.simulatorName(parts[...(index + 1)].joined(separator: "/")) ?? "Simulator")
            }
        }
        if name.hasPrefix("qemu-system-") {
            for (index, argument) in facts.arguments.enumerated() {
                let model = argument.hasPrefix("@") ? String(argument.dropFirst()) : argument == "-avd" ? facts.arguments.dropFirst(index + 1).first : nil
                if let model, let resource = ResourceName("emulator:\(model)") { return (resource, model.split(separator: "_").joined(separator: " ")) }
            }
        }
        return nil
    }

    /// UDIDs of simulators among the arguments, such as `-destination id=…`.
    static func identifiers(_ arguments: [String]) -> [String] {
        var found: [String] = []
        for argument in arguments.prefix(200) where argument.utf8.count >= 36 && argument.utf8.count < 4096 {
            var run: [UInt8] = []
            for byte in Array(argument.utf8) + [0] {
                if (48...57).contains(byte) || (65...70).contains(byte) || byte == 45 {
                    run.append(byte)
                } else {
                    if run.count == 36, run[8] == 45, run[13] == 45, run[18] == 45, run[23] == 45 { found.append(String(decoding: run, as: UTF8.self)) }
                    run = []
                }
            }
        }
        return found
    }
}
