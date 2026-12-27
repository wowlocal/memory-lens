#if os(iOS) && DEBUG
import MemoryLensCore
import MemoryLensFleet
import SwiftUI
import UIKit

/// `MEMORY_LENS_SCROLL=1` scrolls what is on screen up and down for ten seconds while readings
/// keep coming, and prints how much of the time frames were late. For comparing two builds.
/// With `finger` it holds readings back as a real finger does; otherwise each one is drawn at once.
@MainActor
final class ScrollProbe: NSObject {
    private static var current: ScrollProbe?
    private var last: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private var times: [CFTimeInterval] = []
    private var late: CFTimeInterval = 0
    private weak var view: UIScrollView?
    private let started = CACurrentMediaTime()

    static func startIfWanted() {
        guard let mode = ProcessInfo.processInfo.environment["MEMORY_LENS_SCROLL"], current == nil else { return }
        let probe = ScrollProbe()
        current = probe
        let link = CADisplayLink(target: probe, selector: mode == "watch" ? #selector(watch) : #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
    }

    private var state = ""

    /// `watch` prints when a finger moves a list and when readings wait for it.
    @objc private func watch(_ link: CADisplayLink) {
        let now = "\(RunLoop.main.currentMode == .tracking ? "moving" : "still"), \(StillGate.shared.isHolding ? "holding" : "open")"
        if now != state { print("SCROLL \(String(format: "%.2f", CACurrentMediaTime() - started)) \(now)") }
        state = now
    }

    @objc private func step(_ link: CADisplayLink) {
        defer { last = link.timestamp }
        let age = CACurrentMediaTime() - started
        guard age > 6 else { return }
        guard age < 16 else {
            link.invalidate()
            return report(link.duration)
        }
        if view == nil {
            let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
            view = windows.flatMap { Self.scrollViews(in: $0) }.filter { $0.contentSize.height > $0.bounds.height + 40 }.max { $0.bounds.width * $0.contentSize.height < $1.bounds.width * $1.contentSize.height }
            return
        }
        guard let view else { return }
        StillGate.shared.isMoving = ProcessInfo.processInfo.environment["MEMORY_LENS_SCROLL"] == "finger"
        let frame = link.timestamp - last
        times.append(frame)
        if frame > link.duration * 1.5 { late += frame - link.duration }
        let top = -view.adjustedContentInset.top, bottom = max(top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        var y = view.contentOffset.y + direction * 2400 * link.duration
        if y >= bottom { (y, direction) = (bottom, -1) }
        if y <= top { (y, direction) = (top, 1) }
        view.contentOffset.y = y
    }

    private func report(_ frame: CFTimeInterval) {
        let total = times.reduce(0, +), worst = times.sorted().suffix(5).reversed().map { String(format: "%.0f", $0 * 1000) }
        print("SCROLL " + String(format: "hitches %.1f ms/s, late frames %d of %d, frame %.1f ms, worst ", late / max(total, 0.001) * 1000,
                                  times.count { $0 > frame * 1.5 }, times.count, frame * 1000) + worst.joined(separator: " ") + " ms, height \(Int(view?.contentSize.height ?? 0))")
        exit(0)
    }

    private static func scrollViews(in view: UIView) -> [UIScrollView] {
        [view as? UIScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
    }
}
#endif
