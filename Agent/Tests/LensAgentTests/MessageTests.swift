import Testing
@testable import LensWire

private let key = (0..<32).map { UInt8($0) }
let gibibyte: UInt64 = 1 << 30

/// The testing macros cannot wrap a mutating call, so these take its result.
private func present<T>(_ value: T?) throws -> T { try #require(value) }
private func isPresent<T>(_ value: T?) -> Bool { value != nil }

#if os(macOS)
@Test func snapshotReviewCarriesOnlyACorrelationID() throws {
    let bytes = ClientMessage.showSnapshotReview(request: 42).encoded()
    #expect(bytes == [11, 42])
    guard case .showSnapshotReview(42) = try ClientMessage(bytes) else { Issue.record("Invalid request"); return }
    #expect(throws: WireError.malformed) { try ClientMessage(bytes + [1]) }
}
#endif

@Test func clientMessagesSurviveARoundTrip() throws {
    let host = HostRecord(key: key, name: "mini", port: 7717, addresses: ["192.168.1.5", "mini.tail.ts.net"])
    let messages: [ClientMessage] = [
        .hello(revision: 1, name: "Мой iPhone", token: nil, known: [1, 2]),
        .hello(revision: 1, name: "a", token: Array(key[..<16]), known: []),
        .subscribe(Subscription([.system: 5000, .processes: 3000], isCoarse: true)), .subscribe(Subscription()),
        .inspect(request: 9, pid: 4123), .invite(request: 300),
        .authorize(request: 1, DeviceRecord(key: key, name: "iPad", pairedAt: 1_800_000_000)),
        .revoke(request: 2, key: key), .putHost(request: 3, host), .removeHost(request: 4, key: key), .unknown(200),
    ]
    for message in messages { #expect(try ClientMessage(message.encoded()) == message) }
}

private func sample(_ time: UInt64, anonymous: UInt64 = 90, cpu: UInt64? = 473, gpuNames: [String] = ["RTX 4090", "RTX 4090"]) -> SystemSample {
    SystemSample(
        uptimeMilliseconds: time, total: 256 * gibibyte, anonymous: anonymous * gibibyte, compressed: 3 * gibibyte,
        wired: 8 * gibibyte, files: 100 * gibibyte, free: 55 * gibibyte, pressure: 2, swapUsed: 0, swapTotal: 8 * gibibyte,
        swapIns: 1 << 40, swapOuts: 1 << 40, cpu: cpu, load: 1234, diskTotal: 8192 * gibibyte, diskFree: 100 * gibibyte,
        gpus: gpuNames.map { GPUSample(name: $0, utilization: 97, memoryUsed: 20 * gibibyte, memoryTotal: 24 * gibibyte,
                                       temperature: 71, watts: 412) })
}

@Test func systemSamplesTravelAsDifferences() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    let steps = [sample(9_000_000_000), sample(9_000_003_000), sample(9_000_006_000, anonymous: 70, cpu: nil),
                 sample(9_000_009_000, gpuNames: []), sample(9_000_012_000)]
    var sizes: [Int] = []
    for step in steps {
        let frame = try present(encoder.encode(step, isCoarse: false, always: true))
        sizes.append(frame.bytes.count)
        #expect(try decoder.apply(frame) == step)
    }
    #expect(sizes[0] < 120)
    #expect(sizes[1] < 8)
}

@Test func anOverviewHearsOnlyVisibleChanges() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    _ = try decoder.apply(present(encoder.encode(sample(1000), isCoarse: true, always: false)))
    var next = sample(2000)
    next.anonymous += 64 << 20
    next.cpu = 476
    next.swapIns += 500
    #expect(isPresent(encoder.encode(next, isCoarse: true, always: false)) == false)
    #expect(isPresent(encoder.encode(next, isCoarse: true, always: true)) == true)
    next.anonymous += 2 * gibibyte
    next.free -= 2 * gibibyte
    let seen = try decoder.apply(SystemFrame(bytes: [0, 0, 0]))
    #expect(seen.cpu == 473)
    #expect(isPresent(encoder.encode(next, isCoarse: true, always: false)) == true)
}

@Test func additionalRAMCountersNeverMovePhysicalOrGPUFields() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    var current = sample(1000)
    let legacy = try present(encoder.encode(current, isCoarse: false, always: false))
    #expect(try decoder.apply(legacy) == current)

    current.purgeable = 3 * gibibyte
    current.reusable = 20 * gibibyte
    // Nothing shown in a quiet overview has changed.
    #expect(encoder.encode(current, isCoarse: true, always: false) == nil)
    let detail = try present(encoder.encode(current, isCoarse: false, always: false))
    #expect(detail.bytes.first == 4)
    #expect(try decoder.apply(detail) == current)
    #expect(current.memoryUsed == 101 * gibibyte)
    #expect(encoder.encode(current, isCoarse: false, always: false) == nil)

    current.diskReclaimable = 43 * gibibyte
    current.purgeable = 0
    current.gpus[1].utilization = 38
    let combined = try present(encoder.encode(current, isCoarse: true, always: true))
    #expect(combined.bytes.first == 6)
    #expect(try decoder.apply(combined) == current)
    current.reusable = nil
    let missing = try present(encoder.encode(current, isCoarse: false, always: false))
    #expect(try decoder.apply(missing) == current)
    encoder.reset()
    let full = try present(encoder.encode(current, isCoarse: false, always: false))
    #expect(full.bytes.first == 7)
    #expect(try decoder.apply(full) == current)
    #expect(try decoder.apply(legacy) == sample(1000))
    var broken = SystemFrameDecoder()
    #expect(throws: WireError.self) { try broken.apply(SystemFrame(bytes: Array(full.bytes.dropLast()))) }
}

@Test func largeDisksReportSmallChangesAndDoNotDriftAcrossHeartbeats() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    var current = sample(1000)
    current.diskTotal = 4_000_000_000_000
    current.diskFree = 48 * gibibyte
    _ = try decoder.apply(present(encoder.encode(current, isCoarse: true, always: false)))
    current.uptimeMilliseconds += 5000
    current.diskFree! -= 192 << 20
    let change = try present(encoder.encode(current, isCoarse: true, always: false))
    #expect(try decoder.apply(change).diskFree == current.diskFree)
    current.uptimeMilliseconds += 5000
    current.diskFree! += 4096
    #expect(!isPresent(encoder.encode(current, isCoarse: true, always: false)))
    let beat = try present(encoder.encode(current, isCoarse: true, always: true))
    #expect(try decoder.apply(beat).diskFree == current.diskFree)
    current.uptimeMilliseconds += 5000
    current.cpu = 900
    current.gpus[0].utilization = 41
    current.diskFree! -= 8192
    let withCPU = try present(encoder.encode(current, isCoarse: true, always: false))
    let updated = try decoder.apply(withCPU)
    #expect(updated.diskFree == current.diskFree)
    #expect(updated.cpu == 900 && updated.gpus[0].utilization == 41)
    encoder.reset()
    current.diskFree! -= 4096
    let afterRefresh = try present(encoder.encode(current, isCoarse: true, always: false))
    #expect(try decoder.apply(afterRefresh).diskFree == current.diskFree)
}

@Test func reclaimableSpaceChangesWithoutFreeBlocksAndSurvivesGPUUpdates() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    var current = sample(1000)
    current.diskTotal = 4 << 40
    current.diskFree = 41 * gibibyte
    let legacy = try present(encoder.encode(current, isCoarse: true, always: false))
    #expect(try decoder.apply(legacy).diskReclaimable == nil)
    for extra in [UInt64(0), 1406 * gibibyte, 400 * gibibyte] {
        current.diskReclaimable = extra
        let update = try present(encoder.encode(current, isCoarse: true, always: false))
        #expect(update.bytes.count < 12)
        let received = try decoder.apply(update)
        #expect(received.diskFree == current.diskFree && received.diskReclaimable == extra)
        #expect(!isPresent(encoder.encode(current, isCoarse: true, always: false)))
    }
    current.gpus[0].utilization = 75
    let next = try present(encoder.encode(current, isCoarse: true, always: true))
    #expect(next.bytes.first == 0)
    let received = try decoder.apply(next)
    #expect(received.diskReclaimable == current.diskReclaimable && received.gpus[0].utilization == 75)
    encoder.reset()
    let full = try present(encoder.encode(current, isCoarse: true, always: false))
    #expect(full.bytes.first == 3)
    #expect(try decoder.apply(full).diskReclaimable == current.diskReclaimable)
    current.diskReclaimable = nil
    let missing = try present(encoder.encode(current, isCoarse: true, always: false))
    #expect(try decoder.apply(missing).diskReclaimable == nil)
    _ = try decoder.apply(full)
    #expect(try decoder.apply(legacy).diskReclaimable == nil)
    var broken = SystemFrameDecoder()
    #expect(throws: WireError.self) { try broken.apply(SystemFrame(bytes: Array(full.bytes.dropLast()))) }
}

@Test func driftNeverExceedsTheInstalledMemory() throws {
    var encoder = SystemFrameEncoder(), decoder = SystemFrameDecoder()
    var parts: [UInt64] = [40, 10, 20, 20, 10].map { $0 << 20 }
    for time in 1...3000 {
        // Move a little from one category to another, just below the step.
        let from = Int.random(in: 0..<5), to = Int.random(in: 0..<5), size = min(parts[from], UInt64.random(in: 0...70_000))
        parts[from] -= size
        parts[to] += size
        let sample = SystemSample(uptimeMilliseconds: UInt64(time), total: 100 << 20, anonymous: parts[0], compressed: parts[1],
                                  wired: parts[2], files: parts[3], free: parts[4])
        guard let frame = encoder.encode(sample, isCoarse: true, always: false) else { continue }
        let seen = try decoder.apply(frame)
        #expect(seen.anonymous + seen.compressed + seen.wired + seen.files + seen.free <= seen.total)
        #expect(max(seen.anonymous, parts[0]) - min(seen.anonymous, parts[0]) <= 104 << 10)
    }
}

@Test func compressionIsBoundedAndReversible() throws {
    let text = (0..<900).flatMap { Array("/System/Library/PrivateFrameworks/Example\($0).framework/Versions/A/helper".utf8) }
    let packed = Compression.pack(text)
    #expect(packed.count * 6 < text.count)
    #expect(try Compression.unpack(packed, limit: text.count) == text)
    #expect(throws: WireError.tooLarge) { try Compression.unpack(packed, limit: text.count - 1) }
    #expect(try Compression.unpack(Compression.pack([1, 2, 3]), limit: 3) == [1, 2, 3])
    #expect(throws: (any Error).self) { try Compression.unpack(Array(packed.dropLast(5)), limit: 1 << 20) }
    let messages: [[UInt8]] = [[1], [], text, [2, 3]]
    #expect(try Envelope.open(Envelope.seal(messages), limit: 1 << 20) == messages)
}

@Test func damagedMessagesThrowInsteadOfCrashing() {
    var generator = SystemRandomNumberGenerator()
    let host = HostRecord(key: key, name: "mini", port: 1, addresses: ["10.0.0.1"])
    let valid = AgentMessage.roster(Roster(hosts: [host], devices: [DeviceRecord(key: key, name: "x", pairedAt: 1)])).encoded()
    for length in 0..<valid.count { #expect(throws: (any Error).self) { try AgentMessage(Array(valid[..<length])) } }
    for _ in 0..<20_000 {
        var bytes = (0..<Int.random(in: 0...80)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        if !bytes.isEmpty { bytes[0] = UInt8.random(in: 0...9) }
        _ = try? Envelope.open(bytes, limit: 1 << 16)
        _ = try? Introduction.link(from: bytes)
        _ = try? AgentMessage(bytes)
        _ = try? ClientMessage(bytes)
        var decoder = ProcessFrameDecoder()
        try? decoder.apply(ProcessFrame(bytes: bytes))
        var system = SystemFrameDecoder()
        for _ in 0..<2 { _ = try? system.apply(SystemFrame(bytes: bytes)) }
    }
}

/// Valid frames with one byte changed reach much deeper than noise.
@Test func damagedFramesNeverCrash() throws {
    var generator = SystemRandomNumberGenerator()
    let list = (1...60).map { WireProcess(pid: $0 * 3, parent: 1, identity: "/bin/p\($0 % 9)", footprint: UInt64($0) << 20, compressed: 0, cpu: 50) }
    var changed = list
    for index in stride(from: 0, to: 60, by: 4) { changed[index].footprint = 9 << 24 }
    changed.removeSubrange(10..<14)
    var encoder = ProcessFrameEncoder()
    let first = try present(encoder.encode(list)), second = try present(encoder.encode(changed))
    for _ in 0..<20_000 {
        var frames = [first.bytes, second.bytes]
        let which = Int.random(in: 0...1, using: &generator)
        frames[which][Int.random(in: 0..<frames[which].count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
        var decoder = ProcessFrameDecoder()
        for frame in frames { guard (try? decoder.apply(ProcessFrame(bytes: frame))) != nil else { break } }
        _ = decoder.processes
    }
}

@Test func processStreamStaysCloseToTheTruth() throws {
    var encoder = ProcessFrameEncoder(), decoder = ProcessFrameDecoder()
    var processes: [Int32: WireProcess] = [:]
    func close(_ a: UInt64?, _ b: UInt64?, _ limit: UInt64) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return max(a, b) - min(a, b) <= limit
    }
    for step in 0..<400 {
        for _ in 0..<Int.random(in: 0...12) {
            let pid = Int32.random(in: 0...400)
            if var old = processes[pid], Bool.random() {
                old.footprint = old.footprint.map { $0 + UInt64.random(in: 0...200_000) }
                processes[pid] = old
                continue
            }
            processes[pid] = Bool.random() ? nil : WireProcess(
                pid: pid, parent: Int32.random(in: 0...400), identity: ["/usr/bin/a", "/usr/bin/ab", "kworker", "/opt/é/\(pid)"].randomElement()!,
                footprint: Bool.random() ? nil : UInt64.random(in: 0...(1 << 40)), compressed: Bool.random() ? 0 : nil,
                cpu: Bool.random() ? nil : UInt64.random(in: 0...64_000))
        }
        if let frame = encoder.encode(Array(processes.values).shuffled()) { try decoder.apply(frame) }
        let seen = decoder.processes
        #expect(seen.map(\.pid) == processes.keys.sorted())
        for process in seen {
            let truth = processes[process.pid]!
            #expect(process.identity == truth.identity && process.parent == truth.parent)
            #expect(close(process.footprint, truth.footprint, 66_000) && close(process.compressed, truth.compressed, 66_000))
            #expect(close(process.cpu, truth.cpu, max(3, (truth.cpu ?? 0) / 18)))
        }
        if step == 200 { encoder.reset() }
    }
}

@Test func unchangedProcessesCostNothing() throws {
    var encoder = ProcessFrameEncoder()
    var list = (1...1500).map {
        WireProcess(pid: $0, parent: 1, identity: "/System/Library/Frameworks/Example.framework/helper\($0 % 700)",
                    footprint: UInt64($0) << 20, compressed: 0, cpu: 0)
    }
    let first = try present(encoder.encode(list))
    #expect(Envelope.seal([AgentMessage.processes(first).encoded()]).count < 8_000)
    #expect(isPresent(encoder.encode(list)) == false)
    for index in 0..<50 { list[index * 30].footprint! += 1 << 20 }
    let update = try present(encoder.encode(list))
    #expect(update.bytes.count < 220)
}

@Test func pairingLinkSurvivesATerminalCopy() throws {
    let host = HostRecord(key: key, name: "Сервер в шкафу", port: 7717, addresses: ["192.168.1.5", "fd7a:115c:a1e0::1"])
    let link = PairingLink(host: host, token: Array(key[..<16]), expiresAt: 1_800_000_000)
    #expect(PairingLink(link.text) == link)
    #expect(link.text.hasPrefix("tyto://pair/"))
    let old = "memorylens://" + link.text.dropFirst("tyto://".count)
    #expect(PairingLink(old) == link)
    #expect(PairingLink.inOutput("first line\n\(old)\n") == link)
    #expect(PairingLink.inOutput("first line\n\(link.text)\n") == link)
    let middle = link.text.index(link.text.startIndex, offsetBy: 60)
    #expect(PairingLink("  " + link.text[..<middle] + "\n   " + link.text[middle...] + "\r\n") == link)
    #expect(PairingLink(String(link.text.dropLast(12))) == nil)
    #expect(PairingLink("https://example.com") == nil)
}

@Test func namesCannotRewriteATerminalOrAFile() {
    #expect("a\u{1B}[2Jb\nc\u{202E}d".singleLine() == "a[2Jbcd")
    #expect(HostRecord(key: key, name: "x", port: 1, addresses: ["ok.example", "bad host", "a,b", ""]).addresses == ["ok.example"])
}
