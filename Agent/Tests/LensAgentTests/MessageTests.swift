import Testing
@testable import LensWire

private let key = (0..<32).map { UInt8($0) }
let gibibyte: UInt64 = 1 << 30

@Test func clientMessagesSurviveARoundTrip() throws {
    let host = HostRecord(key: key, name: "mini", port: 7717, addresses: ["192.168.1.5", "mini.tail.ts.net"])
    let messages: [ClientMessage] = [
        .hello(revision: 1, name: "Мой iPhone", token: nil), .hello(revision: 1, name: "a", token: Array(key[..<16])),
        .subscribe(Subscription([.system: 5000, .processes: 3000])), .subscribe(Subscription()),
        .inspect(request: 9, pid: 4123), .invite(request: 300),
        .authorize(request: 1, DeviceRecord(key: key, name: "iPad", pairedAt: 1_800_000_000)),
        .revoke(request: 2, key: key), .putHost(request: 3, host), .removeHost(request: 4, key: key), .unknown(200),
    ]
    for message in messages { #expect(try ClientMessage(message.encoded()) == message) }
}

@Test func systemSampleFitsOnePacket() throws {
    let gpu = GPUSample(name: "NVIDIA GeForce RTX 4090", utilization: 97, memoryUsed: 20 * gibibyte, memoryTotal: 24 * gibibyte,
                        temperature: 71, watts: 412)
    let sample = SystemSample(
        uptimeMilliseconds: 9_000_000_000, total: 256 * gibibyte, anonymous: 90 * gibibyte, compressed: 3 * gibibyte,
        wired: 8 * gibibyte, files: 100 * gibibyte, free: 55 * gibibyte, pressure: 2, swapUsed: 0, swapTotal: 8 * gibibyte,
        swapIns: 1 << 40, swapOuts: 1 << 40, cpu: 473, cores: [UInt8](repeating: 50, count: 64), load: 1234,
        diskTotal: 8192 * gibibyte, diskFree: 100 * gibibyte, gpus: [gpu, gpu])
    let bytes = AgentMessage.system(sample).encoded()
    #expect(bytes.count < 300)
    guard case let .system(decoded) = try AgentMessage(bytes) else { Issue.record("wrong type"); return }
    #expect(decoded == sample)
    // A field added by a newer agent does not disturb an older client.
    guard case let .system(extended) = try AgentMessage(bytes + [1, 2, 3]) else { Issue.record("wrong type"); return }
    #expect(extended == sample)
}

@Test func damagedMessagesThrowInsteadOfCrashing() {
    var generator = SystemRandomNumberGenerator()
    let host = HostRecord(key: key, name: "mini", port: 1, addresses: ["10.0.0.1"])
    let valid = AgentMessage.roster(Roster(hosts: [host], devices: [DeviceRecord(key: key, name: "x", pairedAt: 1)])).encoded()
    for length in 0..<valid.count { #expect(throws: (any Error).self) { try AgentMessage(Array(valid[..<length])) } }
    for _ in 0..<20_000 {
        var bytes = (0..<Int.random(in: 0...80)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        if !bytes.isEmpty { bytes[0] = UInt8.random(in: 0...9) }
        _ = try? AgentMessage(bytes)
        _ = try? ClientMessage(bytes)
        var decoder = ProcessFrameDecoder()
        try? decoder.apply(ProcessFrame(bytes: bytes))
    }
}

@Test func processStreamRebuildsEveryStep() throws {
    var encoder = ProcessFrameEncoder(), decoder = ProcessFrameDecoder()
    var processes: [Int32: WireProcess] = [:]
    for step in 0..<300 {
        for _ in 0..<Int.random(in: 0...12) {
            let pid = Int32.random(in: 1...400)
            processes[pid] = Bool.random() ? nil : WireProcess(
                pid: pid, parent: Int32.random(in: 0...400), identity: ["/usr/bin/a", "/usr/bin/ab", "kworker", "/opt/é/\(pid)"].randomElement()!,
                footprint: Bool.random() ? nil : UInt64.random(in: 0...(1 << 40)), compressed: Bool.random() ? 0 : nil,
                cpu: Bool.random() ? nil : UInt64.random(in: 0...64_000))
        }
        try decoder.apply(encoder.encode(Array(processes.values).shuffled(), uptimeMilliseconds: UInt64(step)))
        #expect(decoder.processes == processes)
        #expect(decoder.uptimeMilliseconds == UInt64(step))
        if step == 150 { encoder.reset() }
    }
}

@Test func unchangedProcessesCostNothing() {
    var encoder = ProcessFrameEncoder()
    let list = (1...1500).map {
        WireProcess(pid: $0, parent: 1, identity: "/System/Library/Frameworks/Example.framework/helper\($0 % 700)",
                    footprint: UInt64($0) << 20, compressed: 0, cpu: 0)
    }
    let first = encoder.encode(list, uptimeMilliseconds: 1).bytes.count
    #expect(first < 32_000)
    #expect(encoder.encode(list, uptimeMilliseconds: 2).bytes.count < 10)
}

@Test func pairingLinkSurvivesATerminalCopy() throws {
    let host = HostRecord(key: key, name: "Сервер в шкафу", port: 7717, addresses: ["192.168.1.5", "fd7a:115c:a1e0::1"])
    let link = PairingLink(host: host, token: Array(key[..<16]), expiresAt: 1_800_000_000)
    #expect(PairingLink(link.text) == link)
    let middle = link.text.index(link.text.startIndex, offsetBy: 60)
    #expect(PairingLink("  " + link.text[..<middle] + "\n   " + link.text[middle...] + "\r\n") == link)
    #expect(PairingLink(String(link.text.dropLast(12))) == nil)
    #expect(PairingLink("https://example.com") == nil)
}

@Test func namesCannotRewriteATerminalOrAFile() {
    #expect("a\u{1B}[2Jb\nc\u{202E}d".singleLine() == "a[2Jbcd")
    #expect(HostRecord(key: key, name: "x", port: 1, addresses: ["ok.example", "bad host", "a,b", ""]).addresses == ["ok.example"])
}
