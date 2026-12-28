import LensSampling
import LensWire

/// The part of the agent that looks at disks. It runs as a process of its own for one request:
/// its memory is gone when it ends, a crash hurts nobody, and killing it cancels the scan.
///
/// It writes replies to standard output, each after its length in four bytes.
public enum DiskWorker {
    public static func arguments(path: String, limit: UInt32, refresh: Bool) -> [String] {
        ["disk-worker", path, String(limit), refresh ? "1" : "0"]
    }

    public static func run(_ arguments: [String]) -> Never {
        if arguments == ["access"] { exit(ProtectedFolders.isLimited ? 1 : 0) }
        #if os(macOS)
        if arguments == ["capacity"] {
            guard let volume = DiskVolumes.root() else { finish(.failed) }
            finish(.volumes([volume], home: "", places: []))
        }
        #endif
        guard arguments.count == 3, let limit = Int(arguments[1]) else { exit(2) }
        var path = arguments[0]
        if path.isEmpty {
            let home = getenv("HOME").map { String(cString: $0) } ?? "/"
            let suffix = "/Contents/MacOS/tyto-agent"
            let item = program.hasSuffix("/Tyto Agent.app" + suffix) ? String(program.dropLast(suffix.count)) : program
            send(.volumes(DiskVolumes.list(), home: home, places: DiskPlaces.list(home: home, cache: DiskCache()),
                          lacksAccess: ProtectedFolders.isLimited ? item : ""))
            exit(0)
        }
        let list = DiskReply.Origin.list(path)
        if let list { path = list.folder }
        func answer(_ tree: DiskTree, _ path: String) -> DiskReply? {
            (list.map { DiskReport(tree, all: $0.origin, in: path, limit: limit, previews: true) } ?? DiskReport(tree, path: path, limit: limit, previews: true)).map { .folder($0.message) }
        }
        let cache = DiskCache()
        if arguments[2] != "1", let tree = cache?.load(covering: path), let reply = answer(tree, path) {
            send(reply)
            exit(0)
        }
        if let tree = cache?.updated(covering: path, started: startReporting), let reply = answer(tree, path) {
            finish(reply)
        }
        guard let scanner = DiskScanner(path) else { finish(.failed) }
        startReporting(scanner)
        guard let tree = scanner.run(), let reply = answer(tree, tree.root) else { finish(.failed) }
        cache?.save(tree)
        finish(reply)
    }

    /// This program's file, as System Settings wants to have it.
    private static var program: String {
        #if canImport(Darwin)
        KernelProcesses.executablePath(for: getpid()) ?? ""
        #else
        ""
        #endif
    }

    private static func finish(_ reply: DiskReply) -> Never {
        send(reply)
        exit(0)
    }

    nonisolated(unsafe) private static var current: DiskScanner?
    nonisolated(unsafe) private static var mutex = pthread_mutex_t()

    private static func send(_ reply: DiskReply) {
        var writer = WireWriter()
        reply.write(to: &writer)
        let count = UInt32(writer.bytes.count)
        let bytes = [UInt8(count >> 24), UInt8(count >> 16 & 255), UInt8(count >> 8 & 255), UInt8(count & 255)] + writer.bytes
        pthread_mutex_lock(&mutex)
        defer { pthread_mutex_unlock(&mutex) }
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(1, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0, errno != EINTR { exit(1) }  // nobody listens any more
            offset += max(0, written)
        }
    }

    /// Says twice a second how far the scan got.
    private static func startReporting(_ scanner: DiskScanner) {
        let isFirst = current == nil
        if isFirst { pthread_mutex_init(&mutex, nil) }
        pthread_mutex_lock(&mutex)
        current = scanner
        pthread_mutex_unlock(&mutex)
        guard isFirst else { return }
        Threads.start {
            var turn = 0
            while true {
                usleep(500_000)
                pthread_mutex_lock(&mutex)
                let scanner = current
                pthread_mutex_unlock(&mutex)
                let progress = scanner?.progress ?? .init()
                // The folders are worth more bytes, but not twice a second.
                let soFar = turn % 2 == 0 ? scanner?.soFar() ?? [] : []
                turn += 1
                send(.scanning(files: UInt64(progress.files), allocated: progress.allocated, soFar: soFar))
            }
        }
    }

    /// Splits off the complete replies at the start of `buffer`.
    public static func replies(from buffer: inout [UInt8]) throws -> [DiskReply] {
        var replies: [DiskReply] = [], cursor = 0
        while buffer.count - cursor >= 4 {
            let length = buffer[cursor..<cursor + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= Wire.agentMessageLimit else { throw WireError.tooLarge }
            guard buffer.count - cursor - 4 >= length else { break }
            var reader = WireReader(Array(buffer[cursor + 4..<cursor + 4 + length]))
            replies.append(try DiskReply(from: &reader))
            cursor += 4 + length
        }
        buffer.removeFirst(cursor)
        return replies
    }
}

extension DiskReport.Item {
    var message: DiskReply.Item {
        DiskReply.Item(name: name, isFolder: isFolder, allocated: allocated, files: UInt64(files), origin: origin, inside: items.map(\.message))
    }
}

extension DiskReport {
    var message: DiskReply.Folder {
        DiskReply.Folder(
            path: path, scannedAt: scannedAt, allocated: allocated, files: UInt64(files), unreadable: UInt64(unreadable),
            isPartial: isPartial,
            items: items.map(\.message),
            omitted: UInt64(omitted), omittedBytes: omittedBytes)
    }
}

/// Runs a closure on a new thread. Dispatch would bring its own pool of them.
package enum Threads {
    private final class Box { let body: () -> Void; init(_ body: @escaping () -> Void) { self.body = body } }

    @discardableResult
    package static func start(_ body: @escaping () -> Void) -> pthread_t? {
        let context = Unmanaged.passRetained(Box(body)).toOpaque()
        #if canImport(Darwin)
        var thread: pthread_t?
        let status = pthread_create(&thread, nil, {
            Unmanaged<Box>.fromOpaque($0).takeRetainedValue().body()
            return nil
        }, context)
        #else
        var thread = pthread_t(bitPattern: 0)
        let status = pthread_create(&thread, nil, {
            Unmanaged<Box>.fromOpaque($0!).takeRetainedValue().body()
            return nil
        }, context)
        #endif
        guard status == 0 else {
            Unmanaged<Box>.fromOpaque(context).release()
            return nil
        }
        return thread
    }
}
