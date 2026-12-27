import Foundation
import LensSampling
import Testing
@testable import LensWork

private func json(_ text: String) -> JSONText? { JSONText(parsing: Array(text.utf8)) }

@Test func jsonIsReadAsOthersWriteIt() throws {
    let text = #"{"a":[1,-2.5e3,true,null],"b":{"c":"é\n\"\\\u0041\ud83d\ude00"},"big":12345678901234567890123}"#
    let value = try #require(json(text))
    #expect(value["b"]?["c"]?.string == "é\n\"\\A😀")
    #expect(value["a"]?.items?.count == 4 && value["a"]?.items?.first?.unsigned == 1)
    // What is not understood comes back exactly as it was.
    #expect(value["a"]?.items?[1].encoded == "-2.5e3" && value["big"]?.encoded == "12345678901234567890123")
    let again = try JSONSerialization.jsonObject(with: Data(value.encoded.utf8)) as? NSDictionary
    #expect(again == (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary))
    for broken in ["", "{", "[1,]", "{\"a\"}", "nul", "\"\\x\"", "1 2", "{\"a\":1,}", String(repeating: "[", count: 5000)] { #expect(json(broken) == nil, "\(broken.prefix(20))") }
}

@Test func toolsHaveValidSchemasAndSafeCommands() throws {
    let tools = MCPTool.all(isApp: true)
    #expect(Set(tools.map(\.name)).count == tools.count && tools.count == MCPTool.all(isApp: false).count + 3)
    for tool in tools { #expect(json(tool.listing.encoded)?["inputSchema"]?["type"]?.string == "object", "\(tool.name)") }
    func command(_ name: String, _ input: String) throws -> [String] {
        try #require(tools.first { $0.name == name }).command(try #require(json(input)))
    }
    #expect(try command("disk_usage", #"{"path":"/tmp","show":"builds","limit":5000}"#) == ["disk", "/tmp", "--json", "-n", "200", "-d", "1", "--builds"])
    #expect(try command("take_lease", #"{"resources":["build"],"task":"--force","minutes":5}"#)
        == ["lease", "take", "build", "--task", "--force", "--for", "5m", "--wait", "0s", "--json"])
    #expect(try command("mark_work", #"{"task":"-x","pids":[12,13],"folders":["/a b"]}"#) == ["lease", "mark", "--task", "-x", "--json", "12", "13", "--folder", "/a b"])
    #expect(try command("unmark_work", "{}") == ["lease", "unmark", "--all", "--json"])
    #expect(try command("release_lease", "{}") == ["lease", "release", "--all", "--json"])
    // Nothing an agent writes becomes an option of the command.
    for (name, input) in [("release_lease", #"{"resources":["--force","build"]}"#), ("who_uses", #"{"resource":"--help"}"#), ("disk_usage", #"{"path":"--full"}"#),
                          ("disk_usage", #"{"path":"etc"}"#), ("release_lease", #"{"resources":[]}"#), ("take_lease", #"{"resources":["build"]}"#), ("list_programs", #"{"search":"-m"}"#)] {
        #expect(throws: UsageProblem.self, "\(name) \(input)") { try command(name, input) }
    }
}

/// Talks to a server that runs `sh -c` for its tools.
@Suite struct MCPConversation {
    private func tool(_ name: String, _ script: String, isSlow: Bool = false) -> MCPTool {
        MCPTool(name: name, title: name, description: "", properties: "", isSlow: isSlow) { _ in ["-c", script] }
    }

    private func talk(_ tools: [MCPTool], patience: UInt64 = 50_000, _ body: (_ ask: (String) -> Void, _ next: () -> JSONText?) throws -> Void) throws {
        var there: [Int32] = [0, 0], back: [Int32] = [0, 0]
        try #require(pipe(&there) == 0 && pipe(&back) == 0)
        // Commands of other tests, running at the same time, must not keep these open.
        for end in there + back { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let (source, sink) = (there[0], back[1]), finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var server = MCPServer(tools: tools, program: "/bin/sh")
            server.patience = patience
            #expect(server.serve(from: source, to: sink) == 0)
            close(sink)
            finished.signal()
        }
        var rest: [UInt8] = []
        try body({ line in _ = Array((line + "\n").utf8).withUnsafeBytes { Foundation.write(there[1], $0.baseAddress!, $0.count) } }) {
            while !rest.contains(10) {
                var ready = [pollfd(fd: back[0], events: Int16(POLLIN), revents: 0)]
                guard poll(&ready, 1, 10_000) == 1, let bytes = LeaseFiles.some(of: back[0]), !bytes.isEmpty else { return nil }
                rest += bytes
            }
            let end = rest.firstIndex(of: 10)!
            defer { rest.removeSubrange(...end) }
            return JSONText(parsing: Array(rest[..<end]))
        }
        close(there[1])
        #expect(finished.wait(timeout: .now() + 10) == .success)
        close(there[0])
        close(back[0])
    }

    private func call(_ id: Int, _ name: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(name)","arguments":{}}}"# }
    private func text(_ answer: JSONText?) -> String? { answer?["result"]?["content"]?.items?.first?["text"]?.string }

    @Test func greetsListsAndAnswers() throws {
        try talk([tool("hello", "echo '{\"a\":1}'"), tool("bad", "echo no >&2; exit 2"), tool("busy", "echo '{}'; echo taken >&2; exit 75")]) { ask, next in
            ask(#"{"jsonrpc":"2.0","id":"x","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}"#)
            let hello = next()
            #expect(hello?["id"]?.string == "x" && hello?["result"]?["protocolVersion"]?.string == "2025-06-18")
            ask(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
            #expect(next()?["result"]?["tools"]?.items?.count == 3)
            ask(call(3, "hello"))
            let answer = next()
            #expect(text(answer) == "{\"a\":1}\n" && answer?["id"]?.unsigned == 3 && answer?["result"]?["isError"]?.isTrue == false)
            ask(call(4, "bad"))
            #expect(next()?["result"]?["isError"]?.isTrue == true)
            ask(call(5, "busy"))
            let busy = next()
            #expect(text(busy)?.contains("taken") == true && busy?["result"]?["isError"]?.isTrue == false)
            ask("nonsense")
            #expect(next()?["error"]?["code"]?.encoded == "-32700")
            ask(call(6, "missing"))
            #expect(next()?["error"]?["code"]?.encoded == "-32602")
            ask(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
            #expect(next()?["error"]?["code"]?.encoded == "-32601")
        }
    }

    /// A long count does not hold up other questions, and the same question joins it.
    @Test func aSlowToolIsJoinedAndDoesNotBlock() throws {
        let file = NSTemporaryDirectory() + "mcp-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: file) }
        try talk([tool("slow", "echo x >> '\(file)'; sleep 1.2; echo done", isSlow: true), tool("quick", "echo now")], patience: 400) { ask, next in
            ask(call(1, "slow"))
            ask(call(2, "quick"))
            #expect(next()?["id"]?.unsigned == 2)
            let excuse = next()
            #expect(excuse?["id"]?.unsigned == 1 && text(excuse)?.contains("Still counting") == true)
            // Told to wait again and again, until the one count is over.
            var last: JSONText?, id = 2
            repeat {
                id += 1
                ask(call(id, "slow"))
                last = next()
                #expect(last?["id"]?.unsigned == UInt64(id))
            } while id < 30 && text(last)?.contains("Still counting") == true
            #expect(text(last) == "done\n")
            // It may have ended just when nobody waited. Then the next question counted once more.
            let runs = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").count
            #expect(id > 3 && runs <= 2)
        }
    }

    @Test func aCancelledQuestionEndsItsCommand() throws {
        let start = Date()
        try talk([tool("wait", "exec sleep 30"), tool("quick", "echo now")]) { ask, next in
            ask(call(1, "wait"))
            ask(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
            ask(call(2, "quick"))
            #expect(next()?["id"]?.unsigned == 2)
        }
        #expect(Date().timeIntervalSince(start) < 10)
    }
}

@Suite struct MCPInstalling {
    /// A home with agents whose commands keep a settings file as the real ones do.
    private func home(_ agents: [String]) throws -> String {
        let home = NSTemporaryDirectory() + "mcp-home-\(UUID().uuidString)", files = FileManager.default
        try files.createDirectory(atPath: home + "/bin", withIntermediateDirectories: true)
        func write(_ text: String, _ path: String) throws {
            try files.createDirectory(atPath: (home + "/" + path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: home + "/" + path, atomically: true, encoding: .utf8)
        }
        func program(_ name: String, _ script: String) throws {
            try write("#!/bin/sh\necho \"$@\" >> \"$HOME/log\"\n" + script, "bin/" + name)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/bin/" + name)
        }
        if agents.contains("claude") {
            try write(#"{"projects":{"/x":{}},"mcpServers":{"other":{"command":"x"}}}"#, ".claude.json")
            try program("claude", "if [ \"$2\" = add ]; then printf '{\"mcpServers\":{\"memory-lens\":{\"type\":\"stdio\",\"command\":\"%s\",\"args\":[\"%s\"]}}}' \"$7\" \"$8\" > \"$HOME/.claude.json\"; else echo '{}' > \"$HOME/.claude.json\"; fi\n")
        }
        if agents.contains("codex") {
            try write("model = \"x\"\n", ".codex/config.toml")
            try program("codex", "if [ \"$2\" = add ]; then printf '[mcp_servers.memory-lens]\\ncommand = \"%s\"\\nargs = [\"%s\"]\\n' \"$5\" \"$6\" > \"$HOME/.codex/config.toml\"; else : > \"$HOME/.codex/config.toml\"; fi\n")
        }
        if agents.contains("cursor") { try write("{}", ".cursor/mcp.json") }
        return home
    }

    @Test func agentsAreAskedWithTheirOwnCommands() throws {
        let home = try home(["claude", "codex", "cursor"])
        defer { try? FileManager.default.removeItem(atPath: home) }
        let old = MCPInstaller(program: "/old/memory-lens", home: home, places: [home + "/bin"])
        #expect(old.targets().map(\.state) == [.missing, .missing, .missing])
        #expect(try old.install().map(\.state) == [.current, .current, .missing])
        let new = MCPInstaller(program: "/Applications/Memory Lens.app/memory-lens", home: home, places: [home + "/bin"])
        #expect(new.targets().map(\.state) == [.outdated, .outdated, .missing])
        #expect(try new.install().map(\.state) == [.current, .current, .missing])
        #expect(try new.install().map(\.state) == [.current, .current, .missing])
        #expect(try new.remove().map(\.state) == [.missing, .missing, .missing])
        let log = try String(contentsOfFile: home + "/log", encoding: .utf8).split(separator: "\n")
        #expect(log.count == 8 && log[0] == "mcp add --scope user memory-lens -- /old/memory-lens mcp" && log.last == "mcp remove memory-lens")
        // The link carries the same entry.
        let link = try #require(URLComponents(string: new.link)), config = try #require(link.queryItems?.first { $0.name == "config" }?.value)
        let entry = try JSONSerialization.jsonObject(with: try #require(Data(base64Encoded: config))) as? [String: Any]
        #expect(entry?["command"] as? String == new.program && entry?["args"] as? [String] == ["mcp"])
    }

    @Test func anotherServerOfThisNameIsLeftAlone() throws {
        let home = try home(["claude", "codex"])
        defer { try? FileManager.default.removeItem(atPath: home) }
        try #"{"mcpServers":{"memory-lens":{"command":"npx","args":["x"]}}}"#.write(toFile: home + "/.claude.json", atomically: true, encoding: .utf8)
        try "[mcp_servers.\"memory-lens\"] # mine\nurl = \"https://x\"\n[other]\ncommand = \"y\"\n".write(toFile: home + "/.codex/config.toml", atomically: true, encoding: .utf8)
        let installer = MCPInstaller(program: "/x/memory-lens", home: home, places: [home + "/bin"])
        #expect(try installer.install().map(\.state) == [.foreign, .foreign])
        #expect(try installer.remove().map(\.state) == [.foreign, .foreign])
        #expect(!FileManager.default.fileExists(atPath: home + "/log"))
    }

    @Test func aMissingCommandIsSaidWithWhatToRun() throws {
        let home = try home(["claude", "codex"])
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.removeItem(atPath: home + "/bin/claude")
        let installer = MCPInstaller(program: "/x/memory-lens", home: home, places: [home + "/bin"])
        let error = #expect(throws: WorkError.self) { try installer.install() }
        #expect(error?.description.hasSuffix("claude mcp add --scope user memory-lens -- /x/memory-lens mcp") == true)
        // The others got it all the same.
        #expect(installer.targets().map(\.state) == [.missing, .current])
    }
}
