import XCTest
@testable import Speakeasy

final class CancelledRunsTests: XCTestCase {
    func testRemembersACancellationThatComesBeforeItsRun() {
        let runs = CancelledRuns()
        runs.insert(7)
        XCTAssertTrue(runs.contains(7))
        XCTAssertFalse(runs.contains(8))
    }

    func testNeverCancelsStartupWarmup() {
        let runs = CancelledRuns()
        runs.insert(startupWarmupRunID)
        XCTAssertFalse(runs.contains(startupWarmupRunID))
    }

    func testForgetsTheOldestPastItsLimit() {
        let runs = CancelledRuns()
        for run in 1...UInt64(CancelledRuns.limit + 1) { runs.insert(run) }
        XCTAssertFalse(runs.contains(1))
        XCTAssertTrue(runs.contains(2))
        XCTAssertTrue(runs.contains(UInt64(CancelledRuns.limit + 1)))
    }
}
