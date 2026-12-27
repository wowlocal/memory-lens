import LensSampling
import LensWire

extension AgentCommand {
    /// Prints what watching this machine costs. `memory-lens-agent benchmark`
    static func benchmark() {
        let sampler = HostSampler()
        measure("system sample", 20) { _ = sampler.system() }
        var list: [WireProcess] = []
        measure("first process list", 1) { list = sampler.processes(everything: true) }
        print("processes: \(list.count)")

        var encoder = ProcessFrameEncoder(), decoder = ProcessFrameDecoder()
        let first = AgentMessage.processes(encoder.encode(list) ?? ProcessFrame(bytes: [])).encoded()
        print("first list: \(first.count) bytes, \(Compression.pack(first).count) packed")
        var frames: [ProcessFrame] = [], sizes: [String] = []
        var sampling: UInt64 = 0, encoding: UInt64 = 0
        for _ in 1...6 {
            usleep(3_000_000)
            sampling += cost { list = sampler.processes(everything: false) }
            encoding += cost { frames.append(encoder.encode(list) ?? ProcessFrame(bytes: [0, 0, 0, 0, 0])) }
            let message = AgentMessage.processes(frames.last!).encoded()
            sizes.append("\(message.count)/\(Compression.pack(message).count)")
        }
        print("update every 3 s: \(sampling / 6000) µs to sample, \(encoding / 6000) µs to encode")
        print("update bytes, plain/packed: \(sizes.joined(separator: " "))")
        if case let .processes(frame)? = try? AgentMessage(first) { try? decoder.apply(frame) }
        var decoded = 0
        let decoding = cost { for frame in frames { if (try? decoder.apply(frame)) != nil { decoded += 1 } } }
        print("decode: \(decoding / 6000) µs, \(decoded) of 6 applied")
    }

    private static func measure(_ name: String, _ count: Int, _ body: () -> Void) {
        print("\(name): \(cost { for _ in 0..<count { body() } } / UInt64(count) / 1000) µs")
    }

    /// CPU time in nanoseconds.
    private static func cost(_ body: () -> Void) -> UInt64 {
        func now() -> UInt64 {
            var time = timespec()
            clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
            return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
        }
        let start = now()
        body()
        return now() - start
    }
}
