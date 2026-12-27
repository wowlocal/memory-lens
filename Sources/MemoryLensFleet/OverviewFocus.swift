import MemoryLensCore

/// Which resource the overview shows wide. The others shrink to a number. With `all`, every one
/// of them gets an equal, full form. The numbers are kept in the settings.
package enum OverviewFocus: Int, CaseIterable, Sendable {
    case memory, cpu, gpu, disk, all

    /// In the order of the sections of a machine, whose first one is about everything too.
    package static let allCases: [OverviewFocus] = [.all, .memory, .cpu, .gpu, .disk]
    package static let key = "overviewFocus"

    /// How much room a resource gets.
    package enum Form: Sendable { case brief, full, wide }

    package var section: MachineSection? { self == .all ? nil : MachineSection.resources[rawValue] }
    /// The same place among the sections of a machine. The agents have none here.
    package init?(_ section: MachineSection) {
        if section == .overview { self = .all } else if let index = MachineSection.resources.firstIndex(of: section) { self.init(rawValue: index) } else { return nil }
    }
    package var place: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    package var title: String { section?.title ?? "Всё" }
    /// Whether the load of the last minutes is on screen.
    package var showsLoad: Bool { self == .cpu || self == .gpu || self == .all }

    package func form(of section: MachineSection) -> Form {
        self == .all ? .full : section == self.section ? .wide : .brief
    }
}
