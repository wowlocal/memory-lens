#if DEBUG
import Foundation
import LensWire
import MemoryLensCore

/// Debug builds only: made-up machines for screenshots, `MEMORY_LENS_DEMO=1`. Real ones would show
/// a person's programs, folders and addresses. Nothing is connected to and nothing is saved.
extension Fleet {
    package static var isDemo: Bool { ProcessInfo.processInfo.environment["MEMORY_LENS_DEMO"] != nil }

    /// `MEMORY_LENS_DEMO=one` and `many` show how the overview copes with few and many machines.
    static func demoMachines() -> [RemoteMachine] {
        let kind = ProcessInfo.processInfo.environment["MEMORY_LENS_DEMO"]
        let usual = usualMachines()
        return kind == "one" ? [usual[0]] : kind == "many" ? usual + otherMachines() : usual
    }

    private static func otherMachines() -> [RemoteMachine] {
        let away = RemoteMachine.demo(8, "Old MacBook Pro", .macOS, "macOS 13.7", "Intel Core i7", cores: 8, memory: 16, use: 0.61, cpu: 0.22, gpu: 0.12, disk: (500, 31), swap: 2.1, programs: mac)
        let stranger = RemoteMachine.demo(9, "pi", .linux, "Debian 13", "Cortex-A76", cores: 4, memory: 8, use: 0.3, cpu: 0.05, gpu: nil, disk: (64, 40), swap: 0, programs: linux)
        for (machine, error) in [(away, LinkError.timedOut), (stranger, .rejected(.notPaired))] {
            machine.worker?.cancel()
            machine.state = .offline(error)
        }
        (stranger.info, stranger.sample, stranger.memory, stranger.history, stranger.snapshot) = (nil, nil, nil, [], nil)
        return [
            .demo(5, "render-box-with-a-long-name", .linux, "Arch Linux", "AMD Ryzen 9", cores: 32, memory: 64, use: 0.38, cpu: 0.21, gpu: 0.74, disk: (2000, 96), swap: 0, programs: linux),
            .demo(6, "Mac mini", .macOS, "macOS 27.2", "Apple M4", cores: 10, memory: 24, use: 0.85, cpu: 0.29, gpu: 0.7, disk: (500, 170), swap: 2, programs: mac),
            .demo(7, "nas", .linux, "Debian 13", "Intel N100", cores: 4, memory: 16, use: 0.24, cpu: 0.02, gpu: nil, disk: (16000, 3100), swap: 0, programs: linux),
            away, stranger,
            .demo(10, "Work MacBook Pro", .macOS, "macOS 27.2", "Apple M4 Pro", cores: 14, memory: 48, use: 0.74, cpu: 0.28, gpu: 0.18, disk: (1000, 310), swap: 16.4, programs: mac),
        ]
    }

    private static func usualMachines() -> [RemoteMachine] {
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
        // `MEMORY_LENS_DEMO_CROWD=1` makes the list as long as on a busy Mac, with a new order at every reading.
        let crowds: [ProcessSnapshot] = ProcessInfo.processInfo.environment["MEMORY_LENS_DEMO_CROWD"] == nil || index != 1 ? [] : (0..<4).compactMap { turn in
            let crowd = (0..<2800).map { number -> ProcessRecord in
                let group = number % 780, size = UInt64(2 << 20) * UInt64(1 + (group * 7919 + turn * 37) % 400), load = UInt64((group * 31 + turn * 977 + number) % 900)
                return ProcessRecord(WireProcess(pid: Int32(20_000 + number), parent: 1, identity: "/Applications/Program \(group).app/Contents/MacOS/Helper \(number)",
                                                 footprint: size, compressed: size / 4, cpu: load), graphics: load / 20)
            }
            return try? ProcessSnapshot.build(records + workers + crowd, pathCache: &paths)
        }
        if index % 2 == 1 { machine.work = work }
        if let snapshot = try? ProcessSnapshot.build(records + (index % 2 == 1 ? workers : []), pathCache: &paths) { machine.record(snapshot.reconciled(with: sample(start), cores: cores)) }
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
        // `MEMORY_LENS_DEMO_PACE=5000` sets the milliseconds between readings, to measure costs as in life.
        let pace = ProcessInfo.processInfo.environment["MEMORY_LENS_DEMO_PACE"].flatMap(Int.init) ?? 100
        machine.worker = Task { [weak machine] in
            var time = start
            while !Task.isCancelled, let machine {
                time += 3
                let reading = sample(time), next = crowds.isEmpty ? machine.snapshot : crowds[Int(time / 3) % crowds.count]
                let snapshot = await Task.detached { next?.reconciled(with: reading, cores: cores) }.value
                StillGate.shared.perform { machine.record(reading) }
                if let snapshot { machine.record(snapshot) }
                try? await Task.sleep(for: .milliseconds(pace))
            }
        }
        return machine
    }

    /// Coding agents with their programs, on every other machine.
    private static func demoWork(_ system: MachineInfo.System) -> (WorkReport, [ProcessRecord]) {
        let now = UInt64(Date.now.timeIntervalSince1970), isMac = system == .macOS
        var workers: [ProcessRecord] = []
        func add(_ pid: Int32, _ parent: Int32, _ path: String, _ size: Double, _ cpu: Double, gpu: UInt64? = nil) {
            workers.append(ProcessRecord(WireProcess(pid: pid, parent: parent, identity: path, footprint: UInt64(size * gib), compressed: 0, cpu: UInt64(cpu * 1000)), graphics: isMac ? gpu : nil))
        }
        let home = isMac ? "/Users/sam" : "/home/sam", simulator = "/Library/Developer/CoreSimulator/Volumes/iOS/iOS 27.1.simruntime/Contents/Resources/RuntimeRoot"
        add(5001, 1, home + "/.local/bin/claude", 0.62, 0.21)
        add(5002, 5001, isMac ? "/usr/bin/swift-frontend" : "/usr/lib/llvm/bin/clang-tidy", 3.8, 5.6)
        add(5003, 5001, "/usr/local/bin/node", 0.9, 0.12)
        add(5101, 1, home + "/.local/bin/codex", 0.41, 0.08)
        add(5102, 5101, "/usr/local/bin/python3", 1.7, 0.93, gpu: 210)
        add(5103, 5101, "/usr/local/bin/node", 0.5, 0.02)
        add(5301, 1, "/usr/lib/jvm/java/bin/java", 1.4, 0.01)
        var report = WorkReport(sessions: [
            .init(kind: "claude-code", pid: 5001, startedAt: now - 5400, folder: "~/Developer/ios-app", ports: [8081]),
            .init(kind: "codex", pid: 5101, startedAt: now - 2700, folder: "~/Developer/server", ports: [3000, 5432]),
            .init(kind: "claude-code", state: .ended, folder: "~/Developer/website", detached: [5301]),
        ])
        report.hasGraphicsRates = isMac
        report.sessions[0].listeners = [.init(port: 8081, pid: 5003, project: "ios-app")]
        report.sessions[1].listeners = [.init(port: 3000, pid: 5103, project: "server"), .init(port: 5432, pid: 5102, project: "ranking")]
        for (index, disk, builds) in [(0, (6 << 20, 148 << 20), [("~/Developer/ios-app/.build", 11.0), ("~/Library/Developer/Xcode/DerivedData/ios-app-bqx", 7.4)]),
                                      (1, (0, 2 << 20), [("~/Developer/server/target", 8.2)])] as [(Int, (UInt64, UInt64), [(String, Double)])] {
            (report.sessions[index].diskRead, report.sessions[index].diskWritten) = disk
            report.sessions[index].builds = builds.map { .init(path: isMac ? $0.0 : $0.0.replacingOccurrences(of: "~/Library/Developer/Xcode/DerivedData", with: "~/build"), allocated: UInt64($0.1 * 1_073_741_824), scannedAt: now - 720) }
            report.sessions[index].buildBytes = report.sessions[index].builds.reduce(0) { $0 + $1.allocated }
        }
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
        add(5202, 5201, simulator + "/System/Library/CoreServices/SpringBoard.app/SpringBoard", 1.9, 0.31, gpu: 80)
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
            claim(5, 1, [], "Медленный поиск", 400), claim(6, 1, [], "Обучение модели", 400), claim(7, 1, [], "Сервер", 400),
        ]
        report.claims[5].processes = [ProcessKey(pid: 5102, started: 1)]
        report.claims[5].folders = ["~/Developer/ranking"]
        (report.claims[5].folderBytes, report.claims[5].measuredAt) = (UInt64(12.4 * 1_073_741_824), now - 600)
        report.traffic = [6: .init(read: 2 << 20, written: 0)]
        report.claims[6].processes = [ProcessKey(pid: 5103, started: 1)]
        return (report, workers)
    }

    /// Volumes and one made-up home folder.
    /// With `MEMORY_LENS_GROW` a folder is counted for some seconds first.
    func demoScan(_ path: String, limit: UInt32, refresh: Bool, _ handler: @escaping @MainActor (DiskReply) -> Void) {
        browsing = nil
        let answer = demoReply(path)
        guard ProcessInfo.processInfo.environment["MEMORY_LENS_GROW"] != nil, case let .folder(folder) = answer else { return handler(answer) }
        // Use the real request slot so Stop and navigation also discard late demo frames.
        let id = nextRequest
        nextRequest += 1
        browsing = Browsing(request: id, path: path, limit: limit, refresh: refresh, handler: handler)
        Task { [weak self] in
            for step in 1...12 {
                guard self?.browsing?.request == id else { return }
                let shares = folder.items.indices.map { min(1, max(0, Double(step) / 4 - Double($0 * 7 % folder.items.count) / 6)) }
                func part(_ item: DiskReply.Item, _ share: Double) -> DiskReply.Item {
                    .init(name: item.name, isFolder: item.isFolder, allocated: UInt64(Double(item.allocated) * share), files: UInt64(Double(item.files) * share),
                          inside: item.inside.enumerated().map { part($1, min(1, max(0, share * 2 - Double($0) / 4))) }.filter { $0.allocated > 0 })
                }
                let soFar = zip(folder.items, shares).map { part($0, $1) }.filter { $0.allocated > 0 }.sorted { $0.allocated > $1.allocated }
                handler(.scanning(files: soFar.reduce(0) { $0 + $1.files }, allocated: soFar.reduce(0) { $0 + $1.allocated }, soFar: soFar))
                try? await Task.sleep(for: .seconds(1))
            }
            guard self?.browsing?.request == id else { return }
            self?.browsing = nil
            handler(answer)
        }
    }

    func demoReply(_ path: String) -> DiskReply {
        guard !path.isEmpty else {
            let sizes: [(DiskReply.Place.Kind, String, Double)] = [
                (.projectBuilds, "builds:/Users/sam", 150.6), (.untracked, "untracked:/Users/sam", 14), (.xcodeBuilds, "/Users/sam/Library/Developer/Xcode/DerivedData", 61), (.appCaches, "/Users/sam/Library/Caches", 41),
                (.simulators, "/Users/sam/Library/Developer/CoreSimulator", 35), (.homebrew, "/opt/homebrew", 14),
                (.gradle, "/Users/sam/.gradle", 9.4), (.toolCaches, "/Users/sam/.cache", 6.8), (.home, "/Users/sam", 1235),
            ]
            let scannedAt = UInt64(Date.now.timeIntervalSince1970) - 7300
            let places = sizes.map { DiskReply.Place(kind: $0.0, path: $0.1, allocated: UInt64($0.2 * gib), scannedAt: scannedAt) }
            let volumes: [DiskReply.Volume] = [
                .init(path: "/", name: "", total: sample?.diskTotal ?? 0, free: sample?.diskFree ?? 0),
                .init(path: "/Volumes/Archive", name: "Archive", total: 4_000_000_000_000, free: 1_460_000_000_000),
            ]
            return .volumes(volumes, home: "/Users/sam", places: places,
                            lacksAccess: ProcessInfo.processInfo.environment["MEMORY_LENS_LIMITED"] == nil ? "" : "/Users/sam/.local/bin/memory-lens-agent")
        }
        func item(_ name: String, _ size: Double, _ files: UInt64, _ inside: [(String, Double)] = []) -> DiskReply.Item {
            .init(name: name, isFolder: files > 1, allocated: UInt64(size * gib), files: files,
                  inside: inside.map { .init(name: $0.0, isFolder: !$0.0.contains("."), allocated: UInt64($0.1 * gib), files: 900) })
        }
        let builds = [
            item("Library/Developer/Xcode/DerivedData", 61, 402_000, [("ios-app", 38), ("website", 9), ("ModuleCache", 6)]),
            item("Developer/server/target", 44, 118_400, [("debug", 31), ("release", 12)]),
            item("Developer/experiments/data", 14, 2_310, [("train", 9), ("test", 4)]), item("Developer/website/node_modules", 13, 214_000),
            item("Developer/ios-app/.build", 11, 46_200), item("Developer/server/fuzz/target", 8.2, 21_800), item(".cargo/registry", 6.1, 88_000),
            item("Developer/website/.next", 4.4, 9_100), item("Developer/experiments/.venv", 2.9, 41_300),
        ].map { build in
            var build = build
            build.origin = build.name.hasSuffix("data") ? .untracked : .rebuildable
            for place in build.inside.indices { build.inside[place].origin = build.origin }
            return build
        }
        let items = DiskReply.Origin.list(path).map { list in builds.filter { $0.origin == list.origin } } ?? [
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
