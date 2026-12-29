#if canImport(Darwin)
import ApplicationServices
import Foundation
import LensSampling
import LensWire
import SystemConfiguration

extension Service {
    static let label = "local.macos.memory-lens.agent"
    /// Only ask the desktop app in the same login session to display a
    /// review. The headless service has no snapshot deletion operation.
    static func requestSnapshotReview() -> Bool {
        var uid: uid_t = 0
        guard getuid() != 0, SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid == getuid(),
              let app = Bundle(path: "/Applications/Tyto.app"), app.bundleIdentifier == "local.macos.memory-lens",
              let version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              version.compare("4.2", options: .numeric) != .orderedAscending else { return false }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(Wire.snapshotReviewNotification), object: nil, userInfo: nil, deliverImmediately: true)
        return true
    }

    static var logHint: String { "Look at ~/Library/Logs/memory-lens-agent.log" }

    private struct Location {
        let user: User
        /// A daemon starts at boot, but still runs as the person who installed it, not as root.
        let isDaemon = geteuid() == 0
        var program: String { isDaemon ? "/usr/local/libexec/memory-lens-agent" : "\(user.home)/.local/bin/memory-lens-agent" }
        var alias: String { isDaemon ? "/usr/local/bin/tyto-agent" : "\(user.home)/.local/bin/tyto-agent" }
        var bundle: String { (isDaemon ? "/usr/local/libexec" : "\(user.home)/.local/libexec") + "/Tyto Agent.app" }
        var plist: String { (isDaemon ? "/Library/LaunchDaemons/" : "\(user.home)/Library/LaunchAgents/") + "\(label).plist" }
        var domain: String { isDaemon ? "system" : "gui/\(user.id)" }
        var log: String { "\(user.home)/Library/Logs/memory-lens-agent.log" }
        var owner: (uid_t, gid_t)? { isDaemon ? (0, 0) : nil }
    }

    static func installLaunchd(_ options: AgentCommand.Options) throws -> StateStore {
        let location = Location(user: try User.current())
        if let source = try programPath(), source.hasSuffix("/Tyto Agent.app" + bundleBinary) {
            try installBundle(from: String(source.dropLast(bundleBinary.count)), at: location.bundle, link: location.program)
        } else {
            try copyProgram(to: location.program, owner: location.owner)
        }
        try commandAlias(location.alias, to: location.program)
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

    static let bundleBinary = "/Contents/MacOS/tyto-agent"

    /// Copy the signed bundle as a unit. The conventional command remains a symlink to it.
    static func installBundle(from source: String, at target: String, link: String) throws {
        let fm = FileManager.default
        let program = target + bundleBinary
        let parent = URL(fileURLWithPath: target).deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try Files.makeDirectory(String(link[..<link.lastIndex(of: "/")!]), mode: 0o755)
        let temporary = parent.appendingPathComponent(".tyto-\(UUID().uuidString)")
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let stage = temporary.appendingPathComponent("Tyto Agent.app").path
        let old = fm.fileExists(atPath: target)
        if old && !isAgent(at: target) { throw AgentError("Another application exists at \(target)") }
        guard isAgent(at: source) else { throw AgentError("Not a Tyto agent bundle") }
        let stagedLink = link + ".\(UUID().uuidString)"
        try fm.createSymbolicLink(atPath: stagedLink, withDestinationPath: program)
        defer { unlink(stagedLink) }
        if source != target {
            try fm.copyItem(atPath: source, toPath: stage)
            guard renamex_np(stage, target, old ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)) == 0 else {
                throw AgentError.system("Cannot install \(target)")
            }
        }
        if rename(stagedLink, link) != 0 {
            let error = AgentError.system("Cannot replace \(link)")
            if source != target, old { _ = renamex_np(stage, target, UInt32(RENAME_SWAP)) }
            throw error
        }
    }

    static func isAgent(at path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let bundle = Bundle(path: path), bundle.bundleIdentifier == "memory-lens-agent" else { return false }
        return bundle.executableURL?.path == path + bundleBinary
    }

    /// A launchd job does not normally register with the window server. Ask only in
    /// the console user's session. This loads no NSApplication and creates no window.
    static func ownerIsLoggedIn() -> Bool {
        var uid: uid_t = 0
        return SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil && uid == getuid() && uid != 0
    }

    static func registerIcon() {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid == getuid() else { return }
        // LaunchServices looks at the launch path, not the target of a CLI symlink.
        // Enter the same executable by its kernel-reported bundle path, once. This
        // keeps the launchd PID and its existing arguments, including custom state.
        if let path = KernelProcesses.executablePath(for: getpid()),
           path.hasSuffix("/Tyto Agent.app" + bundleBinary), CommandLine.arguments.first != path {
            var argv = Array(UnsafeBufferPointer(start: CommandLine.unsafeArgv, count: Int(CommandLine.argc) + 1))
            path.withCString { name in
                argv[0] = UnsafeMutablePointer(mutating: name)
                _ = execv(name, &argv)
            }
        }
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier == "memory-lens-agent" else { return }
        var process = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
        _ = TransformProcessType(&process, ProcessApplicationTransformState(kProcessTransformToUIElementApplication))
    }

    /// Full Disk Access is granted to the bundle for a packaged agent, or to the
    /// executable for an existing standalone installation.
    static func accessTarget(for program: String) -> String {
        let path = URL(fileURLWithPath: program).resolvingSymlinksInPath().path
        guard path.hasSuffix("/Tyto Agent.app" + bundleBinary) else { return program }
        let bundle = String(path.dropLast(bundleBinary.count))
        return isAgent(at: bundle) ? bundle : program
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
        removeAlias(location.alias, to: location.program)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: location.program)) == location.bundle + bundleBinary,
           isAgent(at: location.bundle) { try FileManager.default.removeItem(atPath: location.bundle) }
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
