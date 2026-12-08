import Testing
@testable import MemoryLens

@Test func physicalMemoryRemovesSpeculativeOverlap() throws {
    let physical = try #require(PhysicalMemory(
        total: 128, pageSize: 1, anonymousPages: 40, compressorPages: 45,
        wiredPages: 12, filePages: 26, freePages: 6, speculativePages: 2
    ))
    #expect(physical.free == 4)
    #expect(physical.files == 26)
    #expect(physical.other == 1)
    #expect(physical.anonymous + physical.compressed + physical.wired
            + physical.files + physical.other + physical.free == physical.total)
}

@Test func groupsSimulatorDescendantsAndChromeHelpers() throws {
    let snapshot = try ProcessSnapshot.parse(top: """
        PID MEM CMPRS COMMAND
        123 200M 100M webbookmarksd
        120 2M 0B launchd_sim
        124 6M 3M child
        200 1.5G 120M Google Chrome Helper
        250 1M N/A unrelated
        """, ps: """
        123 120 /usr/libexec/webbookmarksd
        120 1 /Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/sbin/launchd_sim
        124 123 /usr/local/bin/child
        200 1 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper
        250 1 /usr/local/bin/unrelated
        """)
    let simulator = try #require(snapshot.groups.first { $0.name == "iOS Simulator" })
    let chrome = try #require(snapshot.groups.first { $0.name == "Google Chrome" })
    let other = try #require(snapshot.groups.first { $0.name == "unrelated" })
    #expect(simulator.compressed == 103 * 1_048_576)
    #expect(simulator.processes.count == 3)
    #expect(chrome.footprint == 1_610_612_736)
    #expect(other.compressed == nil)
    #expect(snapshot.compressedTotal == 223 * 1_048_576)
    #expect(snapshot.missingCompressedCount == 1)
}

@Test func readsLiveMacMemory() throws {
    let system = try #require(SystemMemory.read())
    #expect(system.physical.total > 0)
    #expect(system.physical.compressed <= system.physical.total)

    let processes = try ProcessSnapshot.read()
    #expect(processes.groups.flatMap(\.processes).contains { $0.footprint != nil })
    #expect(processes.groups.flatMap(\.processes).contains { $0.compressed != nil })
}
