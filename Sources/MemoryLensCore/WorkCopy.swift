import LensWire

/// Both menus capture the displayed reading. Format long lists only on a copy action.
@MainActor
package struct WorkCopy {
    package let title: String
    package let symbol: String
    package let text: @MainActor () -> String

    init(_ title: String, _ symbol: String = "doc.on.doc", text: @escaping @MainActor () -> String) {
        self.title = title
        self.symbol = symbol
        self.text = text
    }
}

@MainActor
extension WorkBoard.Agent {
    package var copyActions: [WorkCopy] {
        var actions = [WorkCopy("Скопировать сведения") { listing }]
        if !folder.isEmpty { actions.append(WorkCopy("Скопировать путь", "folder") { folder }) }
        if let pid { actions.append(WorkCopy("Скопировать PID", "number") { String(pid) }) }
        actions.append(WorkCopy(task == nil ? "Скопировать название" : "Скопировать задачу", "textformat") { task ?? title })
        if !members.isEmpty {
            actions.append(WorkCopy("Скопировать список процессов", "list.bullet") {
                ([heading] + orderedMembers.map(\.listing)).joined(separator: "\n")
            })
        }
        if members.count > 1 {
            actions.append(WorkCopy("Скопировать PID процессов", "number") {
                orderedMembers.map { String($0.id) }.joined(separator: " ")
            })
        }
        if !ports.isEmpty {
            actions.append(WorkCopy("Скопировать порты", "network") { ports.map(String.init).joined(separator: " ") })
        }
        return actions
    }

    private var orderedMembers: [ProcessMemory] {
        members.sorted { lhs, rhs in
            let a = lhs.physical ?? lhs.footprint ?? 0, b = rhs.physical ?? rhs.footprint ?? 0
            return a == b ? lhs.id < rhs.id : a > b
        }
    }

    private var heading: String {
        [title, subtitle].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    fileprivate var listing: String {
        var lines = [heading, "RAM \(Format.bytes(memory)) · \(load) · \(Format.processes(processes))"]
        if !programs.isEmpty {
            lines.append(programs.map { "\($0.name) \(Format.bytes($0.memory))" }.joined(separator: ", "))
        }
        if !portNames.isEmpty { lines.append("Порты " + portNames.joined(separator: ", ")) }
        lines += parts.map { "\($0.task) · \($0.detail)" }
        for item in holds {
            lines.append(item.title)
            if !item.note.isEmpty { lines.append(item.note) }
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
extension WorkBoard.Resource {
    package var copyActions: [WorkCopy] {
        if let buildPID {
            return [WorkCopy("Скопировать сведения") { listing },
                    WorkCopy("Скопировать PID", "number") { String(buildPID) }]
        }
        var actions = [WorkCopy("Скопировать сведения") { listing },
                       WorkCopy("Скопировать идентификатор", "tag") { resource.text }]
        if let port = resource.port {
            actions.append(WorkCopy("Скопировать порт", "number") { String(port) })
            if !name.isEmpty { actions.append(WorkCopy("Скопировать название", "textformat") { title }) }
        }
        if let detail = resource.detail, resource.kind == .simulator || resource.kind == .device {
            actions.append(WorkCopy("Скопировать UDID", "number") { detail })
        }
        return actions
    }

    fileprivate var listing: String {
        var lines = [title == resource.text || buildPID != nil ? title : "\(title) · \(resource.text)"]
        if buildPID != nil { lines.append(name) }
        if resource.port != nil, !name.isEmpty { lines.append(name) }
        if let memory { lines.append("RAM \(Format.bytes(memory)) · \(load)") }
        else if !load.isEmpty { lines.append(load) }
        lines += users.map { "\($0.who) · \($0.detail())" }
        lines += waiting.map { "\($0.who) · \($0.detail(isWaiting: true))" }
        if users.isEmpty && waiting.isEmpty { lines.append(unknownOwner) }
        return lines.joined(separator: "\n")
    }
}

@MainActor
extension WorkBoard {
    package func summary(machine: String) -> String {
        var sections = ["Агенты · \(machine)\nПамять агентов \(Format.bytes(agentMemory))"]
        if deviceMemory > 0 { sections[0] += "\nСимуляторы и эмуляторы \(Format.bytes(deviceMemory))" }
        sections += agents.map(\.listing)
        if !leftovers.isEmpty { sections += ["Осталось без агента"] + leftovers.map(\.listing) }
        if !resources.isEmpty { sections += ["Общие ресурсы"] + resources.map(\.listing) }
        if isLimited { sections.append("Папки и аренды других пользователей недоступны.") }
        return sections.joined(separator: "\n\n")
    }
}
