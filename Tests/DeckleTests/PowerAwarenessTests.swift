import XCTest
@testable import Deckle

final class PowerAwarenessTests: XCTestCase {
    @MainActor
    func testPowerTogglesDefaultOffAndPersist() throws {
        let suite = "DecklePowerAwarenessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        XCTAssertFalse(state.pauseInLowPowerMode)
        XCTAssertFalse(state.pauseOnBattery)

        state.pauseInLowPowerMode = true
        state.pauseOnBattery = true

        let reloaded = AppState(defaults: defaults)
        XCTAssertTrue(reloaded.pauseInLowPowerMode)
        XCTAssertTrue(reloaded.pauseOnBattery)
    }

    @MainActor
    func testPowerPolicyHidesOverlayAndAllowsPreviewOverride() throws {
        let suite = "DecklePowerPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.isEnabled = true

        // Opt-in: neither condition hides when toggles are off.
        XCTAssertTrue(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: true, onBattery: true))

        state.pauseInLowPowerMode = true
        XCTAssertFalse(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: true, onBattery: false))
        XCTAssertTrue(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: false, onBattery: true))
        XCTAssertTrue(state.shouldShowOverlay, "shouldShowOverlay stays tied to enabled/snoozed state")

        state.pauseInLowPowerMode = false
        state.pauseOnBattery = true
        XCTAssertFalse(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: false, onBattery: true))
        XCTAssertTrue(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: true, onBattery: false))

        // Paper Mill preview overrides power policy, while excluded displays still win.
        state.previewPaper = CustomPaper(name: "Draft")
        XCTAssertTrue(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: true, onBattery: true))
        state.excludedDisplays.insert("1")
        XCTAssertFalse(state.overlayIsVisible(on: "1", frontmost: nil, lowPowerMode: true, onBattery: true))
    }
}
