import Foundation
import MemoryLensCore
import Observation

/// A fleet view only observes while visible. A burst of replies gets one redraw,
/// after scrolling stops. A pending notification must not restart a hidden view.
@MainActor
final class FleetObservation {
    private let key = UUID().uuidString
    private var revision = 0
    private var redraw: (() -> Void)?
    private var pending: Task<Void, Never>?

    var isActive: Bool { redraw != nil }

    func start(_ redraw: @escaping () -> Void) {
        guard !isActive else { return }
        self.redraw = redraw
        refresh()
    }

    func stop() {
        revision += 1
        pending?.cancel()
        pending = nil
        redraw = nil
    }

    func refresh() {
        guard let redraw else { return }
        pending?.cancel()
        pending = nil
        revision += 1
        let current = revision
        withObservationTracking(redraw) { [weak self] in
            Task { @MainActor in self?.schedule(current) }
        }
    }

    private func schedule(_ current: Int) {
        guard current == revision else { return }
        pending = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(150))) != nil, let self else { return }
            StillGate.shared.perform(key: key) { [weak self] in
                guard let self, self.revision == current else { return }
                self.refresh()
            }
        }
    }
}
