import LensSampling
import LensWire

#if canImport(Darwin)
private typealias SpawnActions = posix_spawn_file_actions_t?
#else
private typealias SpawnActions = posix_spawn_file_actions_t
#endif

/// Starts programs with the surroundings of this one, never through a shell.
enum Programs {
    struct Child {
        var pid: pid_t
        /// Its standard output and its standard error.
        var ends: [Int32]
    }

    /// Everything this process was started with.
    static func environment() -> [String] {
        #if canImport(Darwin)
        // Only Foundation declares it.
        typealias Environment = @convention(c) () -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>>
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_NSGetEnviron") else { return [] }
        var place = unsafeBitCast(symbol, to: Environment.self)().pointee
        var result: [String] = []
        while let entry = place.pointee {
            result.append(String(cString: entry))
            place += 1
        }
        return result
        #else
        return ((try? LeaseFiles.read("/proc/self/environ")) ?? nil ?? []).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #endif
    }

    static func start(_ path: String, _ arguments: [String], environment: [String]? = nil) -> Child? {
        var pipes: [[Int32]] = []
        func closeAll() { pipes.joined().forEach { close($0) } }
        for _ in 0..<2 {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else {
                closeAll()
                return nil
            }
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            pipes.append(ends)
        }
        #if canImport(Darwin)
        var actions: SpawnActions = nil
        #else
        var actions = SpawnActions()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            closeAll()
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, pipes[0][1], 1)
        posix_spawn_file_actions_adddup2(&actions, pipes[1][1], 2)
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        var variables: [UnsafeMutablePointer<CChar>?] = (environment ?? Self.environment()).map { strdup($0) } + [nil]
        defer { (argv + variables).forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, nil, &argv, &variables) == 0 else {
            closeAll()
            return nil
        }
        pipes.forEach { close($0[1]) }
        return Child(pid: pid, ends: pipes.map { $0[0] })
    }

    /// Reaps a child that closed its output and returns its exit status, or -1.
    static func finish(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { if errno != EINTR { return -1 } }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : -1
    }

    /// Runs a program to its end, for at most `timeout` seconds. Returns what it wrote to either output.
    static func run(_ path: String, _ arguments: [String], environment: [String]? = nil, timeout: UInt64) -> (status: Int32, output: String) {
        guard let child = start(path, arguments, environment: environment) else { return (-1, "") }
        var output: [UInt8] = [], open = child.ends
        let deadline = Clock.now() + timeout
        while !open.isEmpty {
            var watched = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let now = Clock.now()
            guard now < deadline else {
                kill(child.pid, SIGKILL)
                break
            }
            guard poll(&watched, nfds_t(watched.count), Int32(min(deadline - now, 60) * 1000)) > 0 else { continue }
            for entry in watched where entry.revents != 0 {
                guard let bytes = LeaseFiles.some(of: entry.fd), !bytes.isEmpty else {
                    close(entry.fd)
                    open.removeAll { $0 == entry.fd }
                    continue
                }
                output += bytes
            }
        }
        open.forEach { close($0) }
        return (finish(child.pid), String(decoding: output, as: UTF8.self))
    }
}

extension LeaseFiles {
    /// What is there to read now. Empty at the end, nil after an error.
    static func some(of descriptor: Int32) -> [UInt8]? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = readBytes(descriptor, &chunk, chunk.count)
            if count >= 0 { return Array(chunk[..<count]) }
            if errno != EINTR { return nil }
        }
    }
}
