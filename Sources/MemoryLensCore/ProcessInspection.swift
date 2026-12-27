import Foundation
import LensWire
#if os(macOS)
import LensSampling
#endif

package struct ProcessInspection: Sendable {
    package typealias LaunchOptions = LensWire.LaunchOptions

    package let executablePath: String?
    package let startedAt: Date?
    package let options: LaunchOptions

    package init(_ details: ProcessDetails) {
        executablePath = details.path
        startedAt = details.startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        options = details.options
    }

    #if os(macOS)
    package static func read(pid: Int32) -> Self? { HostSampler().details(of: pid).map(Self.init) }
    #endif
}
