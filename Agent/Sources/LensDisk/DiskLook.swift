import LensSampling

extension DiskCache {
    /// Brings the newest scan that covers a path up to date and keeps it: by the journal of the
    /// disk where there is one, else by scanning this folder again. Nil when only a full scan of
    /// the path helps.
    func updated(covering path: String, threads: Int = DiskScanner.defaultThreads, started: (DiskScanner) -> Void = { _ in }) -> DiskTree? {
        guard let old = load(covering: path), old.knowsBuilds, let scanner = DiskScanner(old.root) else { return nil }
        started(scanner)
        guard let tree = scanner.update(old, threads: threads) ?? scanner.recount(path, in: old, threads: threads), tree.index(of: path) != nil else { return nil }
        save(tree)
        return tree
    }
}
