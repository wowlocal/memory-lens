import LensSampling
import LensWire

/// `mcp`: answers a coding agent over its standard input and output, in the Model Context Protocol.
///
/// It sleeps until asked. Every answer comes from a command of this program that runs only for that
/// long, so the server itself holds nothing and an update of the app needs no restart.
struct MCPServer {
    /// Newest first.
    static let revisions = ["2025-11-25", "2025-06-18", "2024-11-05"]
    private static let instructions = "What uses the memory and the disk of this computer, and turns between coding agents. Take a lease before using a simulator, a port or all cores for a build, and release it afterwards."

    private struct Call {
        /// Who waits for the answer. Empty when everybody was told to ask again.
        var requests: [JSONText]
        var arguments: [String]
        var isSlow: Bool
        var child: Programs.Child
        var output: [[UInt8]] = [[], []]
        var deadline: UInt64
    }

    let tools: [MCPTool]
    let program: String
    var version = "1"
    /// Some agents give up after a minute.
    var patience: UInt64 = 50_000
    private var calls: [Call] = []
    private var input: [UInt8] = []

    init(tools: [MCPTool], program: String) { (self.tools, self.program) = (tools, program) }

    mutating func serve(from source: Int32 = 0, to sink: Int32 = 1) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // Nobody is left to read the answers.
        defer { for call in calls { kill(call.child.pid, SIGTERM) } }
        while true {
            let now = Clock.monotonic(), waiting = calls.filter { !$0.requests.isEmpty }.map(\.deadline).min()
            var watched = ([source] + calls.flatMap(\.child.ends).filter { $0 >= 0 }).map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let count = poll(&watched, nfds_t(watched.count), waiting.map { Int32($0 > now ? min($0 - now, 60_000) : 0) } ?? -1)
            if count < 0, errno != EINTR { return WorkExit.failure }
            var answers: [JSONText] = []
            for entry in watched where count > 0 && entry.revents != 0 {
                let bytes = LeaseFiles.some(of: entry.fd) ?? []
                if entry.fd == source {
                    guard !bytes.isEmpty else { return WorkExit.success }
                    answers += receive(bytes)
                } else {
                    answers += collect(bytes, from: entry.fd)
                }
            }
            answers += excuse(at: Clock.monotonic())
            for answer in answers where !Self.write(Array((answer.encoded + "\n").utf8), to: sink) { return WorkExit.success }
        }
    }

    // MARK: Requests

    private mutating func receive(_ bytes: [UInt8]) -> [JSONText] {
        input += bytes
        var answers: [JSONText] = []
        while let end = input.firstIndex(of: 10) {
            let line = Array(input[..<end])
            input.removeSubrange(...end)
            if line.contains(where: { $0 > 32 }) { answers += [answer(line)].compactMap { $0 } }
        }
        // No request is that long.
        if input.count > 1 << 20 { input = [] }
        return answers
    }

    /// Nil when the answer comes later or none is expected.
    private mutating func answer(_ line: [UInt8]) -> JSONText? {
        guard let message = JSONText(parsing: line) else { return Self.failure(.null, -32700, "Not valid JSON") }
        let method = message["method"]?.string, id = message["id"]
        guard let id else {
            if method == "notifications/cancelled", let request = message["params"]?["requestId"] { cancel(request) }
            return nil
        }
        switch method {
        case "initialize":
            let wanted = message["params"]?["protocolVersion"]?.string ?? "", revision = Self.revisions.first { $0 == wanted } ?? Self.revisions[0]
            return Self.success(id, .object([
                ("protocolVersion", .text(revision)), ("capabilities", .object([("tools", .object([]))])),
                ("serverInfo", .object([("name", .text("memory-lens")), ("title", .text("Memory Lens")), ("version", .text(version))])),
                ("instructions", .text(Self.instructions)),
            ]))
        case "ping": return Self.success(id, .object([]))
        case "tools/list": return Self.success(id, .object([("tools", .list(tools.map(\.listing)))]))
        case "tools/call":
            guard let name = message["params"]?["name"]?.string, let tool = tools.first(where: { $0.name == name }) else { return Self.failure(id, -32602, "No such tool") }
            do {
                return try start(tool, try tool.command(message["params"]?["arguments"] ?? .object([])), for: id)
            } catch { return Self.result(id, "\(error)", isError: true) }
        case nil: return nil  // An answer. Nothing was asked from here.
        default: return Self.failure(id, -32601, "Unknown method")
        }
    }

    private mutating func start(_ tool: MCPTool, _ arguments: [String], for id: JSONText) throws -> JSONText? {
        let deadline = Clock.monotonic() + patience
        if tool.isSlow, let index = calls.firstIndex(where: { $0.arguments == arguments }) {
            if calls[index].requests.isEmpty { calls[index].deadline = deadline }
            calls[index].requests.append(id)
            return nil
        }
        guard calls.count < 16 else { throw WorkError("Too many questions at once") }
        guard let child = Programs.start(program, arguments) else { throw WorkError("Cannot start \(program)") }
        calls.append(Call(requests: [id], arguments: arguments, isSlow: tool.isSlow, child: child, deadline: tool.isSlow ? deadline : .max))
        return nil
    }

    private mutating func cancel(_ request: JSONText) {
        for index in calls.indices where calls[index].requests.contains(where: { $0.encoded == request.encoded }) {
            calls[index].requests.removeAll { $0.encoded == request.encoded }
            // A lease nobody waits for any more must not be taken. A count goes on for the next time.
            if calls[index].requests.isEmpty, !calls[index].isSlow { kill(calls[index].child.pid, SIGTERM) }
        }
    }

    // MARK: Answers

    private mutating func collect(_ bytes: [UInt8], from descriptor: Int32) -> [JSONText] {
        guard let index = calls.firstIndex(where: { $0.child.ends.contains(descriptor) }), let end = calls[index].child.ends.firstIndex(of: descriptor) else { return [] }
        guard bytes.isEmpty else {
            calls[index].output[end] += bytes
            return []
        }
        close(descriptor)
        calls[index].child.ends[end] = -1
        guard calls[index].child.ends.allSatisfy({ $0 < 0 }) else { return [] }
        let call = calls.remove(at: index), status = Programs.finish(call.child.pid)
        let output = String(decoding: call.output[0], as: UTF8.self), problem = String(decoding: call.output[1], as: UTF8.self)
        // Busy or unknown is an answer like any other.
        let isError = status != WorkExit.success && output.isEmpty
        let text = [output, status == WorkExit.success ? "" : problem].filter { !$0.isEmpty }.joined(separator: "\n")
        return call.requests.map { Self.result($0, text.isEmpty ? "It ended without an answer" : text, isError: isError) }
    }

    /// Tells those who waited long enough to come back. The work goes on.
    private mutating func excuse(at now: UInt64) -> [JSONText] {
        var answers: [JSONText] = []
        for index in calls.indices where calls[index].deadline <= now && !calls[index].requests.isEmpty {
            answers += calls[index].requests.map { Self.result($0, "Still counting. Ask exactly the same again in a minute: the count goes on.", isError: false) }
            calls[index].requests = []
        }
        return answers
    }

    private static func result(_ id: JSONText, _ text: String, isError: Bool) -> JSONText {
        success(id, .object([("content", .list([.object([("type", .text("text")), ("text", .text(text))])])), ("isError", .flag(isError))]))
    }

    private static func success(_ id: JSONText, _ result: JSONText) -> JSONText { .object([("jsonrpc", .text("2.0")), ("id", id), ("result", result)]) }
    private static func failure(_ id: JSONText, _ code: Int, _ message: String) -> JSONText {
        .object([("jsonrpc", .text("2.0")), ("id", id), ("error", .object([("code", .raw(String(code))), ("message", .text(message))]))])
    }

    private static func write(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { send($0.baseAddress! + offset, $0.count - offset, to: descriptor) }
            if count < 0, errno != EINTR { return false }
            offset += max(0, count)
        }
        return true
    }
}

/// The name `write` is taken inside of the server.
private func send(_ bytes: UnsafeRawPointer, _ count: Int, to descriptor: Int32) -> Int { write(descriptor, bytes, count) }
