import AppKit
import MemoryLensCore

@MainActor
final class DetailViewController: NSViewController {
    let processPanel = ProcessPanelView()
    private let backdrop = AmbientBackgroundView()
    private let ramCard = RAMCardView()
    private let swapCard = SwapCardView()
    let loadCard = LoadCardView()
    private var memoryLayout: [NSLayoutConstraint] = []
    private var loadLayout: [NSLayoutConstraint] = []
    private var memoryGlass: [NSView] = []
    private var loadGlass: NSView?
    private var section = MachineSection.memory

    override func loadView() {
        let ramGlass = GlassCard(content: ramCard)
        let swapGlass = GlassCard(content: swapCard)
        let processGlass = GlassCard(content: processPanel,
                                     padding: NSEdgeInsets(top: 16, left: 14, bottom: 12, right: 14))

        // One container: the glass panes share a single sampling pass instead of three.
        let stage = NSView()
        let loadGlass = GlassCard(content: loadCard)
        for glass in [ramGlass, swapGlass, loadGlass, processGlass] { stage.addSubview(glass) }
        memoryGlass = [ramGlass, swapGlass]
        self.loadGlass = loadGlass
        memoryLayout = [processGlass.topAnchor.constraint(equalTo: ramGlass.bottomAnchor, constant: 14)]
        loadLayout = [processGlass.topAnchor.constraint(equalTo: loadGlass.bottomAnchor, constant: 14)]
        NSLayoutConstraint.activate([
            loadGlass.topAnchor.constraint(equalTo: stage.topAnchor),
            loadGlass.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            loadGlass.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            ramGlass.topAnchor.constraint(equalTo: stage.topAnchor),
            ramGlass.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            swapGlass.topAnchor.constraint(equalTo: stage.topAnchor),
            swapGlass.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            swapGlass.leadingAnchor.constraint(equalTo: ramGlass.trailingAnchor, constant: 14),
            swapGlass.widthAnchor.constraint(equalToConstant: 270),
            swapGlass.heightAnchor.constraint(equalTo: ramGlass.heightAnchor),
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
        show(section)
    }

    /// Memory, CPU and GPU share this screen; the cards at the top differ.
    func show(_ section: MachineSection) {
        self.section = section
        guard isViewLoaded || !memoryLayout.isEmpty else { return }
        let isMemory = section == .memory
        let wanted = isMemory ? memoryLayout : loadLayout
        if wanted.first?.isActive != true {
            NSLayoutConstraint.deactivate(isMemory ? loadLayout : memoryLayout)
            NSLayoutConstraint.activate(wanted)
            memoryGlass.forEach { $0.isHidden = !isMemory }
            loadGlass?.isHidden = isMemory
        }
        if !isMemory { loadCard.show(section) }
        if let metric = section.metric { processPanel.setMetric(metric) }
    }

    func setTerms(_ terms: MemoryTerms) {
        ramCard.setTerms(terms)
        processPanel.setTerms(terms)
        swapCard.setTitle(terms.isLinux ? "Swap" : "Swap на SSD")
    }

    func update(system: SystemMemory?, latest: SystemMemory?, history: [SwapPoint]) {
        backdrop.pressure = latest?.pressure
        guard section == .memory else { return }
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
