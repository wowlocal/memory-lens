#if os(Linux)
import LensSampling

extension Service {
    private static let unit = "memory-lens-agent.service"
    private static var isRoot: Bool { geteuid() == 0 }
    static var logHint: String { "Look at journalctl \(isRoot ? "" : "--user ")-u memory-lens-agent" }

    /// A root installation runs under a throwaway account that can write only its own folder.
    /// GPU tools need the device files, so `/dev` stays visible.
    private static let hardening = """
    DynamicUser=yes
    StateDirectory=memory-lens-agent
    StateDirectoryMode=0700
    ProtectSystem=strict
    CacheDirectory=memory-lens-agent
    CacheDirectoryMode=0700
    ProtectHome=read-only
    PrivateTmp=yes
    ProtectKernelTunables=yes
    ProtectKernelModules=yes
    ProtectControlGroups=yes
    RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
    RestrictNamespaces=yes
    RestrictSUIDSGID=yes
    LockPersonality=yes
    CapabilityBoundingSet=
    SystemCallArchitectures=native
    SystemCallFilter=@system-service
    """

    static func installSystemd(_ options: AgentCommand.Options) throws -> StateStore {
        guard access("/run/systemd/system", F_OK) == 0 else {
            throw AgentError("This machine does not run systemd. Start `tyto-agent run` from its own service manager")
        }
        guard !isRoot || options.state == nil else { throw AgentError("--state cannot be combined with a system-wide installation") }
        let home = try User.current().home
        let program = isRoot ? "/usr/local/bin/memory-lens-agent" : "\(home)/.local/bin/memory-lens-agent"
        let path = (isRoot ? "/etc/systemd/system/" : "\(home)/.config/systemd/user/") + unit
        try copyProgram(to: program, owner: nil)
        let bin = isRoot ? "/usr/local/bin/" : "\(home)/.local/bin/"
        try commandAlias(bin + "tyto-agent", to: program)
        try commandAlias(bin + "tyto", to: program)
        let command = ([program] + arguments(options)).map(quote).joined(separator: " ")
        let text = """
        [Unit]
        Description=Tyto agent
        Wants=network-online.target
        After=network-online.target
        StartLimitIntervalSec=0

        [Service]
        ExecStart=\(command)
        Restart=always
        RestartSec=5
        NoNewPrivileges=yes
        MemoryMax=256M
        TasksMax=32
        \(isRoot ? hardening : "")

        [Install]
        WantedBy=\(isRoot ? "multi-user.target" : "default.target")

        """
        try Files.makeDirectory(String(path[..<path.lastIndex(of: "/")!]), mode: 0o755)
        try Files.replace(path, with: Array(text.utf8), mode: 0o644)
        for step in [["daemon-reload"], ["enable", unit], ["restart", unit]] {
            guard systemctl(step) == 0 else { throw AgentError("systemctl \(step.joined(separator: " ")) failed. \(logHint)") }
        }
        if !isRoot, access("/var/lib/systemd/linger/\(try User.current().name)", F_OK) != 0 {
            print("The agent stops when you log out. To keep it running: sudo loginctl enable-linger \(try User.current().name)\n")
        }
        return try StateStore(directory: try options.state ?? StateStore.defaultDirectory())
    }

    static func uninstall(_ options: AgentCommand.Options) throws {
        let home = try User.current().home
        _ = systemctl(["disable", "--now", unit])
        unlink((isRoot ? "/etc/systemd/system/" : "\(home)/.config/systemd/user/") + unit)
        _ = systemctl(["daemon-reload"])
        let bin = isRoot ? "/usr/local/bin/" : "\(home)/.local/bin/"
        removeAlias(bin + "tyto-agent", to: bin + "memory-lens-agent")
        removeAlias(bin + "tyto", to: bin + "memory-lens-agent")
        unlink(bin + "memory-lens-agent")
        print("The agent is removed. Keys and paired devices are still in \(try options.state ?? StateStore.defaultDirectory())")
    }

    private static func systemctl(_ arguments: [String]) -> Int32 {
        let path = ["/usr/bin/systemctl", "/bin/systemctl"].first { (path: String) in access(path, X_OK) == 0 } ?? "/usr/bin/systemctl"
        return Spawn.run(path, (isRoot ? [] : ["--user"]) + arguments)
    }

    /// Quotes one argument for `ExecStart`, where `%` and `$` have a meaning of their own.
    private static func quote(_ text: String) -> String {
        "\"" + text.reduce(into: "") {
            switch $1 {
            case "\"", "\\": $0 += "\\\($1)"
            case "%": $0 += "%%"
            case "$": $0 += "$$"
            default: $0.append($1)
            }
        } + "\""
    }
}
#endif
