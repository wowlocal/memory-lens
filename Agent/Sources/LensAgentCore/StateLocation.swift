import LensSampling

extension StateStore {
    /// Where the state lives when `--state` is not given. A command run with sudo must find the
    /// folder of the installed service, so both use the same rule.
    static func defaultDirectory() throws -> String {
        // systemd passes the folder it manages for the service.
        if let directory = getenv("STATE_DIRECTORY") { return String(cString: directory) }
        #if canImport(Darwin)
        return try User.current().home + "/Library/Application Support/memory-lens-agent"
        #else
        if geteuid() == 0 { return "/var/lib/memory-lens-agent" }
        if let state = getenv("XDG_STATE_HOME"), state.pointee == 47 { return String(cString: state) + "/memory-lens-agent" }
        return try User.current().home + "/.local/state/memory-lens-agent"
        #endif
    }
}

/// The person behind the command: with sudo, the one who typed it.
struct User {
    let name: String
    let home: String
    let id: uid_t
    let group: gid_t

    static func current() throws -> User {
        if geteuid() == 0, let name = getenv("SUDO_USER"), let entry = getpwnam(name), entry.pointee.pw_uid != 0 {
            return User(entry.pointee)
        }
        guard let entry = getpwuid(geteuid()) else { throw AgentError.system("Cannot find the current user") }
        return User(entry.pointee)
    }

    private init(_ entry: passwd) {
        name = String(cString: entry.pw_name)
        home = String(cString: entry.pw_dir)
        id = entry.pw_uid
        group = entry.pw_gid
    }
}
