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
    @State private var places: [DiskReply.Place] = []
    @State private var progress: String?
    @State private var stamp = 0
    @State private var inventoryID = -1
    @State private var isVisible = false
    @State private var recountFailed = false
    @State private var hasFailed = false
    @State private var lacksAccess = ""
    @State private var showsAccess = false

    var body: some View {
        if !lacksAccess.isEmpty {
            Section {
                Button { showsAccess = true } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Открыть доступ ко всем папкам").foregroundStyle(Color.accentColor)
                            Text("macOS закрывает часть папок, их размер не попадёт в подсчёт").font(.footnote).foregroundStyle(Color.secondary)
                        }
                    } icon: { Image(systemName: "lock.shield").foregroundStyle(.orange) }
                }
            }
            .sheet(isPresented: $showsAccess) { DiskAccessView(machine: machine, lacksAccess: $lacksAccess) }
        }
        Section {
            if machine.isOutdated {
                Text("Агент на этом компьютере нужно обновить до версии 2.1.").foregroundStyle(.secondary)
            } else if hasFailed && home.isEmpty {
                Button("Повторить", action: reload)
            } else if home.isEmpty {
                HStack { ProgressView(); Text("Узнаём, какие есть диски…").foregroundStyle(.secondary) }
            } else {
                NavigationLink(value: DiskPath(path: home)) {
                    let place = places.first { $0.kind == .home }
                    LabeledContent { size(place) } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Домашняя папка")
                                if let place, place.scannedAt > 0 {
                                    Text("Подсчёт \(Format.age(since: place.scannedAt))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: { Image(systemName: "house.fill") }
                    }
                }
                .contextMenu { CopyButton(title: "Скопировать путь") { home } }
                ForEach(volumes, id: \.path) { volume in
                    NavigationLink(value: DiskPath(path: volume.path, expected: volume.total - min(volume.free, volume.total))) {
                        DiskCapacityRow(machine: machine, volume: volume)
                    }
                    .contextMenu { CopyButton(title: "Скопировать путь") { volume.path } }
                }
                if hasFailed { Button("Повторить обновление дисков", action: reload) }
            }
        } footer: {
            Text("Свободное место обновляется автоматически. Размеры папок можно пересчитать внизу списка.")
        }
        .onAppear {
            isVisible = true
            if progress != nil {
                if !machine.hasPendingDiskRequest { recountAll() }
            } else if home.isEmpty || stamp != machine.diskStamp || inventoryID != machine.refreshID {
                reload()
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["MEMORY_LENS_ACCESS"] != nil { showsAccess = true }
            #endif
        }
        .onDisappear { isVisible = false }
        .onChange(of: machine.refreshID) {
            // Browsing has a single listener. Never replace a folder scan
            // with a mount-list request when the phone reconnects.
            guard isVisible, inventoryID != machine.refreshID, !machine.hasPendingDiskRequest else { return }
            reload()
        }
        if !home.isEmpty {
            Section {
                ForEach(places.filter { $0.kind != .home && $0.kind != .wholeDisk }, id: \.path) { place in
                    NavigationLink(value: DiskPath(path: place.path)) {
                        HStack(spacing: 12) {
                            Image(systemName: place.symbol).foregroundStyle(DiskKind.of(place.path, isFolder: true).color).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(place.title)
                                Text(place.shortPath(home: home)).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(DiskReply.Origin.list(place.path) == nil ? 1 : 3).truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            size(place)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .contextMenu {
                        if DiskReply.Origin.list(place.path) == nil { CopyButton(title: "Скопировать путь") { place.path } }
                    }
                }
                if let progress {
                    HStack { ProgressView(); Text(progress).foregroundStyle(.secondary).monospacedDigit() }
                } else {
                    Button(counted == nil ? "Посчитать размеры" : "Пересчитать всё", systemImage: "arrow.clockwise", action: recountAll)
                }
            } header: {
                Text("Часто занимают место")
            } footer: {
                if recountFailed { Text("Пересчёт не удался. Показаны предыдущие размеры.").foregroundStyle(.orange) }
                if let counted { Text("Размеры посчитаны \(Format.age(since: counted.scannedAt)).") }
            }
        }
    }

    /// The scan the sizes on this screen come from.
    private var counted: DiskReply.Place? { places.first { $0.kind == .wholeDisk } ?? places.first { $0.kind == .home } }

    @ViewBuilder private func size(_ place: DiskReply.Place?) -> some View {
        if let size = place?.allocated { Text(Format.diskBytes(size)).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func recountAll() {
        recountFailed = false
        progress = "Пересчитываем…"
        machine.browse(counted?.kind == .wholeDisk ? "/" : home, limit: 1, refresh: true) { reply in
            if case let .scanning(files, allocated, _) = reply {
                progress = "\(Format.count(Int(files))) файлов, \(Format.diskBytes(allocated))"
            } else if case .folder = reply {
                progress = nil
                machine.diskStamp += 1
                machine.refresh()
                if isVisible { reload() }
            } else {
                progress = nil
                recountFailed = true
            }
        }
    }

    private func reload() {
        guard progress == nil else { return }
        hasFailed = false
        inventoryID = machine.refreshID
        machine.browse("") { reply in
            guard case let .volumes(volumes, home, places, lacksAccess) = reply else {
                hasFailed = true
                return
            }
            (self.volumes, self.home, self.places, self.lacksAccess) = (volumes, home, places, lacksAccess)
            inventoryID = machine.refreshID
            stamp = machine.diskStamp
        }
    }
}

/// Scope observation of the live sample to the root row. The other drives
/// and the folder list change only when the inventory is requested.
private struct DiskCapacityRow: View {
    let machine: RemoteMachine
    let volume: DiskReply.Volume

    var body: some View {
        let current = volume.path == "/" ? volume.updatingRoot(from: machine.sample) : volume
        let usage = current.usage
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                HStack(spacing: 10) {
                    if volume.path == "/", let at = machine.sampledAt {
                        Text(Format.time(at)).font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("Замер в \(Format.time(at))")
                    }
                    Text(usage.value)
                }
                .monospacedDigit()
            } label: {
                Label(current.name.isEmpty ? "Весь диск" : current.name, systemImage: "internaldrive.fill")
            }
            if let fraction = usage.fraction {
                ShareBar(fraction: fraction, color: fraction > 0.9 ? .orange : Palette.anonymous)
                Text(current.primaryUsage).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if let estimate = current.estimate {
                Text(estimate).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DiskPath: Hashable {
    let path: String
    var expected: UInt64?
}

/// Avoid rebuilding the map or directory listing on every system sample.
private struct FolderCapacity: View {
    let machine: RemoteMachine
    let folder: DiskReply.Folder

    var body: some View {
        if let comparison = machine.sample?.rootVolume?.comparison(with: folder) {
            VStack(alignment: .leading, spacing: 5) {
                Text(comparison.availability).monospacedDigit()
                DisclosureGroup {
                    Text(comparison.note).foregroundStyle(.secondary).padding(.top, 5)
                } label: {
                    Text(comparison.summary).monospacedDigit()
                }
            }
            .font(.footnote)
        }
    }
}

struct FolderView: View {
    let machine: RemoteMachine
    let path: String
    var expected: UInt64?
    @State private var folder: DiskReply.Folder?
    @State private var progress: String?
    @State private var hasFailed = false

    @State private var isRecounting = false
    /// Counted for the first time: `folder` holds what is known so far.
    @State private var isGrowing = false
    @State private var wasStopped = false
    @State private var stamp = 0
    @State private var width: CGFloat = 0
    @State private var kinds: [DiskKind] = []
    @State private var removal: FileSelection?
    @State private var showsControl = false
    @State private var tappedFolder: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            // An iPad has room for the map next to the list, as on a Mac.
            if let folder, width >= 640 { wide(folder) } else { narrow }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .safeAreaInset(edge: .top, spacing: 0) {
            if isGrowing, let folder {
                DiskScanHeader(reading: DiskScanProgress(allocated: folder.allocated, expected: expected),
                               tappedFolder: tappedFolder, attempt: attempt)
                    .task(id: attempt) {
                        guard tappedFolder != nil else { return }
                        try? await Task.sleep(for: .seconds(2.4))
                        if !Task.isCancelled { tappedFolder = nil }
                    }
            }
        }
        .onChange(of: isGrowing) { tappedFolder = nil }
        .navigationTitle(path == "/" ? "Весь диск" : DiskReply.Origin.list(path).map { $0.origin == .rebuildable ? "Сборки проектов" : "Вне git" } ?? String(path.split(separator: "/").last ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            guard !isGrowing, !isRecounting else { return }
            load(refresh: true)
        }
        .toolbar {
            if isRecounting || isGrowing {
                Button("Остановить", systemImage: "stop.fill") { stop() }
            } else {
                Button("Пересчитать", systemImage: "arrow.clockwise") { load(refresh: true) }
            }
            if DiskReply.Origin.list(path) == nil { CopyButton(title: "Скопировать путь") { path } }
        }
        .task { if folder == nil { load() } }
        .sheet(isPresented: $showsControl) { PermissionSheet(machine: machine, asking: .files) }
        .sheet(item: $removal) { item in
            DeletionSheet(machine: machine, item: item) { load(refresh: true) }
        }
        // A folder inside was counted again meanwhile.
        .onAppear {
            guard folder != nil else { return }
            // Another folder was opened meanwhile. The count went on, so listen to it again.
            if isGrowing || isRecounting { load(refresh: isRecounting) } else if stamp != machine.diskStamp { load() }
        }
    }

    private var narrow: some View {
        List {
            if let folder {
                Section { summary(folder).padding(.vertical, 4) } footer: { note(folder).map { Text($0) } }
                Section { rows(folder) }
            } else if hasFailed {
                ContentUnavailableView {
                    Label(wasStopped ? "Подсчёт остановлен" : "Не удалось прочитать папку", systemImage: wasStopped ? "stop.circle" : "folder.badge.questionmark")
                } actions: {
                    Button(wasStopped ? "Посчитать" : "Повторить") { load() }
                }
            } else {
                HStack { ProgressView(); Text(progress ?? "Читаем…").foregroundStyle(.secondary).monospacedDigit() }
            }
        }
        .holdReadingsWhileScrolling()
    }

    private func wide(_ folder: DiskReply.Folder) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            summary(folder)
            HStack(spacing: 14) {
                FolderMap(folder: folder, kinds: kinds, opensFolders: !isGrowing, onPending: explainScan, menu: itemMenu)
                List { rows(folder).listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 8)) }
                    .holdReadingsWhileScrolling()
                    .listStyle(.plain).scrollContentBackground(.hidden)
                    .frame(width: max(270, width * 0.36))
            }
            if let note = note(folder) { Text(note).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Color(.systemGroupedBackground))
    }

    private func summary(_ folder: DiskReply.Folder) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isGrowing {
                Text((path == "/" ? "На карте " : "") + Format.diskBytes(folder.allocated)).font(.title.weight(.semibold)).monospacedDigit().contentTransition(.numericText())
            }
            if path == "/", !isGrowing { FolderCapacity(machine: machine, folder: folder) }
            let count = Format.plural(Int(clamping: folder.files), "файл", "файла", "файлов")
            Text(isGrowing ? count : "\(count) · посчитано \(Format.age(since: folder.scannedAt))")
                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            // The old sizes stay until the new ones are there.
            if isRecounting {
                HStack { ProgressView().controlSize(.small); Text(progress ?? "Пересчитываем…").font(.footnote).foregroundStyle(.secondary).monospacedDigit() }
            }
            legend(folder)
        }
    }

    private func note(_ folder: DiskReply.Folder) -> String? {
        if folder.isPartial {
            return "Личные папки пропущены: «Документы», «Загрузки», «Рабочий стол», данные приложений. Как открыть их, написано в начале раздела «Диски»."
        }
        return folder.unreadable > 0 ? "Недоступных агенту папок: \(folder.unreadable). Их размер не учтён." : folder.originNote
    }

    @ViewBuilder private func rows(_ folder: DiskReply.Folder) -> some View {
        ForEach(Array(folder.items.enumerated()), id: \.element.name) { index, item in
            let kind = kinds.indices.contains(index) ? kinds[index] : .other
            if item.isFolder, !isGrowing {
                NavigationLink(value: DiskPath(path: folder.path(of: item))) { row(item, kind, folder) }
            } else if item.isFolder {
                row(item, kind, folder)
                    .contentShape(Rectangle())
                    .onTapGesture { explainScan(folder.shortName(of: item)) }
                    .accessibilityHint(Text(DiskScanProgress.hint))
            } else {
                row(item, kind, folder)
            }
        }
        if folder.omitted > 0 { LabeledContent("Ещё \(folder.omitted)", value: Format.diskBytes(folder.omittedBytes)).foregroundStyle(.secondary) }
    }

    private func explainScan(_ name: String) {
        tappedFolder = name
        attempt &+= 1
        UIAccessibility.post(notification: .announcement, argument: DiskScanProgress.hint)
    }

    private func stop() {
        machine.cancelBrowsing()
        if isGrowing { (folder, hasFailed, wasStopped) = (nil, true, true) }
        (isGrowing, isRecounting) = (false, false)
    }

    private func load(refresh: Bool = false) {
        (hasFailed, wasStopped) = (false, false)
        isRecounting = refresh && folder != nil
        progress = nil
        if !refresh { stamp = machine.diskStamp }
        machine.browse(path, limit: 200, refresh: refresh) { reply in
            switch reply {
            case let .scanning(files, allocated, soFar):
                if isGrowing || (folder == nil && !soFar.isEmpty) {
                    isGrowing = true
                    let next = DiskReply.Folder(counting: path, files: files, allocated: allocated, soFar: soFar.isEmpty ? folder?.items ?? [] : soFar)
                    // The progress bar animates independently. Don't slide changing hit targets
                    // across one another as a new folder takes its place in the map.
                    kinds = DiskKind.all(in: next)
                    folder = next
                }
                progress = "Обходим папки: \(Format.count(Int(files))) файлов, \(Format.diskBytes(allocated))"
            case let .folder(folder):
                let changed = refresh || isGrowing
                kinds = DiskKind.all(in: folder)
                self.folder = folder
                isGrowing = false
                if changed {
                    machine.diskStamp += 1
                    machine.refresh()
                }
                (isRecounting, stamp) = (false, machine.diskStamp)
            default:
                if isGrowing { folder = nil }
                (hasFailed, isRecounting, isGrowing) = (true, false, false)
            }
        }
    }

    private func row(_ item: DiskReply.Item, _ kind: DiskKind, _ folder: DiskReply.Folder) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.isFolder ? "folder.fill" : "doc")
                .foregroundStyle(item.isFolder ? kind.color : Color.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(folder.shortName(of: item)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(item.isFolder ? Color.primary : Color.secondary)
                    if item.origin == .untracked, folder.list == nil { Text("вне git").font(.caption).foregroundStyle(.secondary).fixedSize() }
                    Spacer(minLength: 8)
                    Text(Format.diskBytes(item.allocated)).fontWeight(.medium).monospacedDigit()
                }
                ShareBar(fraction: folder.allocated > 0 ? Double(item.allocated) / Double(folder.allocated) : 0, color: kind.color)
            }
        }
        .accessibilityElement(children: .combine)
        .contextMenu { itemMenu(folder.path(of: item), item.isFolder) }
    }

    @ViewBuilder private func itemMenu(_ selected: String, _ directory: Bool) -> some View {
        CopyButton(title: "Скопировать путь") { selected }
        if !isGrowing, !isRecounting, let control = machine.control, ControlStatus.isAbsolutePath(selected) {
            if control.permitsDeletion(of: selected) {
                Button("Удалить навсегда…", systemImage: "trash", role: .destructive) {
                    removal = FileSelection(path: selected, folder: directory)
                }
            } else {
                Button(control.files.granted ? "Вне разрешённой папки…" :
                    (control.files == .off ? "Запросить право на удаление…" : control.files.actionTitle),
                       systemImage: "lock") { showsControl = true }
            }
        }
    }

    /// One bar with the share of each kind, and its legend.
    @ViewBuilder private func legend(_ folder: DiskReply.Folder) -> some View {
        let sums = zip(folder.items, kinds).reduce(into: [DiskKind: UInt64]()) { $0[$1.1, default: 0] += $1.0.allocated }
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
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            Text(kind.title)
                            Text(Format.diskBytes(bytes)).foregroundStyle(.secondary).monospacedDigit()
                        }.fixedSize()
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kind.title)
                            Text(Format.diskBytes(bytes)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }
}

/// The folder as areas, colored by the kind of data, the same map as on a Mac. A tap goes in.
private struct FolderMap<MenuContent: View>: View {
    let folder: DiskReply.Folder
    let kinds: [DiskKind]
    /// False while the folder is being counted: opening one would count it twice.
    let opensFolders: Bool
    let onPending: (String) -> Void
    let menu: (String, Bool) -> MenuContent

    var body: some View {
        GeometryReader { area in
            let tiles = TreemapTile.tiles(of: folder, kinds: kinds, in: CGRect(origin: .zero, size: area.size))
            ZStack(alignment: .topLeading) {
                ForEach(tiles, id: \.identity) { tile in
                    Group {
                        if tile.isFolder, opensFolders {
                            NavigationLink(value: DiskPath(path: tile.path)) { TileView(tile: tile, canOpen: true) }.buttonStyle(.plain).hoverEffect(.highlight)
                        } else if tile.isFolder {
                            TileView(tile: tile).onTapGesture { onPending(tile.title) }
                        } else {
                            TileView(tile: tile)
                        }
                    }
                    .contextMenu {
                        if let path = tile.copyPath { menu(path, tile.isFolder) }
                    }
                    .frame(width: max(0, tile.frame.width - 2), height: max(0, tile.frame.height - 2))
                    .offset(x: tile.frame.minX + 1, y: tile.frame.minY + 1)
                }
            }
        }
        // The list next to it says the same and reads better aloud.
        .accessibilityHidden(true)
    }
}

private struct TileView: View {
    let tile: TreemapTile
    var canOpen = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: tile.level == 0 ? 7 : 5)
        // A folder that shows its inside steps back, so that the parts carry the color.
        shape.fill(tile.kind.color.opacity(tile.hasInside ? 0.3 : tile.isFolder ? 0.92 : 0.50))
            .overlay(alignment: .topLeading) { if tile.frame.width > 62, tile.frame.height > 26 { label } }
            .contentShape(shape)
    }

    @ViewBuilder private var label: some View {
        let isLarge = tile.level == 0 && tile.frame.width > 220 && tile.frame.height > 120 && !tile.hasInside
        let size: CGFloat = isLarge ? 17 : tile.level == 0 ? 13 : 12
        let title = HStack(spacing: 4) {
            if tile.copyPath != nil {
                Image(systemName: tile.isFolder ? "folder.fill" : "doc").font(.system(size: 11))
            }
            Text(tile.title).font(.system(size: size, weight: .semibold)).truncationMode(.middle)
            if canOpen { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }
        }
        let bytes = Text(Format.diskBytes(tile.bytes)).font(.system(size: isLarge ? 15 : size - 0.5)).monospacedDigit()
        Group {
            if tile.hasInside {
                HStack {
                    title
                    if tile.frame.width > 175 { Spacer(minLength: 4); bytes.layoutPriority(1).opacity(0.85) }
                }.frame(height: TreemapTile.header - 2)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    title
                    if tile.frame.height > size * 2 + 18 { bytes.opacity(0.85) }
                }
                .padding(.top, 5)
            }
        }
        .lineLimit(1).padding(.horizontal, 8)
        .foregroundStyle(tile.hasInside ? Color.primary : tile.isFolder && tile.kind == .caches ? .black.opacity(0.85) : tile.isFolder ? .white : .primary)
    }
}
#endif
