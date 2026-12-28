import AppKit
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// Owns the list of other machines and their windows. Connections exist only while a window that
/// needs them is visible.
@MainActor
final class FleetCoordinator {
    let fleet: Fleet
    private var overview: FleetWindowController?
    private var windows: [MachineID: MainWindowController] = [:]
    private var visibleOverview: OverviewFocus?
    private var visibleSidebars: [ObjectIdentifier: OverviewFocus] = [:]
    private var suspension: Task<Void, Never>?

    /// Hidden windows stop their streams at once; the connections stay a little longer, so that
    /// switching between windows does not reconnect everything.
    private let linger: Duration

    convenience init() throws {
        try self.init(fleet: Fleet(storage: .standard, deviceName: Host.current().localizedName ?? "Mac"))
    }

    init(fleet: Fleet, linger: Duration = .seconds(60)) {
        self.fleet = fleet
        self.linger = linger
        fleet.showsOverview = false
    }

    // MARK: Windows

    func showOverview() {
        let controller = overview ?? FleetWindowController(coordinator: self)
        overview = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// `section` is what the machines were compared by. Without it an open window stays as it was.
    func open(_ machine: RemoteMachine, section: MachineSection? = nil) {
        if let controller = windows[machine.id] {
            if let section { controller.show(section) }
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = MainWindowController(machine: machine, fleet: fleet)
        windows[machine.id] = controller
        controller.fleetCoordinator = { [weak self] in self }
        controller.onVisibility = { [weak self] in self?.updateActivity() }
        controller.onClose = { [weak self] in
            self?.updateActivity()
            self?.windows[machine.id] = nil
        }
        if let section { controller.show(section) }
        controller.showWindow(nil)
    }

    func overviewVisibility(_ focus: OverviewFocus?) {
        guard focus != visibleOverview else { return }
        visibleOverview = focus
        updateActivity()
    }

    func sidebarVisibility(_ focus: OverviewFocus?, owner: ObjectIdentifier) {
        guard visibleSidebars[owner] != focus else { return }
        visibleSidebars[owner] = focus
        updateActivity()
    }

    /// The sidebar draws history only in CPU and GPU mode. Its compact "All"
    /// view needs no charts, unlike the full Computers window.
    private func updateActivity() {
        let all = visibleOverview != nil || !visibleSidebars.isEmpty
        fleet.overviewShowsLoad = visibleOverview?.showsLoad == true ||
            visibleSidebars.values.contains { $0.sidebarChart != nil }
        fleet.showsOverview = all
        suspension?.cancel()
        suspension = nil
        if all || !fleet.opened.isEmpty { fleet.isActive = true }
        guard !all, fleet.isActive else { return }
        suspension = Task { [weak self, linger] in
            guard (try? await Task.sleep(for: linger)) != nil, let self else { return }
            if fleet.opened.isEmpty { fleet.isActive = false }
            else { fleet.closeIdleConnections() }
            suspension = nil
        }
    }

    func remove(_ machine: RemoteMachine) {
        windows[machine.id]?.close()
        fleet.remove(machine.id)
    }

    // MARK: Pairing

    /// A link from another program is only ever used after the person confirms it.
    func confirm(_ link: PairingLink) {
        showOverview()
        overview?.confirm(link)
    }
}

/// Installs the agent bundled with the app on this Mac.
enum LocalAgent {
    static var program: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["MEMORY_LENS_AGENT"] { return URL(fileURLWithPath: path) }
        #endif
        return Bundle.main.bundleURL.appending(path: "Contents/Helpers/Tyto Agent.app/Contents/MacOS/tyto-agent")
    }

    /// The agent that serves other devices, if this Mac has one.
    static var installed: URL? {
        ["\(NSHomeDirectory())/.local/bin/memory-lens-agent", "/usr/local/libexec/memory-lens-agent"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
    }

    static var installedItem: URL? {
        guard let program = installed else { return nil }
        if program.path.hasSuffix("/Tyto Agent.app/Contents/MacOS/tyto-agent") {
            return program.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        }
        return program
    }

    /// Whether macOS lets the disk worker of this app into all folders.
    static func hasDiskAccess() async -> Bool { await output(of: program, ["disk-worker", "access"])?.status == 0 }

    /// The same for the installed agent, which is another program to macOS and answers itself.
    static func agentHasDiskAccess() async -> Bool {
        guard let installed else { return false }
        return await output(of: installed, ["access", "status"])?.text.hasPrefix("full") == true
    }

    private static func output(of program: URL, _ arguments: [String]) async -> (status: Int32, text: String)? {
        await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = program
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus, text)
        }.value
    }

    /// Returns the link the agent printed.
    static func install() async throws -> PairingLink {
        let program = program
        return try await Task.detached {
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = program
            process.arguments = ["install"]
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let problem = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0, let link = PairingLink.inOutput(text) else {
                throw Failure(message: problem.isEmpty ? "Агент не запустился." : problem)
            }
            return link
        }.value
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
