#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

/// What to do on the Mac so that its agent may read all folders.
struct DiskAccessView: View {
    let machine: RemoteMachine
    @Binding var lacksAccess: String
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var result: String?

    var body: some View {
        NavigationStack {
            List {
                Section { Text(DiskAccessSteps.why).foregroundStyle(.secondary) }
                Section("На «\(machine.name)»") {
                    step(1, "Откройте «Полный доступ к диску»", DiskAccessSteps.open)
                    step(2, "Добавьте агент", DiskAccessSteps.add)
                    Button { UIPasteboard.general.string = path } label: {
                        HStack {
                            Text(path).font(.footnote.monospaced()).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "doc.on.doc")
                        }
                    }
                    .accessibilityLabel("Скопировать путь к агенту")
                    step(3, "Включите переключатель memory-lens-agent", DiskAccessSteps.turnOn)
                }
                Section { Button("Проверить", action: check) } footer: { result.map { Text($0) } }
            }
            .navigationTitle("Доступ ко всем папкам")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
        }
        .onAppear { path = lacksAccess }
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: "\(number).circle.fill") }
    }

    private func check() {
        result = "Проверяем…"
        machine.browse("") { reply in
            guard case let .volumes(_, _, _, path) = reply else { return result = "Компьютер не ответил." }
            guard path.isEmpty else { return result = "Доступа пока нет." }
            lacksAccess = ""
            dismiss()
        }
    }
}
#endif
