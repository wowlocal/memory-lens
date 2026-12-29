import AppKit
import LensWire
import MemoryLensCore

@MainActor
final class DetailViewController: NSViewController {
    // A CPU process list and a GPU process list may differ by hundreds
    // of rows. Never put one into the other's table, even for one frame.
    private let processHost = ProgramPanels()
    var configurePanel: ((ProcessPanelView) -> Void)?
    var processPanel: ProcessPanelView { processHost.panel(for: section, terms: terms, configure: configurePanel) }
    private let backdrop = AmbientBackgroundView()
    private lazy var ramCard = RAMCardView()
    private lazy var swapCard = SwapCardView()
    private var terms = MemoryTerms.mac
    let loadCard = LoadCardView()
    private let stage = NSView()
    private lazy var processGlass = GlassCard(content: processHost, padding: NSEdgeInsets(top: 16, left: 14, bottom: 12, right: 14))
    private var memoryGlass: [NSView] = []
    private var loadGlass: NSView?
    private var headerConstraint: NSLayoutConstraint?
    private var section = MachineSection.memory

    override func loadView() {
        stage.addSubview(processGlass)
        NSLayoutConstraint.activate([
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

    // Build the two types of header independently. The memory card has its
    // own grid of legends, which CPU and GPU would otherwise have to lay out.
    private func header(memory: Bool) -> NSView {
        if memory {
            if let ram = memoryGlass.first { return ram }
            ramCard.setTerms(terms)
            swapCard.setTitle(terms.isLinux ? "Swap" : "Swap на SSD")
            let ram = GlassCard(content: ramCard), swap = GlassCard(content: swapCard)
            stage.addSubview(ram)
            stage.addSubview(swap)
            NSLayoutConstraint.activate([
                ram.topAnchor.constraint(equalTo: stage.topAnchor),
                ram.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                swap.topAnchor.constraint(equalTo: stage.topAnchor),
                swap.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                swap.leadingAnchor.constraint(equalTo: ram.trailingAnchor, constant: 14),
                swap.widthAnchor.constraint(equalToConstant: 270),
                swap.heightAnchor.constraint(equalTo: ram.heightAnchor),
            ])
            memoryGlass = [ram, swap]
            return ram
        }
        if let loadGlass { return loadGlass }
        let load = GlassCard(content: loadCard)
        stage.addSubview(load)
        NSLayoutConstraint.activate([
            load.topAnchor.constraint(equalTo: stage.topAnchor),
            load.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            load.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
        ])
        loadGlass = load
        return load
    }

    /// Memory, CPU and GPU share this screen; the cards at the top differ.
    func show(_ section: MachineSection) {
        let isMemory = section == .memory
        let changesHeader = (self.section == .memory) != isMemory
        self.section = section
        guard isViewLoaded else { return }
        if changesHeader || headerConstraint == nil {
            let top = header(memory: isMemory)
            headerConstraint?.isActive = false
            headerConstraint = processGlass.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 14)
            headerConstraint?.isActive = true
            memoryGlass.forEach { $0.isHidden = !isMemory }
            loadGlass?.isHidden = isMemory
        }
        if !isMemory { loadCard.show(section) }
        processHost.display(processPanel)
    }

    func setTerms(_ terms: MemoryTerms) {
        self.terms = terms
        processHost.updateTerms(terms)
        if !memoryGlass.isEmpty {
            ramCard.setTerms(terms)
            swapCard.setTitle(terms.isLinux ? "Swap" : "Swap на SSD")
        }
    }

    func setProcessPermission(_ permission: ControlPermission?) {
        processHost.setProcessPermission(permission)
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

/// Keep the table, sort descriptors, selection and scroll offset together.
/// Allocate a panel only on the first visit and lay out only the visible one.
private final class ProgramPanels: NSView {
    private var panels: [MachineSection: ProcessPanelView] = [:]
    private weak var current: ProcessPanelView?

    func panel(for section: MachineSection, terms: MemoryTerms, configure: ((ProcessPanelView) -> Void)?) -> ProcessPanelView {
        if let panel = panels[section] { return panel }
        let panel = ProcessPanelView(frame: bounds)
        panel.setTerms(terms)
        if let metric = section.metric { panel.setMetric(metric) }
        configure?(panel)
        panels[section] = panel
        return panel
    }

    func display(_ panel: ProcessPanelView) {
        guard panel !== current else { return }
        current?.leaveSection()
        current?.isHidden = true
        if panel.superview == nil { addSubview(panel) }
        panel.isHidden = false
        current = panel
        needsLayout = true
    }

    func updateTerms(_ terms: MemoryTerms) {
        for panel in panels.values { panel.setTerms(terms) }
    }

    func setProcessPermission(_ permission: ControlPermission?) {
        for panel in panels.values { panel.remotePermission = permission }
    }

    override func layout() {
        super.layout()
        if let current, current.frame != bounds { current.frame = bounds }
    }
}

extension RAMCardView {
    enum Status { case live, stale, unavailable }
}
