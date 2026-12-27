#if os(Linux)
import LensWire

extension HostSampler {
    struct Card {
        let name: String
        let path: String
        let busyFile: String?
        /// Intel: milliseconds the GPU has been asleep.
        var sleepFile: String?
    }

    /// Cards whose driver publishes load or memory in `/sys`: AMD and some embedded GPUs.
    /// NVIDIA needs its own tool, whose readings arrive in `helpers`.
    static func findCards(_ files: FileReader) -> [Card] {
        directory("/sys/class/drm").filter { name in
            name.hasPrefix("card") && name.dropFirst(4).allSatisfy(\.isNumber)
        }.sorted().compactMap { card in
            let path = "/sys/class/drm/\(card)/device"
            let busy = ["gpu_busy_percent", "load"].map { "\(path)/\($0)" }.first { files.number($0) != nil }
            let sleep = "/sys/class/drm/\(card)/gt/gt0/rc6_residency_ms"
            if busy == nil, files.number(sleep) != nil {
                return Card(name: "Intel GPU", path: path, busyFile: nil, sleepFile: sleep)
            }
            guard busy != nil || files.number("\(path)/mem_info_vram_total") != nil else { return nil }
            let vendor = files.text("\(path)/vendor")
            let name = files.text("\(path)/product_name") ?? (vendor == "0x1002" ? "AMD GPU" : "GPU")
            return Card(name: name, path: path, busyFile: busy)
        }
    }

    /// Percent of the time since the last sample the GPU was not asleep.
    private func awakeShare(_ file: String, forHistory: Bool) -> UInt64? {
        guard let asleep = files.number(file) else { return nil }
        let now = Clock.monotonic()
        let last = forHistory ? baselines.sleeps[file] : sleeps[file]
        if forHistory { baselines.sleeps[file] = (now, asleep) } else { sleeps[file] = (now, asleep) }
        let age = forHistory ? AverageBaselines.maximumAge : CPURates.maximumAge
        guard let last, now > last.time, now - last.time <= age, asleep >= last.asleep else { return nil }
        let elapsed = now - last.time
        return 100 - min(100, (asleep - last.asleep) * 100 / elapsed)
    }

    func graphics(forHistory: Bool) -> [GPUSample] {
        cards.map { card in
            let load = card.busyFile.flatMap { files.number($0) } ?? card.sleepFile.flatMap { awakeShare($0, forHistory: forHistory) }
            return GPUSample(
                name: card.name,
                // The Tegra driver reports tenths of a percent.
                utilization: card.busyFile?.hasSuffix("/load") == true ? load.map { $0 / 10 } : load,
                memoryUsed: files.number("\(card.path)/mem_info_vram_used"),
                memoryTotal: files.number("\(card.path)/mem_info_vram_total")
            )
        } + helpers.nvidia
    }
}
#endif
