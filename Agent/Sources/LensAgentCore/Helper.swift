import LensSampling
import LensWire

#if canImport(Darwin)
typealias SpawnActions = posix_spawn_file_actions_t?
#else
typealias SpawnActions = posix_spawn_file_actions_t
#endif

/// Starts programs directly, never through a shell.
enum Spawn {
    /// With `output`, the program's standard output goes to that descriptor. Otherwise it keeps
    /// the terminal and gets the few variables `launchctl` and `systemctl --user` rely on.
    static func start(_ path: String, _ arguments: [String], output: Int32?, quiet: Bool = false, input: Int32? = nil) -> pid_t? {
        #if canImport(Darwin)
        var actions: SpawnActions = nil
        #else
        var actions = SpawnActions()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let input {
            guard input > STDERR_FILENO, output == nil,
                  posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO) == 0,
                  posix_spawn_file_actions_addclose(&actions, input) == 0,
                  posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
        } else if let output {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, output, 1)
        }
        if output != nil || quiet { posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) }
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let inherited = output == nil ? ["HOME", "USER", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] : ["HOME", "CACHE_DIRECTORY", "XDG_CACHE_HOME"]
        // The Tailscale app on macOS is also its command line, and has to be told which to be.
        let variables = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", "TAILSCALE_BE_CLI=1"]
            + inherited.compactMap { name in getenv(name).map { "\(name)=\(String(cString: $0))" } }
        var environment: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
        defer { (argv + environment).forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, path, &actions, nil, &argv, &environment) == 0 ? pid : nil
    }

    /// Runs a program to the end and returns its exit status, or -1.
    static func run(_ path: String, _ arguments: [String], quiet: Bool = false, input: Int32? = nil) -> Int32 {
        guard let pid = start(path, arguments, output: nil, quiet: quiet, input: input) else { return -1 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { if errno != EINTR { return -1 } }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : -1
    }

    /// For steps that may fail as a matter of course.
    static func quiet(_ path: String, _ arguments: [String]) -> Int32 { run(path, arguments, quiet: true) }
}

/// A helper program whose output the poll loop collects without ever waiting for it.
final class Helper {
    static let maximumOutput = 4 * 1024 * 1024

    let path: String
    let arguments: [String]
    let timeout: UInt64
    private(set) var descriptor: Int32 = -1
    private(set) var lastStart: UInt64?
    /// Running this often keeps the helper at one percent of a core.
    private(set) var fairInterval: UInt64 = 0
    private var pid: pid_t = 0
    private var output: [UInt8] = []

    init(path: String, arguments: [String], timeout: UInt64 = 10_000) {
        self.timeout = timeout
        self.path = path
        self.arguments = arguments
    }

    deinit { stop() }

    var isRunning: Bool { descriptor >= 0 }
    var deadline: UInt64? { isRunning ? (lastStart ?? 0) + timeout : nil }

    func start(now: UInt64) {
        guard !isRunning else { return }
        lastStart = now
        output = []
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        let child = Spawn.start(path, arguments, output: ends[1])
        close(ends[1])
        guard let child else {
            close(ends[0])
            return
        }
        pid = child
        descriptor = ends[0]
    }

    /// Call when the descriptor is readable. Returns the whole output once the program is done.
    func collect() -> [UInt8]? {
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 {
                output.append(contentsOf: chunk[..<count])
                if output.count > Self.maximumOutput { break }
            } else if count == 0 {
                defer { stop() }
                return output
            } else if errno == EAGAIN {
                return nil
            } else if errno != EINTR {
                break
            }
        }
        stop()
        return nil
    }

    /// Takes what has arrived so far, for a program that answers piece by piece.
    func drain() -> (bytes: [UInt8], isOver: Bool) {
        var bytes: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 {
                bytes.append(contentsOf: chunk[..<count])
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return (bytes, false)
            } else {
                stop()
                return (bytes, true)
            }
        }
    }

    /// Also reaps the program. It has closed its output or run out of time, so it may be killed.
    func stop() {
        guard isRunning else { return }
        close(descriptor)
        descriptor = -1
        kill(pid, SIGKILL)
        let before = Self.childrenTime()
        while waitpid(pid, nil, 0) < 0, errno == EINTR {}
        fairInterval = (Self.childrenTime() - before) * 100
    }

    /// CPU time of finished children, in milliseconds.
    private static func childrenTime() -> UInt64 {
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        func milliseconds(_ time: timeval) -> UInt64 { UInt64(max(0, time.tv_sec)) * 1000 + UInt64(max(0, time.tv_usec)) / 1000 }
        return milliseconds(usage.ru_utime) + milliseconds(usage.ru_stime)
    }
}
