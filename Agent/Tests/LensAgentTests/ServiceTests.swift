import Foundation
import Testing
@testable import LensAgentCore

@Test func aliasKeepsAnExistingCommandAndUninstallsOnlyItsOwnLink() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let alias = root.appendingPathComponent("tyto-agent").path
    let legacy = root.appendingPathComponent("memory-lens-agent").path
    try Service.commandAlias(alias, to: legacy)
    #expect(try fm.destinationOfSymbolicLink(atPath: alias) == legacy)
    Service.removeAlias(alias, to: "/other")
    #expect(try fm.destinationOfSymbolicLink(atPath: alias) == legacy)
    Service.removeAlias(alias, to: legacy)
    try "custom".write(toFile: alias, atomically: true, encoding: .utf8)
    try Service.commandAlias(alias, to: legacy)
    Service.removeAlias(alias, to: legacy)
    #expect(try String(contentsOfFile: alias, encoding: .utf8) == "custom")
}

#if os(macOS)
@Test func agentBundleUpgradeKeepsStateAndCommand() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    let source = root.appendingPathComponent("source/Tyto Agent.app")
    let installed = root.appendingPathComponent("tools/Tyto Agent.app")
    let link = root.appendingPathComponent("bin/memory-lens-agent")
    let file = source.appendingPathComponent("Contents/MacOS/tyto-agent")
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let info = ["CFBundleIdentifier": "memory-lens-agent", "CFBundleExecutable": "tyto-agent", "CFBundlePackageType": "APPL"]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: source.appendingPathComponent("Contents/Info.plist"))
    let state = root.appendingPathComponent("state")
    try Data([1, 2, 3]).write(to: state)
    try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0]).write(to: link)
    #expect(Service.accessTarget(for: link.path) == link.path)
    for version: UInt8 in [1, 2] {
        try Data([version]).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try Service.installBundle(from: source.path, at: installed.path, link: link.path)
        #expect(try Data(contentsOf: link) == Data([version]))
        #expect(try Data(contentsOf: state) == Data([1, 2, 3]))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == installed.path + Service.bundleBinary)
        #expect(Service.accessTarget(for: link.path) == installed.path)
    }
}
#endif
