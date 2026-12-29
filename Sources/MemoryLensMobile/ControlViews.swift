#if os(iOS)
import SwiftUI
import LensWire
import MemoryLensCore
import MemoryLensFleet

/// The host is the only place that can approve. A pending code can be checked
/// in the local dialog or with tyto-agent control list.
struct PermissionSheet: View {
    let machine: RemoteMachine
    var asking: ControlScope?
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var sending: Set<ControlScope> = []
    @State private var copied: String?
    @State private var copyCount = 0

    var body: some View {
        NavigationStack {
            List {
                ForEach(ControlScope.allCases, id: \.self) { scope in
                    Section {
                        if let permission = machine.control?[scope] {
                            Label(scope.title, systemImage: scope == .processes ? "xmark.circle" : "trash").font(.headline)
                            Text(permission.label).textSelection(.enabled).monospacedDigit()
                            if permission == .off || permission == .denied {
                                Button(permission == .denied ? "Запросить снова" : "Запросить доступ") { Task { await send(scope) } }
                                    .disabled(sending.contains(scope))
                            }
                            if case let .pending(code) = permission {
                                Menu {
                                    ForEach(ApprovalCommand.allCases, id: \.self) { kind in
                                        if kind == .code { Divider() }
                                        Button(kind.title, systemImage: kind.symbol) {
                                            guard machine.isOnline, machine.control?[scope] == .pending(code: code),
                                                  let value = kind.text(for: machine.control?[scope]) else { return }
                                            UIPasteboard.general.string = value
                                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                                            copied = code
                                            copyCount &+= 1
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Label(copied == code ? "Скопировано" : "Скопировать команду",
                                              systemImage: copied == code ? "checkmark" : "terminal")
                                        Spacer()
                                        Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                                            .accessibilityHidden(true)
                                    }
                                    .contentShape(Rectangle())
                                }
                            }
                            if scope == .files, let folder = machine.control?.folder {
                                Text(folder).font(.footnote).textSelection(.enabled)
                            }
                        }
                    } footer: { Text(scope.purpose) }
                }
                Section {
                    Text("Запрос действует 10 минут. На «\(machine.name)» сверьте код и вставьте команду в терминал. Выберите папку по номеру и подтвердите доступ отдельно. На Mac нажмите щит в строке меню. Пароль в Tyto вводить не нужно.")
                        .font(.footnote).textSelection(.enabled)
                    if let problem { Text(problem).foregroundStyle(.red) }
                    if machine.control == nil { Text("Нет связи с агентом.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Права управления")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
        }
        .task { if let asking, machine.control?[asking] == .off || machine.control?[asking] == .denied { await send(asking) } }
        .task(id: copyCount) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { copied = nil }
        }
    }

    private func send(_ scope: ControlScope) async {
        guard sending.insert(scope).inserted else { return }
        defer { sending.remove(scope) }
        problem = nil
        do { try await machine.askForControl(scope) }
        catch { problem = ControlFailure.message(error) }
    }
}

struct ProcessSelection: Identifiable {
    let id = UUID()
    let name: String
    let targets: [ProcessTarget]
    let skipped: Int

    init(_ name: String, processes: [ProcessMemory]) {
        self.name = name
        targets = processes.compactMap(\.controlTarget)
        skipped = processes.count - targets.count
    }
}

struct TerminationSheet: View {
    let machine: RemoteMachine
    let selection: ProcessSelection
    @Environment(\.dismiss) private var dismiss
    @State private var running: [ProcessTarget]?
    @State private var problem: String?
    @State private var sending = false
    @State private var done = false
    @State private var forceConfirmation = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Компьютер", value: machine.name)
                    LabeledContent("Программа", value: selection.name)
                    LabeledContent("Процессы", value: Format.count(targets.count))
                    Text(targets.map { String($0.pid) }.joined(separator: ", ")).font(.caption.monospaced()).textSelection(.enabled)
                    if selection.skipped > 0 { Text("Недоступны и будут пропущены — \(selection.skipped).") }
                } footer: { Text("Несохранённые данные могут быть потеряны.") }
                if let problem { Text(problem).foregroundStyle(.red) }
                if sending { ProgressView("Ждём ответ от агента…") }
                else if !done, !targets.isEmpty, machine.control?.processes.granted == true {
                    if running == nil {
                        Button("Завершить", role: .destructive) { Task { await perform(force: false) } }
                    }
                    Button("Завершить принудительно…", role: .destructive) { forceConfirmation = true }
                } else if !done {
                    Text("Нет доступных процессов. Проверьте права и обновите список.")
                }
            }
            .navigationTitle("Завершить процессы?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(done ? "Готово" : "Отменить") { dismiss() }.disabled(sending) }
            .confirmationDialog("Завершить принудительно на «\(machine.name)»?", isPresented: $forceConfirmation, titleVisibility: .visible) {
                Button("Завершить принудительно", role: .destructive) { Task { await perform(force: true) } }
                Button("Отменить", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(sending)
    }

    private var targets: [ProcessTarget] { running ?? selection.targets }

    private func perform(force: Bool) async {
        guard !sending, !done, !targets.isEmpty else { return }
        sending = true
        defer { sending = false }
        do {
            let results = try await machine.terminate(targets, force: force)
            let failures = results.filter { $0.value != .exited }.sorted { $0.key < $1.key }
            guard !failures.isEmpty else { return dismiss() }
            running = targets.filter { results[$0.pid] == .running }
            done = force || running?.isEmpty == true
            problem = failures.prefix(12).map { "PID \($0.key) · \($0.value.explanation)" }.joined(separator: "\n")
        } catch { problem = ControlFailure.message(error); done = true }
    }
}

struct FileSelection: Identifiable {
    let id = UUID()
    let path: String
    let folder: Bool
}

struct DeletionSheet: View {
    let machine: RemoteMachine
    let item: FileSelection
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var preview: DeletionPreview?
    @State private var remaining: Int?
    @State private var problem: String?
    @State private var committing = false
    @State private var timer: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Компьютер", value: machine.name)
                    Text(item.path).textSelection(.enabled)
                    if let preview {
                        LabeledContent("Размер", value: Format.diskBytes(preview.bytes))
                        if preview.folder { LabeledContent("Объектов внутри", value: String(preview.items - 1)) }
                    } else if problem == nil { ProgressView("Проверяем содержимое…") }
                } footer: { Text("Удаление без Корзины. После подтверждения есть 4 секунды на отмену.") }
                if let problem { Text(problem).foregroundStyle(.red) }
                else if committing { ProgressView("Удаляем…") }
                else if let remaining {
                    Text("Удаление через \(remaining) с").font(.title2.monospacedDigit()).foregroundStyle(.red)
                    Button("Отменить удаление") { cancel() }
                } else if let preview {
                    Button("Удалить навсегда", role: .destructive) { begin(preview) }
                }
            }
            .navigationTitle(item.folder ? "Удалить папку целиком?" : "Удалить файл?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(problem == nil ? "Отменить" : "Закрыть") { cancel() }.disabled(committing) }
        }
        .interactiveDismissDisabled(committing)
        .onDisappear { timer?.cancel() }
        .onChange(of: phase) { if phase != .active, !committing { cancel() } }
        .task {
            do {
                let latest = try await machine.deletionPreview(path: item.path)
                guard latest.folder == item.folder, latest.items > 0 else { throw ControlFailure.changed }
                preview = latest
            } catch { problem = ControlFailure.message(error) }
        }
    }

    private func cancel() {
        guard !committing else { return }
        timer?.cancel()
        dismiss()
    }

    private func begin(_ preview: DeletionPreview) {
        guard timer == nil, phase == .active else { return }
        timer = Task {
            for second in (1...DeletionPreview.countdown).reversed() {
                remaining = second
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled, phase == .active else { return }
            committing = true
            defer { committing = false; refresh() }
            do { try await machine.delete(preview); dismiss() }
            catch { problem = ControlFailure.message(error) }
        }
    }
}
#endif
