import AppKit
import MemoryLensCore

@MainActor
final class ProcessChainView: NSView {
    var onNavigate: ((Int32) -> Void)?
    var onInspect: ((Int32) -> Void)?

    private let path = NSPathControl()
    private let detailsButton = NSButton()
    private var displayedNodes: [ProcessSnapshot.ChainNode] = []

    var inspectionAnchor: NSView { detailsButton.isHidden ? self : detailsButton }

    override init(frame: NSRect) {
        super.init(frame: frame)
        path.pathStyle = .standard
        path.isEditable = false
        path.backgroundColor = .clear
        path.controlSize = .small
        path.font = .systemFont(ofSize: 11)
        path.placeholderString = "Выберите процесс"
        path.target = self
        path.action = #selector(navigate(_:))
        path.setDraggingSourceOperationMask([], forLocal: true)
        path.setDraggingSourceOperationMask([], forLocal: false)
        path.setAccessibilityLabel("Цепочка родителей выбранного процесса")
        path.toolTip = "Нажмите на родителя, чтобы перейти к нему, или на последний PID, чтобы открыть сведения о процессе."
        path.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailsButton.isBordered = false
        detailsButton.image = Icons.symbol("info.circle", size: 13)
        detailsButton.imagePosition = .imageOnly
        detailsButton.imageScaling = .scaleProportionallyDown
        detailsButton.contentTintColor = .secondaryLabelColor
        detailsButton.toolTip = "Сведения о выбранном процессе"
        detailsButton.setAccessibilityLabel("Сведения о выбранном процессе")
        detailsButton.target = self
        detailsButton.action = #selector(inspectSelected)
        detailsButton.isHidden = true
        let label = NSTextField.label("Цепочка процессов", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let row = NSStackView(views: [label, path, detailsButton, NSView()])
        row.alignment = .centerY
        row.spacing = 10
        row.setCustomSpacing(2, after: path)
        pinned(row, insets: NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            detailsButton.widthAnchor.constraint(equalToConstant: 24),
            detailsButton.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ nodes: [ProcessSnapshot.ChainNode], multipleSelection: Bool = false) {
        path.placeholderString = multipleSelection ? "Выберите одну строку" : "Выберите процесс"
        guard displayedNodes != nodes else { return }
        displayedNodes = nodes
        detailsButton.isHidden = nodes.isEmpty
        path.pathItems = nodes.map { node in
            let item = NSPathControlItem()
            if let name = node.name {
                item.title = "\(name) · \(node.pid)"
            } else {
                item.title = "PID \(node.pid) · нет данных"
            }
            return item
        }
    }

    @objc private func navigate(_ sender: NSPathControl) {
        guard let item = sender.clickedPathItem,
              let index = sender.pathItems.firstIndex(where: { $0.title == item.title }),
              displayedNodes.indices.contains(index), displayedNodes[index].name != nil else { return }
        let pid = displayedNodes[index].pid
        if index == displayedNodes.count - 1 { onInspect?(pid) }
        else { onNavigate?(pid) }
    }

    @objc private func inspectSelected() {
        guard let pid = displayedNodes.last?.pid else { return }
        onInspect?(pid)
    }
}
