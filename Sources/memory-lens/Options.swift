import Foundation
import MemoryLensCore

struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Exit codes: 0 success, 1 failure (sampling error, process did not exit), 2 usage / not found.
enum ExitCode {
    static let success: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 2
}

struct Options {
    static let commands: Set<String> = [
        "summary", "ram", "swap", "pressure", "apps", "group", "processes", "search",
        "snapshot", "watch", "kill", "reveal", "open", "help", "version",
    ]

    var command = "summary"
    var positional: [String] = []
    var json = false
    var metric: Metric = .compressed
    var metricExplicit = false
    var sort: ProcessSortKey?
    var ascending: Bool?
    var limit: Int?
    var search: String?
    var interval: Double?
    var count: Int?
    var fast = false
    var force = false
    var timeout: Double = 5
    var escalate = true
    var yes = false
    var group: String?
    var refresh = false
    var bytes = false

    init(_ arguments: [String]) throws {
        var iterator = arguments.makeIterator()
        var sawCommand = false

        func value(for flag: String) throws -> String {
            guard let value = iterator.next() else { throw UsageError("\(flag) needs a value") }
            return value
        }

        while let argument = iterator.next() {
            switch argument {
            case "--json", "-j": json = true
            case "--metric", "-m":
                let raw = try value(for: argument)
                guard let metric = Metric(id: raw), metric.isForCLI else {
                    throw UsageError("unknown metric '\(raw)': use compressed or footprint")
                }
                self.metric = metric
                metricExplicit = true
            case "--sort", "-s":
                let raw = try value(for: argument)
                // One reading has no CPU load: that takes two.
                guard let key = ProcessSortKey(rawValue: raw.lowercased()), key != .cpu, key != .gpu, key != .physical, key != .packed else {
                    throw UsageError("unknown sort '\(raw)': use name, pid, footprint or compressed")
                }
                sort = key
            case "--ascending", "--asc": ascending = true
            case "--descending", "--desc": ascending = false
            case "--limit", "-n":
                let raw = try value(for: argument)
                guard let limit = Int(raw), limit >= 0 else { throw UsageError("--limit needs a number ≥ 0") }
                self.limit = limit
            case "--all", "-a": limit = 0
            case "--search", "-q": search = try value(for: argument)
            case "--interval", "-i":
                let raw = try value(for: argument)
                guard let interval = Double(raw), interval > 0 else { throw UsageError("--interval needs seconds > 0") }
                self.interval = interval
            case "--count", "-c":
                let raw = try value(for: argument)
                guard let count = Int(raw), count > 0 else { throw UsageError("--count needs a number > 0") }
                self.count = count
            case "--timeout", "-t":
                let raw = try value(for: argument)
                guard let timeout = Double(raw), timeout >= 0 else { throw UsageError("--timeout needs seconds ≥ 0") }
                self.timeout = timeout
            case "--fast": fast = true
            case "--force", "-9": force = true
            case "--no-escalate": escalate = false
            case "--yes", "-y": yes = true
            case "--group", "-g": group = try value(for: argument)
            case "--refresh": refresh = true
            case "--bytes": bytes = true
            case "--help", "-h": command = "help"; sawCommand = true
            case "--version": command = "version"; sawCommand = true
            default:
                if argument.hasPrefix("-"), argument.count > 1, Int(argument) == nil {
                    throw UsageError("unknown option '\(argument)'")
                }
                if !sawCommand, Self.commands.contains(argument) {
                    command = argument
                    sawCommand = true
                } else if !sawCommand {
                    throw UsageError("unknown command '\(argument)'. Run memory-lens help")
                } else {
                    positional.append(argument)
                }
            }
        }
    }

    /// The process sort key: explicit `--sort`, otherwise the metric.
    var processSort: ProcessSortKey { sort ?? (metric == .compressed ? .compressed : .footprint) }
}

let helpText = """
memory-lens — Memory Lens from the command line: RAM composition, memory pressure, swap,
memory by app group and by process, and process termination.

USAGE
  memory-lens [command] [arguments] [options]

READING
  summary                 Pressure, RAM composition, swap and the top app groups (default)
  ram                     Physical RAM split into disjoint categories that sum to installed RAM
  swap                    Swap used on disk and swap-in/out activity, sampled over --interval (1 s)
  pressure                Memory pressure as macOS rates it: normal, elevated or critical
  apps                    App groups ranked by --metric (the app's sidebar)
  group <query>           One group and its processes (the app's process panel).
                          <query>: group name, partial name, bundle/executable path or a PID in it
  processes               Every process with its group, sorted by --sort
  search <text>           Groups and processes matching a name or PID (the app's search field)
  snapshot                Everything at once as JSON: system, swap rates and all groups with processes
  disk [path]             What takes space in a folder, largest first (see `memory-lens disk --help`)
  agents                  Coding agents such as Claude Code and Codex: task, folder, memory, CPU, ports,
                          simulators and leases (see `memory-lens agents --help`)
  who <name|pid>          Who uses port:3000, simulator:UDID or a process
  watch [command]         Repeat a reading command every --interval seconds (default 2).
                          With --json prints one JSON document per line (NDJSON)

COORDINATING CODING AGENTS
  lease ...               Take turns over simulators, ports and heavy builds (`memory-lens lease --help`)
  skill ...               Teach the coding agents on this computer to do so and to read memory and
                          disks with this program (`memory-lens skill --help`)
  mcp ...                 Offer the same to them as an MCP server (`memory-lens mcp --help`)
  hook ...                Let them name their task after each request (`memory-lens hook --help`)

ACTING
  kill <pid|query>...     End processes. Numbers are PIDs; anything else names a group (all its
                          processes). GUI apps get a normal Quit so they can save, others SIGTERM;
                          survivors get SIGKILL after --timeout (default 5 s). Asks for confirmation
                          on a terminal; non-interactive callers must pass --yes
  reveal <query>          Show a group's app bundle or executable in Finder
  open                    Open the Memory Lens app, or drive the running one, with
                          --metric, --search, --group <query> (or a positional query) and --refresh

OPTIONS
  -j, --json              Machine-readable JSON (sizes in bytes)
  -m, --metric M          compressed (size of compressed pages before compression; default)
                          or footprint (macOS phys_footprint, includes compressed pages)
  -s, --sort K            Process order: name, pid, parent, footprint or compressed (default: the metric)
      --asc / --desc      Sort direction (numbers default to largest first)
  -n, --limit N           Rows to show (apps 25, processes 50, summary 10); 0 or --all for all
  -q, --search TEXT       Filter apps, group processes or processes by name or PID
  -i, --interval S        Swap sampling window, or watch period
  -c, --count N           Stop watch after N iterations
      --fast              Skip `top` (~0.5 s). Root daemons then lack compressed/footprint data
  -9, --force             kill: send SIGKILL immediately
  -t, --timeout S         kill: seconds to wait before escalating to SIGKILL (default 5)
      --no-escalate       kill: never send SIGKILL; report survivors instead
  -y, --yes               kill: do not ask for confirmation
      --bytes             Show raw byte counts in human output

EXIT STATUS
  0 success · 1 sampling failed or a process survived · 2 usage error or nothing matched
  75 lease: somebody else holds the resource

EXAMPLES
  memory-lens                               # overview
  memory-lens apps --metric footprint -n 10
  memory-lens group Safari --sort footprint
  memory-lens group 4123                    # the group containing PID 4123
  memory-lens processes -q python --json
  memory-lens watch swap -i 5 -c 12 --json
  memory-lens kill "iOS Simulator" --yes
  memory-lens kill 4123 --force --yes
  memory-lens open --group Xcode --metric footprint
"""
