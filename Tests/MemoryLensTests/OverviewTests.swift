import Foundation
import LensWire
import Testing
@testable import MemoryLensCore
@testable import MemoryLensFleet

private let now: TimeInterval = 1_800_000_000

@Test func barsHoldAReadingThroughSilence() {
    // Quiet at 20 %, then 60 % for the last half a minute. An agent said nothing in between.
    let bars = LoadBars(live: [(now - 90, 0.2), (now - 30, 0.6)], until: now, recorded: [], now: now)
    #expect(bars.values.count == LoadBars.count)
    #expect(bars.values.suffix(9).map { ($0! * 10).rounded() } == [2, 2, 2, 2, 2, 2, 6, 6, 6])
    #expect(bars.values.dropLast(9).allSatisfy { $0 == nil })
    #expect(bars.peak == bars.values.last!)
}

@Test func barsTakeUnwatchedMinutesFromTheRecord() {
    // Nobody watched between the two readings: too long for silence.
    let bars = LoadBars(live: [(now - 400, 0.9), (now - 20, 0.5)], until: now, recorded: [(now - 60, 0.3), (now, 0.1)], now: now)
    #expect(bars.values.suffix(12) == [0.3, 0.3, 0.3, 0.3, 0.3, 0.3, 0.1, 0.1, 0.1, 0.1, 0.5, 0.5])
    #expect(bars.values.dropLast(12).allSatisfy { $0 == nil })
    // Readings from the future and before the ten minutes do no harm.
    let odd = LoadBars(live: [(now - 5000, 1), (now + 50, 1)], until: now, recorded: [(now - 5000, 1), (now + 600, 1)], now: now)
    #expect(odd.values.allSatisfy { $0 == nil })
}

@Test func barsJoinAndFit() {
    let machine = { (value: Double) in LoadBars(live: stride(from: 0, through: 600, by: 50).map { (now - 600 + $0, value) }, until: now, recorded: [], now: now) }
    let both = LoadBars([(machine(0.2), 30), (machine(1), 10), (.empty, 100)])
    #expect(both.values.allSatisfy { abs($0! - 0.4) < 0.001 })
    #expect(both.fitted(to: 300).count == 60)
    #expect(both.fitted(to: 150).count == 30)
    #expect(both.fitted(to: 100).count == 20)
    #expect(both.fitted(to: 10).count == 15)
    #expect(both.fitted(to: 100).allSatisfy { abs($0! - 0.4) < 0.001 })

    // Seven seconds later the finished bars are the same, only moved.
    let live = (0..<60).map { (time: now - 600 + Double($0) * 10, value: Double($0 % 7) / 10) }
    let before = LoadBars(live: live, until: now, recorded: [], now: now).fitted(to: 100)
    let after = LoadBars(live: live, until: now + 7, recorded: [], now: now + 7).fitted(to: 100)
    #expect(after.dropLast().suffix(18).elementsEqual(before.suffix(18)) || after.suffix(18).dropLast().elementsEqual(before.suffix(18).dropLast()))
}

@MainActor @Test func readingsSayWhatIsMissing() {
    let gib: UInt64 = 1 << 30
    let sample = SystemSample(uptimeMilliseconds: 1000, total: 64 * gib, anonymous: 30 * gib, compressed: 4 * gib, wired: 6 * gib, files: 16 * gib,
                              free: 8 * gib, pressure: 1, swapUsed: 0, swapTotal: 0, swapIns: 0, swapOuts: 0, cpu: 250, load: 100,
                              diskTotal: 2048 * gib, diskFree: 512 * gib, gpus: [])
    let machine = RemoteMachine(host: HostRecord(key: [1], name: "box", port: 1, addresses: ["127.0.0.1"]))
    #expect(machine.reading(.memory).value == "—")
    #expect(machine.reading(.disk).fraction == nil)
    machine.record(sample)
    #expect(machine.reading(.memory).amount == "40,0 из 64,0 ГиБ")
    #expect(machine.reading(.disk).amount == "1,65 из 2,2 ТБ")
    #expect(machine.reading(.disk).note == "свободно 549,76 ГБ")
    #expect(machine.reading(.gpu).amount == "GPU не найден")
    #expect(ResourceReading.part(512 * gib, of: 2048 * gib) == "512,0 ГиБ из 2,0 ТиБ")

    let totals = FleetTotals([(sample, 8), (sample, 4)])
    #expect(totals.composition?.total == 128 * gib)
    #expect(totals.composition?.used == totals.memory.used)
    #expect(totals.reading(.cpu).amount == "12 ядер")
}

@MainActor @Test func computerStatusTracksFocusAndIgnoresReadingsFromAnOldConnection() {
    let machine = RemoteMachine(host: HostRecord(key: [1], name: "test", port: 1, addresses: []))
    var sample = SystemSample(uptimeMilliseconds: 10, total: 128, anonymous: 30, compressed: 6, wired: 4,
                              files: 68, free: 20, pressure: 1, cpu: 160, diskTotal: 4000, diskFree: 1520,
                              gpus: [.init(name: "Graphics", utilization: 10)])
    machine.change(to: .online)
    #expect(machine.status(for: .all).level == nil)
    machine.record(sample)
    #expect(machine.status(for: .all).title == "Всё в норме")
    #expect(machine.status(for: .memory).title == "Память в норме")
    #expect(machine.status(for: .cpu).title == "CPU в норме")
    #expect(machine.status(for: .gpu).title == "GPU в норме")
    #expect(machine.status(for: .disk).title == "Места хватает")
    sample.cpu = 900
    sample.diskFree = 80
    machine.record(sample)
    #expect(machine.status(for: .all).title == "Диск почти полон")
    #expect(machine.status(for: .all).level == .critical)
    #expect(machine.status(for: .cpu).level == .elevated)
    #expect(machine.status(for: .memory).level == .normal)
    sample.diskFree = 1520
    sample.gpus = []
    machine.record(sample)
    #expect(machine.status(for: .all).title == "CPU загружен")
    #expect(machine.status(for: .gpu).level == nil)
    machine.change(to: .offline(.timedOut))
    for focus in OverviewFocus.allCases {
        #expect(machine.status(for: focus).title == "Не в сети")
        #expect(machine.status(for: focus).level == nil)
    }
    machine.invalidatePendingReadings()
    machine.change(to: .online)
    #expect(machine.status(for: .cpu).title == "Обновляем…")
    #expect(machine.status(for: .all).level == nil)
}

@Test func theFocusWidensOneResource() {
    #expect(MachineSection.resources.map { OverviewFocus.cpu.form(of: $0) } == [.brief, .wide, .brief, .brief])
    #expect(MachineSection.resources.allSatisfy { OverviewFocus.all.form(of: $0) == .full })
    #expect(OverviewFocus.allCases.filter(\.showsLoad) == [.all, .cpu, .gpu])
    // The keys are the same in both windows.
    #expect(MachineSection.allCases.map(OverviewFocus.init) == [.all, .memory, .cpu, .gpu, .disk, nil])
    #expect(OverviewFocus.allCases.map(\.section) == [nil, .memory, .cpu, .gpu, .disk])
}

@MainActor @Test func rootCapacityUpdatesTheOverviewTheFleetAndTheOpenDiskRowTogether() throws {
    let gib: UInt64 = 1 << 30
    let capacity: UInt64 = 3_996_276_899_840
    var sample = SystemSample(uptimeMilliseconds: 10, total: 16 * gib, anonymous: 8 * gib, compressed: 0,
                              wired: gib, files: 3 * gib, free: 4 * gib, diskTotal: capacity, diskFree: 48 * gib)
    let root = DiskReply.Volume(path: "/", name: "", total: capacity, free: 48 * gib, availableForImportantUsage: 1400 * gib)
    let external = DiskReply.Volume(path: "/Volumes/Archive", name: "Archive", total: 100 * gib, free: 20 * gib)
    let machine = RemoteMachine(host: HostRecord(key: [1], name: "Mac", port: 1, addresses: []))
    machine.record(sample)
    let old = machine.reading(.disk)
    #expect(old.amount != "3,6 из 3,6 ТиБ")
    #expect(old.amount.split(separator: " ").first != old.amount.split(separator: " ").dropFirst(2).first)
    #expect(root.estimate != nil && external.estimate == nil)
    #expect(root.updatingRoot(from: nil) == root)
    sample.diskFree = 80 * gib
    sample.uptimeMilliseconds += 5000
    machine.record(sample)
    let live = root.updatingRoot(from: machine.sample)
    #expect(live.free == 80 * gib && live.total == capacity)
    #expect(live.availableForImportantUsage == nil) // A saved mount must not override a live counter.
    #expect(external.updatingRoot(from: sample) == external)
    #expect(live.usage.note == "свободно 85,9 ГБ")
    #expect(live.usage == machine.reading(.disk))
    #expect(live.usage == FleetTotals([(sample, 16)]).reading(.disk))
    #expect(live.usage.amount != old.amount)
    sample.diskTotal = 100 * gib
    #expect(root.updatingRoot(from: sample).availableForImportantUsage == nil)
    sample.diskFree = 101 * gib
    #expect(root.updatingRoot(from: sample).usage.fraction == 0)
}

@MainActor @Test func reclaimableSpaceMatchesTheOpenDiskAndAggregateAfterCleanup() throws {
    let gib: UInt64 = 1 << 30
    let total: UInt64 = 3_996_276_899_840, raw: UInt64 = 44_297_699_328, available: UInt64 = 1_554_709_390_528
    var mac = SystemSample(uptimeMilliseconds: 10, total: 16 * gib, anonymous: 8 * gib, compressed: 0,
                           wired: gib, files: 3 * gib, free: 4 * gib, diskTotal: total, diskFree: raw)
    let old = try #require(mac.rootVolume)
    #expect(old.usage.value.contains("99"))
    mac.diskReclaimable = available - raw
    let live = old.updatingRoot(from: mac), current = mac.reading(.disk, cores: 18)
    #expect(live.available == available && live.free == raw)
    #expect(live.usage == current && current == FleetTotals([(mac, 18)]).reading(.disk))
    #expect(current.value.contains("61") && current.note.contains("1,55 ТБ"))
    #expect(live.primaryUsage.contains("1,55 ТБ из 4 ТБ"))
    #expect(live.estimate?.contains("44,3 ГБ") == true)
    #expect(Format.capacity(43_880_000_000) == "43,88 ГБ")
    var linux = mac
    linux.diskReclaimable = nil
    linux.diskTotal = 100 * gib
    linux.diskFree = 20 * gib
    let combined = FleetTotals([(mac, 18), (linux, 4)])
    #expect(combined.disk.total == total + 100 * gib)
    #expect(combined.disk.used == total - available + 80 * gib)
    #expect(combined.reading(.disk).note.contains("доступно"))
    #expect(linux.reading(.disk, cores: 4).note == "свободно 21,47 ГБ")
    mac.diskReclaimable = .max
    #expect(mac.rootVolume?.available == raw)
    let folder = DiskReply.Folder(path: "/", scannedAt: 1, allocated: 3_094_937_415_680, files: 11_453_664,
                                  unreadable: 314, isPartial: false, items: [], omitted: 0, omittedBytes: 0)
    let comparison = try #require(live.comparison(with: folder))
    #expect(comparison.summary.contains("2,815") && comparison.summary.contains("3,594"))
    #expect(comparison.availability.contains("1,414"))
    var other = folder
    other.path = "/Users"
    #expect(live.comparison(with: other) == nil)
    other.path = "/"
    other.allocated = total + 500 * gib
    #expect(live.comparison(with: other)?.note.contains("сверх") == true)
}

/// Not a check of the code but of its price: what an agent sends to fill the bars of one machine.
@Test func fillingTheBarsIsCheap() {
    let names = ["Xcode", "Google Chrome", "WindowServer", "Final Cut Pro", "clang", "com.docker.backend"]
    let points = (0..<11).map { minute in
        func top(_ shift: Int) -> [LensWire.HistoryPoint.Share] {
            (0..<3).map { .init(name: names[($0 + shift + minute / 4) % names.count], load: UInt32(1900 - $0 * 500 + minute * 37)) }
        }
        return LensWire.HistoryPoint(minute: UInt32(30_000_000 + minute), cpu: UInt16(200 + minute * 71 % 190), gpu: UInt16(300 + minute * 53 % 170),
                                     memory: UInt16(710 + minute % 4), swap: UInt32(1200 + minute), topCPU: top(0), topGPU: top(2))
    }
    let reply = Envelope.seal([AgentMessage.history(request: 1, History(minutesPerPoint: 1, points: points)).encoded()])
    let request = Envelope.seal([ClientMessage.history(request: 1, isLong: false, after: 30_000_000).encoded()])
    print("history: request \(request.count), reply \(reply.count) bytes")
    #expect(reply.count < 400)
}
