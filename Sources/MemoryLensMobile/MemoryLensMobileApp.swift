#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

public struct MemoryLensMobileApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel()

    public init() {
        StillGate.shared.isTracking = { RunLoop.main.currentMode == .tracking }
    }

    public var body: some Scene {
        WindowGroup {
            StartView()
                .environment(model)
                // The app speaks Russian whatever the phone does, so its dates should too.
                .environment(\.locale, Locale(identifier: "ru_RU"))
                .onOpenURL { model.open($0) }
                // Nothing runs in the background: no connections, no traffic.
                .onChange(of: phase, initial: true) { model.fleet?.isActive = phase != .background }
                #if DEBUG
                .task { ScrollProbe.startIfWanted() }
                #endif
        }
    }
}

private struct StartView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if DEBUG
        // `MEMORY_LENS_FOLDER` opens a folder of the first machine, or with "" the machine itself,
        // so that a script can take pictures without touching the screen.
        if let path = ProcessInfo.processInfo.environment["MEMORY_LENS_FOLDER"], let fleet = model.fleet, let machine = fleet.machines.first {
            NavigationSplitView { Text(machine.name) } detail: {
                NavigationStack { if path.isEmpty { MachineView(machine: machine) } else { FolderView(machine: machine, path: path) } }
            }
            .environment(fleet)
        } else {
            RootView()
        }
        #else
        RootView()
        #endif
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var fleet: Fleet?
    private(set) var failure: String?
    /// A link waiting for the user to confirm it.
    var pendingLink: PairingLink?
    var alert: String?

    init() {
        do {
            let fleet = try Fleet(storage: .standard, deviceName: UIDevice.current.name)
            let saved = UserDefaults.standard.integer(forKey: Self.intervalKey)
            if saved > 0 { fleet.overviewInterval = saved }
            self.fleet = fleet
        } catch {
            failure = error.localizedDescription
        }
        #if DEBUG
        // Lets a simulator test pair without the system's "open this link" question.
        if let fleet, let text = ProcessInfo.processInfo.environment["MEMORY_LENS_PAIR"], let link = PairingLink(text),
           fleet.machine(Hex.encode(link.host.key)) == nil {
            fleet.isActive = true
            Task {
                do { try await fleet.pair(link) } catch { alert = error.fleetDescription }
            }
        }
        #endif
    }

    private static let intervalKey = "overviewInterval"

    var interval: Int {
        get { fleet?.overviewInterval ?? 5 }
        set {
            fleet?.overviewInterval = newValue
            UserDefaults.standard.set(newValue, forKey: Self.intervalKey)
        }
    }

    func open(_ url: URL) {
        if let link = PairingLink(url.absoluteString) {
            pendingLink = link
        } else {
            alert = "Это не ссылка привязки Memory Lens, или она скопирована не полностью."
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            if let fleet = model.fleet {
                FleetView().environment(fleet)
            } else {
                ContentUnavailableView("Не удалось открыть ключ устройства", systemImage: "key.slash",
                                       description: Text(model.failure ?? ""))
            }
        }
        .alert("Memory Lens", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(model.alert ?? "")
        }
    }
}
#endif
