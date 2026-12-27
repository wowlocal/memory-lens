#if canImport(Darwin)
import LensSampling

extension Service {
    static let label = "local.macos.memory-lens.agent"
    static var logHint: String { "Look at ~/Library/Logs/memory-lens-agent.log" }

    private struct Location {
        let user: User
        /// A daemon starts at boot, but still runs as the person who installed it, not as root.
        let isDaemon = geteuid() == 0
        var program: String { isDaemon ? "/usr/local/libexec/memory-lens-agent" : "\(user.home)/.local/bin/memory-lens-agent" }
        var plist: String { (isDaemon ? "/Library/LaunchDaemons/" : "\(user.home)/Library/LaunchAgents/") + "\(label).plist" }
        var domain: String { isDaemon ? "system" : "gui/\(user.id)" }
        var log: String { "\(user.home)/Library/Logs/memory-lens-agent.log" }
        var owner: (uid_t, gid_t)? { isDaemon ? (0, 0) : nil }
    }

    static func installLaunchd(_ options: AgentCommand.Options) throws -> StateStore {
        let location = Location(user: try User.current())
        try copyProgram(to: location.program, owner: location.owner)
        let directory = try options.state ?? StateStore.defaultDirectory()
        try Files.makeDirectory(directory, mode: 0o700)
        if location.isDaemon { chown(directory, location.user.id, location.user.group) }

        let user = location.isDaemon ? "<key>UserName</key><string>\(escape(location.user.name))</string>" : ""
        let program = ([location.program] + arguments(options)).map { "<string>\(escape($0))</string>" }.joined()
        // Not a background job: those get next to no time on an overloaded Mac, which is exactly
        // when somebody wants to look at it. The agent uses too little for this to matter otherwise.
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(label)</string>
        <key>ProgramArguments</key><array>\(program)</array>
        \(user)
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        <key>ThrottleInterval</key><integer>10</integer>
        <key>ProcessType</key><string>Interactive</string>
        <key>StandardErrorPath</key><string>\(escape(location.log))</string>
        </dict></plist>

        """
        try Files.makeDirectory(String(location.plist[..<location.plist.lastIndex(of: "/")!]), mode: 0o755)
        _ = Spawn.quiet("/bin/launchctl", ["bootout", "\(location.domain)/\(label)"])
        try Files.replace(location.plist, with: Array(plist.utf8), mode: 0o644, owner: location.owner)
        // launchd needs a moment to forget the previous copy.
        for attempt in 0..<20 {
            if Spawn.quiet("/bin/launchctl", ["bootstrap", location.domain, location.plist]) == 0 { break }
            guard attempt < 19 else { throw AgentError("launchd did not start the agent from \(location.plist)") }
            usleep(250_000)
        }
        return try StateStore(directory: directory)
    }

    /// What the running agent may read: "full", "limited", or nil when it does not answer.
    static func access(_ store: StateStore) throws -> (state: String?, program: String) {
        let location = Location(user: try User.current())
        store.access = nil
        guard Spawn.quiet("/bin/launchctl", ["kill", "SIGUSR1", "\(location.domain)/\(label)"]) == 0 else { return (nil, location.program) }
        for _ in 0..<40 {
            if let access = store.access { return (access, location.program) }
            usleep(50_000)
        }
        return (nil, location.program)
    }

    static func uninstall(_ options: AgentCommand.Options) throws {
        let location = Location(user: try User.current())
        _ = Spawn.quiet("/bin/launchctl", ["bootout", "\(location.domain)/\(label)"])
        guard unlink(location.plist) == 0 || errno == ENOENT else { throw AgentError.system("Cannot remove \(location.plist)") }
        unlink(location.program)
        print("The agent is removed. Keys and paired devices are still in \(try options.state ?? StateStore.defaultDirectory())")
    }

    private static func escape(_ text: String) -> String {
        text.reduce(into: "") {
            switch $1 {
            case "&": $0 += "&amp;"
            case "<": $0 += "&lt;"
            case ">": $0 += "&gt;"
            default: $0.append($1)
            }
        }
    }
}
#endif
