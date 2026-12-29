import LensSampling
import LensWire
import LensWork
#if os(macOS)
import Dispatch
#endif

extension AgentCommand {
    static func store(_ options: Options) throws -> StateStore {
        try StateStore(directory: try options.state ?? StateStore.defaultDirectory())
    }

    static func run(_ options: Options) throws -> Never {
        if options.state == nil, let path = try? Service.programPath() {
            SkillInstaller.refreshInstalled(program: path, isApp: false)
        }
        #if os(macOS)
        Service.registerIcon()
        #endif
        let server = try AgentServer(store: try store(options), port: options.port ?? Wire.defaultPort,
                                     addresses: options.bind, name: options.name, trustsTailnet: options.trustsTailnet,
                                     keepsHistory: options.keepsHistory)
        #if os(macOS)
        if let program = try Service.programPath() {
            let directory = server.store.directory
            // A launchd user agent can be the only installed Tyto component.
            if getppid() == 1, geteuid() != 0 {
                let parent = String(getpid())
                DispatchQueue.global(qos: .utility).async {
                    // A boot-time agent can start before its owner logs in.
                    // Retry the accessory after login and if its process exits.
                    while true {
                        if Service.ownerIsLoggedIn() {
                            _ = Spawn.run(program, ["control", "menu", parent, "--state", directory], quiet: true)
                        }
                        sleep(15)
                    }
                }
            }
            server.promptControl = { code in
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = Spawn.run(program, ["control", "notify", code, "--state", directory], quiet: true)
                }
            }
        }
        #endif
        log("version \(AgentServer.version), listening on port \(server.port)")
        server.run()
    }

    static func pair(_ options: Options) throws { try printLink(store: try store(options), options) }

    static func printLink(store: StateStore, _ options: Options) throws {
        let identity = try store.identity()
        // An agent bound to certain addresses cannot be reached through the others.
        let own = options.bind.isEmpty ? Machine.addresses() : options.bind
        let host = HostRecord(
            key: identity.publicKey, name: options.name ?? Machine.hostName(),
            port: options.port ?? store.port ?? Wire.defaultPort, addresses: options.addresses + own
        )
        guard !host.addresses.isEmpty else {
            throw AgentError("This machine has no network address. Connect it, or name one with --address")
        }
        let invitation = try store.invite()
        let link = PairingLink(host: host, token: invitation.token, expiresAt: invitation.expiresAt)
        print("""
        Open this link on your device, or paste it into Tyto. It works once, for 10 minutes.

        \(link.text)

        """)
    }

    static func clients(_ options: Options) throws {
        let devices = try store(options).devices()
        guard !devices.isEmpty else { return print("No paired devices. Run tyto-agent pair to add one.") }
        for device in devices { print("\(Hex.encode(device.key.prefix(8)))  \(device.name)") }
    }

    static func revoke(_ options: Options) throws {
        guard let query = options.arguments.first, !query.isEmpty else { throw AgentError("Say which device: its key or name") }
        let store = try store(options)
        let matches = try store.devices().filter { $0.name == query || Hex.encode($0.key).hasPrefix(query.lowercased()) }
        guard matches.count == 1 else {
            throw AgentError(matches.isEmpty ? "No paired device matches \(query)" : "Several devices match \(query). Use the key")
        }
        try store.revoke(matches[0].key)
        print("Removed \(matches[0].name)")
    }

    static func status(_ options: Options) throws {
        let store = try store(options)
        let port = options.port ?? store.port ?? Wire.defaultPort
        let sampler = HostSampler()
        _ = sampler.system()
        _ = sampler.processes(everything: true)
        usleep(500_000)
        guard let sample = sampler.system() else { throw AgentError("Cannot read the memory counters") }
        let info = sampler.describe(name: options.name ?? Machine.hostName(), version: AgentServer.version, port: port)
        func size(_ bytes: UInt64?) -> String { bytes.map { "\(($0 + (1 << 19)) >> 20) MiB" } ?? "-" }
        func percent(_ tenths: UInt64?) -> String { tenths.map { "\($0 / 10).\($0 % 10)%" } ?? "-" }
        print("""
        \(info.name): \(info.systemVersion), \(info.processor), \(info.cores) cores
        Agent      \(Sockets.isListening(address: options.bind.first ?? "127.0.0.1", port: port) ? "running" : "not running") on port \(port)
        Addresses  \(info.addresses.joined(separator: ", "))
        RAM        \(size(sample.memoryUsed)) used of \(size(sample.total)), \(size(sample.free)) free
                   \(size(sample.anonymous)) data, \(size(sample.compressed)) compressed, \(size(sample.wired)) \(info.system == .macOS ? "wired" : "kernel"), \(size(sample.files)) files
        Swap       \(size(sample.swapUsed)) of \(size(sample.swapTotal))
        CPU        \(percent(sample.cpu))
        Processes  \(sampler.processes(everything: true).count)
        """)
        for gpu in sample.gpus {
            print("GPU        \(gpu.name): \(percent(gpu.utilization.map { $0 * 10 })), \(size(gpu.memoryUsed)) of \(size(gpu.memoryTotal))")
        }
    }

    static func access(_ options: Options) throws {
        #if canImport(Darwin)
        let (state, program) = try Service.access(try store(options))
        if options.arguments == ["status"] { return print(state ?? "unknown") }
        let item = Service.accessTarget(for: program)
        let quoted = item.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''")
        print("""
        Full Disk Access of the agent: \(state ?? "unknown, the agent is not running")

        macOS lets no program turn this on by itself. Without it, disk scans pass over Documents,
        Downloads, Desktop and the data of other apps. On this Mac:

          1. Open System Settings, Privacy & Security, Full Disk Access:
             open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
          2. Reveal the installed agent in Finder and drag it into the list:
             open -R '\(quoted)'
          3. Turn on its switch and run this command again.
        """)
        #else
        print(options.arguments == ["status"] ? "full" : "Linux has no such setting. The agent reads what its user may read.")
        #endif
    }
}
