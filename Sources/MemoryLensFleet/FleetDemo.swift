#if DEBUG
import Foundation
import LensWire
import MemoryLensCore

/// Debug builds only: made-up machines for screenshots, `MEMORY_LENS_DEMO=1`. Real ones would show
/// a person's programs, folders and addresses. Nothing is connected to and nothing is saved.
extension Fleet {
    package static var isDemo: Bool { ProcessInfo.processInfo.environment["MEMORY_LENS_DEMO"] != nil }

    static func demoMachines() -> [RemoteMachine] {
        [
            .demo(1, "Mac Studio", .macOS, "macOS 27.2", "Apple M4 Max", cores: 16, memory: 64, use: 0.71, cpu: 0.34, gpu: 0.46, disk: (2000, 612), swap: 1.2, programs: mac),
            .demo(2, "MacBook Air", .macOS, "macOS 27.2", "Apple M4", cores: 10, memory: 24, use: 0.83, cpu: 0.18, gpu: 0.09, disk: (500, 58), swap: 3.4, programs: Array(mac.dropFirst(2))),
            .demo(3, "build-server", .linux, "Debian 13", "AMD EPYC 9354P", cores: 32, memory: 128, use: 0.44, cpu: 0.67, gpu: nil, disk: (4000, 1730), swap: 0, programs: linux),
            .demo(4, "home-server", .linux, "Ubuntu 26.04", "Intel N100", cores: 4, memory: 16, use: 0.52, cpu: 0.07, gpu: nil, disk: (8000, 2210), swap: 0.3, programs: Array(linux.dropFirst(3))),
        ]
    }

    /// Path, GiB before compression, compressed part, load in cores, GPU share, processes.
    fileprivate typealias Program = (path: String, size: Double, packed: Double, cpu: Double, gpu: Double, count: Int)

    private static let mac: [Program] = [
        ("/Applications/Xcode.app/Contents/MacOS/Xcode", 9.4, 0.22, 2.1, 0.03, 9),
        ("/Applications/Final Cut Pro.app/Contents/MacOS/Final Cut Pro", 7.1, 0.12, 1.3, 0.31, 3),
        ("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", 6.2, 0.41, 0.62, 0.05, 28),
        ("/Applications/Docker.app/Contents/MacOS/com.docker.backend", 5.3, 0.18, 0.41, 0, 6),
        ("/System/Applications/Photos.app/Contents/MacOS/Photos", 2.4, 0.5, 0.12, 0.02, 4),
        ("/Applications/Safari.app/Contents/MacOS/Safari", 2.1, 0.35, 0.21, 0.03, 14),
        ("/System/Applications/Music.app/Contents/MacOS/Music", 0.9, 0.44, 0.04, 0, 2),
        ("/System/Applications/Mail.app/Contents/MacOS/Mail", 0.7, 0.6, 0.01, 0, 3),
        ("/System/Applications/Notes.app/Contents/MacOS/Notes", 0.4, 0.55, 0.01, 0, 1),
        ("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 0.35, 0.3, 0.02, 0, 1),
        ("/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", 0.3, 0.2, 0.03, 0.01, 5),
    ]
    private static let linux: [Program] = [
        ("/usr/bin/clang", 21, 0, 17.4, 0, 24),
        ("/usr/bin/ninja", 0.6, 0, 0.4, 0, 1),
        ("/usr/lib/jvm/java/bin/java", 11.5, 0, 2.1, 0, 2),
        ("/usr/lib/postgresql/bin/postgres", 3.1, 0.02, 0.12, 0, 14),
        ("/usr/bin/dockerd", 1.6, 0.05, 0.06, 0, 3),
        ("/usr/bin/python3", 1.2, 0.04, 0.05, 0, 4),
        ("/usr/sbin/nginx", 0.3, 0, 0.02, 0, 5),
    ]
}

private let gib = Double(1 << 30)

extension RemoteMachine {
    fileprivate static func demo(_ index: UInt8, _ name: String, _ system: MachineInfo.System, _ version: String, _ processor: String, cores: Int,
                                 memory: Double, use: Double, cpu: Double, gpu: Double?, disk: (total: Double, free: Double), swap: Double,
                                 programs: [Fleet.Program]) -> RemoteMachine {
        let host = HostRecord(key: [UInt8](repeating: index, count: IdentityKey.length), name: name, port: Wire.defaultPort, addresses: ["192.0.2.\(index)"])
        let machine = RemoteMachine(host: host, address: host.addresses[0])
        machine.info = MachineInfo(agentVersion: "3.2", name: name, system: system, systemVersion: version, architecture: "arm64", processor: processor,
                                   cores: cores, memory: UInt64(memory * gib), port: host.port, addresses: host.addresses)
        machine.state = .online

        /// Smooth, different for every machine, and the same at every launch.
        func wave(_ time: Double, _ speed: Double) -> Double {
            let phase = Double(index) * 1.7
            return (sin(time * speed + phase) + 0.6 * sin(time * speed * 2.3 + phase * 2) + 0.35 * sin(time * speed * 7.1)) / 1.95
        }
        func sample(_ time: Double) -> SystemSample {
            let bytes = { (part: Double) in UInt64(memory * gib * part) }
            let anonymous = use * 0.66 + wave(time, 0.011) * 0.012, packed = system == .macOS ? use * 0.13 : 0, wired = use * 0.21
            let files = (1 - anonymous - packed - wired) * 0.72
            let busy: Double = max(0.01, cpu * (1 + 0.35 * wave(time, 0.05)))
            let graphics = gpu.map { UInt64(max(1, $0 * 100 * (1 + 0.3 * wave(time, 0.07)))) }
            return SystemSample(
                uptimeMilliseconds: UInt64(time * 1000), total: bytes(1), anonymous: bytes(anonymous), compressed: bytes(packed), wired: bytes(wired),
                files: bytes(files), free: bytes(1 - anonymous - packed - wired - files), pressure: 1, swapUsed: UInt64(swap * gib),
                swapTotal: UInt64((swap * 1.4).rounded(.up) * gib), swapIns: UInt64(time * 40 + 300 * sin(time / 9)), swapOuts: UInt64(time * 25 + 250 * sin(time / 14)),
                cpu: UInt64(busy * 1000), load: UInt64(cpu * Double(cores) * 100),
                diskTotal: UInt64(disk.total * 1e9), diskFree: UInt64(disk.free * 1e9),
                gpus: graphics.map { [GPUSample(name: processor, utilization: $0)] } ?? [])
        }
        let start = 400_000.0
        for step in 0...200 { machine.record(sample(start - 600 + Double(step) * 3)) }

        var pid: Int32 = 400
        let records = programs.flatMap { program -> [ProcessRecord] in
            // The first process is the largest, the others share the rest unevenly.
            let weights = (0..<program.count).map { 1 / Double($0 + 1) }, sum = weights.reduce(0, +), parent = pid
            return weights.map { weight in
                defer { pid += 3 }
                let part = weight / sum, size = program.size * gib * part
                return ProcessRecord(
                    WireProcess(pid: pid, parent: pid == parent ? 1 : parent, identity: program.path, footprint: UInt64(size),
                                compressed: UInt64(size * program.packed), cpu: UInt64(program.cpu * part * 1000)),
                    graphics: system == .macOS ? UInt64(program.gpu * part * 1000) : nil)
            }
        }
        var paths: [String: ProcessSnapshot.PathClass] = [:]
        let (work, workers) = demoWork(system)
        if index % 2 == 1 { machine.work = work }
        if let snapshot = try? ProcessSnapshot.build(records + (index % 2 == 1 ? workers : []), pathCache: &paths) { machine.record(snapshot) }
        machine.cores = (0..<cores).map { core in
            let slope: Double = 1.9 - 1.6 * Double(core) / Double(cores)
            return UInt8(clamping: Int(100 * cpu * slope * (1 + 0.25 * wave(Double(core) * 40, 1))))
        }

        let now = UInt32(Date.now.timeIntervalSince1970 / 60)
        let names = programs.map { ($0.path.split(separator: "/").last.map(String.init) ?? "", $0) }
        func past(_ count: UInt32, every length: UInt32) -> History {
            History(minutesPerPoint: length, points: (0..<count).map { step in
                let minute = (now / length - count + 1 + step) * length
                // Busy by day, quiet at night.
                let angle: Double = (Double(minute % 1440) / 1440 - 0.2) * 2 * Double.pi
                let day: Double = 0.45 + 0.55 * max(0, sin(angle))
                let busy: Double = max(0.02, day * (1 + 0.45 * wave(Double(minute), 0.021)))
                func thousandths(_ value: Double) -> UInt16 { UInt16(min(1, value) * 1000) }
                func top(_ value: (Fleet.Program) -> Double) -> [LensWire.HistoryPoint.Share] {
                    names.map { LensWire.HistoryPoint.Share(name: $0.0, load: UInt32(value($0.1) * busy * 1000)) }.sorted { $0.load > $1.load }.prefix(3).map { $0 }
                }
                return LensWire.HistoryPoint(
                    minute: minute, cpu: thousandths(cpu * busy * 1.3), gpu: gpu.map { thousandths($0 * busy * 1.3) },
                    cpuPeak: thousandths(cpu * busy * 1.9), gpuPeak: gpu.map { thousandths($0 * busy * 1.8) },
                    memory: thousandths(use * (0.92 + 0.08 * busy)), swap: UInt32(swap * 1024),
                    topCPU: top { $0.cpu }, topGPU: gpu == nil ? [] : top { $0.gpu })
            })
        }
        machine.day = past(1440, every: 1)
        machine.month = past(2880, every: 15)
        machine.recent = past(11, every: 1)

        // Time runs fast, so that the two minutes of the swap chart fill up at once.
        machine.worker = Task { [weak machine] in
            var time = start
            while !Task.isCancelled, let machine {
                time += 3
                machine.record(sample(time))
                if let snapshot = machine.snapshot { machine.record(snapshot) }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return machine
    }

    /// Coding agents with their programs, on every other machine.
    private static func demoWork(_ system: MachineInfo.System) -> (WorkReport, [ProcessRecord]) {
        let now = UInt64(Date.now.timeIntervalSince1970), isMac = system == .macOS
        var workers: [ProcessRecord] = []
        func add(_ pid: Int32, _ parent: Int32, _ path: String, _ size: Double, _ cpu: Double) {
            workers.append(ProcessRecord(WireProcess(pid: pid, parent: parent, identity: path, footprint: UInt64(size * gib), compressed: 0, cpu: UInt64(cpu * 1000)), graphics: nil))
        }
        let home = isMac ? "/Users/sam" : "/home/sam", simulator = "/Library/Developer/CoreSimulator/Volumes/iOS/iOS 27.1.simruntime/Contents/Resources/RuntimeRoot"
        add(5001, 1, home + "/.local/bin/claude", 0.62, 0.21)
        add(5002, 5001, isMac ? "/usr/bin/swift-frontend" : "/usr/lib/llvm/bin/clang-tidy", 3.8, 5.6)
        add(5003, 5001, "/usr/local/bin/node", 0.9, 0.12)
        add(5101, 1, home + "/.local/bin/codex", 0.41, 0.08)
        add(5102, 5101, "/usr/local/bin/python3", 1.7, 0.93)
        add(5103, 5101, "/usr/local/bin/node", 0.5, 0.02)
        add(5301, 1, "/usr/lib/jvm/java/bin/java", 1.4, 0.01)
        var report = WorkReport(sessions: [
            .init(kind: "claude-code", pid: 5001, startedAt: now - 5400, folder: "~/Developer/ios-app", ports: [8081]),
            .init(kind: "codex", pid: 5101, startedAt: now - 2700, folder: "~/Developer/server", ports: [3000, 5432]),
            .init(kind: "claude-code", state: .ended, folder: "~/Developer/website", detached: [5301]),
        ])
        func claim(_ id: UInt64, _ session: Int, _ names: [String], _ task: String, _ minutes: UInt64, _ state: Claim.State = .held) -> Claim {
            let owner = ProcessKey(pid: report.sessions[session].pid, started: 1)
            return Claim(id: id, state: state, resources: names.compactMap { ResourceName($0) }, task: task, owner: owner, agent: owner, agentKind: report.sessions[session].kind,
                         folder: report.sessions[session].folder, since: now - 400 + id, expiresAt: now + minutes * 60)
        }
        guard isMac else {
            report.claims = [claim(1, 0, ["build"], "Предупреждения анализатора", 52), claim(2, 1, ["port:5432"], "Перенос базы", 18)]
            return (report, workers)
        }
        add(5201, 1, simulator + "/sbin/launchd_sim", 0.1, 0.01)
        add(5202, 5201, simulator + "/System/Library/CoreServices/SpringBoard.app/SpringBoard", 1.9, 0.31)
        add(5211, 1, simulator + "/sbin/launchd_sim", 0.1, 0)
        add(5212, 5211, simulator + "/System/Library/CoreServices/SpringBoard.app/SpringBoard", 1.4, 0.02)
        add(5401, 1, home + "/.local/bin/gemini", 0.36, 0.02)
        report.sessions.insert(.init(kind: "gemini-cli", pid: 5401, startedAt: now - 1200, folder: "~/Documents/Проекты/docs"), at: 2)
        report.devices = [
            .init(resource: ResourceName("simulator:7C1A2F40-0000-4000-8000-00000000A001")!, name: "iPhone 17 Pro · iOS 27.1", pid: 5201, users: [0]),
            .init(resource: ResourceName("simulator:7C1A2F40-0000-4000-8000-00000000A002")!, name: "iPad Air · iOS 27.1", pid: 5211),
        ]
        report.claims = [
            claim(1, 0, ["simulator:7C1A2F40-0000-4000-8000-00000000A001"], "Экран входа", 24), claim(2, 0, ["build"], "Экран входа", 6),
            claim(3, 1, ["port:3000"], "Медленный поиск", 41), claim(4, 1, ["build"], "Медленный поиск", 2, .waiting),
        ]
        return (report, workers)
    }

    /// Volumes and one made-up home folder.
    func demoReply(_ path: String) -> DiskReply {
        guard !path.isEmpty else {
            let sizes: [(DiskReply.Place.Kind, String, Double)] = [
                (.xcodeBuilds, "/Users/sam/Library/Developer/Xcode/DerivedData", 61), (.appCaches, "/Users/sam/Library/Caches", 41),
                (.simulators, "/Users/sam/Library/Developer/CoreSimulator", 35), (.homebrew, "/opt/homebrew", 14),
                (.gradle, "/Users/sam/.gradle", 9.4), (.toolCaches, "/Users/sam/.cache", 6.8), (.home, "/Users/sam", 1235),
            ]
            let scannedAt = UInt64(Date.now.timeIntervalSince1970) - 7300
            let places = sizes.map { DiskReply.Place(kind: $0.0, path: $0.1, allocated: UInt64($0.2 * gib), scannedAt: scannedAt) }
            let volumes: [DiskReply.Volume] = [
                .init(path: "/", name: "", total: sample?.diskTotal ?? 0, free: sample?.diskFree ?? 0),
                .init(path: "/Volumes/Archive", name: "Archive", total: 4_000_000_000_000, free: 1_460_000_000_000),
            ]
            return .volumes(volumes, home: "/Users/sam", places: places)
        }
        func item(_ name: String, _ size: Double, _ files: UInt64, _ inside: [(String, Double)] = []) -> DiskReply.Item {
            .init(name: name, isFolder: files > 1, allocated: UInt64(size * gib), files: files,
                  inside: inside.map { .init(name: $0.0, isFolder: !$0.0.contains("."), allocated: UInt64($0.1 * gib), files: 900) })
        }
        let items = [
            item("Movies", 412, 1_840, [("Final Cut Pro", 236), ("Отпуск.mov", 88), ("Интервью", 61)]),
            item("Pictures", 268, 94_310, [("Photos Library.photoslibrary", 231), ("Сканы", 24)]),
            item("Library", 187, 812_400, [("Developer", 96), ("Caches", 41), ("Containers", 28), ("Application Support", 17)]),
            item("Developer", 143, 1_204_550, [("server", 52), ("ios-app", 47), ("website", 21), ("experiments", 14)]),
            item("Documents", 76, 21_730, [("Проекты", 38), ("Договоры", 19), ("Книги", 12)]),
            item("Downloads", 49, 3_120, [("macOS.dmg", 17), ("dataset.zip", 14), ("Фильтры", 6)]),
            item(".docker", 38, 210, [("images", 33)]), item("Music", 31, 8_460, [("Music", 28)]), item("backup.tar.gz", 12, 1),
            item(".gradle", 9.4, 61_200), item(".cache", 6.8, 40_110), item("Desktop", 4.1, 312),
        ]
        return .folder(.init(path: path, scannedAt: UInt64(Date.now.timeIntervalSince1970) - 20, allocated: items.reduce(0) { $0 + $1.allocated },
                             files: items.reduce(0) { $0 + $1.files }, unreadable: 0, isPartial: false, items: items, omitted: 0, omittedBytes: 0))
    }
}
#endif
