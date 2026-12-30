import XCTest
@testable import Speakeasy

final class SettingsInsightsTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func stats(words: Int, attempts: Int) -> AggregateStats {
        var stats = AggregateStats()
        stats.wordCount = words
        stats.attemptCount = attempts
        return stats
    }

    func testDaysCoverFourteenDaysEndingToday() throws {
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 28, hour: 10)))
        let document = DiagnosticsDocument(dailyBuckets: [
            DailyStats(day: "2026-09-26", aggregate: stats(words: 40, attempts: 2)),
            DailyStats(day: "2026-09-27", aggregate: stats(words: 90, attempts: 3)),
            DailyStats(day: "2026-09-28", aggregate: stats(words: 10, attempts: 1)),
            DailyStats(day: "2026-09-01", aggregate: stats(words: 500, attempts: 9))
        ])
        let insights = SettingsInsights.make(document: document, now: now, calendar: calendar)
        XCTAssertEqual(insights.days.count, 14)
        XCTAssertEqual(insights.days.last?.id, "2026-09-28")
        XCTAssertEqual(insights.days.last?.isToday, true)
        XCTAssertEqual(insights.days.first?.id, "2026-09-15")
        XCTAssertEqual(insights.days.map(\.dictations).reduce(0, +), 6, "the Sep 1 bucket is outside the window")
    }

    func testFixedWordsNameHitsByWrittenFormAndDropDeletedCorrections() {
        let debug = TranscriptCorrection(heard: "deepug", written: "debug")
        let debugAgain = TranscriptCorrection(heard: "de bug", written: "debug")
        let hillclimb = TranscriptCorrection(heard: "health climb", written: "hillclimb")
        let document = DiagnosticsDocument(correctionHits: [
            debug.id.uuidString: 3,
            debugAgain.id.uuidString: 2,
            hillclimb.id.uuidString: 4,
            UUID().uuidString: 50
        ])
        let insights = SettingsInsights.make(
            document: document,
            now: Date(),
            corrections: [debug, debugAgain, hillclimb]
        )
        XCTAssertEqual(insights.fixedWords, [
            SettingsInsights.Tally(id: "debug", count: 5),
            SettingsInsights.Tally(id: "hillclimb", count: 4)
        ])
    }

    func testAppsRankByCountAndFoldTheTailIntoOther() {
        let document = DiagnosticsDocument(deliveryApps: [
            "com.a": 50, "com.b": 30, "com.c": 10, "com.d": 5, "com.e": 3, "com.f": 2
        ])
        let insights = SettingsInsights.make(document: document, now: Date(), appName: { $0.uppercased() })
        XCTAssertEqual(insights.apps.map(\.id), ["COM.A", "COM.B", "COM.C", "Other"])
        XCTAssertEqual(insights.apps.map(\.count), [50, 30, 10, 10])
        XCTAssertEqual(insights.appTotal, 100)
    }

    func testLevelSamplerIgnoresStaleSnapshots() {
        var sampler = LiveLevelSampler()
        let stale = MicrophoneLevelSnapshot(normalizedLevel: 0.5, sequence: 42)
        _ = sampler.next(stale)
        _ = sampler.next(stale)
        XCTAssertFalse(sampler.isLive)
        var level: Float = 0
        for sequence in 43...52 {
            level = sampler.next(MicrophoneLevelSnapshot(normalizedLevel: 0.2, sequence: UInt64(sequence)))
        }
        XCTAssertTrue(sampler.isLive)
        XCTAssertGreaterThan(level, 0.1)
        for _ in 0..<LiveLevelSampler.idleAfterTicks { _ = sampler.next(MicrophoneLevelSnapshot(normalizedLevel: 0.2, sequence: 52)) }
        XCTAssertFalse(sampler.isLive)
    }
}
