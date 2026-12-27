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
    private var visibleOwners: Set<String> = []
    private var suspension: Task<Void, Never>?

    /// Hidden windows stop their streams at once; the connections stay a little longer, so that
    /// switching between windows does not reconnect everything.
    private static let linger: Duration = .seconds(60)

    init() throws {
        fleet = try Fleet(storage: .standard, deviceName: Host.current().localizedName ?? "Mac")
        fleet.showsOverview = false
    }

    // MARK: Windows

    func showOverview() {
        let controller = overview ?? FleetWindowController(coordinator: self)
        overview = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func open(_ machine: RemoteMachine) {
        if let controller = windows[machine.id] {
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = MainWindowController(machine: machine, fleet: fleet)
        windows[machine.id] = controller
        controller.onVisibility = { [weak self] in self?.setVisible($0, owner: machine.id) }
        controller.onClose = { [weak self] in
            self?.setVisible(false, owner: machine.id)
            self?.windows[machine.id] = nil
        }
        controller.showWindow(nil)
    }

    func overviewVisibility(_ isVisible: Bool) {
        fleet.showsOverview = isVisible
        setVisible(isVisible, owner: "overview")
    }

    private func setVisible(_ isVisible: Bool, owner: String) {
        if isVisible { visibleOwners.insert(owner) } else { visibleOwners.remove(owner) }
        suspension?.cancel()
        if !visibleOwners.isEmpty {
            fleet.isActive = true
        } else if fleet.isActive {
            suspension = Task { [weak self] in
                guard (try? await Task.sleep(for: Self.linger)) != nil else { return }
                self?.fleet.isActive = false
            }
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
        return Bundle.main.bundleURL.appending(path: "Contents/Helpers/memory-lens-agent")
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
            let line = text.split(separator: "\n").first { $0.hasPrefix("memorylens://") }
            guard process.terminationStatus == 0, let line, let link = PairingLink(String(line)) else {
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
