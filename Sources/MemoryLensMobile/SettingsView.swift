#if os(iOS)
import LensWire
import MemoryLensFleet
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var revoked: DeviceRecord?

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker("Обновлять обзор", selection: $model.interval) {
                        ForEach([2, 5, 15, 60], id: \.self) { Text($0 == 60 ? "раз в минуту" : "раз в \($0) с").tag($0) }
                    }
                } footer: {
                    Text("Каждое обновление — один сетевой пакет на компьютер. В фоне приложение ни с чем не соединяется.")
                }
                if !fleet.machines.isEmpty { machines; devices }
                Section("Это устройство") {
                    LabeledContent("Ключ", value: String(Hex.encode(fleet.publicKey).prefix(16)))
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .confirmationDialog("Закрыть доступ для «\(revoked?.name ?? "")»?", isPresented: Binding(
                get: { revoked != nil }, set: { if !$0 { revoked = nil } }), titleVisibility: .visible, presenting: revoked) { device in
                    Button("Закрыть доступ", role: .destructive) { fleet.revoke(device) }
                } message: { _ in
                    Text("Устройство перестанет видеть все компьютеры. Выключенные узнают об этом, когда включатся.")
                }
        }
    }

    private var machines: some View {
        Section {
            ForEach(fleet.machines) { machine in
                NavigationLink {
                    MachineSettingsView(machine: machine)
                } label: {
                    LabeledContent(machine.name) { if machine.id == fleet.home { Text("Дом") } }
                }
            }
        } header: {
            Text("Компьютеры")
        } footer: {
            Text("Дом хранит общий список компьютеров для всех ваших устройств. Выберите тот, что всегда включён.")
        }
    }

    private var devices: some View {
        Section {
            ForEach(fleet.devices, id: \.key) { device in
                let isOwn = device.key == fleet.publicKey
                LabeledContent(device.name) { if isOwn { Text("Это устройство") } }
                    .swipeActions { if !isOwn { Button("Закрыть доступ", role: .destructive) { revoked = device } } }
            }
            if fleet.devices.isEmpty { Text("Список появится, когда дом ответит").foregroundStyle(.secondary) }
            NavigationLink("Добавить устройство") { InviteView() }
        } header: {
            Text("Устройства с доступом")
        }
    }
}

struct MachineSettingsView: View {
    let machine: RemoteMachine
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var addresses = ""
    @State private var port = ""
    @State private var isRemoving = false

    private var parsed: (addresses: [String], port: UInt16)? {
        let list = addresses.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        guard !list.isEmpty, list.allSatisfy(HostRecord.isAddress), let port = UInt16(port), port > 0 else { return nil }
        return (list, port)
    }

    var body: some View {
        Form {
            Section {
                TextField("Адреса", text: $addresses, axis: .vertical).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Порт", text: $port).keyboardType(.numberPad)
                Button("Сохранить") {
                    if let parsed { fleet.edit(machine.id, addresses: parsed.addresses, port: parsed.port) }
                    dismiss()
                }
                .disabled(parsed == nil)
            } header: {
                Text("Адреса, по одному в строке")
            } footer: {
                Text("Имена вроде box.tailnet.ts.net сохраняются. Числовые адреса компьютер обновляет сам.")
            }
            Section {
                if machine.id != fleet.home { Button("Сделать домом") { fleet.setHome(machine.id) } }
                Button("Удалить компьютер", role: .destructive) { isRemoving = true }
            }
        }
        .navigationTitle(machine.name)
        .onAppear {
            addresses = machine.host.addresses.joined(separator: "\n")
            port = String(machine.host.port)
        }
        .confirmationDialog("Удалить «\(machine.name)»?", isPresented: $isRemoving, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                fleet.remove(machine.id)
                dismiss()
            }
        } message: {
            Text("Компьютер исчезнет и с других ваших устройств. Агент на нём останется установленным.")
        }
    }
}
#endif
