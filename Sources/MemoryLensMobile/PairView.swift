#if os(iOS)
import CoreImage.CIFilterBuiltins
import LensWire
import MemoryLensFleet
import SwiftUI

extension PairingLink: @retroactive Identifiable {
    public var id: String { text }
}

/// Adds a machine. A link opened from outside is shown first and used only after a tap.
struct PairView: View {
    @State var link: PairingLink?
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isWorking = false
    @State private var failure: String?

    init(link: PairingLink? = nil) { _link = State(initialValue: link) }

    var body: some View {
        NavigationStack {
            Form {
                if let link {
                    Section {
                        LabeledContent("Имя", value: link.host.name)
                        LabeledContent("Адреса", value: link.host.addresses.joined(separator: "\n"))
                        LabeledContent("Ключ", value: String(Hex.encode(link.host.key).prefix(16)))
                    } header: {
                        Text("Компьютер")
                    } footer: {
                        Text("Это устройство сможет видеть его память, процессы и загрузку. Менять что-либо на компьютере оно не сможет.")
                    }
                } else {
                    Section {
                        Text("memory-lens-agent install").font(.callout.monospaced()).textSelection(.enabled)
                    } header: {
                        Text("На компьютере")
                    } footer: {
                        Text("Команда установит агент и напечатает ссылку. Если агент уже работает, новую ссылку даст memory-lens-agent pair.")
                    }
                    Section {
                        TextField("memorylens://pair/… или mac-mini", text: $text, axis: .vertical)
                            .lineLimit(2...5).autocorrectionDisabled().textInputAutocapitalization(.never)
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in text = strings.first ?? "" }
                        }
                    } header: {
                        Text("Ссылка или адрес")
                    } footer: {
                        Text("В Tailscale и Headscale достаточно имени или адреса компьютера, если он в той же учётной записи.")
                    }
                }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
            .navigationTitle("Новый компьютер")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отменить") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking { ProgressView() } else {
                        Button("Подключить", action: connect).disabled(link == nil && !isUsable)
                    }
                }
            }
        }
    }

    /// A link, or the tailnet name or address of a machine of the same account.
    private var isUsable: Bool {
        PairingLink(text) != nil || HostRecord.isAddress(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func connect() {
        guard link != nil || isUsable else { return }
        isWorking = true
        failure = nil
        Task {
            do {
                if let link = link ?? PairingLink(text) {
                    try await fleet.pair(link)
                } else {
                    try await fleet.introduce(to: text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                dismiss()
            } catch {
                failure = error.fleetDescription
            }
            isWorking = false
        }
    }
}

/// Shows a code that lets another device see the same machines.
struct InviteView: View {
    @Environment(Fleet.self) private var fleet
    @State private var link: PairingLink?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 18) {
            if let link {
                if let image = Self.code(for: link.text) {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                        .padding(14).background(.white, in: .rect(cornerRadius: 18)).frame(maxWidth: 320)
                        .accessibilityLabel("QR-код для привязки")
                }
                Text("Наведите камеру другого iPhone или iPad. Код действует 10 минут и срабатывает один раз.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                ShareLink("Отправить ссылку", item: link.text)
            } else if let failure {
                ContentUnavailableView("Не удалось создать код", systemImage: "qrcode", description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .padding()
        .navigationTitle("Новое устройство")
        .task {
            do { link = try await fleet.invitation() } catch { failure = error.fleetDescription }
        }
    }

    private static func code(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}
#endif
