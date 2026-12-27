/// What to do on a Mac so that its agent may read all folders. Shown on every device.
package enum DiskAccessSteps {
    package static let why = "macOS не показывает программам «Документы», «Загрузки», «Рабочий стол» и данные других приложений, пока вы это не разрешите. Без доступа эти папки не попадут в подсчёт. Memory Lens читает только имена и размеры, а не содержимое файлов."
    package static let open = "Системные настройки → Конфиденциальность и безопасность"
    package static let add = "Нажмите «+», затем ⌘⇧G, и вставьте этот путь. Если агент уже в списке, этот шаг не нужен."
    package static let turnOn = "После этого вернитесь сюда и нажмите «Проверить»."
    /// Where the agent usually is, for agents that do not tell.
    package static let usualPath = "~/.local/bin/memory-lens-agent"
}
