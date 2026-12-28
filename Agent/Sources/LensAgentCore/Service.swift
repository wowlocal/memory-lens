import LensSampling
import LensWire

/// Registers the agent with launchd or systemd.
enum Service {
    /// Keep the path older launchd/systemd jobs and shell scripts use. Never replace
    /// another program someone already installed under the new name.
    static func commandAlias(_ alias: String, to program: String) throws {
        let parent = String(alias[..<alias.lastIndex(of: "/")!])
        try Files.makeDirectory(parent, mode: 0o755)
        if symlink(program, alias) != 0, errno != EEXIST { throw AgentError.system("Cannot link \(alias)") }
    }

    static func removeAlias(_ alias: String, to program: String) {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlink(alias, &buffer, buffer.count)
        guard count > 0, Int(count) == program.utf8.count,
              buffer.prefix(Int(count)).map({ UInt8(bitPattern: $0) }).elementsEqual(program.utf8) else { return }
        unlink(alias)
    }

    static func install(_ options: AgentCommand.Options) throws {
        // Check the options now: a mistake found by the service would only show up in its log.
        for address in options.bind { try Sockets.listen(on: [address], port: 0).forEach { close($0) } }
        #if canImport(Darwin)
        let store = try installLaunchd(options)
        #else
        let store = try installSystemd(options)
        #endif
        let port = options.port ?? Wire.defaultPort
        let address = options.bind.first ?? "127.0.0.1"
        for _ in 0..<200 where !Sockets.isListening(address: address, port: port) { usleep(100_000) }
        guard Sockets.isListening(address: address, port: port) else {
            throw AgentError("The agent is installed but does not answer on port \(port). \(logHint)")
        }
        print("Tyto agent is installed and running.\n")
        if options.bind == ["127.0.0.1"] {
            let user = (try? User.current().name) ?? "user"
            return print("It accepts connections from this machine only. In Tyto on a Mac add\n\n  ssh://\(user)@\(Machine.hostName())\n")
        }
        try AgentCommand.printLink(store: store, options)
    }

    /// Options the service has to be started with.
    static func arguments(_ options: AgentCommand.Options) -> [String] {
        var arguments = ["run", "--port", String(options.port ?? Wire.defaultPort)]
        for address in options.bind { arguments += ["--bind", address] }
        if let name = options.name { arguments += ["--name", name] }
        if let state = options.state { arguments += ["--state", state] }
        if !options.trustsTailnet { arguments.append("--no-tailnet") }
        if !options.keepsHistory { arguments.append("--no-history") }
        return arguments
    }

    /// Copies this program to `path`. A new file replaces the old one, so a running agent keeps
    /// its own copy and macOS never sees a changed file under a cached signature.
    static func copyProgram(to path: String, owner: (uid_t, gid_t)?) throws {
        guard let source = try programPath(), let bytes = try Files.read(source, limit: 1 << 29) else {
            throw AgentError("Cannot find this program's own file")
        }
        guard source != path else { return }
        try Files.makeDirectory(String(path[..<path.lastIndex(of: "/")!]), mode: 0o755)
        try Files.replace(path, with: bytes, mode: 0o755, owner: owner)
    }

    static func programPath() throws -> String? {
        #if canImport(Darwin)
        return KernelProcesses.executablePath(for: getpid())
        #else
        return realpath("/proc/self/exe", nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        #endif
    }
}
