import Dispatch
import LensSampling

public enum FolderSize {
    /// Bytes that some folders take, counted now, each thing once. Nil when that takes longer than
    /// `seconds` or a folder is gone.
    public static func measure(_ folders: [String], seconds: Int) -> UInt64? {
        let deadline = DispatchTime.now() + .seconds(seconds)
        var sum: UInt64 = 0
        for folder in folders where !folders.contains(where: { $0 != folder && Projects.isInside(folder, $0) }) {
            guard let scanner = DiskScanner(folder) else { return nil }
            let stop = DispatchWorkItem { scanner.cancel() }
            DispatchQueue.global().asyncAfter(deadline: deadline, execute: stop)
            defer { stop.cancel() }
            guard let tree = scanner.run() else { return nil }
            sum += tree.allocated
        }
        return sum
    }
}
