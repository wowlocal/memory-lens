#if os(Linux)
import LensWire

extension HostSampler {
    public func describe(name: String, version: String, port: UInt16) -> MachineInfo {
        var system = "Linux"
        if let release = files.read("/etc/os-release") {
            for line in release.split(separator: 10) where line.starts(with: "PRETTY_NAME=".utf8) {
                system = String(decoding: line.dropFirst(12).filter { $0 != 34 }, as: UTF8.self)
            }
        }
        var info = utsname()
        uname(&info)
        let architecture = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var processor = files.text("/proc/device-tree/model") ?? architecture
        if let text = files.read("/proc/cpuinfo") {
            for line in text.split(separator: 10) where line.starts(with: "model name".utf8) {
                guard let colon = line.firstIndex(of: 58) else { continue }
                processor = String(decoding: line[(colon + 1)...].drop { $0 == 32 }, as: UTF8.self)
                break
            }
        }
        return MachineInfo(
            agentVersion: version, name: name, system: .linux, systemVersion: system, architecture: architecture,
            processor: processor, cores: max(1, sysconf(Int32(_SC_NPROCESSORS_ONLN))),
            memory: files.read("/proc/meminfo").map { ProcText.memory($0).total } ?? 0,
            port: port, addresses: Machine.addresses()
        )
    }
}
#endif
