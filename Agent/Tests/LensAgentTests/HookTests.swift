import Foundation
import Testing
@testable import LensWire
@testable import LensWork

private let messy = """
{
  "model": "opus",
  "size": 1.50,
  "hooks": {
    "Stop": [ {"hooks": [{"type": "command", "command": "a \\"b\\""}]} ],
    "UserPromptSubmit": [
      {
        "hooks": [ { "type": "command", "command": "other" } ]
      }
    ]
  },
  "last": -2e3
}

"""

@Test func settingsKeepEveryOtherByte() throws {
    for text in [messy, "{}\n", "{\"hooks\": {}}", "{\"a\": [1, 2]}", "{ \"hooks\": { \"Stop\": [] } }"] {
        var editor = try #require(JSONEditor(Array(text.utf8)))
        let isAdded = editor.append("{\"x\": 1}", to: ["hooks", "UserPromptSubmit"])
        #expect(isAdded)
        let changed = try #require(try JSONSerialization.jsonObject(with: Data(editor.bytes)) as? [String: Any])
        let list = try #require((changed["hooks"] as? [String: Any])?["UserPromptSubmit"] as? [[String: Any]])
        #expect(list.last?["x"] as? Int == 1 && list.count == (text == messy ? 2 : 1))
        editor.remove(from: ["hooks", "UserPromptSubmit"]) { $0["x"] != nil }
        if text == messy || text.contains("Stop") { #expect(String(decoding: editor.bytes, as: UTF8.self) == text) }
        #expect(!String(decoding: editor.bytes, as: UTF8.self).contains("UserPromptSubmit") || text == messy)
    }
    for bad in ["[1]", "{\"a\": 1,}", "// x\n{}", "{"] { #expect(JSONEditor(Array(bad.utf8)) == nil) }
    var list = try #require(JSONEditor(Array("{\"hooks\": [1]}".utf8)))
    let isForced = list.append("1", to: ["hooks", "UserPromptSubmit"])
    #expect(!isForced)
}

@Test func theHookComesAndGoes() throws {
    let files = FileManager.default, home = NSTemporaryDirectory() + "lens-hook-\(UUID().uuidString)"
    defer { try? files.removeItem(atPath: home) }
    for folder in ["/.claude", "/.codex", "/dotfiles"] { try files.createDirectory(atPath: home + folder, withIntermediateDirectories: true) }
    // Settings kept elsewhere stay a link.
    try Data(messy.utf8).write(to: URL(fileURLWithPath: home + "/dotfiles/claude.json"))
    try files.createSymbolicLink(atPath: home + "/.claude/settings.json", withDestinationPath: home + "/dotfiles/claude.json")
    let installer = HookInstaller(program: "/Apps/Memory Lens.app/memory-lens", home: home)
    #expect(installer.targets().map(\.state) == [.missing, .missing])
    // Codex wants to be asked about a new hook.
    #expect(try installer.install().map(\.state) == [.current, .waiting])
    try Data("[hooks.state.\"\(home)/.codex/hooks.json:user_prompt_submit:0:0\"]".utf8).write(to: URL(fileURLWithPath: home + "/.codex/config.toml"))
    #expect(try installer.install().map(\.state) == [.current, .current])
    #expect(try files.destinationOfSymbolicLink(atPath: home + "/.claude/settings.json") == home + "/dotfiles/claude.json")
    // Another place of the program replaces the entry.
    let moved = HookInstaller(program: "/else/memory-lens", home: home)
    #expect(moved.targets().map(\.state) == [.outdated, .outdated])
    #expect(try moved.install().map(\.state) == [.current, .current])
    #expect(try String(contentsOfFile: home + "/.claude/settings.json", encoding: .utf8).components(separatedBy: "hook prompt").count == 2)
    #expect(try moved.remove().map(\.state) == [.missing, .missing])
    #expect(try String(contentsOfFile: home + "/.claude/settings.json", encoding: .utf8) == messy)

    try Data("{ // mine\n}".utf8).write(to: URL(fileURLWithPath: home + "/dotfiles/claude.json"))
    #expect(throws: WorkError.self) { try installer.install() }
    #expect(try String(contentsOfFile: home + "/.claude/settings.json", encoding: .utf8) == "{ // mine\n}")
}

@Test func aRequestNamesTheTask() {
    #expect(HookCommand.task("\n## Почини экран входа\nПодробности") == "Почини экран входа")
    #expect(HookCommand.task("use sk-\(String(repeating: "a", count: 60)) for it") == "use … for it")
    let long = HookCommand.task(String(repeating: "слово ", count: 40))
    #expect(long?.count ?? 0 <= 65 && long?.hasSuffix("…") == true)
    for nothing in ["", "  ", "/clear", "<task-notification>x", "!ls -la", "42"] { #expect(HookCommand.task(nothing) == nil) }

    let key = ProcessKey(pid: 1, started: 1), agent = Claimant(owner: key, agent: key, agentKind: "codex")
    var table = LeaseTable()
    func suggest(_ text: String) -> [String] {
        table.suggest(text, for: agent, duration: 10, now: 1, id: 1)
        return table.claims.map(\.task)
    }
    let first = suggest("Почини экран входа"), more = suggest("давай дальше"), next = suggest("Теперь ускорь поиск по дискам")
    #expect(first == ["Почини экран входа"] && more == first && next == ["Теперь ускорь поиск по дискам"])
    table.announce("Поиск", for: agent, duration: 10, now: 1, id: 2)
    let last = suggest("И ещё одна очень длинная просьба")
    #expect(last == ["Поиск"])
}
