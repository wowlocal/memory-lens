import LensDisk
import LensSampling
import LensWire

/// `lease` of `memory-lens` and `memory-lens-agent`.
enum LeaseCommand {
    static let usage = """
    lease take NAME... --task TEXT      Take resources, all of them or none. The lease belongs to the
                                        coding agent that runs this and ends with it, or after --for.
                                        Asking again for the same task renews it
    lease run NAME... --task TEXT -- COMMAND [ARGUMENT]...
                                        Run a command that holds the resources until it ends. Its exit
                                        status is that of the command
    lease release [NAME]... | --all     Give back leases of this agent
    lease task TEXT                     Say what this agent is working on, without taking anything
    lease mark --task TEXT [PID]... [--folder PATH]...
                                        Say that running processes, with all they start, and folders belong
                                        to that task of this agent. One mark for each task, and marking
                                        again adds to it. Their memory, CPU, GPU and disk traffic
                                        count for it, and the folders are measured (again each time)
    lease unmark [--task TEXT] | --all  Take marks back
    lease list                          Leases in force, and who waits

      -t, --task TEXT   What it is for, in a few words. People and other agents see it
          --for TIME    Longest time to hold it: 90s, 30m, 2h (take 30m, run 4h, task and mark 8h; at most 24h)
      -w, --wait TIME   Wait for a busy resource, first come first served (default 0, at most 1h)
          --slots N     Let up to N hold it at once, if the others agree (default 1)
          --shared      Let any number hold it, but nobody who wants it alone
          --force       release: take it from another agent, which will be told by whom
      -j, --json        One JSON object

    Names: simulator:UDID  emulator:AVD  device:UDID  port:3000  build  desktop, or your own.
    Leases are advice between agents: nothing is blocked and no process is ended.
    Exit status: 0 done, 1 failed, 2 wrong usage, 75 busy.
    """

    struct Options {
        var names: [ResourceName] = []
        var words: [String] = []
        var task: String?
        var duration: UInt64?
        var patience: UInt64 = 0
        var limit: UInt64 = 1
        var command: [String] = []
        var folders: [String] = []
        var isJSON = false, isForced = false, isAll = false

        init(_ arguments: ArraySlice<String>, takesNames: Bool) throws {
            var rest = arguments
            func value(_ option: String) throws -> String {
                guard let value = rest.popFirst() else { throw UsageProblem("\(option) needs a value") }
                return value
            }
            func time(_ option: String, limit: UInt64) throws -> UInt64 {
                guard let seconds = Words.parse(duration: try value(option)) else { throw UsageProblem("\(option) needs a time such as 90s, 30m or 2h") }
                return min(seconds, limit)
            }
            while let argument = rest.popFirst() {
                switch argument {
                case "-t", "--task": task = try value(argument).singleLine(limit: 200)
                case "--folder": folders.append(try value(argument))
                case "--for": duration = max(1, try time(argument, limit: 86_400))
                case "-w", "--wait": patience = try time(argument, limit: 3600)
                case "--slots":
                    guard let count = UInt64(try value(argument)), (1...1000).contains(count) else { throw UsageProblem("--slots needs a number from 1") }
                    limit = count
                case "--shared": limit = Claim.shared
                case "--force": isForced = true
                case "--all": isAll = true
                case "-j", "--json": isJSON = true
                case "--":
                    command = Array(rest)
                    rest = []
                default:
                    guard !argument.hasPrefix("-") else { throw UsageProblem("unknown option \(argument)") }
                    guard takesNames else {
                        words.append(argument)
                        continue
                    }
                    guard let name = ResourceName(argument) else { throw UsageProblem("\(argument) cannot name a resource: use letters, digits and . _ : / @ + -") }
                    if !names.contains(name) { names.append(name) }
                }
            }
        }
    }

    static func run(_ arguments: ArraySlice<String>) throws -> Int32 {
        guard let action = arguments.first, action != "-h", action != "--help" else {
            print(usage)
            return arguments.isEmpty ? WorkExit.usage : WorkExit.success
        }
        let options = try Options(arguments.dropFirst(), takesNames: !["task", "mark", "unmark"].contains(action)), book = LeaseBook()
        switch action {
        case "take": return try take(options, book)
        case "run": return try start(options, book)
        case "release": return try release(options, book)
        case "task": return try announce(options, book)
        case "mark": return try mark(options, book)
        case "unmark": return try unmark(options, book)
        case "list": return list(options, book)
        default: throw UsageProblem("unknown lease command \(action)")
        }
    }

    // MARK: Taking

    private static func claimant() throws -> Claimant {
        guard let claimant = Claimant.current() else { throw WorkError("Cannot find the process that asks for the lease") }
        return claimant
    }

    private static func request(_ options: Options, fallback: UInt64, isCommand: Bool) throws -> LeaseRequest {
        guard !options.names.isEmpty else { throw UsageProblem("say what to take, for example simulator:UDID or build") }
        guard options.names.count <= 32 else { throw UsageProblem("at most 32 resources at once") }
        // The commands of a task taken with `run` need not repeat it.
        guard let task = options.task ?? getenv("MEMORY_LENS_TASK").map({ String(cString: $0).singleLine(limit: 200) }), !task.isEmpty else {
            throw UsageProblem("say what it is for: --task \"Fix the login screen\"")
        }
        return LeaseRequest(options.names, task: task, limit: options.limit, duration: options.duration ?? fallback, isCommand: isCommand)
    }

    /// Nil when it was not granted, and that has been said.
    private static func obtain(_ request: LeaseRequest, _ claimant: Claimant, _ options: Options, _ book: LeaseBook) throws -> (claim: Claim?, notices: [Claim])? {
        let (answer, notices) = try book.take(request, for: claimant, patience: options.patience) { blockers in
            say("waiting up to \(Words.duration(options.patience)). \(describe(blockers, request))")
        }
        for lost in notices {
            let what = lost.owner.pid == getpid() ? "your wait for \(Words.names(lost)) was ended" : "your lease of \(Words.names(lost)) was taken away"
            say("\(what) by \(lost.revokedBy)")
        }
        switch answer {
        case let .granted(claim): return (claim, notices)
        case let .busy(blockers):
            if options.isJSON {
                print(JSONText.object([("granted", .flag(false)), ("blockedBy", .list(blockers.map(json))), ("revoked", .list(notices.map(json)))]).encoded)
            }
            say("busy. \(describe(blockers, request))")
            return nil
        }
    }

    private static func describe(_ blockers: [Claim], _ request: LeaseRequest) -> String {
        let now = Clock.now(), holders = blockers.filter { $0.state == .held }, queue = blockers.count - holders.count
        var parts = holders.prefix(3).map { claim in
            let names = claim.resources.filter(request.resources.contains).map(\.text).joined(separator: ", ")
            return "\(names) is held by \(Words.holder(claim)), for \(Words.duration(claim.expiresAt - min(now, claim.expiresAt))) more at most"
        }
        if holders.count > 3 { parts.append("\(holders.count - 3) more hold it") }
        if queue > 0 { parts.append("\(queue) came first and \(queue == 1 ? "waits" : "wait") too") }
        return parts.joined(separator: "; ")
    }

    private static func take(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        guard options.command.isEmpty else { throw UsageProblem("lease take runs no command: use lease run") }
        let claimant = try claimant(), request = try request(options, fallback: 1800, isCommand: false)
        guard let (claim, notices) = try obtain(request, claimant, options, book) else { return WorkExit.busy }
        let expiresAt = claim?.expiresAt ?? Clock.now() + request.duration
        if options.isJSON {
            print(JSONText.object([
                ("granted", .flag(true)), ("resources", .list(request.resources.map { .text($0.text) })), ("task", .text(request.task)),
                ("expiresAt", .number(expiresAt)), ("isRenewal", .flag(claim == nil)), ("ownerPid", .number(UInt64(claimant.owner.pid))),
                ("agent", .optional(claimant.agentKind)), ("revoked", .list(notices.map(json))),
            ]).encoded)
        } else {
            print("\(claim == nil ? "renewed" : "taken"): \(request.resources.map(\.text).joined(separator: ", ")) for \(Words.duration(request.duration)), "
                + (claimant.agent == nil ? "or until process \(claimant.owner.pid) ends" : "or until this \(CodingAgent.title(of: claimant.agentKind)) session ends"))
        }
        return WorkExit.success
    }

    /// Turns into the command. The lease belongs to this process, which keeps its number, so the
    /// lease ends with the command, whatever happens to it, and nothing has to stand guard.
    private static func start(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        guard let program = options.command.first else { throw UsageProblem("put the command after --") }
        guard let path = find(program) else { throw UsageProblem("no such command: \(program)") }
        var claimant = try claimant()
        guard let me = Processes.key(getpid()) else { throw WorkError("Cannot read this process") }
        claimant.owner = me
        let request = try request(options, fallback: 14_400, isCommand: true)
        guard let (claim, _) = try obtain(request, claimant, options, book) else { return WorkExit.busy }

        if let claim { setenv("MEMORY_LENS_LEASE", (claimant.inherited.sorted() + [claim.id]).map(String.init).joined(separator: ","), 1) }
        setenv("MEMORY_LENS_TASK", request.task, 1)
        var argv: [UnsafeMutablePointer<CChar>?] = options.command.map { strdup($0) } + [nil]
        execv(path, &argv)
        let problem = String(cString: strerror(errno))
        if let claim { try? book.change { table, _ in table.claims.removeAll { $0.id == claim.id } } }
        throw WorkError("Cannot start \(program): \(problem)")
    }

    private static func find(_ program: String) -> String? {
        func isProgram(_ path: String) -> Bool {
            var info = stat()
            return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
        }
        if program.includes("/") { return isProgram(program) ? program : nil }
        let folders = getenv("PATH").map { String(cString: $0) } ?? "/usr/bin:/bin"
        return folders.split(separator: ":").lazy.map { "\($0)/\(program)" }.first(where: isProgram)
    }

    // MARK: Giving back

    private static func release(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        guard options.names.isEmpty == options.isAll else { throw UsageProblem("name what to give back, or use --all") }
        guard !(options.isForced && options.isAll) else { throw UsageProblem("--force needs names") }
        let claimant = try claimant()
        let (released, taken, holders) = try book.change { table, _ -> ([Claim], [Claim], [Claim]) in
            _ = table.takeNotices(for: claimant)
            let own = table.release(options.names, task: options.task, for: claimant)
            let left = table.claims.filter { claim in claim.state == .held && claim.resources.contains { options.names.contains($0) } }
            guard options.isForced else { return (own, [], left) }
            let me = claimant.agentKind.isEmpty ? "process \(claimant.owner.pid)" : CodingAgent.title(of: claimant.agentKind)
            return (own, table.revoke(options.names, by: "\(me)\(claimant.folder.isEmpty ? "" : " in \(claimant.folder)")\(options.task.map { " for “\($0)”" } ?? "")"), [])
        }
        if options.isJSON {
            print(JSONText.object([("released", .list(released.map(json))), ("takenAway", .list(taken.map(json))), ("heldByOthers", .list(holders.map(json)))]).encoded)
        } else {
            for claim in released { print("released: \(Words.names(claim))") }
            for claim in taken { print("taken away from \(Words.holder(claim)): \(Words.names(claim))") }
            if released.isEmpty, taken.isEmpty, holders.isEmpty { print("nothing to release") }
        }
        guard released.isEmpty, taken.isEmpty, let other = holders.first else { return WorkExit.success }
        say("\(Words.names(other)) is held by \(Words.holder(other)). Ask before using --force")
        return WorkExit.busy
    }

    private static func announce(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        let task = (options.task ?? options.words.joined(separator: " ")).singleLine(limit: 200), claimant = try claimant()
        try book.change { table, now in table.announce(task, for: claimant, duration: options.duration ?? 28_800, now: now, id: LeaseBook.newID()) }
        if options.isJSON { print(JSONText.object([("task", .optional(task)), ("agent", .optional(claimant.agentKind)), ("ownerPid", .number(UInt64(claimant.owner.pid)))]).encoded) }
        else { print(task.isEmpty ? "task cleared" : "task: \(task)") }
        return WorkExit.success
    }

    // MARK: Marking work

    private static func mark(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        guard let task = options.task, !task.isEmpty else { throw UsageProblem("say which task it belongs to: --task \"Fix the login screen\"") }
        guard !(options.words.isEmpty && options.folders.isEmpty) else { throw UsageProblem("name processes by PID, or a --folder") }
        guard options.words.count <= 32, options.folders.count <= 32 else { throw UsageProblem("at most 32 processes and 32 folders at once") }
        let claimant = try claimant()
        guard let agent = claimant.agent else { throw WorkError("No coding agent runs this command, so there is nobody to mark the work for") }
        let above = Set(Processes.chain(from: agent.pid).map(\.key.pid)), report = WorkWatch(book: book).report()
        let processes = try options.words.map { word -> ProcessKey in
            guard let pid = Int32(word), pid > 1 else { throw UsageProblem("\(word) is not a PID") }
            guard let entry = Processes.entry(pid) else { throw WorkError("No process \(pid)") }
            guard entry.user == getuid() else { throw WorkError("Process \(pid) belongs to another user") }
            guard !above.contains(pid) else { throw WorkError("Process \(pid) is this agent or runs it, so it is not the work of one task") }
            if let device = report.devices.first(where: { $0.pid == pid }) { throw WorkError("Process \(pid) is \(device.name): use lease take \(device.resource.text)") }
            if let other = report.sessions.first(where: { $0.pid == pid }) { throw WorkError("Process \(pid) is another agent, \(CodingAgent.title(of: other.kind))") }
            return entry.key
        }
        let folders = try options.folders.map { folder -> String in
            guard let resolved = realpath(folder, nil) else { throw WorkError("No such folder: \(folder)") }
            defer { free(resolved) }
            let path = String(cString: resolved), found = getenv("HOME").flatMap { realpath($0, nil) }, home = found.map { String(cString: $0) } ?? "/"
            free(found)
            guard path != "/", home != path, !home.hasPrefix(path + "/") else { throw WorkError("\(path) is more than the work of one task") }
            return path
        }
        var (others, mark) = try book.change { table, now in
            (table.mark(processes, folders, task: task, for: claimant, duration: options.duration ?? 28_800, now: now, id: LeaseBook.newID()),
             table.claims.last { $0.isMark && $0.task == task && claimant.owns($0) })
        }
        if let other = others.first {
            if options.isJSON { print(JSONText.object([("marked", .flag(false)), ("blockedBy", .list(others.map(json)))]).encoded) }
            say("already marked by \(Words.holder(other))")
            return WorkExit.busy
        }
        if let id = mark?.id, let all = mark?.folders, !all.isEmpty {
            // The mark stands already, so that others see it while the folders are counted.
            let bytes = FolderSize.measure(all, seconds: 20), measuredAt = Clock.now()
            mark = try book.change { table, _ in
                guard let index = table.claims.firstIndex(where: { $0.id == id }) else { return nil }
                (table.claims[index].folderBytes, table.claims[index].measuredAt) = (bytes ?? 0, bytes == nil ? 0 : measuredAt)
                return table.claims[index]
            }
        }
        if options.isJSON { print(JSONText.object([("marked", .flag(true)), ("mark", mark.map(json) ?? .null)]).encoded) }
        else { print("marked for “\(task)”: \(mark?.processes.count ?? 0) processes, \(mark?.folders.count ?? 0) folders\(mark.flatMap { $0.folderBytes > 0 ? ", \(Words.size($0.folderBytes))" : nil } ?? "")") }
        return WorkExit.success
    }

    private static func unmark(_ options: Options, _ book: LeaseBook) throws -> Int32 {
        guard options.words.isEmpty, (options.task == nil) == options.isAll else { throw UsageProblem("name a --task, or use --all") }
        let claimant = try claimant(), gone = try book.change { table, _ in table.unmark(task: options.task, for: claimant) }
        if options.isJSON { print(JSONText.object([("unmarked", .list(gone.map(json)))]).encoded) }
        else { print(gone.isEmpty ? "nothing to unmark" : gone.map { "unmarked: \($0.task)" }.joined(separator: "\n")) }
        return WorkExit.success
    }

    // MARK: Reading

    private static func list(_ options: Options, _ book: LeaseBook) -> Int32 {
        let claims = book.read().filter { options.names.isEmpty || $0.resources.contains(where: options.names.contains) }
        if options.isJSON {
            print(JSONText.object([("leases", .list(claims.map(json)))]).encoded)
            return WorkExit.success
        }
        let now = Clock.now()
        for claim in claims where !claim.resources.isEmpty {
            let state = switch claim.state {
            case .held: "held by \(Words.holder(claim)), \(Words.duration(claim.expiresAt - min(now, claim.expiresAt))) left"
            case .waiting: "wanted by \(Words.holder(claim)), waiting for \(Words.duration(now - min(now, claim.since)))"
            case .revoked: "taken from \(Words.holder(claim)) by \(claim.revokedBy)"
            }
            print("\(Words.names(claim)): \(state)")
        }
        if claims.allSatisfy(\.resources.isEmpty) { print("no leases") }
        return WorkExit.success
    }

    static func json(_ claim: Claim) -> JSONText {
        let state = switch claim.state { case .held: "held"; case .waiting: "waiting"; case .revoked: "revoked" }
        var fields: [(String, JSONText)] = [
            ("resources", .list(claim.resources.map { .text($0.text) })), ("state", .text(state)), ("task", .optional(claim.task)), ("agent", .optional(claim.agentKind)),
            ("agentPid", claim.agent.map { .number(UInt64($0.pid)) } ?? .null), ("ownerPid", .number(UInt64(claim.owner.pid))), ("isCommand", .flag(claim.isCommand)),
            ("folder", .optional(claim.folder)), ("since", .number(claim.since)), ("expiresAt", .number(claim.expiresAt)),
        ]
        if claim.limit != 1 { fields.append(claim.limit == Claim.shared ? ("shared", .flag(true)) : ("slots", .number(claim.limit))) }
        if claim.isMark { fields += [("pids", .list(claim.processes.map { .number(UInt64($0.pid)) })), ("folders", .list(claim.folders.map { .text($0) })), ("folderBytes", claim.measuredAt > 0 ? .number(claim.folderBytes) : .null)] }
        if !claim.revokedBy.isEmpty { fields.append(("revokedBy", .text(claim.revokedBy))) }
        return .object(fields)
    }

    static func say(_ text: String) { fputs("lease: \(text)\n", stderr) }
}

struct UsageProblem: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
