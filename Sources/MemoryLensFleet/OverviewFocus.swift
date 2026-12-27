import MemoryLensCore

/// Which resource the overview shows wide. The others shrink to a number. With `all`, every one
/// of them gets an equal, full form. The first four match the sections of a machine.
package enum OverviewFocus: Int, CaseIterable, Sendable {
    case memory, cpu, gpu, disk, all

    package static let key = "overviewFocus"

    /// How much room a resource gets.
    package enum Form: Sendable { case brief, full, wide }

    package var section: MachineSection? { self == .all ? nil : MachineSection(rawValue: rawValue) }
    package var title: String { section?.title ?? "Всё" }
    /// Whether the load of the last minutes is on screen.
    package var showsLoad: Bool { self == .cpu || self == .gpu || self == .all }

    package func form(of section: MachineSection) -> Form {
        self == .all ? .full : section == self.section ? .wide : .brief
    }
}
