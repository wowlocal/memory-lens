import LensSampling

/// One question an agent can ask through MCP. Each is a command of this program, so both give the
/// same answers. Nothing here ends a process or deletes a file.
struct MCPTool: Sendable {
    var name: String
    var title: String
    var description: String
    /// The JSON schema of its properties, and those that are needed.
    var properties: String
    var required: [String] = []
    var isReadOnly = true
    /// Counting a disk takes minutes. Asking again joins the count under way.
    var isSlow = false
    var command: @Sendable (JSONText) throws -> [String]

    static func all(isApp: Bool) -> [MCPTool] { (isApp ? app : []) + everywhere }

    private static let app: [MCPTool] = [
        MCPTool(name: "memory_summary", title: "Memory of this Mac",
                description: "Where the RAM of this Mac goes: memory pressure, RAM by kind, swap and the largest apps. Sizes are in bytes. compressedBytes is counted before compression.",
                properties: "") { _ in ["summary", "--json", "-n", "10"] },
        MCPTool(name: "list_programs", title: "Programs by memory",
                description: "App groups with their memory, largest first. A search matches names of apps and processes and PIDs.",
                properties: #""search":{"type":"string"},"metric":{"type":"string","enum":["footprint","compressed"],"description":"What to rank by (default footprint)"},"limit":{"type":"integer","minimum":1,"maximum":200}"#) { input in
            let metric = input["metric"]?.string == "compressed" ? "compressed" : "footprint"
            return ["apps", "--json", "-m", metric, "-n", count(input["limit"], 15, 200)] + (try text(input["search"]).map { ["-q", $0] } ?? [])
        },
        MCPTool(name: "list_processes", title: "Processes by memory",
                description: "Single processes with their PID, parent and memory, largest first. A search matches names and PIDs.",
                properties: #""search":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":200}"#) { input in
            ["processes", "--json", "-m", "footprint", "-n", count(input["limit"], 20, 200)] + (try text(input["search"]).map { ["-q", $0] } ?? [])
        },
    ]

    private static let everywhere: [MCPTool] = [
        MCPTool(name: "disk_usage", title: "What fills a folder",
                description: "What takes space in a folder, largest first. The first count of a disk takes seconds to minutes, folders inside it then answer at once. show=builds lists all folders inside, however deep, that a build tool can make again, with the agents that work on each project in usedBy. show=untracked lists others that git ignores: maybe the only copy of something, so never delete them without asking the person. Deletes nothing.",
                properties: #""path":{"type":"string","description":"Absolute, or from ~ (default: the home folder)"},"show":{"type":"string","enum":["contents","builds","untracked"]},"limit":{"type":"integer","minimum":1,"maximum":200},"depth":{"type":"integer","minimum":1,"maximum":5},"refresh":{"type":"boolean","description":"Count changes since the last scan, for example after something was deleted"}"#,
                isSlow: true) { input in
            var path = try text(input["path"]) ?? "~"
            let home = getenv("HOME").map { String(cString: $0) } ?? "/"
            if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst() }
            guard path.hasPrefix("/") else { throw UsageProblem("path has to be absolute or begin with ~/") }
            let list = input["show"]?.string.flatMap { ["builds": "--builds", "untracked": "--untracked"][$0] }
            return ["disk", path, "--json", "-n", count(input["limit"], 20, 200), "-d", count(input["depth"], 1, 5)]
                + (list.map { [$0] } ?? []) + (input["refresh"]?.isTrue == true ? ["--refresh"] : [])
        },
        MCPTool(name: "coding_agents", title: "Coding agents here",
                description: "Coding agents on this computer (Claude Code, Codex and others): task, folder, memory, CPU, GPU, disk traffic, build folders, ports, simulators and leases, and what outlived a finished session.",
                properties: "") { _ in ["agents", "--json"] },
        MCPTool(name: "who_uses", title: "Who uses it",
                description: "Who uses a simulator, a port, a process or a folder, and for which task. Ask before deleting build folders: for a path it names the agents that work on the same project. An empty usedBy means unknown, not free.",
                properties: #""resource":{"type":"string","description":"port:3000, simulator:UDID, emulator:AVD, a PID or an absolute path"}"#, required: ["resource"]) { input in
            guard let name = try text(input["resource"]) else { throw UsageProblem("say which resource") }
            return ["who", name, "--json"]
        },
        MCPTool(name: "list_leases", title: "Leases in force",
                description: "Which shared resources coding agents have taken, for which task, and who waits.",
                properties: "") { _ in ["lease", "list", "--json"] },
        MCPTool(name: "take_lease", title: "Take shared resources",
                description: "Take turns with other coding agents: ask before using a simulator, an emulator, a device or a port, before a heavy build or test run and before UI automation. Takes all resources or none. granted=false tells who has them. The lease belongs to this agent session and ends with it. Asking again with the same task renews it. Release it as soon as you are done.",
                properties: #""resources":{"type":"array","minItems":1,"maxItems":32,"items":{"type":"string"},"description":"simulator:UDID, emulator:AVD, device:UDID, port:3000, build, desktop, or any name all agents use"},"task":{"type":"string","description":"What it is for, in a few words. The person and other agents see it"},"minutes":{"type":"integer","minimum":1,"maximum":1440,"description":"Longest time to hold it (default 30)"},"wait_seconds":{"type":"integer","minimum":0,"maximum":50,"description":"Wait in line for a busy resource (default 0)"}"#,
                required: ["resources", "task"], isReadOnly: false) { input in
            guard let task = input["task"]?.string, !task.isEmpty else { throw UsageProblem("say what it is for in task") }
            return ["lease", "take"] + (try names(input)) + ["--task", task, "--for", count(input["minutes"], 30, 1440) + "m", "--wait", "\(min(50, input["wait_seconds"]?.unsigned ?? 0))s", "--json"]
        },
        MCPTool(name: "mark_work", title: "Mark processes and folders as work",
                description: "Say that running processes, with everything they start, and folders belong to one task of this agent. The person then sees memory, CPU, GPU, disk traffic and the size of the folders of that task by itself, and other agents see that the folders are in use. Use it for servers, builds, training runs and simulators' helpers that were started elsewhere, or to tell several tasks apart. Marking the same task again adds to it and measures the folders again. Marks end with this session.",
                properties: #""task":{"type":"string","description":"What it is for, in a few words"},"pids":{"type":"array","maxItems":32,"items":{"type":"integer","minimum":2}},"folders":{"type":"array","maxItems":32,"items":{"type":"string"},"description":"Absolute paths"}"#,
                required: ["task"], isReadOnly: false) { input in
            guard let task = input["task"]?.string, !task.isEmpty else { throw UsageProblem("say what it is for in task") }
            let folders = try (input["folders"]?.items ?? []).compactMap(text)
            guard folders.allSatisfy({ $0.hasPrefix("/") }) else { throw UsageProblem("folders have to be absolute paths") }
            return ["lease", "mark", "--task", task, "--json"] + (input["pids"]?.items ?? []).compactMap(\.unsigned).map(String.init) + folders.flatMap { ["--folder", $0] }
        },
        MCPTool(name: "unmark_work", title: "Take marks back",
                description: "Take back what mark_work marked, for one task or for all.",
                properties: #""task":{"type":"string","description":"Leave out for all tasks"}"#, isReadOnly: false) { input in
            guard let task = input["task"]?.string, !task.isEmpty else { return ["lease", "unmark", "--all", "--json"] }
            return ["lease", "unmark", "--task", task, "--json"]
        },
        MCPTool(name: "release_lease", title: "Give resources back",
                description: "Give back leases of this agent session: those named, or all of them.",
                properties: #""resources":{"type":"array","items":{"type":"string"},"description":"Leave out to give back everything"}"#, isReadOnly: false) { input in
            ["lease", "release"] + (input["resources"] == nil ? ["--all"] : try names(input)) + ["--json"]
        },
    ]

    /// A word for the command line that cannot be taken for an option.
    private static func text(_ value: JSONText?) throws -> String? {
        guard let text = value?.string, !text.isEmpty else { return nil }
        guard !text.hasPrefix("-"), !text.utf8.contains(0) else { throw UsageProblem("\(text.singleLine(limit: 60)) cannot be used here") }
        return text
    }

    private static func names(_ input: JSONText) throws -> [String] {
        let names = try (input["resources"]?.items ?? []).compactMap(text)
        guard !names.isEmpty else { throw UsageProblem("name the resources, for example [\"build\"]") }
        return names
    }

    private static func count(_ value: JSONText?, _ usual: UInt64, _ most: UInt64) -> String { String(min(most, max(1, value?.unsigned ?? usual))) }

    var listing: JSONText {
        .object([
            ("name", .text(name)), ("title", .text(title)), ("description", .text(description)),
            ("inputSchema", .raw("{\"type\":\"object\",\"properties\":{\(properties)},\"required\":\(JSONText.list(required.map { .text($0) }).encoded),\"additionalProperties\":false}")),
            ("annotations", .object([("readOnlyHint", .flag(isReadOnly)), ("destructiveHint", .flag(false)), ("openWorldHint", .flag(false))])),
        ])
    }
}
