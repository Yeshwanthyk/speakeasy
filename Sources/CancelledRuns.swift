import Foundation

/// The runs somebody has cancelled. A cancellation may come before its run has
/// started, so it is remembered; only the latest ones are, as run IDs grow.
final class CancelledRuns: @unchecked Sendable {
    static let limit = 64

    private let lock = NSLock()
    private var runs: [UInt64] = []

    func insert(_ run: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard run != startupWarmupRunID, !runs.contains(run) else { return }
        runs.append(run)
        if runs.count > Self.limit { runs.removeFirst() }
    }

    func contains(_ run: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runs.contains(run)
    }
}
