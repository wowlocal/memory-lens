#if canImport(Darwin)
import CoreFoundation
import Dispatch
import LensSampling
import LensWire

/// Asks the journal macOS keeps of every volume which folders changed since a moment. Time
/// Machine finds its work the same way.
struct DiskChanges {
    /// Folders whose own contents changed, and folders to read again with everything inside.
    var folders = Set<String>()
    var whole = Set<String>()

    /// A place in the journal. The journal has a name, and gets a new one when it starts over.
    struct Mark: Equatable, Sendable {
        var event: UInt64
        var journal: String
    }

    static func mark(_ root: String) -> Mark? {
        guard let calls = Calls.shared, let journal = calls.journal(of: root) else { return nil }
        return Mark(event: calls.currentEvent(), journal: journal)
    }

    /// Nil when the journal cannot tell, and only a full scan can.
    static func since(_ mark: Mark, in root: String, timeout: Double = 15) -> DiskChanges? {
        guard let calls = Calls.shared, calls.journal(of: root) == mark.journal else { return nil }
        let collector = Collector()
        // The five fields of FSEventStreamContext. Only the second is used.
        let context = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: 5)
        context.initialize(repeating: nil, count: 5)
        context[1] = UnsafeRawPointer(Unmanaged.passUnretained(collector).toOpaque())
        defer { context.deallocate() }
        guard let path = CFStringCreateWithCString(nil, root, CFStringBuiltInEncodings.UTF8.rawValue) else { return nil }
        var value: UnsafeRawPointer? = UnsafeRawPointer(Unmanaged.passUnretained(path).toOpaque())
        var arrayCalls = kCFTypeArrayCallBacks
        guard let paths = CFArrayCreate(nil, &value, 1, &arrayCalls),
              let stream = calls.create(nil, Collector.receive, context, paths, mark.event, 0, 0) else { return nil }
        let queue = DispatchQueue(label: "memory-lens.changes")
        calls.setQueue(stream, queue)
        defer {
            calls.stop(stream)
            calls.invalidate(stream)
            calls.release(stream)
            // The last callback may still run.
            queue.sync {}
        }
        guard calls.start(stream), collector.done.wait(timeout: .now() + timeout) == .success else { return nil }
        // What happened a moment ago may still be on its way.
        calls.flush(stream)
        return queue.sync { collector.isLost ? nil : collector.changes }
    }

    /// Collects on the queue of the stream.
    private final class Collector: @unchecked Sendable {
        var changes = DiskChanges()
        var isLost = false
        let done = DispatchSemaphore(value: 0)

        static let receive: Calls.Callback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0..<count { collector.add(paths[index], flags[index]) }
        }

        private func add(_ path: UnsafePointer<CChar>, _ flags: UInt32) {
            if flags & 0x10 != 0 {  // HistoryDone
                done.signal()
                return
            }
            if flags & 0x8 != 0 { isLost = true }  // EventIdsWrapped
            var path = String(cString: path)
            while path.utf8.count > 1, path.utf8.last == 47 { path.removeLast() }
            // The data volume is known by the paths of its firmlinks.
            let data = "/System/Volumes/Data"
            if path == data { path = "/" } else if path.hasPrefix(data + "/") { path = String(path.dropFirst(data.count)) }
            // MustScanSubDirs: too much happened at once to say where.
            if flags & 0x1 != 0 { changes.whole.insert(path) } else { changes.folders.insert(path) }
        }
    }

    /// Loaded on demand, in the short-lived process that scans. The agent that always runs does
    /// not carry the framework.
    private struct Calls: @unchecked Sendable {
        typealias Callback = @convention(c) (OpaquePointer, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer, UnsafePointer<UInt32>, UnsafePointer<UInt64>) -> Void
        typealias Create = @convention(c) (CFAllocator?, Callback, UnsafeMutableRawPointer?, CFArray, UInt64, Double, UInt32) -> OpaquePointer?
        typealias SetQueue = @convention(c) (OpaquePointer, DispatchQueue) -> Void
        typealias Act = @convention(c) (OpaquePointer) -> Void

        let create: Create
        let setQueue: SetQueue
        let start: @convention(c) (OpaquePointer) -> Bool
        let flush: Act, stop: Act, invalidate: Act, release: Act
        let currentEvent: @convention(c) () -> UInt64
        let copyJournal: @convention(c) (dev_t) -> Unmanaged<CFUUID>?

        static let shared: Calls? = {
            guard let library = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY) else { return nil }
            func find<T>(_ name: String, _ type: T.Type) -> T? { dlsym(library, "FSEvent" + name).map { unsafeBitCast($0, to: type) } }
            guard let create = find("StreamCreate", Create.self), let setQueue = find("StreamSetDispatchQueue", SetQueue.self),
                  let start = find("StreamStart", (@convention(c) (OpaquePointer) -> Bool).self), let flush = find("StreamFlushSync", Act.self),
                  let stop = find("StreamStop", Act.self), let invalidate = find("StreamInvalidate", Act.self), let release = find("StreamRelease", Act.self),
                  let current = find("sGetCurrentEventId", (@convention(c) () -> UInt64).self),
                  let journal = find("sCopyUUIDForDevice", (@convention(c) (dev_t) -> Unmanaged<CFUUID>?).self) else { return nil }
            return Calls(create: create, setQueue: setQueue, start: start, flush: flush, stop: stop, invalidate: invalidate, release: release,
                         currentEvent: current, copyJournal: journal)
        }()

        func journal(of root: String) -> String? {
            var info = stat(), system = stat(), data = stat()
            guard stat(root, &info) == 0 else { return nil }
            // Nothing changes on the sealed system volume. Its other half has the journal.
            if stat("/", &system) == 0, stat("/System/Volumes/Data", &data) == 0, info.st_dev == system.st_dev { info = data }
            guard let id = copyJournal(info.st_dev)?.takeRetainedValue() else { return nil }
            let bytes = CFUUIDGetUUIDBytes(id)
            return withUnsafeBytes(of: bytes) { Hex.encode($0) }
        }
    }
}
#endif
