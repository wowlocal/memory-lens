import Foundation

/// Keeps new readings back while a list is moving, and lets them through when it stands still.
/// Nobody can read a number that changes under a finger, but everybody sees a late frame.
@MainActor
package final class StillGate {
    package static let shared = StillGate()

    /// A list that is dragged for longer is given a reading in between.
    private let patience: TimeInterval
    private var waiting: [(key: String?, work: () -> Void)] = []
    private var since: TimeInterval = 0

    package init(patience: TimeInterval = 10) { self.patience = patience }

    /// Told by whoever sees a list move.
    package var isMoving = false { didSet { if !isMoving { open() } } }
    /// Asked at every reading. SwiftUI does not tell when a `List` moves, but iOS runs the main
    /// loop in a mode of its own from the first touch until the list has come to rest.
    package var isTracking: () -> Bool = { false }
    package var isHolding: Bool { !waiting.isEmpty }

    /// With a `key`, only the last piece of work of that name is kept.
    package func perform(key: String? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime, _ work: @escaping () -> Void) {
        let isTracking = isTracking()
        guard isMoving || isTracking else {
            // A reading can beat the default-mode callback when a drag ends. Never let an
            // older queued snapshot overwrite that new one. History points stay in order.
            if !waiting.isEmpty {
                if let key { waiting.removeAll { $0.key == key } }
                open()
            }
            return work()
        }
        if waiting.isEmpty {
            since = now
            // Runs as soon as the loop is back in its usual mode.
            if isTracking { RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { if !self.isMoving { self.open() } } } }
        }
        if let key { waiting.removeAll { $0.key == key } }
        waiting.append((key, work))
        if now - since >= patience { open() }
    }

    private func open() {
        let ready = waiting
        waiting = []
        ready.forEach { $0.work() }
    }
}
