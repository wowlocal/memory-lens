import LensDisk
import LensWire

/// Presets are local, stable identifiers for scripts. Only the interactive menu
/// uses numbers, since the list of existing folders is different on each machine.
struct ControlFolders {
    struct Choice: Codable, Equatable {
        let id: String
        let title: String
        let path: String
    }

    let home: String

    private var presets: [Choice] {
        #if os(macOS)
        let suggestions = [
            ("downloads", "Загрузки", "Downloads"),
            ("caches", "Кэши приложений", "Library/Caches"),
            ("derived-data", "Сборки Xcode", "Library/Developer/Xcode/DerivedData"),
            ("logs", "Журналы", "Library/Logs"),
            ("simulator-caches", "Кэши симуляторов", "Library/Developer/CoreSimulator/Caches"),
        ]
        #else
        let suggestions = [
            ("downloads", "Загрузки", "Downloads"), ("downloads-ru", "Загрузки", "Загрузки"),
            ("build", "Сборки", "build"), ("tmp", "Временные файлы", "tmp"), ("logs", "Журналы", "logs"),
        ]
        #endif
        return suggestions.map { Choice(id: $0.0, title: $0.1, path: home + "/" + $0.2) }
    }

    var choices: [Choice] {
        presets.filter { (try? DeletionRoot(path: $0.path, home: home)) != nil }
    }

    func resolve(_ input: String) throws -> DeletionRoot {
        var path = presets.first(where: { $0.id == input })?.path ?? input
        while path.count > 1 && path.last == "/" { path.removeLast() }
        if path == "~" || path == "$HOME" || path == home || path == "/" {
            throw AgentError("Весь диск и домашнюю папку разрешить нельзя. Выберите конкретную подпапку, например ~/Downloads.")
        }
        if path.hasPrefix("~/") { path = home + path.dropFirst() }
        if path.hasPrefix("$HOME/") { path = home + path.dropFirst(5) }
        guard path.utf8.starts(with: (home + "/").utf8) else {
            throw AgentError("Нужна папка внутри \(home). Пример пути — ~/Downloads.")
        }
        if path == home + "/..." || path == home + "/…" {
            throw AgentError("Вместо многоточия укажите имя существующей папки, например ~/Downloads.")
        }
        do { return try DeletionRoot(path: path, home: home) }
        catch {
            throw AgentError("Папка недоступна. Выберите существующую подпапку, которой вы владеете, без ссылок и служебных каталогов.")
        }
    }

    func select(read: () -> String? = { readLine() }, display: (String) -> Void = AgentCommand.controlPrompt) throws -> DeletionRoot {
        let available = choices
        display("\nГде разрешить удаление без Корзины?\n")
        for (index, item) in available.enumerated() {
            let suffix = item.path.dropFirst(home.count)
            display("  \(index + 1)) \(item.title)  ·  ~\(suffix)\n")
        }
        display("  Можно ввести свой путь, например ~/Downloads/Temp.\n  Enter или 0 — отменить.\n")
        while true {
            display(available.isEmpty ? "\nПуть к папке › " : "\nНомер или путь › ")
            guard let input = read(), !input.isEmpty, input != "0", input != "q" else {
                throw AgentError("Отменено. Права не изменены.")
            }
            do {
                if let number = Int(input) {
                    guard number >= 1 && number <= available.count else {
                        throw AgentError("Такого номера нет. Выберите пункт из списка или введите путь.")
                    }
                    return try resolve(available[number - 1].path)
                }
                return try resolve(input)
            } catch {
                display("\(error)\n")
            }
        }
    }
}
