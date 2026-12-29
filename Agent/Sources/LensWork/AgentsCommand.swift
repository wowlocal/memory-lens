import LensDisk
import LensSampling
import LensWire

/// `agents` and `who`: which coding agent uses what, and for which task.
enum AgentsCommand {
    static let usage = """
    agents          Coding agents on this machine: task, folder, memory, CPU, GPU, disk traffic, build folders,
                    ports and leases, active builds, running simulators, and programs left behind by finished sessions
    who NAME|PID|PATH
                    Who holds or uses a resource, a process or a folder: who port:3000, who simulator:UDID,
                    who 4123, who ./target (agents that work on the same project)

      -j, --json    One JSON object. What is not known is null; "evidence" says how a user was found:
                    lease, mark, process-tree, environment, command, project or observed-build

    Exit status: 0 done, 1 failed, 2 wrong usage or nothing found.
    """

    private static func options(_ arguments: ArraySlice<String>) throws -> (isJSON: Bool, words: [String])? {
        if arguments.contains("-h") || arguments.contains("--help") {
            print(usage)
            return nil
        }
        let words = arguments.filter { $0 != "-j" && $0 != "--json" }
        if let unknown = words.first(where: { $0.hasPrefix("-") }) { throw UsageProblem("unknown option \(unknown)") }
        return (words.count < arguments.count, Array(words))
    }

    // MARK: agents

    static func agents(_ arguments: ArraySlice<String>) throws -> Int32 {
        guard let (isJSON, _) = try options(arguments) else { return WorkExit.success }
        let sampler = HostSampler()
        _ = sampler.processes(everything: false)
        _ = sampler.graphicsLoads()
        let watch = WorkWatch()
        _ = watch.report()
        // Everything but memory is the difference between two readings.
        usleep(300_000)
        let report = watch.report(), graphics = sampler.graphicsLoads()
        let unused: Double? = sampler.hasGraphicsRates ? 0 : nil
        let usage = WorkUsage(report, processes: sampler.processes(everything: true).map {
            .init(pid: $0.pid, parent: $0.parent, name: $0.name, memory: $0.footprint ?? 0, cpu: $0.cpu.map { Double($0) / 1000 },
                  gpu: graphics[$0.pid].map { Double($0) / 1000 } ?? unused, startID: $0.startID)
        })
        print(isJSON ? json(report, usage).encoded : text(report, usage))
        return WorkExit.success
    }

    private static func number(_ value: UInt64?) -> JSONText { value.map { .number($0) } ?? .null }
    private static func texts(_ values: [String]) -> JSONText { .list(values.map { .text($0) }) }

    private static func json(_ load: WorkUsage.Load) -> [(String, JSONText)] {
        [("processes", .number(UInt64(load.processes))), ("footprintBytes", .number(load.memory)), ("cpuCores", load.cpu.map { .decimal($0) } ?? .null),
         ("gpuShare", load.gpu.map { .decimal($0) } ?? .null)]
    }

    private static func traffic(_ read: UInt64?, _ written: UInt64?) -> [(String, JSONText)] {
        [("diskReadBytesPerSecond", number(read)), ("diskWrittenBytesPerSecond", number(written))]
    }

    private static func mark(_ claim: Claim, _ report: WorkReport, _ usage: WorkUsage) -> JSONText {
        let rate = report.traffic[claim.id]
        var fields: [(String, JSONText)] = [("task", .text(claim.task)), ("pids", .list(claim.processes.map { .number(UInt64($0.pid)) })), ("folders", texts(claim.folders))]
        fields.append(("folderBytes", claim.measuredAt > 0 ? .number(claim.folderBytes) : .null))
        fields.append(("foldersMeasuredAt", claim.measuredAt > 0 ? .number(claim.measuredAt) : .null))
        return .object(fields + json(usage.claims[claim.id] ?? .init()) + traffic(rate?.read, rate?.written))
    }

    private static func agent(_ index: Int, _ report: WorkReport, _ usage: WorkUsage) -> JSONText {
        let session = report.sessions[index], load = usage.sessions[index]
        let state = switch session.state { case .running: "running"; case .ended: "ended"; case .unknown: "unknown" }
        let own = report.claims.filter { $0.state == .held && report.session(of: $0) == index }
        var fields: [(String, JSONText)] = [
            ("agent", .optional(session.kind)), ("state", .text(state)), ("pid", session.pid > 0 ? .number(UInt64(session.pid)) : .null),
            ("folder", .optional(session.folder)), ("task", .optional(report.task(of: index))), ("startedAt", session.startedAt > 0 ? .number(session.startedAt) : .null),
        ]
        fields += json(load) + traffic(session.diskRead, session.diskWritten)
        fields.append(("topPrograms", .list(top(load).map { .object([("name", .text($0.key)), ("footprintBytes", .number($0.value))]) })))
        fields.append(("buildBytes", .number(session.buildBytes)))
        fields.append(("largestBuilds", .list(session.builds.map { .object([("path", .text($0.path)), ("bytes", .number($0.allocated)), ("scannedAt", .number($0.scannedAt))]) })))
        fields.append(("marks", .list(own.filter(\.isMark).map { mark($0, report, usage) })))
        fields.append(("ports", .list(session.ports.map { .number(UInt64($0)) })))
        fields.append(("listeners", .list(session.listeners.map {
            .object([("port", .number(UInt64($0.port))), ("pid", .number(UInt64($0.pid))), ("project", .optional($0.project))])
        })))
        fields.append(("detachedPids", .list(session.detached.map { .number(UInt64($0)) })))
        fields.append(("resources", texts(own.flatMap(\.resources).map(\.text))))
        return .object(fields)
    }

    static func json(_ report: WorkReport, _ usage: WorkUsage) -> JSONText {
        func activeBuild(_ build: WorkReport.ActiveBuild) -> JSONText? {
            guard let load = usage.activeBuilds[build.root.pid] else { return nil }
            let user = observed(build, in: report)
            let fields: [(String, JSONText)] = [
                ("pid", .number(UInt64(build.root.pid))), ("tool", .text(build.tool)),
                ("project", .optional(build.project)), ("launcher", .optional(build.launcher)),
                ("agent", .optional(user.kind)), ("agentPid", user.kind.isEmpty ? .null : number(user.pid.map(UInt64.init))),
                ("task", .optional(user.task))
            ]
            return .object(fields + json(load) + traffic(build.traffic?.read, build.traffic?.written))
        }
        func lease(_ claim: Claim) -> JSONText {
            guard claim.isCommand, let load = usage.claims[claim.id], case let .object(fields) = LeaseCommand.json(claim) else {
                return LeaseCommand.json(claim)
            }
            let rate = report.traffic[claim.id]
            return .object(fields + json(load) + traffic(rate?.read, rate?.written))
        }
        return .object([
            ("agents", .list(report.sessions.indices.map { agent($0, report, usage) })),
            ("devices", .list(report.devices.indices.map { index in
                let device = report.devices[index]
                return .object([("resource", .text(device.resource.text)), ("name", .text(device.name)), ("pid", .number(UInt64(device.pid)))] + json(usage.devices[index])
                    + [("usedBy", .list(users(of: device.resource, in: report).map(\.json)))])
            })),
            ("leases", .list(report.claims.filter { !$0.resources.isEmpty }.map(lease))),
            ("activeBuilds", .list(report.activeBuilds.compactMap(activeBuild))),
            ("isLimited", .flag(report.isLimited)),
        ])
    }

    private static func top(_ load: WorkUsage.Load) -> [(key: String, value: UInt64)] {
        Array(load.programs.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(3))
    }

    static func text(_ report: WorkReport, _ usage: WorkUsage) -> String {
        var lines: [String] = []
        func percent(_ value: Double?) -> String {
            guard let value else { return "—" }
            let tenths = Int((value * 1000).rounded())
            return tenths % 10 == 0 ? "\(tenths / 10)%" : "\(tenths / 10).\(tenths % 10)%"
        }
        func describe(_ load: WorkUsage.Load) -> String {
            "\(Words.size(load.memory)), CPU \(percent(load.cpu)), GPU \(percent(load.gpu)), \(load.processes) processes"
        }
        for (index, session) in report.sessions.enumerated() {
            let title = CodingAgent.title(of: session.kind), load = usage.sessions[index]
            let line = switch session.state {
            case .running: "\(title) (\(session.pid)) in \(session.folder.isEmpty ? "an unknown folder" : session.folder): \(report.task(of: index) ?? "task not named")"
            case .ended: "Left by a finished \(title) session"
            case .unknown: "Started by \(title), session unknown"
            }
            lines.append(line)
            lines.append("    \(describe(load)): \(top(load).map { "\($0.key) \(Words.size($0.value))" }.joined(separator: ", "))")
            for mark in report.claims where mark.isMark && report.session(of: mark) == index {
                var parts = [usage.claims[mark.id].map(describe) ?? "no processes"]
                if let moved = report.traffic[mark.id] { parts.append("disk \(Words.size(moved.total))/s") }
                if !mark.folders.isEmpty { parts.append(mark.folders.joined(separator: ", ") + (mark.folderBytes > 0 ? " (\(Words.size(mark.folderBytes)))" : "")) }
                lines.append("    “\(mark.task)”: \(parts.joined(separator: "; "))")
            }
            if let rate = session.traffic { lines.append("    disk: reads \(Words.size(rate.read))/s, writes \(Words.size(rate.written))/s") }
            if session.buildBytes > 0 { lines.append("    builds \(Words.size(session.buildBytes)): \(session.builds.prefix(3).map { "\($0.path) \(Words.size($0.allocated))" }.joined(separator: ", "))") }
            if !session.ports.isEmpty { lines.append("    listens on \(session.ports.map(String.init).joined(separator: ", "))") }
            let held = report.claims.filter { $0.state == .held && report.session(of: $0) == index && !$0.resources.isEmpty }
            if !held.isEmpty { lines.append("    holds \(held.map { "\(Words.names($0)) for “\($0.task)”" }.joined(separator: ", "))") }
        }
        if report.sessions.isEmpty { lines.append("No coding agents are running") }
        for build in report.activeBuilds {
            guard let load = usage.activeBuilds[build.root.pid] else { continue }
            let user = observed(build, in: report)
            let owner = user.kind.isEmpty ? "agent unknown" : CodingAgent.title(of: user.kind)
            let context = [build.project, build.launcher, owner, user.task ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
            lines.append("Active build: \(build.tool) (\(build.root.pid)), \(context) — \(describe(load))")
        }
        for (index, device) in report.devices.enumerated() {
            let users = users(of: device.resource, in: report).map(\.text).joined(separator: "; ")
            lines.append("\(device.name) (\(device.resource.text)): \(describe(usage.devices[index])), \(users.isEmpty ? "user unknown" : users)")
        }
        for claim in report.claims where !claim.resources.isEmpty && (claim.state == .waiting || report.session(of: claim) == nil) {
            lines.append("\(Words.names(claim)): \(claim.state == .waiting ? "wanted" : claim.state == .held ? "held" : "lost") by \(Words.holder(claim))")
            if claim.isCommand, let load = usage.claims[claim.id] {
                let disk = report.traffic[claim.id].map { ", disk \(Words.size($0.total))/s" } ?? ""
                lines.append("    " + describe(load) + disk)
            }
        }
        if report.isLimited { lines.append("Some agents belong to another user, so their folders and leases are hidden") }
        return lines.joined(separator: "\n")
    }

    // MARK: who

    struct User {
        var kind: String, pid: Int32?, folder: String, task: String?, evidence: String

        var json: JSONText {
            .object([("agent", .optional(kind)), ("pid", pid.map { .number(UInt64($0)) } ?? .null), ("folder", .optional(folder)), ("task", .optional(task)), ("evidence", .text(evidence))])
        }

        var text: String {
            let who = kind.isEmpty ? "process \(pid ?? 0)" : CodingAgent.title(of: kind) + (pid.map { " (\($0))" } ?? "")
            let why = ["lease": "by lease", "mark": "marked for this task", "process-tree": "started it", "environment": "started it, then it was detached", "command": "names it in a command", "project": "works on this project", "observed-build": "observed build command"][evidence] ?? evidence
            return "\(who)\(folder.isEmpty ? "" : " in \(folder)"): \(task ?? "task not named") [\(why)]"
        }
    }

    private static func observed(_ build: WorkReport.ActiveBuild, in report: WorkReport) -> User {
        guard let index = build.session, report.sessions.indices.contains(index) else {
            return User(kind: "", pid: build.root.pid, folder: "", task: nil, evidence: "observed-build")
        }
        let session = report.sessions[index]
        return User(kind: session.kind, pid: session.pid, folder: session.folder, task: report.task(ofBuild: build), evidence: "observed-build")
    }

    /// Everybody a lease or a fact connects with a resource. Leases come first.
    static func users(of resource: ResourceName, in report: WorkReport) -> [User] {
        var users = report.claims.filter { $0.state == .held && $0.resources.contains(resource) }.map {
            User(kind: $0.agentKind, pid: $0.agent?.pid ?? $0.owner.pid, folder: $0.folder, task: $0.task, evidence: "lease")
        }
        func add(_ index: Int, _ evidence: String) {
            let session = report.sessions[index]
            guard session.pid == 0 || !users.contains(where: { $0.pid == session.pid }) else { return }
            users.append(User(kind: session.kind, pid: session.pid > 0 ? session.pid : nil, folder: session.folder, task: report.task(of: index), evidence: evidence))
        }
        for device in report.devices where device.resource == resource { device.users.forEach { add($0, "command") } }
        if let port = resource.port { for (index, session) in report.sessions.enumerated() where session.ports.contains(port) { add(index, "process-tree") } }
        if resource.key == "build" {
            for build in report.activeBuilds {
                let active = observed(build, in: report)
                if !users.contains(where: { $0.pid == active.pid }) { users.append(active) }
            }
        }
        return users
    }

    private static func users(workingOn path: String, _ watch: WorkWatch, _ report: WorkReport) -> [User] {
        watch.sessions(workingOn: path).map { index in
            let session = report.sessions[index]
            return User(kind: session.kind, pid: session.pid > 0 ? session.pid : nil, folder: session.folder, task: report.task(of: index), evidence: "project")
        }
    }

    /// Walk up once. A task may have its own subtree, even on a worker with no agent parent.
    static func users(ofProcess chain: [ProcessKey], in report: WorkReport) -> [User] {
        let build = report.activeBuilds.first { chain.contains($0.root) }
        for key in chain {
            if let device = report.devices.first(where: { $0.pid == key.pid }) { return users(of: device.resource, in: report) }
            if let claim = report.claims.first(where: { $0.state == .held && ($0.processes.contains(key) || ($0.isCommand && $0.owner == key)) }) {
                return [User(kind: claim.agentKind, pid: claim.agent?.pid ?? claim.owner.pid, folder: claim.folder,
                             task: claim.task, evidence: claim.isMark ? "mark" : "lease")]
            }
            if let index = report.sessions.firstIndex(where: { $0.pid == key.pid || $0.detached.contains(key.pid) }) {
                let session = report.sessions[index]
                let task = if let build, build.session == index { report.task(ofBuild: build) } else { report.task(of: index) }
                return [User(kind: session.kind, pid: session.pid > 0 ? session.pid : nil, folder: session.folder, task: task,
                             evidence: session.detached.contains(key.pid) ? "environment" : "process-tree")]
            }
        }
        if let build { return [observed(build, in: report)] }
        return []
    }

    /// For the list of builds of the command `disk`.
    static func builders(_ paths: [String]) -> [String: [DiskCommand.User]] {
        guard !paths.isEmpty else { return [:] }
        let watch = WorkWatch(), report = watch.report()
        return Dictionary(uniqueKeysWithValues: Set(paths).map { path in
            (path, users(workingOn: path, watch, report).map { .init(text: "\(CodingAgent.title(of: $0.kind))\($0.task.map { " (\($0))" } ?? "")", json: $0.json.encoded) })
        })
    }

    static func who(_ arguments: ArraySlice<String>) throws -> Int32 {
        guard let (isJSON, words) = try options(arguments) else { return WorkExit.success }
        guard words.count == 1, let word = words.first else { throw UsageProblem("name one resource or process, for example port:3000") }
        let watch = WorkWatch(), report = watch.report()
        var found: [User] = [], waiting: [Claim] = []
        if let pid = Int32(word) {
            guard let entry = Processes.entry(pid) else { throw UsageProblem("no process \(pid)") }
            found = users(ofProcess: Processes.chain(from: pid).map(\.key), in: report)
            if !isJSON, found.isEmpty { print("\(entry.name) (\(pid)): no coding agent is known to use it") }
        } else if let first = word.first, "/.~".contains(first) {
            guard let resolved = realpath(word, nil) else { throw UsageProblem("no such file or folder: \(word)") }
            let path = String(cString: resolved)
            free(resolved)
            found = users(workingOn: path, watch, report)
            if !isJSON, found.isEmpty { print("\(path): no coding agent is known to work on it") }
        } else {
            guard let resource = ResourceName(word) else { throw UsageProblem("\(word) cannot name a resource") }
            found = users(of: resource, in: report)
            waiting = report.claims.filter { $0.state == .waiting && $0.resources.contains(resource) }
            if !isJSON, found.isEmpty { print("\(resource.text): nobody is known to use it") }
        }
        if isJSON {
            print(JSONText.object([("resource", .text(word)), ("usedBy", .list(found.map(\.json))), ("waiting", .list(waiting.map(LeaseCommand.json)))]).encoded)
        } else {
            found.forEach { print($0.text) }
            waiting.forEach { print("waiting: \(Words.holder($0))") }
        }
        return found.isEmpty ? WorkExit.usage : WorkExit.success
    }
}

/// The commands about coding agents, with the same words and output on every system.
public enum WorkCommand {
    public static let names: Set<String> = ["agents", "who", "lease", "skill", "mcp", "hook"]

    /// Agents that work on the projects of some builds, by path.
    public static func builders(_ paths: [String]) -> [String: [DiskCommand.User]] { AgentsCommand.builders(paths) }

    /// Runs the command, whose name comes first. The Mac app can tell more than the agent.
    public static func run(_ arguments: [String], isApp: Bool, version: String) -> Int32 {
        let rest = arguments.dropFirst(), name = arguments.first ?? ""
        do {
            switch name {
            case "agents": return try AgentsCommand.agents(rest)
            case "who": return try AgentsCommand.who(rest)
            case "lease": return try LeaseCommand.run(rest)
            case "skill": return try SkillCommand.run(rest, isApp: isApp)
            case "hook": return try HookCommand.run(rest)
            case "mcp": return try MCPCommand.run(rest, isApp: isApp, version: version)
            default: throw UsageProblem("unknown command")
            }
        } catch let problem as UsageProblem {
            fputs("\(name): \(problem). See \(name) --help\n", stderr)
            return WorkExit.usage
        } catch {
            fputs("\(name): \(error)\n", stderr)
            return WorkExit.failure
        }
    }
}
