import XCTest
@testable import Speakeasy

final class OnboardingStoreTests: XCTestCase {
    func testNeedsOnboardingUntilCompletedWithAllPermissions() {
        XCTAssertTrue(OnboardingStore.needsOnboarding(
            isComplete: false, microphone: .granted, accessibility: .granted
        ))
        XCTAssertFalse(OnboardingStore.needsOnboarding(
            isComplete: true, microphone: .granted, accessibility: .granted
        ))
    }

    func testRevokedPermissionReopensOnboarding() {
        XCTAssertTrue(OnboardingStore.needsOnboarding(
            isComplete: true, microphone: .denied, accessibility: .granted
        ))
        XCTAssertTrue(OnboardingStore.needsOnboarding(
            isComplete: true, microphone: .granted, accessibility: .denied
        ))
    }

    func testCompletionFlagPersists() throws {
        let suite = testDefaultsSuiteName("OnboardingStoreTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { removeTestDefaults(suite) }

        XCTAssertFalse(OnboardingStore.isComplete(defaults: defaults))
        OnboardingStore.markComplete(defaults: defaults)
        XCTAssertTrue(OnboardingStore.isComplete(defaults: defaults))
    }
}
