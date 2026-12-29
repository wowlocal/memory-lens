import AppKit
import Foundation
import MemoryLensCore

struct ProcessSample {
    let snapshot: ProcessSnapshot
    let privilegedIncluded: Bool
    let privilegedError: String?
}

/// Sampling state that persists across `watch` iterations.
final class Sampling {
    let fast: Bool
    private let sampler = ProcessSampler()
    private var lastPrivileged: Date?
    private(set) var previousSystem: SystemMemory?

    init(fast: Bool) { self.fast = fast }

    func system() throws -> SystemMemory {
        guard let sample = SystemMemory.read() else { throw UsageError("macOS did not return memory counters") }
        return sample
    }

    /// Reads system counters and the swap rates since the previous call (or over `window` seconds).
    func systemWithRates(window: Double?) throws -> (SystemMemory, SwapActivity?, Double?) {
        if previousSystem == nil, let window {
            previousSystem = try system()
            Thread.sleep(forTimeInterval: window)
        }
        let current = try system()
        defer { previousSystem = current }
        guard let previous = previousSystem else { return (current, nil, nil) }
        return (current, SwapActivity(previous: previous, current: current), current.uptime - previous.uptime)
    }

    func processes() throws -> ProcessSample {
        if !fast, lastPrivileged.map({ Date().timeIntervalSince($0) > 20 }) ?? true {
            sampler.updatePrivileged(Result { try PrivilegedReader.read() })
            lastPrivileged = Date()
        }
        return ProcessSample(
            snapshot: try sampler.sample(),
            privilegedIncluded: !fast && sampler.privilegedError == nil,
            privilegedError: sampler.privilegedError
        )
    }
}

struct CLI {
    var options: Options
    let sampling: Sampling
    /// Inside `watch`: compact JSON, one document per line.
    var compact = false

    init(options: Options) {
        self.options = options
        sampling = Sampling(fast: options.fast)
        Text.rawBytes = options.bytes
    }

    func run() throws -> Int32 {
        switch options.command {
        case "help": print(helpText); return ExitCode.success
        case "version": print("tyto \(AppLocator.version)"); return ExitCode.success
        case "summary": return try summary()
        case "ram": return try ram()
        case "swap": return try swap()
        case "pressure": return try pressure()
        case "apps": return try apps()
        case "group": return try group()
        case "processes": return try processes()
        case "search": return try search()
        case "snapshot": return try snapshot()
        case "watch": return try watch()
        case "kill": return try kill()
        case "reveal": return try reveal()
        case "open": return try open()
        default: throw UsageError("unknown command '\(options.command)'")
        }
    }

    private func emit(_ object: Any) { JSON.print(object, compact: compact) }

    private func limit(_ fallback: Int) -> Int? {
        let value = options.limit ?? fallback
        return value == 0 ? nil : value
    }

    // MARK: Reading

    private func summary() throws -> Int32 {
        let system = try sampling.system()
        let sample = try sampling.processes()
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric, search: options.search)
        let scale = MemoryQuery.scale(snapshot: sample.snapshot, ranked: ranked, metric: options.metric)
        let top = Array(ranked.prefix(limit(10) ?? ranked.count))

        if options.json {
            emit([
                "date": JSON.date(sample.snapshot.date),
                "pressure": JSON.nullable(system.pressure?.id),
                "ram": JSON.ram(system),
                "swap": JSON.swap(system, rates: nil, interval: nil),
                "processes": JSON.snapshotHeader(sample, metric: options.metric),
                "topGroups": top.map { JSON.group($0, metric: options.metric, scale: scale) },
            ])
            return ExitCode.success
        }

        let physical = system.physical
        print("Memory pressure  \(system.pressure?.id ?? "unknown")")
        print("RAM              \(Text.bytes(physical.used, precise: true)) used of \(Text.bytes(physical.total))")
        printRAMCategories(physical, indent: "  ")
        print("Swap             \(Text.bytes(system.swapUsed)) on disk")
        print("")
        printGroupsHeader(sample, metric: options.metric, shown: top.count, total: ranked.count)
        printGroups(top, scale: scale)
        return ExitCode.success
    }

    private func ram() throws -> Int32 {
        let system = try sampling.system()
        if options.json { emit(JSON.ram(system)); return ExitCode.success }
        let physical = system.physical
        print("\(Text.bytes(physical.used, precise: true)) used of \(Text.bytes(physical.total)) · pressure \(system.pressure?.id ?? "unknown")")
        printRAMCategories(physical, indent: "")
        print("Memory used excludes free memory and files in RAM.")
        if let app = physical.appMemory, let cached = physical.cachedFiles, let purgeable = physical.purgeable {
            print("App Memory       \(Text.bytes(app, precise: true))")
            print("Cached Files     \(Text.bytes(cached, precise: true)) (includes \(Text.bytes(purgeable, precise: true)) of purgeable memory also counted as used)")
        }
        if let reusable = physical.reusable {
            print("Reusable         \(Text.bytes(reusable, precise: true)) (already counted in uncompressed data)")
        }
        return ExitCode.success
    }

    private func printRAMCategories(_ physical: PhysicalMemory, indent: String) {
        let rows = RAMCategory.all.map { category -> [String] in
            let bytes = category.bytes(physical)
            return [indent + category.englishTitle, Text.bytes(bytes), Text.percent(Double(bytes) / Double(physical.total))]
        }
        for row in rows { print(Text.pad(row[0], 26) + Text.pad(row[1], 11, right: true) + Text.pad(row[2], 8, right: true)) }
    }

    private func swap() throws -> Int32 {
        let window = options.interval ?? 1
        let (system, rates, interval) = try sampling.systemWithRates(window: compact ? nil : window)
        if options.json { emit(JSON.swap(system, rates: rates, interval: interval)); return ExitCode.success }
        let activity = rates.map {
            "read \(Text.rate($0.read)) · written \(Text.rate($0.written)) pages/s over \(String(format: "%.1f", interval ?? 0)) s"
        } ?? "activity: measuring…"
        print("Swap \(Text.bytes(system.swapUsed)) on disk · \(activity)")
        return ExitCode.success
    }

    private func pressure() throws -> Int32 {
        let system = try sampling.system()
        if options.json {
            emit(["pressure": JSON.nullable(system.pressure?.id)])
        } else {
            print(system.pressure?.id ?? "unknown")
        }
        return ExitCode.success
    }

    private func apps() throws -> Int32 {
        let sample = try sampling.processes()
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric, search: options.search)
        let scale = MemoryQuery.scale(snapshot: sample.snapshot, ranked: ranked, metric: options.metric)
        let shown = Array(ranked.prefix(limit(25) ?? ranked.count))
        if options.json {
            var object = JSON.snapshotHeader(sample, metric: options.metric)
            object["search"] = JSON.nullable(options.search)
            object["matchingGroupCount"] = ranked.count
            object["groups"] = shown.map { JSON.group($0, metric: options.metric, scale: scale) }
            emit(object)
            return ExitCode.success
        }
        printGroupsHeader(sample, metric: options.metric, shown: shown.count, total: ranked.count)
        printGroups(shown, scale: scale)
        return ranked.isEmpty ? ExitCode.usage : ExitCode.success
    }

    private func printGroupsHeader(_ sample: ProcessSample, metric: Metric, shown: Int, total: Int) {
        let snapshot = sample.snapshot
        let totals = metric == .compressed
            ? "\(Text.bytes(snapshot.compressedTotal)) before compression"
            : "\(Text.bytes(snapshot.footprintTotal)) total footprint"
        print("App groups by \(metric.id) · \(totals) · \(snapshot.processCount) processes · showing \(shown) of \(total)")
        if let error = sample.privilegedError { print("note: root daemons lack data (\(error))") }
        if sample.snapshot.missingCompressedCount > 0 {
            print("note: no compressed data for \(sample.snapshot.missingCompressedCount) processes\(sampling.fast ? " (--fast)" : "")")
        }
    }

    private func printGroups(_ groups: [ProcessGroup], scale: UInt64) {
        let metric = options.metric
        let rows = groups.map { group -> [String] in
            let value = metric.value(group)
            let share = scale > 0 ? Double(value ?? 0) / Double(scale) : 0
            return [
                Text.bytes(value), metric == .compressed ? Text.percent(share) : Text.bytes(group.compressed),
                metric == .compressed ? Text.bytes(group.footprint) : Text.percent(share),
                String(group.processes.count), group.name, group.kind.id,
            ]
        }
        let header = metric == .compressed
            ? ["COMPRESSED", "SHARE", "FOOTPRINT", "PROCS", "GROUP", "KIND"]
            : ["FOOTPRINT", "COMPRESSED", "OF MAX", "PROCS", "GROUP", "KIND"]
        Text.table(header, rows, right: [0, 1, 2, 3], maxWidth: [4: 48])
    }

    private func resolve(_ query: String, in groups: [ProcessGroup]) throws -> ProcessGroup {
        switch MemoryQuery.lookup(query, in: groups) {
        case let .found(group): return group
        case let .ambiguous(candidates):
            let list = candidates.prefix(15).map { "  \($0.name)  (\($0.kind.path ?? $0.id))" }.joined(separator: "\n")
            throw UsageError("'\(query)' matches \(candidates.count) groups; be more specific or pass a path:\n\(list)")
        case .notFound:
            throw UsageError("no group matches '\(query)'")
        }
    }

    private func group() throws -> Int32 {
        guard let query = options.positional.first ?? options.group else {
            throw UsageError("group needs a name, path or PID. Example: tyto group Safari")
        }
        let sample = try sampling.processes()
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric)
        let group = try resolve(query, in: ranked)
        let scale = MemoryQuery.scale(snapshot: sample.snapshot, ranked: ranked, metric: options.metric)
        let rows = MemoryQuery.processes(in: group, search: options.search, sort: options.processSort,
                                         ascending: options.ascending)
        let shown = Array(rows.prefix(limit(0) ?? rows.count))
        if options.json {
            var object = JSON.group(group, metric: options.metric, scale: scale, processes: shown)
            object["date"] = JSON.date(sample.snapshot.date)
            object["matchingProcessCount"] = rows.count
            emit(object)
            return ExitCode.success
        }
        print("\(group.name) · \(group.kind.id)\(group.kind.path.map { " · \($0)" } ?? "")")
        print("\(group.processes.count) processes · footprint \(Text.bytes(group.footprint)) · compressed \(Text.bytes(group.compressed)) before compression")
        if rows.count != group.processes.count { print("showing \(rows.count) matching '\(options.search ?? "")'") }
        printProcesses(shown, groups: nil)
        return ExitCode.success
    }

    private func printProcesses(_ processes: [(ProcessMemory)], groups: [Int32: ProcessGroup]?) {
        var header = ["PID", "FOOTPRINT", "COMPRESSED", "PROCESS"]
        if groups != nil { header.append("GROUP") }
        let rows = processes.map { process -> [String] in
            var row = [String(process.id), Text.bytes(process.footprint), Text.bytes(process.compressed), process.name]
            if let groups { row.append(groups[process.id]?.name ?? "") }
            return row
        }
        Text.table(header, rows, right: [0, 1, 2], maxWidth: [3: 48, 4: 36])
    }

    private func processes() throws -> Int32 {
        let sample = try sampling.processes()
        let term = MemoryQuery.normalized(options.search)
        var owner: [Int32: ProcessGroup] = [:]
        var all: [ProcessMemory] = []
        for group in sample.snapshot.groups {
            let groupMatches = term.isEmpty || group.name.localizedStandardContains(term)
            for process in group.processes where groupMatches || MemoryQuery.matches(process, term) {
                owner[process.id] = group
                all.append(process)
            }
        }
        let sorted = MemoryQuery.sorted(all, by: options.processSort,
                                        ascending: options.ascending ?? options.processSort.defaultAscending)
        let shown = Array(sorted.prefix(limit(50) ?? sorted.count))
        if options.json {
            var object = JSON.snapshotHeader(sample, metric: options.metric)
            object["matchingProcessCount"] = sorted.count
            object["processes"] = shown.map { JSON.process($0, group: owner[$0.id]) }
            emit(object)
            return ExitCode.success
        }
        print("\(sorted.count) processes\(term.isEmpty ? "" : " matching '\(term)'") · sorted by \(options.processSort.rawValue) · showing \(shown.count)")
        printProcesses(shown, groups: owner)
        return sorted.isEmpty ? ExitCode.usage : ExitCode.success
    }

    private func search() throws -> Int32 {
        guard let text = options.positional.first ?? options.search else {
            throw UsageError("search needs text. Example: tyto search python")
        }
        let sample = try sampling.processes()
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric, search: text)
        let scale = MemoryQuery.scale(snapshot: sample.snapshot, ranked: MemoryQuery.groups(in: sample.snapshot, metric: options.metric), metric: options.metric)
        let shown = Array(ranked.prefix(limit(25) ?? ranked.count))
        let matches = shown.map {
            ($0, MemoryQuery.processes(in: $0, search: text, sort: options.processSort, ascending: options.ascending))
        }
        if options.json {
            emit([
                "query": text,
                "date": JSON.date(sample.snapshot.date),
                "matchingGroupCount": ranked.count,
                "groups": matches.map { JSON.group($0.0, metric: options.metric, scale: scale, processes: $0.1) },
            ])
            return ranked.isEmpty ? ExitCode.usage : ExitCode.success
        }
        guard !ranked.isEmpty else { print("nothing matches '\(text)'"); return ExitCode.usage }
        for (group, processes) in matches {
            print("\(group.name) · \(Text.bytes(options.metric.value(group))) \(options.metric.id) · \(group.processes.count) processes")
            for process in processes.prefix(10) {
                print("  \(Text.pad(String(process.id), 7, right: true))  \(Text.pad(Text.bytes(options.metric.value(process)), 10, right: true))  \(process.name)")
            }
            if processes.count > 10 { print("  … \(processes.count - 10) more (tyto group \"\(group.name)\" -q \"\(text)\")") }
        }
        return ExitCode.success
    }

    private func snapshot() throws -> Int32 {
        let (system, rates, interval) = try sampling.systemWithRates(window: options.interval ?? 1)
        let sample = try sampling.processes()
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric, search: options.search)
        let scale = MemoryQuery.scale(snapshot: sample.snapshot, ranked: ranked, metric: options.metric)
        var processes = JSON.snapshotHeader(sample, metric: options.metric)
        processes["groups"] = ranked.map {
            JSON.group($0, metric: options.metric, scale: scale,
                       processes: MemoryQuery.processes(in: $0, search: options.search, sort: options.processSort,
                                                        ascending: options.ascending))
        }
        emit([
            "date": JSON.date(Date()),
            "pressure": JSON.nullable(system.pressure?.id),
            "ram": JSON.ram(system),
            "swap": JSON.swap(system, rates: rates, interval: interval),
            "processes": processes,
        ])
        return ExitCode.success
    }

    private func watch() throws -> Int32 {
        var inner = options
        inner.command = options.positional.first ?? "summary"
        inner.positional = Array(options.positional.dropFirst())
        guard ["summary", "ram", "swap", "pressure", "apps", "group", "processes", "search"].contains(inner.command) else {
            throw UsageError("watch repeats summary, ram, swap, pressure, apps, group, processes or search")
        }
        var cli = CLI(options: inner, sampling: sampling)
        cli.compact = true
        let interval = options.interval ?? 2
        let clear = isatty(STDOUT_FILENO) == 1 && !options.json
        var iteration = 0
        while options.count.map({ iteration < $0 }) ?? true {
            if clear { print("\u{1B}[H\u{1B}[2J", terminator: "") }
            if !options.json { print("— \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))") }
            _ = try cli.run()
            fflush(stdout)
            iteration += 1
            if options.count.map({ iteration < $0 }) ?? true { Thread.sleep(forTimeInterval: interval) }
        }
        return ExitCode.success
    }

    private init(options: Options, sampling: Sampling) {
        self.options = options
        self.sampling = sampling
    }

    // MARK: Acting

    private func kill() throws -> Int32 {
        let targets = options.positional + (options.group.map { [$0] } ?? [])
        guard !targets.isEmpty else { throw UsageError("kill needs PIDs or a group. Example: tyto kill 4123") }
        let sample = try Sampling(fast: true).processes()
        var owner: [Int32: (ProcessMemory, ProcessGroup)] = [:]
        for group in sample.snapshot.groups { for process in group.processes { owner[process.id] = (process, group) } }
        let ranked = MemoryQuery.groups(in: sample.snapshot, metric: options.metric)

        var pids: [Int32] = []
        var labels: [String] = []
        for target in targets {
            if let pid = Int32(target) {
                guard owner[pid] != nil || ProcessTerminator.isRunning(pid) else { throw UsageError("no process with PID \(pid)") }
                pids.append(pid)
                labels.append("\(owner[pid]?.0.name ?? "process") (PID \(pid))")
            } else {
                let group = try resolve(target, in: ranked)
                pids += group.processes.map(\.id)
                labels.append("\(group.name): \(group.processes.count) processes")
            }
        }
        if let protected = pids.first(where: { ProcessTerminator.protectionReason($0) != nil }),
           let reason = ProcessTerminator.protectionReason(protected) {
            if pids.count == 1 { throw UsageError(reason) }
            pids.removeAll { ProcessTerminator.protectionReason($0) != nil }
        }

        let mode = options.force ? "Force-kill (SIGKILL)" : "Quit"
        if !options.yes {
            guard isatty(STDIN_FILENO) == 1 else {
                throw UsageError("\(mode) \(labels.joined(separator: ", ")): refusing without --yes when not interactive")
            }
            FileHandle.standardError.write(Data("\(mode) \(labels.joined(separator: ", "))? [y/N] ".utf8))
            guard let answer = readLine(), ["y", "yes"].contains(answer.lowercased()) else {
                FileHandle.standardError.write(Data("cancelled\n".utf8))
                return ExitCode.usage
            }
        }

        let results = ProcessTerminator.terminate(
            pids, force: options.force,
            escalateAfter: options.escalate ? options.timeout : nil, wait: options.timeout
        )
        let survived = results.contains { $0.outcome != .exited }
        if options.json {
            emit(["results": results.map { result -> [String: Any] in
                var object: [String: Any] = [
                    "pid": result.pid, "name": JSON.nullable(owner[result.pid]?.0.name),
                    "outcome": result.outcome.id, "forced": result.forced,
                ]
                if case let .failed(reason) = result.outcome { object["error"] = reason }
                return object
            }])
        } else {
            for result in results {
                let name = owner[result.pid]?.0.name ?? "process"
                let detail: String = switch result.outcome {
                case .exited: result.forced ? "killed (SIGKILL)" : "exited"
                case .running: options.escalate || options.force ? "still running" : "still running (rerun with --force)"
                case let .failed(reason): "failed: \(reason)"
                }
                print("\(Text.pad(String(result.pid), 7, right: true))  \(name)  \(detail)")
            }
        }
        return survived ? ExitCode.failure : ExitCode.success
    }

    private func reveal() throws -> Int32 {
        guard let query = options.positional.first ?? options.group else { throw UsageError("reveal needs a group") }
        let sample = try Sampling(fast: true).processes()
        let group = try resolve(query, in: MemoryQuery.groups(in: sample.snapshot, metric: options.metric))
        guard let path = group.kind.path else { throw UsageError("\(group.name) has no bundle or executable path") }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        if options.json { emit(["revealed": path]) } else { print(path) }
        return ExitCode.success
    }

    private func open() throws -> Int32 {
        let request = AppCommand.Request(
            metric: options.metricExplicit ? options.metric : nil,
            search: options.search,
            group: options.positional.first ?? options.group,
            refresh: options.refresh
        )
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: AppCommand.bundleIdentifier).isEmpty
        guard let app = AppLocator.appURL() else {
            throw UsageError("Tyto.app not found. Build it with ./build-app.sh in the memory-lens repository")
        }
        if running {
            if !request.isEmpty {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppCommand.notificationName), object: nil,
                    userInfo: request.userInfo, deliverImmediately: true
                )
            }
            try runOpen(["-a", app.path])
        } else {
            try runOpen(["-a", app.path] + (request.arguments.isEmpty ? [] : ["--args"] + request.arguments))
        }
        if options.json { emit(["app": app.path, "wasRunning": running]) } else { print("opened \(app.path)") }
        return ExitCode.success
    }

    private func runOpen(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageError("open failed with status \(process.terminationStatus)") }
    }
}

enum AppLocator {
    static var version: String {
        appURL().flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String } ?? "4.3.0"
    }

    /// The app this CLI ships in, a `Tyto.app` beside it, or the one LaunchServices knows.
    static func appURL() -> URL? {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var directory = executable.deletingLastPathComponent()
        while directory.path != "/" {
            if directory.pathExtension == "app" { return directory }
            directory.deleteLastPathComponent()
        }
        let sibling = executable.deletingLastPathComponent().appendingPathComponent("Tyto.app")
        if FileManager.default.fileExists(atPath: sibling.path) { return sibling }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppCommand.bundleIdentifier)
    }
}
