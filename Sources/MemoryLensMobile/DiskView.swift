#if os(iOS)
import LensWire
import MemoryLensCore
import MemoryLensFleet
import SwiftUI

extension DiskKind {
    var color: Color {
        let (light, dark): (UInt32, UInt32) = switch self {
        case .code: (0x257DE0, 0x338CED)
        case .archives: (0xF47230, 0xE76624)
        case .documents: (0x00B894, 0x00A888)
        case .caches: (0xF2A600, 0xD28E05)
        case .media: (0xEE7FAC, 0xE24D8B)
        case .system: (0x008A17, 0x0AAC23)
        case .apps: (0x6A4CE2, 0x9887EF)
        case .other: (0x8A8F98, 0x737985)
        }
        return Palette.adaptive(light: light, dark: dark)
    }
}

/// The disks of a machine. Nothing is scanned before a tap.
struct DiskSection: View {
    let machine: RemoteMachine
    @State private var volumes: [DiskReply.Volume] = []
    @State private var home = ""
    @State private var hasFailed = false

    var body: some View {
        Section {
            if machine.isOutdated {
                Text("Агент на этом компьютере нужно обновить до версии 2.1.").foregroundStyle(.secondary)
            } else if hasFailed {
                Button("Повторить", action: load)
            } else if home.isEmpty {
                HStack { ProgressView(); Text("Узнаём, какие есть диски…").foregroundStyle(.secondary) }
            } else {
                NavigationLink(value: DiskPath(path: home)) { Label("Домашняя папка", systemImage: "house.fill") }
                ForEach(volumes, id: \.path) { volume in
                    NavigationLink(value: DiskPath(path: volume.path)) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(volume.name.isEmpty ? "Весь диск" : volume.name, systemImage: "internaldrive.fill")
                            ShareBar(fraction: volume.total > 0 ? 1 - Double(volume.free) / Double(volume.total) : 0, color: Palette.anonymous)
                            Text("свободно \(Format.bytes(volume.free)) из \(Format.bytes(volume.total))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } footer: {
            Text("Компьютер обойдёт папки с низким приоритетом. По сети передаётся только открытая папка.")
        }
        .task { load() }
    }

    private func load() {
        guard home.isEmpty else { return }
        hasFailed = false
        machine.browse("") { reply in
            if case let .volumes(volumes, home) = reply { (self.volumes, self.home) = (volumes, home) } else { hasFailed = true }
        }
    }
}

struct DiskPath: Hashable { let path: String }

struct FolderView: View {
    let machine: RemoteMachine
    let path: String
    @State private var folder: DiskReply.Folder?
    @State private var progress: String?
    @State private var hasFailed = false

    var body: some View {
        List {
            if let folder {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(Format.bytes(folder.allocated)).font(.title.weight(.semibold)).monospacedDigit()
                        Text("\(Format.plural(Int(folder.files), "файл", "файла", "файлов")) · \(Date(timeIntervalSince1970: TimeInterval(folder.scannedAt)).formatted(.relative(presentation: .named).locale(Locale(identifier: "ru_RU"))))")
                            .font(.footnote).foregroundStyle(.secondary)
                        kinds(folder)
                    }
                    .padding(.vertical, 4)
                } footer: {
                    if folder.isPartial {
                        Text("Личные папки пропущены: «Документы», «Загрузки», «Рабочий стол», данные приложений. Чтобы учесть их, дайте memory-lens-agent на том Mac полный доступ к диску.")
                    } else if folder.unreadable > 0 {
                        Text("Недоступных агенту папок: \(folder.unreadable). Их размер не учтён.")
                    }
                }
                Section {
                    ForEach(Array(folder.items.enumerated()), id: \.offset) { _, item in
                        let full = (folder.path == "/" ? "" : folder.path) + "/" + item.name
                        if item.isFolder {
                            NavigationLink(value: DiskPath(path: full)) { row(item, full, folder) }
                        } else {
                            row(item, full, folder)
                        }
                    }
                    if folder.omitted > 0 { LabeledContent("Ещё \(folder.omitted)", value: Format.bytes(folder.omittedBytes)).foregroundStyle(.secondary) }
                }
            } else if hasFailed {
                ContentUnavailableView {
                    Label("Не удалось прочитать папку", systemImage: "folder.badge.questionmark")
                } actions: {
                    Button("Повторить") { load() }
                }
            } else {
                HStack { ProgressView(); Text(progress ?? "Читаем…").foregroundStyle(.secondary).monospacedDigit() }
            }
        }
        .navigationTitle(path == "/" ? "Весь диск" : String(path.split(separator: "/").last ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Просканировать заново", systemImage: "arrow.clockwise") { load(refresh: true) } }
        .task { if folder == nil { load() } }
    }

    private func load(refresh: Bool = false) {
        hasFailed = false
        if refresh { folder = nil }
        machine.browse(path, limit: 200, refresh: refresh) { reply in
            switch reply {
            case let .scanning(files, allocated): progress = "Обходим папки: \(Format.count(Int(files))) файлов, \(Format.bytes(allocated))"
            case let .folder(folder): self.folder = folder
            default: hasFailed = true
            }
        }
    }

    private func row(_ item: DiskReply.Item, _ full: String, _ folder: DiskReply.Folder) -> some View {
        let kind = DiskKind.of(full, isFolder: item.isFolder)
        return HStack(spacing: 12) {
            Image(systemName: item.isFolder ? "folder.fill" : "doc.fill").foregroundStyle(kind.color).frame(width: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(Format.bytes(item.allocated)).fontWeight(.medium).monospacedDigit()
                }
                ShareBar(fraction: folder.allocated > 0 ? Double(item.allocated) / Double(folder.allocated) : 0, color: kind.color)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// One bar with the share of each kind, and its legend.
    @ViewBuilder private func kinds(_ folder: DiskReply.Folder) -> some View {
        let base = folder.path == "/" ? "" : folder.path
        let sums = folder.items.reduce(into: [DiskKind: UInt64]()) { $0[DiskKind.of("\(base)/\($1.name)", isFolder: $1.isFolder), default: 0] += $1.allocated }
            .sorted { $0.value > $1.value }.filter { $0.value > 0 }
        GeometryReader { area in
            HStack(spacing: 2) {
                ForEach(sums, id: \.key) { kind, bytes in
                    kind.color.frame(width: max(2, area.size.width * CGFloat(bytes) / CGFloat(max(1, folder.allocated)) - 2))
                }
            }
        }
        .frame(height: 14).clipShape(.rect(cornerRadius: 5)).accessibilityHidden(true)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(sums, id: \.key) { kind, bytes in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(kind.color).frame(width: 10, height: 10)
                    Text(kind.title).font(.caption)
                    Text(Format.bytes(bytes)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }
}
#endif
