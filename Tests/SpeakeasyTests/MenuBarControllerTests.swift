import AppKit
import Foundation
import XCTest
@testable import Speakeasy

@MainActor
final class MenuBarControllerTests: XCTestCase {
    nonisolated override class func setUp() {
        super.setUp()
        // NSStatusBar asserts without a window-server connection, which
        // NSApplication opens. Headless runners have no session at all.
        MainActor.assumeIsolated { _ = NSApplication.shared }
    }

    nonisolated override func setUpWithError() throws {
        try XCTSkipIf(CGSessionCopyCurrentDictionary() == nil, "No window-server session")
    }

    private func makeStore() -> TranscriptStore {
        TranscriptStore(fileURL: testScratchDirectory
            .appendingPathComponent("speakeasy-menu-\(UUID().uuidString)/history.json"))
    }

    func testMenuIsCompactAndOpensSettings() {
        let controller = MenuBarController(store: makeStore())
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)

        XCTAssertEqual(menu.items.first?.title, "Speakeasy")
        XCTAssertNotNil(menu.items.first?.view)
        XCTAssertTrue(menu.items.contains { $0.title == "No transcripts yet" })
        let settings = menu.items.first { $0.title == "Settings…" }
        XCTAssertEqual(settings?.keyEquivalent, ",")
        XCTAssertEqual(settings?.keyEquivalentModifierMask, [.command])
        XCTAssertEqual(menu.items.last?.title, "Quit Speakeasy")
        XCTAssertEqual(menu.items.filter { $0.submenu != nil }.map(\.title), ["Microphone", "Speech Model"])
    }

    func testDictationRowFollowsState() throws {
        var recording = false
        var busy = false
        var toggles = 0
        let controller = MenuBarController(
            store: makeStore(),
            toggleDictation: { toggles += 1 },
            canCancelDictation: { busy },
            isRecording: { recording }
        )
        let menu = NSMenu()

        controller.menuNeedsUpdate(menu)
        let start = try XCTUnwrap(menu.items.firstIndex { $0.title == "Start Dictation" })
        XCTAssertTrue(menu.items[start].isEnabled)
        menu.performActionForItem(at: start)
        XCTAssertEqual(toggles, 1)

        recording = true
        busy = true
        controller.menuNeedsUpdate(menu)
        let stop = try XCTUnwrap(menu.items.first { $0.title == "Stop Dictation" })
        XCTAssertTrue(stop.isEnabled)
        XCTAssertTrue(menu.items.contains { $0.title == "Cancel Recording" })

        recording = false
        controller.menuNeedsUpdate(menu)
        let waiting = try XCTUnwrap(menu.items.first { $0.title == "Start Dictation" })
        XCTAssertFalse(waiting.isEnabled)
    }

    func testPickersMarkAndChangeSelection() throws {
        var pickedMicrophone: String?
        var pickedModel: ASRModelKind?
        let controller = MenuBarController(
            store: makeStore(),
            currentASRModelKind: { .parakeet110M },
            selectASRModel: { pickedModel = $0 },
            isModelInstalled: { $0 == .parakeetUnified },
            availableInputDevices: { [MicrophoneDevice(uid: "usb", name: "USB Mic")] },
            selectInputDevice: { pickedMicrophone = $0 }
        )
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)

        let microphones = try XCTUnwrap(menu.items.first { $0.title == "Microphone" }?.submenu)
        XCTAssertEqual(microphones.items.map(\.title), ["System Default", "USB Mic"])
        XCTAssertEqual(microphones.items.map(\.state), [.on, .off])
        microphones.performActionForItem(at: 1)
        XCTAssertEqual(pickedMicrophone, "usb")

        // Models that would need a download are left to Settings.
        let models = try XCTUnwrap(menu.items.first { $0.title == "Speech Model" }?.submenu)
        XCTAssertEqual(models.items.map(\.title), ["Parakeet Fast", "Parakeet Accurate", "", "All Models…"])
        XCTAssertEqual(models.items.first?.state, .on)
        models.performActionForItem(at: 1)
        XCTAssertEqual(pickedModel, .parakeetUnified)
    }

    func testMenuCapsRecentsAndPreservesHistoryActions() {
        let store = makeStore()
        for index in 1...8 { store.append("Transcript \(index)") }
        let controller = MenuBarController(store: store)
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)

        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? String }, [
            "Transcript 8", "Transcript 7", "Transcript 6", "Transcript 5", "Transcript 4"
        ])
        XCTAssertTrue(menu.items.contains { $0.title == "Copy Last Transcript" })
        let newest = menu.items.first { $0.representedObject as? String == "Transcript 8" }
        XCTAssertEqual(newest?.keyEquivalent, "v")
        XCTAssertEqual(newest?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("All Transcripts") })
    }

    func testSessionActionsRemainConditional() {
        let controller = MenuBarController(
            store: makeStore(),
            canCancelDictation: { true },
            canRetryFailedCapture: { true },
            canDiscardFailedCapture: { false }
        )
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        XCTAssertTrue(menu.items.contains { $0.title == "Cancel Transcription" })
        XCTAssertTrue(menu.items.contains { $0.title == "Retry Failed Capture" })
        XCTAssertFalse(menu.items.contains { $0.title == "Discard Failed Capture" })
    }

    func testMenuDoesNotLoadSettingsOrCorrections() {
        var count = 0
        let controller = MenuBarController(store: makeStore(), loadCorrections: {
            count += 1
            return []
        })
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        XCTAssertEqual(count, 0)
        XCTAssertFalse(menu.items.contains { $0.title == "Corrections…" })
    }
}
