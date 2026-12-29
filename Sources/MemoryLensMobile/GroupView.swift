#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// The processes of one program. Details of a process are asked for only when it is tapped.
struct GroupView: View {
    let machine: RemoteMachine
    let groupID: ProcessGroup.ID
    @State private var sort = ProcessSortKey.physical
    @State private var inspected: ProcessMemory?
    @State private var ending: ProcessSelection?
    @State private var showsControl = false

    var body: some View {
        let group = machine.snapshot?.groups.first { $0.id == groupID }
        List {
            if let group {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        if let path = group.kind.path {
                            Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        HStack(alignment: .top, spacing: 24) {
                            Stat(title: "В RAM", value: Format.bytes(group.physical))
                            Stat(title: "Пик", value: Format.bytes(machine.peaks[group.id]))
                            Stat(title: machine.terms.compressedColumn, value: Format.bytes(machine.terms.secondary.value(group)))
                            Stat(title: "CPU", value: group.cpu.percent)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text("CPU считается в долях одного ядра. Пик отсчитывается с подключения.")
                }
                Section(Format.processes(group.processes.count)) {
                    ForEach(MemoryQuery.processes(in: group, sort: sort)) { process in
                        Button { inspected = process } label: { ProcessRow(process: process, terms: machine.terms) }
                            .foregroundStyle(.primary)
                            .contextMenu {
                                CopyProcessButtons(machine: machine, process: process)
                                termination(process.name, processes: [process], group: false)
                            }
                    }
                }
            } else {
                ContentUnavailableView("Программа завершилась", systemImage: "moon.zzz")
            }
        }
        .holdReadingsWhileScrolling()
        .navigationTitle(group?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let group {
                if machine.control != nil, !group.processes.isEmpty {
                    Menu("Управление", systemImage: "ellipsis.circle") {
                        termination(group.name, processes: group.processes, group: true)
                    }
                }
                Menu("Скопировать", systemImage: "doc.on.doc") {
                    CopyProgramButtons(machine: machine, id: groupID, name: group.name, path: group.kind.path)
                }
            }
            Menu("Сортировка", systemImage: "arrow.up.arrow.down") {
                Picker("Сортировка", selection: $sort) {
                    Text("В RAM").tag(ProcessSortKey.physical)
                    Text(machine.terms.compressedColumn).tag(machine.terms.secondary.sortKey)
                    Text("CPU").tag(ProcessSortKey.cpu)
                    Text("Имя").tag(ProcessSortKey.name)
                    Text("PID").tag(ProcessSortKey.pid)
                }
            }
        }
        .sheet(item: $inspected) { ProcessInspectorView(machine: machine, process: $0) }
        .sheet(isPresented: $showsControl) { PermissionSheet(machine: machine, asking: .processes) }
        .sheet(item: $ending) { TerminationSheet(machine: machine, selection: $0) }
    }

    @ViewBuilder private func termination(_ name: String, processes: [ProcessMemory], group: Bool) -> some View {
        if let access = machine.control?.processes {
            if access.granted {
                Button(group ? "Завершить группу…" : "Завершить процесс…", systemImage: "xmark.circle", role: .destructive) {
                    ending = ProcessSelection(name, processes: processes)
                }
            } else {
                Button(access == .off ? "Запросить право завершать процессы…" : access.actionTitle, systemImage: "lock") {
                    showsControl = true
                }
            }
        }
    }
}

struct ProcessRow: View {
    let process: ProcessMemory
    let terms: MemoryTerms

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(process.name).lineLimit(1).truncationMode(.middle)
                Text("PID \(String(process.id))" + (process.cpu.map { _ in " · CPU \(process.cpu.percent)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.bytes(process.physical)).fontWeight(.medium)
                if let second = terms.secondary.value(process), second > 0 {
                    Text("\(terms.compressedColumn.lowercased()) \(Format.bytes(second))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .monospacedDigit()
        .contentShape(.rect)
    }
}

struct CopyProcessButtons: View {
    let machine: RemoteMachine
    let process: ProcessMemory

    var body: some View {
        CopyButton(title: "Скопировать путь") {
            if let path = process.executablePath { return path }
            return await machine.inspect(process.id)?.path
        }
        CopyButton(title: "Скопировать PID", symbol: "number") { String(process.id) }
        CopyButton(title: "Скопировать сведения", symbol: "list.bullet") { process.listing }
        CopyButton(title: "Скопировать название", symbol: "textformat") { process.name }
    }
}

struct ProcessInspectorView: View {
    let machine: RemoteMachine
    let process: ProcessMemory
    @Environment(\.dismiss) private var dismiss
    @State private var details: ProcessDetails?
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("PID", String(process.id))
                    if let chain = machine.snapshot?.processChain(for: process.id), chain.count > 1 {
                        row("Цепочка запуска", chain.map { $0.name ?? "PID \($0.pid)" }.joined(separator: " → "))
                    }
                    row("В RAM", Format.bytes(process.physical))
                    row(machine.terms.compressedColumn, Format.bytes(machine.terms.secondary.value(process)))
                    row(machine.terms.isLinux ? "Вместе со swap" : "След, как в «Мониторинге системы»", Format.bytes(process.footprint))
                }
                Section {
                    if let details {
                        row("Исполняемый файл", details.path)
                        row("Запущен", details.startedAt.map {
                            Date(timeIntervalSince1970: Double($0) / 1000).formatted(
                                .dateTime.day().month().year().hour().minute().second().locale(Locale(identifier: "ru_RU")))
                        })
                        row("Потоки", details.threads.map { String($0) })
                        row("В RAM, с общими страницами", details.resident.map { Format.bytes($0) })
                        row("В RAM, доля общих поделена", details.proportional.map { Format.bytes($0) })
                        row("UID", details.user.map { String($0) })
                        row("Роль", details.options.role?.rawValue)
                        row("Подтип", details.options.utilitySubtype)
                        row("Папка профиля", details.options.browserProfile)
                        row("Порт отладки", details.options.debuggingPort.map { $0 == 0 ? "Автовыбор" : String($0) })
                    } else if isLoading {
                        HStack { ProgressView(); Text("Запрашиваем у компьютера…").foregroundStyle(.secondary) }
                    } else {
                        Text("Сведения недоступны: процесс завершился или компьютер не ответил.").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(process.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Скопировать", systemImage: "doc.on.doc") { CopyProcessButtons(machine: machine, process: process) }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            details = await machine.inspect(process.id)
            isLoading = false
        }
    }

    @ViewBuilder private func row(_ title: String, _ value: String?) -> some View {
        if let value {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).textSelection(.enabled).monospacedDigit()
            }
        }
    }
}
#endif
