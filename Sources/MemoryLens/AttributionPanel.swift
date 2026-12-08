import SwiftUI

struct AttributionPanel: View {
    private enum Metric: String, CaseIterable {
        case compressed = "Сжатые страницы"
        case footprint = "След в памяти"

        var help: String {
            switch self {
            case .compressed:
                "Размер страниц до сжатия, привязанный к процессам. В RAM компрессор занимает меньше."
            case .footprint:
                "Показатель macOS для процессов. Уже учитывает сжатые страницы. Сумма по группам может отличаться от физической RAM."
            }
        }

        func value(in group: ProcessGroup) -> UInt64? {
            switch self {
            case .compressed: group.compressed
            case .footprint: group.footprint
            }
        }

        func value(in process: ProcessMemory) -> UInt64? {
            switch self {
            case .compressed: process.compressed
            case .footprint: process.footprint
            }
        }

        var color: Color { self == .compressed ? Palette.compress : Palette.resident }
    }

    let snapshot: ProcessSnapshot?
    let refreshing: Bool
    let error: String?
    @State private var metric: Metric = .compressed
    @State private var query = ""
    @State private var selectedID: ProcessGroup.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Кому принадлежит память").font(.headline)
                Spacer()
                if let snapshot {
                    if metric == .compressed {
                        Text("\(memorySize(snapshot.compressedTotal)) до сжатия")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 6)
                    }
                    Text("Замер \(snapshot.date.formatted(.dateTime.hour().minute().second().locale(Locale(identifier: "ru_RU"))))")
                        .foregroundStyle(.secondary)
                        .font(.caption.monospacedDigit())
                        .accessibilityLabel("Замер процессов")
                        .accessibilityValue(snapshot.date.formatted(date: .omitted, time: .standard))
                }
            }

            HStack {
                Picker("Показатель", selection: $metric) {
                    ForEach(Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()

                Spacer(minLength: 12)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Приложение, процесс или PID", text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Очистить поиск")
                    }
                }
                .padding(6)
                .frame(width: 248)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            }

            Text(metric.help)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error, snapshot != nil {
                Label("\(error) Показан предыдущий замер.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let snapshot {
                let groups = visibleGroups(in: snapshot)
                if let group = groups.first(where: { $0.id == selectedID }) ?? groups.first {
                    let scale = metric == .compressed ? snapshot.compressedTotal : metric.value(in: groups[0]) ?? 0
                    GeometryReader { geometry in
                        let width = max(0, geometry.size.width - 1)
                        HStack(spacing: 0) {
                            groupList(groups, selected: group.id, scale: scale)
                                .frame(width: width * 0.45)
                            Divider()
                            processList(group)
                                .frame(width: width * 0.55)
                        }
                    }
                    .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.07))
                            .allowsHitTesting(false)
                    }
                    if snapshot.missingCompressedCount > 0, metric == .compressed {
                        Text("Недоступны данные о сжатии для \(snapshot.missingCompressedCount) процессов.")
                            .foregroundStyle(.secondary)
                            .font(.caption2)
                    }
                } else {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let error {
                ContentUnavailableView("Нет данных о процессах", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView(refreshing ? "Читаем показатели процессов…" : "Ждём первый замер…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .dashboardCard()
    }

    private func groupList(_ groups: [ProcessGroup], selected: ProcessGroup.ID, scale: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            tableHeader("Приложения и группы", metric == .compressed ? "Доля" : "")
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(groups) { group in
                        groupRow(group, isSelected: group.id == selected, scale: scale)
                    }
                }
                .padding(5)
            }
        }
    }

    private func groupRow(_ group: ProcessGroup, isSelected: Bool, scale: UInt64) -> some View {
        let amount = metric.value(in: group)
        let fraction = scale > 0 ? min(1, Double(amount ?? 0) / Double(scale)) : 0
        let share = fraction.formatted(.percent.precision(.fractionLength(0...1)).locale(Locale(identifier: "ru_RU")))

        return Button {
            selectedID = group.id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: groupIcon(group))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(metric.color)
                    .frame(width: 24, height: 24)
                    .background(metric.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(metric.color.opacity(0.12))
                            Capsule().fill(metric.color)
                                .frame(width: geometry.size.width * fraction)
                        }
                    }
                    .frame(height: 3)
                    .accessibilityHidden(true)
                }

                VStack(alignment: .trailing, spacing: 3) {
                    Text(memorySize(amount))
                        .font(.callout.monospacedDigit())
                    if metric == .compressed, amount != nil {
                        Text(share)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 78, alignment: .trailing)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(isSelected ? metric.color.opacity(0.15) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("\(group.name) · процессов: \(group.processes.count)")
    }

    private func processList(_ group: ProcessGroup) -> some View {
        let rows = visibleProcesses(in: group)
        let count = rows.count == group.processes.count
            ? "Процессов: \(group.processes.count)"
            : "\(rows.count) из \(group.processes.count)"
        return VStack(alignment: .leading, spacing: 0) {
            tableHeader(group.name, count)
            HStack {
                Text("Процесс")
                Spacer(minLength: 4)
                Text(metric == .compressed ? "До сжатия" : "След в памяти")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .font(.caption2)
            .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { process in
                        HStack(spacing: 7) {
                            Text(process.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text("PID \(String(process.id))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(memorySize(metric.value(in: process)))
                                .monospacedDigit()
                                .frame(width: 82, alignment: .trailing)
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .help("\(process.name) · PID \(String(process.id))")
                        Divider().opacity(0.45).padding(.leading, 12)
                    }
                }
            }
            .id(group.id)
        }
    }

    private func tableHeader(_ title: String, _ detail: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text(detail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055))
    }

    private var searchTerm: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func visibleGroups(in snapshot: ProcessSnapshot) -> [ProcessGroup] {
        let searchTerm = self.searchTerm
        return snapshot.groups.filter { group in
            searchTerm.isEmpty || group.name.localizedStandardContains(searchTerm)
                || group.processes.contains { matches($0, searchTerm) }
        }.sorted { lhs, rhs in
            let a = metric.value(in: lhs) ?? 0
            let b = metric.value(in: rhs) ?? 0
            if a != b { return a > b }
            if lhs.name != rhs.name { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    private func visibleProcesses(in group: ProcessGroup) -> [ProcessMemory] {
        let searchTerm = self.searchTerm
        let matchesGroup = searchTerm.isEmpty || group.name.localizedStandardContains(searchTerm)
        return group.processes.filter { matchesGroup || matches($0, searchTerm) }.sorted { lhs, rhs in
            let a = metric.value(in: lhs) ?? 0
            let b = metric.value(in: rhs) ?? 0
            return a == b ? lhs.id < rhs.id : a > b
        }
    }

    private func matches(_ process: ProcessMemory, _ searchTerm: String) -> Bool {
        process.name.localizedStandardContains(searchTerm) || String(process.id).contains(searchTerm)
    }

    private func groupIcon(_ group: ProcessGroup) -> String {
        switch group.id {
        case "simulator": "iphone"
        case "android-emulator": "apps.iphone"
        default: group.processes.count > 1 ? "square.stack" : "app"
        }
    }
}
