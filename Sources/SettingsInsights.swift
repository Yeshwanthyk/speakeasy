import Foundation

/// Chart-ready view of the locally stored diagnostics document for the
/// Advanced settings page. Built off the view body, on refresh.
struct SettingsInsights: Equatable {
    struct Day: Equatable, Identifiable {
        let id: String
        let date: Date
        let words: Int
        let dictations: Int
        let isToday: Bool
    }

    /// A labelled count for the ranked lists on the Advanced page.
    struct Tally: Equatable, Identifiable {
        let id: String
        let count: Int
    }

    static let chartDayCount = 14
    static let maxFixedWords = 5
    static let maxApps = 4
    static let empty = SettingsInsights(days: [], modelUsage: [:], averageWordsPerDictation: 0, fixedWords: [], apps: [])

    let days: [Day]
    /// Lifetime dictations per model, keyed by `ASRModelKind.preferenceValue`.
    let modelUsage: [String: Int]
    let averageWordsPerDictation: Int
    /// Delivered dictionary replacements per written form, most first.
    let fixedWords: [Tally]
    /// Pasted dictations per app, most first; the tail folds into "Other".
    let apps: [Tally]

    var appTotal: Int { apps.reduce(0) { $0 + $1.count } }

    func usage(of kind: ASRModelKind) -> Int { modelUsage[kind.preferenceValue, default: 0] }

    /// - Parameters:
    ///   - corrections: the user's current corrections, used to name hits.
    ///     Hits for deleted corrections are dropped.
    ///   - appName: display name for a bundle ID.
    static func make(
        document: DiagnosticsDocument,
        now: Date,
        calendar: Calendar = .current,
        corrections: [TranscriptCorrection] = [],
        appName: (String) -> String = { $0 }
    ) -> SettingsInsights {
        let byDay = Dictionary(document.dailyBuckets.map { ($0.day, $0.aggregate) }, uniquingKeysWith: { first, _ in first })
        let today = calendar.startOfDay(for: now)

        let days: [Day] = (0..<chartDayCount).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = dayKey(for: date, calendar: calendar)
            let stats = byDay[key]
            return Day(
                id: key,
                date: date,
                words: stats?.wordCount ?? 0,
                dictations: stats?.attemptCount ?? 0,
                isToday: offset == 0
            )
        }

        let lifetime = document.lifetime
        let usage = [
            ASRModelKind.parakeet110M.preferenceValue: lifetime.backends.parakeet110M,
            ASRModelKind.parakeetUnified.preferenceValue: lifetime.backends.parakeetUnified,
            ASRModelKind.cohereNano.preferenceValue: lifetime.backends.cohereNano,
            ASRModelKind.tinyASR.preferenceValue: lifetime.backends.tinyASR
        ]
        let average = lifetime.attemptCount > 0 ? lifetime.wordCount / lifetime.attemptCount : 0

        let written = Dictionary(corrections.map { ($0.id.uuidString, $0.written) }, uniquingKeysWith: { first, _ in first })
        var hitsByWord: [String: Int] = [:]
        for (id, count) in document.correctionHits where count > 0 {
            guard let word = written[id], !word.isEmpty else { continue }
            hitsByWord[word, default: 0] += count
        }
        let fixedWords = ranked(hitsByWord).prefix(maxFixedWords)

        var countsByApp: [String: Int] = [:]
        for (bundleID, count) in document.deliveryApps where count > 0 {
            countsByApp[appName(bundleID), default: 0] += count
        }
        var apps = ranked(countsByApp)
        if apps.count > maxApps {
            let other = apps[(maxApps - 1)...].reduce(0) { $0 + $1.count }
            apps = Array(apps.prefix(maxApps - 1)) + [Tally(id: "Other", count: other)]
        }

        return SettingsInsights(
            days: days,
            modelUsage: usage,
            averageWordsPerDictation: average,
            fixedWords: Array(fixedWords),
            apps: apps
        )
    }

    private static func ranked(_ counts: [String: Int]) -> [Tally] {
        counts
            .map { Tally(id: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.id < $1.id }
    }

    /// Daily bucket key (`yyyy-MM-dd` in `calendar`), shared with `DiagnosticsStore`.
    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}
