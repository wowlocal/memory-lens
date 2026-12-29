import Foundation
import LensWire

extension CodingAgent {
    package var symbol: String {
        switch self {
        case .claude: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .gemini: "sparkle"
        case .cursor: "cursorarrow"
        case .openCode: "curlybraces"
        case .copilot: "paperplane"
        case .droid: "gearshape"
        case .aider: "wrench.adjustable"
        }
    }

    package static func symbol(of id: String) -> String { CodingAgent(rawValue: id)?.symbol ?? "terminal" }
}

/// What the section about coding agents shows: who works on what, and which resource is whose.
/// A window and a phone draw the same board.
package struct WorkBoard: Equatable, Sendable {
    /// A running agent, or what a finished one left behind.
    package struct Agent: Identifiable, Equatable, Sendable {
        package let id: String
        package let kind: String
        package let state: WorkReport.Session.State
        /// The task, or else the folder: the first thing one wants to know.
        package let title: String
        package let subtitle: String
        let pid: Int32?
        let folder: String
        let members: [ProcessMemory]
        /// Nil when the agent did not say.
        package let task: String?
        package let memory: UInt64
        package let cpu: Double?
        package let gpu: Double?
        /// Bytes per second, read and written.
        package let disk: UInt64?
        package let processes: Int
        /// The largest programs with their memory.
        package let programs: [Program]
        package let ports: [UInt16]
        let portNames: [String]
        package let holds: [Holding]
        /// Tasks the agent told apart, by marking processes or by running a command for one.
        package let parts: [Part]
    }

    package struct Part: Identifiable, Equatable, Sendable {
        package let id: UInt64
        package let task: String
        package let detail: String
    }

    package struct Program: Equatable, Sendable {
        package let name: String
        package let memory: UInt64
    }

    package struct Holding: Hashable, Sendable {
        package let symbol: String
        package let title: String
        /// More about it, a line for each thing.
        package var note = ""
    }

    /// Something agents share: a simulator, a port, the right to run a heavy build.
    package struct Resource: Identifiable, Equatable, Sendable {
        package let id: String
        package let symbol: String
        package let title: String
        /// How agents call it, where the title does not say it.
        package let name: String
        /// A running simulator or emulator.
        package let isDevice: Bool
        /// Preserve the original spelling, including the case of device identifiers.
        let resource: ResourceName
        /// Only for what can be measured.
        package let memory: UInt64?
        package let cpu: Double?
        package let gpu: Double?
        package let disk: UInt64?
        package let users: [User]
        package let waiting: [User]
        /// A live driver, even when the coding agent is on another machine.
        var buildPID: Int32?
        package var isDim: Bool { users.isEmpty && buildPID == nil }
        package var unknownOwner: String {
            buildPID == nil ? "Кто использует, неизвестно" : "Кто запустил, неизвестно · без аренды"
        }
    }

    package struct User: Identifiable, Equatable, Sendable {
        package let id: String
        package let kind: String
        package let who: String
        /// Nil when nobody said it.
        package let task: String?
        /// Unix seconds. Nil when it was seen in the process list and nobody took a lease.
        package let until: UInt64?
        /// The lease, for giving it back by hand.
        package let claim: UInt64?
    }

    package private(set) var agents: [Agent] = []
    /// Programs that outlived the agent that started them, or whose session is not known.
    package private(set) var leftovers: [Agent] = []
    package private(set) var resources: [Resource] = []
    package private(set) var isLimited = false

    package init() {}

    @MainActor package init(_ report: WorkReport, processes: [ProcessMemory]) {
        self.init(report, activity: Self.collect(report, processes))
    }

    /// Walk potentially thousands of PIDs away from the UI. Only the small set
    /// of resulting rows needs the main actor's localized formatters.
    @concurrent package static func make(_ report: WorkReport, snapshot: ProcessSnapshot) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let activity = collect(report, snapshot.groups.flatMap(\.processes))
        guard !Task.isCancelled else { return nil }
        return await Self(report, activity: activity)
    }

    private struct Activity: Sendable {
        let usage: WorkUsage
        let members: [[ProcessMemory]]
    }

    private static func collect(_ report: WorkReport, _ processes: [ProcessMemory]) -> Activity {
        var members = [[ProcessMemory]](repeating: [], count: report.sessions.count)
        let usage = WorkUsage(report, processes: processes.map {
            .init(pid: $0.id, parent: $0.parentPID ?? 0, name: $0.name, memory: $0.physical ?? $0.footprint ?? 0,
                  cpu: $0.cpu, gpu: $0.gpu ?? (report.hasGraphicsRates ? 0 : nil), startID: $0.startID)
        }) { session, offset in
            members[session].append(processes[offset])
        }
        return Activity(usage: usage, members: members)
    }

    @MainActor private init(_ report: WorkReport, activity: Activity) {
        let usage = activity.usage, members = activity.members
        let names = Dictionary(report.devices.map { ($0.resource.key, $0.name) }) { first, _ in first }
        let ports = Self.portLabels(report, members: members)
        isLimited = report.isLimited

        let all = report.sessions.indices.map { index -> Agent in
            let session = report.sessions[index], load = usage.sessions[index], who = CodingAgent.title(of: session.kind)
            let task = report.task(of: index), folder = session.folder.split(separator: "/").last.map(String.init) ?? ""
            let holds = report.claims.filter { $0.state == .held && report.session(of: $0) == index }.flatMap(\.resources)
                .map { name in
                    let label = name.port.flatMap { ports[$0]?.short }
                    return Holding(symbol: Self.symbol(name, names), title: label ?? Self.title(name, names))
                }
            let builds = session.buildBytes == 0 ? [] : [Holding(symbol: "externaldrive", title: "Папки сборок \(Format.bytes(session.buildBytes))", note: Self.note(session))]
            let title: String, subtitle: String
            switch session.state {
            case .running:
                title = task ?? (folder.isEmpty || folder == "~" ? who : folder)
                subtitle = [title == who ? nil : who, session.pid > 0 ? "PID \(session.pid)" : nil,
                            session.folder.isEmpty ? nil : session.folder, session.startedAt > 0 ? "с \(Self.start(session.startedAt))" : nil]
                    .compactMap { $0 }.joined(separator: " · ")
            case .ended: (title, subtitle) = ("\(who) уже завершился", session.folder)
            case .unknown: (title, subtitle) = ("Запустил \(who)", session.folder.isEmpty ? "сессия неизвестна" : "\(session.folder) · сессия неизвестна")
            }
            return Agent(id: session.pid > 0 ? "\(session.pid)-\(session.startedAt)" : "left-\(session.detached.first ?? 0)", kind: session.kind, state: session.state,
                         title: title, subtitle: subtitle, pid: session.pid > 0 ? session.pid : nil, folder: session.folder, members: members[index],
                         task: task, memory: load.memory, cpu: load.cpu, gpu: load.gpu,
                         disk: session.traffic?.total, processes: load.processes,
                         programs: load.programs.map { Program(name: $0.key, memory: $0.value) }
                             .sorted { ($1.memory, $0.name) < ($0.memory, $1.name) }.prefix(3).map { $0 },
                         ports: session.ports, portNames: session.ports.map { ports[$0]?.short ?? "Порт \($0)" },
                         holds: holds.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } + builds,
                         parts: report.claims.filter { $0.state == .held && report.session(of: $0) == index && ($0.isMark || $0.isCommand) }.compactMap { Self.part($0, usage.claims[$0.id], report.traffic[$0.id]) })
        }
        agents = Self.steady(all.filter { $0.state == .running })
        leftovers = Self.steady(all.filter { $0.state != .running && $0.processes > 0 })

        // A listening process is evidence even if it never took a lease, just like `who port:…`.
        var observed: [ResourceName: Set<Int>] = [:], devices: [ResourceName: WorkUsage.Load] = [:]
        for (index, device) in report.devices.enumerated() {
            observed[device.resource, default: []].formUnion(device.users)
            devices[device.resource] = usage.devices[index]
        }
        for (index, session) in report.sessions.enumerated() {
            for port in session.ports {
                if let name = ResourceName("port:\(port)") { observed[name, default: []].insert(index) }
            }
        }
        var listed = Set(observed.keys)
        for claim in report.claims where claim.state != .revoked {
            listed.formUnion(claim.resources)
        }
        resources = listed.map { resource in
            let claims = report.claims.filter { $0.resources.contains(resource) }
            let held = claims.filter { $0.state == .held }
            var users = held.map(Self.user)
            for index in (observed[resource] ?? []).sorted() where report.sessions.indices.contains(index) {
                let session = report.sessions[index]
                guard !held.contains(where: { report.session(of: $0) == index }) else { continue }
                users.append(User(id: "session-\(index)", kind: session.kind, who: CodingAgent.title(of: session.kind), task: report.task(of: index), until: nil, claim: nil))
            }
            let command = held.count == 1 && held[0].isCommand && held[0].resources.count == 1 && devices[resource] == nil ? held[0].id : nil
            let load = devices[resource] ?? command.flatMap { usage.claims[$0] }
            let disk = command.flatMap { report.traffic[$0]?.total }
            let port = resource.port.flatMap { ports[$0] }
            return Resource(id: resource.key, symbol: Self.symbol(resource, names), title: port?.title ?? Self.title(resource, names),
                            name: port?.subtitle ?? (Self.isPlain(resource) ? "" : resource.text),
                            isDevice: devices[resource] != nil, resource: resource, memory: load?.memory, cpu: load?.cpu, gpu: load?.gpu, disk: disk,
                            users: users, waiting: claims.filter { $0.state == .waiting }.map(Self.user))
        }
        for build in report.activeBuilds {
            guard let load = usage.activeBuilds[build.root.pid] else { continue }
            let id = "build#\(build.root.pid)-\(build.root.started)"
            var users: [User] = []
            if let index = build.session, report.sessions.indices.contains(index) {
                let session = report.sessions[index]
                users.append(User(id: "session-\(index)", kind: session.kind, who: CodingAgent.title(of: session.kind),
                                  task: report.task(ofBuild: build), until: nil, claim: nil))
            }
            let title = build.project.isEmpty ? build.tool : build.project
            let parts = [build.project.isEmpty ? "" : build.tool, "PID \(build.root.pid)", build.launcher]
            resources.append(Resource(id: id, symbol: "hammer", title: "Сборка · \(title)",
                                      name: parts.filter { !$0.isEmpty }.joined(separator: " · "),
                                      isDevice: false, resource: ResourceName("build")!, memory: load.memory, cpu: load.cpu,
                                      gpu: load.gpu, disk: build.traffic?.total, users: users, waiting: [], buildPID: build.root.pid))
        }
        resources.sort { ($0.isDim ? 1 : 0, $0.title, $0.id) < ($1.isDim ? 1 : 0, $1.title, $1.id) }
    }

    package var isEmpty: Bool { agents.isEmpty && leftovers.isEmpty && resources.isEmpty }
    package var agentMemory: UInt64 { (agents + leftovers).reduce(0) { $0 + $1.memory } }
    /// Simulators and emulators count apart from the agents.
    package var deviceMemory: UInt64 { resources.filter(\.isDevice).reduce(0) { $0 + ($1.memory ?? 0) } }

    /// The largest first, but without places changing at every reading: those of about the same
    /// size stay in the order in which they started.
    private static func steady(_ agents: [Agent]) -> [Agent] {
        func size(_ agent: Agent) -> Int { UInt64.bitWidth - agent.memory.leadingZeroBitCount }
        return agents.enumerated().sorted { (size($1.element), $0.offset) < (size($0.element), $1.offset) }.map(\.element)
    }

    private struct PortLabel {
        let title: String
        let subtitle: String
        let short: String
    }

    /// Prefer the listening program's own project over the folder where the coding agent started.
    /// Older servers only sent the latter. A lease can also precede the first open socket.
    private static func portLabels(_ report: WorkReport, members: [[ProcessMemory]]) -> [UInt16: PortLabel] {
        func project(_ path: String) -> String? {
            guard let part = path.split(separator: "/").last, !part.hasPrefix("."),
                  !["~", "Developer", "Projects", "tmp", "bin", "src", "build", "dist", "node_modules"].contains(part) else { return nil }
            return String(part)
        }
        var titles: [UInt16: [String]] = [:], programs: [UInt16: [String]] = [:]
        for (index, session) in report.sessions.enumerated() where !session.ports.isEmpty {
            let fallback = project(session.folder) ?? report.task(of: index)
            let listeners = Dictionary(grouping: session.listeners, by: \.port)
            let byID = Dictionary(members[index].map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            for port in session.ports {
                let sockets = listeners[port] ?? []
                if sockets.isEmpty { titles[port, default: []].append(fallback ?? CodingAgent.title(of: session.kind)) }
                for socket in sockets {
                    let program = byID[socket.pid]
                    let title = project(socket.project) ?? fallback ?? program ?? CodingAgent.title(of: session.kind)
                    titles[port, default: []].append(title)
                    if let program { programs[port, default: []].append("\(program) · PID \(socket.pid)") }
                }
            }
        }
        let open = Set(titles.keys)
        for claim in report.claims where claim.state != .revoked {
            for port in claim.resources.compactMap(\.port) where !open.contains(port) {
                let fallback = claim.task.isEmpty ? CodingAgent.title(of: claim.agentKind) : claim.task
                titles[port, default: []].append(project(claim.folder) ?? fallback)
            }
        }
        var result: [UInt16: PortLabel] = [:]
        for (port, labels) in titles {
            let title = Set(labels.filter { !$0.isEmpty }).sorted().joined(separator: ", ")
            guard !title.isEmpty else { continue }
            let subtitle = (["Порт \(port)"] + Set(programs[port] ?? []).sorted()).joined(separator: " · ")
            result[port] = PortLabel(title: title, subtitle: subtitle, short: "\(title) · \(port)")
        }
        return result
    }

    /// "Поиск", "1,2 ГиБ · CPU 93 % · GPU 21 % · диск 14 МиБ/с · ~/search 12 ГиБ"
    @MainActor private static func part(_ claim: Claim, _ load: WorkUsage.Load?, _ traffic: WorkReport.Traffic?) -> Part? {
        guard load != nil || !claim.folders.isEmpty else { return nil }
        let size = load.map { [Format.bytes($0.memory)] + Self.load($0.cpu, $0.gpu, traffic?.total) } ?? []
        let folders = claim.folders.isEmpty ? [] : [claim.folders.joined(separator: ", ") + (claim.folderBytes > 0 ? " \(Format.bytes(claim.folderBytes))" : "")]
        return Part(id: claim.id, task: claim.task, detail: (size + folders).joined(separator: " · "))
    }

    /// The folders behind the sum: they are taken while the agent works on their project.
    @MainActor private static func note(_ session: WorkReport.Session) -> String {
        let rest = session.buildBytes - min(session.buildBytes, session.builds.reduce(0) { $0 + $1.allocated })
        return (session.builds.map { "\($0.path) — \(Format.bytes($0.allocated))" } + (rest > 0 ? ["и другие — \(Format.bytes(rest))"] : [])
            + [session.builds.map(\.scannedAt).min().map { "Замер \(Format.age(since: $0))" }].compactMap { $0 }).joined(separator: "\n")
    }

    /// Keep a measured zero distinct from a missing counter or the first reading.
    @MainActor fileprivate static func load(_ cpu: Double?, _ gpu: Double?, _ disk: UInt64?, showDisk: Bool = true) -> [String] {
        var parts = ["CPU " + (cpu.map(Format.percent) ?? "—"), "GPU " + (gpu.map(Format.percent) ?? "—")]
        if showDisk { parts.append("диск " + (disk.map { Format.bytes($0) + "/с" } ?? "—")) }
        return parts
    }

    @MainActor private static func start(_ time: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(time))
        return Calendar.current.isDateInToday(date) ? Format.clock(date) : Format.day(date)
    }

    private static func user(_ claim: Claim) -> User {
        User(id: "claim-\(claim.id)", kind: claim.agentKind, who: claim.agentKind.isEmpty ? "Процесс \(claim.owner.pid)" : CodingAgent.title(of: claim.agentKind),
             task: claim.task.isEmpty ? nil : claim.task, until: claim.expiresAt, claim: claim.id)
    }

    private static func isPlain(_ resource: ResourceName) -> Bool {
        switch resource.kind {
        case .port, .build, .desktop, nil: true
        case .simulator, .emulator, .device: false
        }
    }

    private static func symbol(_ resource: ResourceName, _ names: [String: String]) -> String {
        switch resource.kind {
        case .simulator where names[resource.key]?.contains("iPad") == true: "ipad"
        case .simulator where names[resource.key]?.contains("Watch") == true: "applewatch"
        case .simulator: "iphone"
        case .emulator: "apps.iphone"
        case .device: "ipad.and.iphone"
        case .port: "network"
        case .build: "hammer"
        case .desktop: "cursorarrow.rays"
        case nil: "tag"
        }
    }

    private static func title(_ resource: ResourceName, _ names: [String: String]) -> String {
        if let name = names[resource.key] { return name }
        let detail = resource.detail ?? ""
        return switch resource.kind {
        case .simulator: "Симулятор \(detail.prefix(8))"
        case .emulator: "Эмулятор \(detail)"
        case .device: "Устройство \(detail.prefix(12))"
        case .port: "Порт \(detail)"
        case .build: detail.isEmpty ? "Сборка" : "Сборка \(detail)"
        case .desktop: "Рабочий стол"
        case nil: resource.text
        }
    }
}

extension WorkBoard.User {
    /// "Экран входа · не дольше 24 мин", or that nobody told the task.
    @MainActor package func detail(isWaiting: Bool = false) -> String {
        let left = until.map { until in
            let minutes = (Int(clamping: until) - Int(Date.now.timeIntervalSince1970) + 59) / 60
            return isWaiting ? "ждёт" : minutes < 1 ? "заканчивается" : minutes < 60 ? "не дольше \(minutes) мин" : "не дольше \((minutes + 59) / 60) ч"
        } ?? "без аренды"
        return "\(task ?? "задача не названа") · \(left)"
    }
}

extension WorkBoard.Agent {
    /// "swift-frontend 6,1 ГиБ, node 1,2 ГиБ · порты 3000, 8080"
    @MainActor package var details: String {
        var parts = [programs.map { "\($0.name) \(Format.bytes($0.memory))" }.joined(separator: ", ")]
        if !portNames.isEmpty { parts.append(portNames.prefix(4).joined(separator: ", ") + (portNames.count > 4 ? "…" : "")) }
        if processes > 1 { parts.append(Format.processes(processes)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @MainActor package var load: String { WorkBoard.load(cpu, gpu, disk).joined(separator: " · ") }
}

extension WorkBoard.Resource {
    @MainActor package var load: String {
        guard memory != nil || cpu != nil || gpu != nil || disk != nil else { return "" }
        return WorkBoard.load(cpu, gpu, disk, showDisk: !isDevice).joined(separator: " · ")
    }
}
