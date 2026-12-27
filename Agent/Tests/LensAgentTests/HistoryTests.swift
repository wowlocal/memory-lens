import Testing
@testable import LensAgentCore
@testable import LensSampling
@testable import LensWire

private func point(_ minute: UInt32, cpu: UInt16? = 100, top: [(String, UInt32)] = []) -> HistoryPoint {
    HistoryPoint(minute: minute, cpu: cpu, gpu: minute % 3 == 0 ? nil : UInt16(minute % 900), memory: 500, swap: minute,
                 topCPU: top.map { .init(name: $0.0, load: $0.1) }, topGPU: [])
}

@Test func historyTravelsCompactly() throws {
    let names = ["Xcode", "Google Chrome", "clang", "WindowServer"]
    var history = History(minutesPerPoint: 1)
    for minute in 0..<1440 as Range<UInt32> where minute % 200 != 7 {
        history.points.append(point(29_000_000 + minute, cpu: UInt16(200 + minute % 40), top: [
            (names[Int(minute / 90 % 4)], 900 + minute % 7 * 10), (names[Int(minute / 50 % 4)] + " Helper", 200)]))
    }
    var writer = WireWriter()
    history.write(to: &writer)
    var reader = WireReader(writer.bytes)
    #expect(try History(from: &reader) == history)
    let packed = Compression.pack(writer.bytes).count
    #expect(packed < 9_000, "\(packed) bytes for a day")
    for length in stride(from: 0, to: writer.bytes.count, by: 97) {
        var reader = WireReader(Array(writer.bytes[..<length]))
        #expect(throws: (any Error).self) { try History(from: &reader) }
    }
}

@Test func quartersAverageAndKeepThePeak() throws {
    let points = [point(1, cpu: 100, top: [("a", 300)]), point(2, cpu: nil), point(3, cpu: 700, top: [("b", 900), ("a", 300)])]
    let merged = try #require(History.merge(points[...], minute: 15))
    #expect(merged.cpu == 400 && merged.cpuPeak == 700)
    #expect(merged.topCPU == [.init(name: "b", load: 300), .init(name: "a", load: 200)])
}

private func averages(_ cpu: UInt16) -> HostAverages {
    HostAverages(cpu: cpu, gpu: nil, memory: 400, swap: 0, topCPU: [.init(name: "x", load: 50)], topGPU: [])
}

@Test func keeperFillsBothScalesAndSurvivesARestart() throws {
    let store = try temporaryStore()
    let keeper = HistoryKeeper(store: store, now: 0)
    let start: UInt64 = 29_000_010 * 60  // ten minutes into a quarter
    for minute in 0..<2000 as Range<UInt64> where !(300..<340).contains(minute) {
        keeper.record(averages(UInt16(minute % 500)), now: minute * 60_000, unixSeconds: start + minute * 60)
    }
    #expect(keeper.minutes.points.count == 1440 || keeper.minutes.points.count == 1441)
    let quarters = keeper.quarters.points.map(\.minute)
    #expect(quarters.allSatisfy { $0 % 15 == 0 } && Set(quarters).count == quarters.count)
    #expect((128...132).contains(quarters.count))
    #expect(keeper.points(isLong: false, after: 29_000_010 + 1990).points.count == 9)
    keeper.save(now: 0)
    let again = HistoryKeeper(store: store, now: 0)
    #expect(again.minutes == keeper.minutes && again.quarters == keeper.quarters)
    // The clock set back an hour drops what became the future.
    again.record(averages(1), now: 0, unixSeconds: start + 1900 * 60)
    again.record(averages(1), now: 0, unixSeconds: start + 1901 * 60)
    let last = again.minutes.points.last.map { Int($0.minute) - 29_000_010 }
    #expect(last == 1901)
    try store.replace("history", with: [9, 9, 9])
    #expect(HistoryKeeper(store: store, now: 0).minutes.points.isEmpty)
}

@Test func averagesNeedTwoLooks() throws {
    let sampler = HostSampler()
    #expect(sampler.averages() == nil)
    let end = Clock.monotonic() + 400
    while Clock.monotonic() < end {}
    let averages = try #require(sampler.averages())
    #expect(averages.cpu != nil && averages.memory > 0)
    #expect(averages.topCPU.count <= History.topCount)
    #expect(ProgramNames.program("/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper") == "Google Chrome")
    #expect(ProgramNames.program("/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python") == "Python")
    #expect(ProgramNames.program("/usr/bin/python3") == "python3" && ProgramNames.program("kworker/0") == "kworker/0")
}
