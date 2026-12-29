/// A paired client may ask for either permission. There is deliberately no network
/// operation that can grant it. A grant belongs to one device on one host.
public enum ControlScope: UInt8, CaseIterable, Codable, Sendable {
    case processes = 1, files
}

public enum ControlPermission: Equatable, Sendable {
    case off, pending(code: String), denied
    /// Unix seconds. Zero means until explicitly revoked on this host.
    case allowed(until: UInt64)

    public var granted: Bool {
        if case .allowed = self { return true }
        return false
    }

    fileprivate func write(to writer: inout WireWriter) {
        switch self {
        case .off: writer.byte(0)
        case let .pending(code): writer.byte(1); writer.string(code)
        case .denied: writer.byte(2)
        case let .allowed(until): writer.byte(3); writer.varint(until)
        }
    }

    fileprivate init(from reader: inout WireReader) throws {
        switch try reader.byte() {
        case 0: self = .off
        case 1:
            let code = try reader.string(limit: 16)
            guard code.utf8.count == 12, Hex.decode(code)?.count == 6 else { throw WireError.malformed }
            self = .pending(code: code)
        case 2: self = .denied
        case 3: self = .allowed(until: try reader.varint())
        default: throw WireError.malformed
        }
    }
}

/// Sent only to the client it describes, never copied with the shared device roster.
public struct ControlStatus: Equatable, Sendable {
    public var processes: ControlPermission = .off
    public var files: ControlPermission = .off
    public var folder: String?

    public init() {}

    public subscript(_ scope: ControlScope) -> ControlPermission {
        get { scope == .processes ? processes : files }
        set { if scope == .processes { processes = newValue } else { files = newValue } }
    }

    public func permitsDeletion(of path: String) -> Bool {
        guard files.granted, let folder, folder != "/", path.utf8.starts(with: (folder + "/").utf8) else { return false }
        return Self.isAbsolutePath(path)
    }

    /// Reject ambiguous paths, including strings that would be truncated by C or
    /// rendered differently in the confirmation. The host checks filesystem identity too.
    public static func isAbsolutePath(_ path: String) -> Bool {
        guard path.utf8.first == 47, path.utf8.count <= 4096,
              path.utf8.elementsEqual(path.singleLine(limit: 4096).utf8) else { return false }
        return path.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    func write(to writer: inout WireWriter) {
        processes.write(to: &writer)
        files.write(to: &writer)
        if let folder { writer.string(folder) }
    }

    init(from reader: inout WireReader) throws {
        processes = try ControlPermission(from: &reader)
        files = try ControlPermission(from: &reader)
        if files.granted { folder = try reader.controlPath() }
        guard reader.remaining == 0 else { throw WireError.malformed }
    }
}

public struct ProcessTarget: Hashable, Sendable {
    public let pid: Int32
    /// The start identifier from the selected process snapshot, not a fresh lookup by PID.
    public let startID: UInt64

    public init(pid: Int32, startID: UInt64) {
        self.pid = pid
        self.startID = startID
    }
}

public struct DeletionPreview: Equatable, Sendable {
    public static let countdown = 4
    public let ticket: UInt64
    public let folder: Bool
    public let bytes: UInt64
    public let items: UInt64

    public init(ticket: UInt64, folder: Bool, bytes: UInt64, items: UInt64) {
        self.ticket = ticket
        self.folder = folder
        self.bytes = bytes
        self.items = items
    }
}

public enum ControlCommand: Equatable, Sendable {
    public static let maximumTargets = 512
    case ask(ControlScope)
    case terminate([ProcessTarget], force: Bool)
    case preview(String)
    /// Consumes a single-use ticket on the connection that requested the preview.
    case delete(ticket: UInt64)

    func write(to writer: inout WireWriter) {
        switch self {
        case let .ask(scope):
            writer.byte(1); writer.byte(scope.rawValue)
        case let .terminate(targets, force):
            writer.byte(2); writer.byte(force ? 1 : 0); writer.varint(targets.count)
            for target in targets {
                writer.varint(UInt64(UInt32(bitPattern: target.pid)))
                writer.varint(target.startID)
            }
        case let .preview(path):
            writer.byte(3); writer.string(path)
        case let .delete(ticket):
            writer.byte(4); writer.varint(ticket)
        }
    }

    init(from reader: inout WireReader) throws {
        switch try reader.byte() {
        case 1:
            guard let scope = ControlScope(rawValue: try reader.byte()) else { throw WireError.malformed }
            self = .ask(scope)
        case 2:
            let force = try reader.byte(), count = try reader.count(minimumSize: 2)
            guard force <= 1, (1...Self.maximumTargets).contains(count) else { throw WireError.malformed }
            var pids = Set<Int32>(), targets: [ProcessTarget] = []
            for _ in 0..<count {
                let pid: Int32 = try reader.integer(), startID = try reader.varint()
                guard pid > 1, startID != 0, pids.insert(pid).inserted else { throw WireError.malformed }
                targets.append(ProcessTarget(pid: pid, startID: startID))
            }
            self = .terminate(targets, force: force == 1)
        case 3: self = .preview(try reader.controlPath())
        case 4: self = .delete(ticket: try reader.varint())
        default: throw WireError.malformed
        }
        guard reader.remaining == 0 else { throw WireError.malformed }
    }
}

private extension WireReader {
    mutating func controlPath() throws -> String {
        let bytes = try data(limit: 4096)
        let path = String(decoding: bytes, as: UTF8.self)
        guard path.utf8.elementsEqual(bytes), ControlStatus.isAbsolutePath(path) else { throw WireError.malformed }
        return path
    }
}

public enum ControlFailure: UInt8, Error, Equatable, Sendable {
    case denied = 1, changed, protected, busy, expired, failed, tooLarge, partial
}

public enum ControlReply: Equatable, Sendable {
    public enum Outcome: UInt8, Sendable { case exited = 1, running, protected, changed, failed }
    case done
    case processes([Int32: Outcome])
    case preview(DeletionPreview)
    case failure(ControlFailure)

    func write(to writer: inout WireWriter) {
        switch self {
        case .done: writer.byte(1)
        case let .processes(outcomes):
            writer.byte(2); writer.varint(outcomes.count)
            for pid in outcomes.keys.sorted() {
                writer.varint(UInt64(UInt32(bitPattern: pid)))
                writer.byte(outcomes[pid]!.rawValue)
            }
        case let .preview(preview):
            writer.byte(3); writer.varint(preview.ticket); writer.byte(preview.folder ? 1 : 0)
            writer.varint(preview.bytes); writer.varint(preview.items)
        case let .failure(reason):
            writer.byte(4); writer.byte(reason.rawValue)
        }
    }

    init(from reader: inout WireReader) throws {
        switch try reader.byte() {
        case 1: self = .done
        case 2:
            let count = try reader.count(minimumSize: 2)
            guard (1...ControlCommand.maximumTargets).contains(count) else { throw WireError.malformed }
            var outcomes: [Int32: Outcome] = [:]
            for _ in 0..<count {
                let pid: Int32 = try reader.integer()
                guard pid > 1, outcomes[pid] == nil, let outcome = Outcome(rawValue: try reader.byte()) else { throw WireError.malformed }
                outcomes[pid] = outcome
            }
            self = .processes(outcomes)
        case 3:
            let ticket = try reader.varint(), folder = try reader.byte()
            guard folder <= 1 else { throw WireError.malformed }
            self = .preview(try DeletionPreview(ticket: ticket, folder: folder == 1, bytes: reader.varint(), items: reader.varint()))
        case 4:
            guard let failure = ControlFailure(rawValue: try reader.byte()) else { throw WireError.malformed }
            self = .failure(failure)
        default: throw WireError.malformed
        }
        guard reader.remaining == 0 else { throw WireError.malformed }
    }
}
