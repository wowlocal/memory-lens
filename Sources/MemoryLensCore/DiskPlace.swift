import LensWire

/// Names and symbols of the folders that often grow large.
extension DiskReply.Place {
    package var title: String {
        switch kind {
        case .xcodeBuilds: "Сборки Xcode"
        case .simulators: "Симуляторы"
        case .simulatorImages: "Системы симуляторов"
        case .deviceSupport: "Символы устройств iOS"
        case .xcodeArchives: "Архивы Xcode"
        case .appCaches: "Кэши приложений"
        case .toolCaches: "Кэши утилит"
        case .gradle: "Gradle"
        case .maven: "Maven"
        case .docker: "Docker"
        case .orbstack: "OrbStack"
        case .androidSDK: "Android SDK"
        case .androidEmulators: "Эмуляторы Android"
        case .npm: "npm"
        case .pnpm: "pnpm"
        case .bun: "Bun"
        case .cargo: "Cargo"
        case .rust: "Rust"
        case .go: "Go"
        case .homebrew: "Homebrew"
        case .ollama: "Модели Ollama"
        case .lmStudio: "Модели LM Studio"
        case .huggingFace: "Модели Hugging Face"
        case .phoneBackups: "Копии iPhone и iPad"
        case .downloads: "Загрузки"
        case .trash: "Корзина"
        case .applications: "Программы"
        case .serviceCaches: "Кэши служб"
        case .logs: "Журналы"
        case .home: "Домашняя папка"
        case .wholeDisk: "Весь диск"
        case .projectBuilds: "Сборки и кэши проектов"
        case .untracked: "Вне git"
        }
    }

    package var symbol: String {
        switch kind {
        case .xcodeBuilds, .gradle, .maven, .projectBuilds: "hammer.fill"
        case .simulators, .simulatorImages, .deviceSupport, .androidEmulators, .phoneBackups: "iphone"
        case .xcodeArchives: "archivebox.fill"
        case .appCaches, .toolCaches, .serviceCaches: "clock.arrow.circlepath"
        case .docker, .orbstack, .npm, .pnpm, .bun, .cargo, .rust, .go, .homebrew: "shippingbox.fill"
        case .androidSDK: "wrench.and.screwdriver.fill"
        case .ollama, .lmStudio, .huggingFace: "brain"
        case .downloads: "arrow.down.circle.fill"
        case .trash: "trash.fill"
        case .applications: "square.grid.2x2.fill"
        case .logs: "doc.text.fill"
        case .home: "house.fill"
        case .wholeDisk: "internaldrive.fill"
        case .untracked: "questionmark.folder.fill"
        }
    }

    /// The path as people write it, with `~` for the home folder.
    package func shortPath(home: String) -> String {
        switch kind {
        case .projectBuilds: return "target, node_modules, .build и другие, можно собрать заново"
        case .untracked: return "Остальное из .gitignore: сборки, данные, записи"
        default: break
        }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension DiskReply.Folder {
    /// Set for a list of folders from many places.
    package var list: (origin: DiskReply.Origin, folder: String)? { DiskReply.Origin.list(path) }

    package func path(of item: DiskReply.Item) -> String {
        let base = list?.folder ?? path
        return (base == "/" ? "" : base) + "/" + item.name
    }

    /// A name for a small place. In a list that is the project and the folder.
    package func shortName(of item: DiskReply.Item) -> String { list != nil ? item.name.split(separator: "/").suffix(2).joined(separator: "/") : item.name }

    /// What to know before deleting anything.
    package var originNote: String? {
        guard list?.origin == .untracked || items.contains(where: { $0.origin == .untracked }) else { return nil }
        return "«Вне git» — то, что пропускает .gitignore. Это бывают и сборки, и данные в единственной копии."
    }

    /// A folder that is still being counted, with what is known so far.
    package init(counting path: String, files: UInt64, allocated: UInt64, soFar: [DiskReply.Item]) {
        let shown = soFar.reduce(0) { $0 + $1.allocated }
        // Counted a moment apart, the parts may be ahead of the sum.
        self.init(path: path, scannedAt: 0, allocated: max(allocated, shown), files: files, unreadable: 0, isPartial: false, items: soFar,
                  omitted: 0, omittedBytes: allocated - min(allocated, shown))
    }
}
