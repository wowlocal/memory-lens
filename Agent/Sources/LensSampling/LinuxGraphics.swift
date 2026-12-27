#if os(Linux)
import LensWire

extension HostSampler {
    struct Card {
        let name: String
        let path: String
        let busyFile: String?
    }

    /// Cards whose driver publishes load or memory in `/sys`: AMD and some embedded GPUs.
    /// NVIDIA needs its own tool, whose readings arrive in `helpers`.
    static func findCards(_ files: FileReader) -> [Card] {
        directory("/sys/class/drm").filter { name in
            name.hasPrefix("card") && name.dropFirst(4).allSatisfy(\.isNumber)
        }.sorted().compactMap { card in
            let path = "/sys/class/drm/\(card)/device"
            let busy = ["gpu_busy_percent", "load"].map { "\(path)/\($0)" }.first { files.number($0) != nil }
            guard busy != nil || files.number("\(path)/mem_info_vram_total") != nil else { return nil }
            let vendor = files.text("\(path)/vendor")
            let name = files.text("\(path)/product_name") ?? (vendor == "0x1002" ? "AMD GPU" : "GPU")
            return Card(name: name, path: path, busyFile: busy)
        }
    }

    func graphics() -> [GPUSample] {
        cards.map { card in
            let load = card.busyFile.flatMap { files.number($0) }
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
