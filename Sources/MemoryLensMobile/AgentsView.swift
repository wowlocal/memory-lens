#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import Observation
import SwiftUI

extension CodingAgent {
    static func color(of id: String) -> Color {
        switch CodingAgent(rawValue: id) {
        case .claude: .orange
        case .codex: .teal
        case .gemini: .blue
        case .cursor: .purple
        case .openCode: .green
        case .copilot: .indigo
        case .droid: .pink
        case .aider: .mint
        case nil: .gray
        }
    }
}

/// Which coding agent works on what, what it uses and what it holds. A phone only looks: leases
/// are taken and given back on the computer itself.
struct AgentsSection: View {
    let machine: RemoteMachine
    /// Adding up all the processes belongs to a new reading, not to every redraw.
    @State private var board: WorkBoard?
    @State private var total: UInt64?

    var body: some View {
        Group {
            if let problem = machine.workProblem {
                Section { Text(problem).foregroundStyle(.secondary) }
            } else if let board {
                if board.isEmpty { quiet } else { sections(board) }
            } else if machine.problem == nil {
                Section { HStack { ProgressView(); Text("Ищем агентов…").foregroundStyle(.secondary) } }
            }
        }
        .task(id: machine.id) {
            // Read the two streams together, outside the body. An unrelated PID
            // changing must not ask SwiftUI to lay out all the sections again.
            for await (work, reading, ram) in Observations({ (machine.work, machine.snapshot, machine.memory?.physical.total) }) {
                guard let work, let reading else { continue }
                guard let new = await WorkBoard.make(work, snapshot: reading), !Task.isCancelled else { return }
                if total != ram { total = ram }
                if new != board { board = new }
            }
        }
    }

    private var quiet: some View {
        Section {
            ContentUnavailableView {
                Label("Сейчас агентов нет", systemImage: MachineSection.agents.symbol)
            } description: {
                Text("Здесь появятся Claude Code, Codex, Gemini CLI и другие: сколько памяти занимает каждый, какие порты и симуляторы у него и над чем он работает.")
            }
        }
    }

    @ViewBuilder private func sections(_ board: WorkBoard) -> some View {
        Section { WorkSummary(board: board, machine: machine.name, total: total) }
        if !board.agents.isEmpty {
            Section {
                ForEach(board.agents) { AgentRow(agent: $0).equatable() }
            } header: {
                Text("Агенты")
            } footer: {
                Text("Загрузка считается по процессам на этом компьютере. Прочерк означает, что замера нет. Если агент не назвал задачу, показана его папка.")
            }
        }
        Section {
            ForEach(board.resources) { ResourceRow(resource: $0).equatable() }
            if board.resources.isEmpty { Text("Нет активных аренд, симуляторов или портов агентов").foregroundStyle(.secondary) }
        } header: {
            Text("Общие ресурсы")
        } footer: {
            Text("Симуляторы и открытые агентами порты видны автоматически. Аренда появляется, когда агент запрашивает её на том компьютере, где работает.")
        }
        if !board.leftovers.isEmpty {
            Section("Осталось без агента") { ForEach(board.leftovers) { AgentRow(agent: $0).equatable() } }
        }
        if board.isLimited {
            Section { Text("Часть агентов запущена другим пользователем: их папки и аренды отсюда не видны.").font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

private struct WorkSummary: View {
    let board: WorkBoard
    let machine: String
    let total: UInt64?

    var body: some View {
        let parts = (board.agents + board.leftovers).map { ($0.memory, CodingAgent.color(of: $0.kind).opacity($0.state == .running ? 1 : 0.5)) } + [(board.deviceMemory, Color.gray.opacity(0.7))]
        let whole = max(1, total ?? 0, parts.reduce(0) { $0 + $1.0 })
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Память агентов").font(.subheadline).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(Format.bytes(board.agentMemory)).font(.title.weight(.semibold)).monospacedDigit()
                        if let total { Text("из \(Format.bytes(total))").font(.subheadline).foregroundStyle(.secondary) }
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                CopyButton(title: "Скопировать сводку") { board.summary(machine: machine) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Скопировать сводку")
            }
            GeometryReader { area in
                HStack(spacing: 0) {
                    ForEach(parts.indices, id: \.self) { index in
                        let width = area.size.width * CGFloat(parts[index].0) / CGFloat(whole)
                        parts[index].1.frame(width: max(0, width - (width > 4 ? 2 : 0))).padding(.trailing, width > 4 ? 2 : 0)
                    }
                }
            }
            .frame(height: 14).background(Color(.quaternarySystemFill)).clipShape(.capsule).accessibilityHidden(true)
            if board.deviceMemory > 0 {
                Text("Симуляторы и эмуляторы занимают ещё \(Format.bytes(board.deviceMemory))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.vertical, 6)
    }
}

private struct WorkCopyButtons: View {
    let actions: [WorkCopy]

    var body: some View {
        ForEach(actions, id: \.title) { action in
            CopyButton(title: action.title, symbol: action.symbol) { action.text() }
        }
    }
}

private struct AgentRow: View, Equatable {
    let agent: WorkBoard.Agent

    var body: some View {
        WorkRow(symbol: CodingAgent.symbol(of: agent.kind), color: CodingAgent.color(of: agent.kind), title: agent.title, subtitle: agent.subtitle,
                memory: agent.memory, load: agent.load, isDim: agent.state != .running) {
            if !agent.details.isEmpty { Text(agent.details).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            ForEach(agent.parts) { part in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "scope").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
                    Text("\(Text(part.task).fontWeight(.medium))  \(Text(part.detail).foregroundStyle(.secondary))").font(.caption).monospacedDigit()
                }
            }
            if !agent.holds.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { tags }
                    VStack(alignment: .leading, spacing: 5) { tags }
                }
            }
        }
        .contextMenu { WorkCopyButtons(actions: agent.copyActions) }
    }

    private var tags: some View {
        ForEach(agent.holds, id: \.self) { holding in
            Label(holding.title, systemImage: holding.symbol).font(.caption.weight(.medium)).labelStyle(TagStyle()).lineLimit(1)
        }
    }
}

private struct ResourceRow: View, Equatable {
    let resource: WorkBoard.Resource

    var body: some View {
        WorkRow(symbol: resource.symbol, color: resource.users.isEmpty ? .gray : Palette.anonymous, title: resource.title, subtitle: resource.name,
                memory: resource.memory, load: resource.load, isDim: resource.users.isEmpty) {
            ForEach(resource.users) { line($0, CodingAgent.symbol(of: $0.kind), CodingAgent.color(of: $0.kind), $0.detail()) }
            ForEach(resource.waiting) { line($0, "hourglass", .secondary, $0.detail(isWaiting: true)) }
            if resource.users.isEmpty, resource.waiting.isEmpty { Text("Кто использует, неизвестно").font(.caption).foregroundStyle(.secondary) }
        }
        .contextMenu { WorkCopyButtons(actions: resource.copyActions) }
    }

    private func line(_ user: WorkBoard.User, _ symbol: String, _ color: Color, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption2.weight(.semibold)).foregroundStyle(color).frame(width: 16)
            Text("\(Text(user.who).fontWeight(.medium))  \(Text(detail).foregroundStyle(.secondary))").font(.caption)
        }
    }
}

private struct WorkRow<Details: View>: View {
    let symbol: String
    let color: Color
    let title: String
    let subtitle: String
    let memory: UInt64?
    let load: String
    let isDim: Bool
    @ViewBuilder let details: Details

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(color)
                .frame(width: 34, height: 34).background(color.opacity(0.18), in: .rect(cornerRadius: 9)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(.body.weight(.semibold)).lineLimit(2)
                        Spacer(minLength: 8)
                        if let memory { Text(Format.bytes(memory)).font(.body.weight(.medium)).monospacedDigit() }
                    }
                    .foregroundStyle(isDim ? .secondary : .primary)
                    if !subtitle.isEmpty { Text(subtitle).lineLimit(1).truncationMode(.middle) }
                    if !load.isEmpty { Text(load).monospacedDigit() }
                }
                .font(.caption).foregroundStyle(.secondary)
                details
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct TagStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.foregroundStyle(Palette.anonymous).imageScale(.small)
            configuration.title
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Palette.anonymous.opacity(0.16), in: .capsule)
    }
}
#endif
