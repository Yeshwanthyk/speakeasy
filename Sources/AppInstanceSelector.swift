import Foundation

enum AppInstanceSelector {
    struct Descriptor: Equatable {
        let pid: Int32
        let bundleURL: URL?
        var launchDate: Date? = nil
    }

    enum Decision: Equatable {
        case proceed
        /// A copy at a better install location is running; explain and quit.
        case terminateSelf(preferred: Descriptor)
        /// The same bundle is already running; hand over to it and quit quietly.
        case yieldToRunning(Descriptor)
        case terminateOthers([Int32])
    }

    /// The best install location wins. Between copies at equally good
    /// locations the one that launched first wins, so a short-lived extra
    /// process (a snapshot run, a double launch) never quits the running app.
    static func decide(current: Descriptor, others: [Descriptor]) -> Decision {
        let competitors = others.filter { $0.pid != current.pid }
        let currentRank = installRank(for: current.bundleURL)
        let outranked = competitors.filter { installRank(for: $0.bundleURL) < currentRank }
        let peers = competitors.filter { installRank(for: $0.bundleURL) == currentRank }

        if let better = competitors
            .filter({ installRank(for: $0.bundleURL) > currentRank })
            .max(by: { installRank(for: $0.bundleURL) < installRank(for: $1.bundleURL) }) {
            return .terminateSelf(preferred: better)
        }

        if let earlier = peers.filter({ !launchedBefore(current, $0) }).min(by: launchedBefore) {
            return isSameBundle(current, earlier) ? .yieldToRunning(earlier) : .terminateSelf(preferred: earlier)
        }

        return outranked.isEmpty ? .proceed : .terminateOthers(outranked.map(\.pid))
    }

    /// Unknown launch dates count as later, so a copy with no date never wins a tie.
    private static func launchedBefore(_ lhs: Descriptor, _ rhs: Descriptor) -> Bool {
        switch (lhs.launchDate, rhs.launchDate) {
        case let (left?, right?): return left < right
        case (.some, nil): return true
        default: return false
        }
    }

    private static func isSameBundle(_ lhs: Descriptor, _ rhs: Descriptor) -> Bool {
        guard let left = lhs.bundleURL, let right = rhs.bundleURL else { return false }
        return left.standardizedFileURL.path == right.standardizedFileURL.path
    }

    private static func installRank(for bundleURL: URL?) -> Int {
        guard let bundleURL else { return 0 }

        let standardizedPath = bundleURL.standardizedFileURL.path
        if standardizedPath.hasPrefix("/Applications/") || standardizedPath == "/Applications" {
            return 2
        }
        if standardizedPath.hasPrefix(userApplicationsPath + "/") || standardizedPath == userApplicationsPath {
            return 1
        }
        return 0
    }

    private static let userApplicationsPath: String = {
        FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask).first?
            .standardizedFileURL.path ?? ""
    }()
}
