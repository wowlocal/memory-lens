import AppKit
import MemoryLensCore

@MainActor
final class DetailViewController: NSViewController {
    let processPanel = ProcessPanelView()
    private let backdrop = AmbientBackgroundView()
    private let ramCard = RAMCardView()
    private let swapCard = SwapCardView()

    override func loadView() {
        let ramGlass = GlassCard(content: ramCard)
        let swapGlass = GlassCard(content: swapCard)
        let processGlass = GlassCard(content: processPanel,
                                     padding: NSEdgeInsets(top: 16, left: 14, bottom: 12, right: 14))

        // One container: the glass panes share a single sampling pass instead of three.
        let stage = NSView()
        for glass in [ramGlass, swapGlass, processGlass] { stage.addSubview(glass) }
        NSLayoutConstraint.activate([
            ramGlass.topAnchor.constraint(equalTo: stage.topAnchor),
            ramGlass.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            swapGlass.topAnchor.constraint(equalTo: stage.topAnchor),
            swapGlass.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            swapGlass.leadingAnchor.constraint(equalTo: ramGlass.trailingAnchor, constant: 14),
            swapGlass.widthAnchor.constraint(equalToConstant: 270),
            swapGlass.heightAnchor.constraint(equalTo: ramGlass.heightAnchor),
            processGlass.topAnchor.constraint(equalTo: ramGlass.bottomAnchor, constant: 14),
            processGlass.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            processGlass.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            processGlass.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
        ])

        let container = NSGlassEffectContainerView()
        container.spacing = 0
        container.contentView = stage
        container.translatesAutoresizingMaskIntoConstraints = false

        backdrop.addSubview(container)
        let safe = backdrop.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            container.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            container.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            container.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),
        ])
        view = backdrop
    }

    func setTerms(_ terms: MemoryTerms) {
        ramCard.setTerms(terms)
        processPanel.setTerms(terms)
        swapCard.setTitle(terms.isLinux ? "Swap" : "Swap на SSD")
    }

    func update(system: SystemMemory?, latest: SystemMemory?, history: [SwapPoint]) {
        backdrop.pressure = latest?.pressure
        if let latest {
            ramCard.update(latest.physical)
            swapCard.update(used: latest.swapUsed, history: history, uptime: latest.uptime)
        }
        ramCard.setStatus(system == nil ? (latest == nil ? .unavailable : .stale) : .live)
    }
}

extension RAMCardView {
    enum Status { case live, stale, unavailable }
}
