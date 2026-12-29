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

    @MainActor
    func testExposedPowerPausedStateReasonAndTemporaryResume() throws {
        let suite = "DecklePowerPausedUIStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.isEnabled = true
        state.pauseOnBattery = true
        state.pauseInLowPowerMode = true

        XCTAssertFalse(state.isPowerPaused)
        XCTAssertNil(state.powerPauseReason)
        XCTAssertTrue(state.isEffectivelyActive)

        state.isOnBattery = true
        XCTAssertTrue(state.shouldShowOverlay)
        XCTAssertTrue(state.isPowerPaused)
        XCTAssertEqual(state.powerPauseReason, .battery)
        XCTAssertFalse(state.isEffectivelyActive)
        XCTAssertFalse(state.overlayIsVisible(on: "1", frontmost: nil))

        // Low Power Mode takes precedence over battery when both apply.
        state.isLowPowerMode = true
        XCTAssertEqual(state.powerPauseReason, .lowPowerMode)

        // User can temporarily resume without mutating saved preferences.
        state.resumeFromPowerPause()
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)
        XCTAssertTrue(state.overlayIsVisible(on: "1", frontmost: nil))
        XCTAssertTrue(state.pauseOnBattery)
        XCTAssertTrue(state.pauseInLowPowerMode)

        // Power-state transitions clear the temporary override for the next cycle.
        state.isLowPowerMode = false
        XCTAssertTrue(state.isPowerPaused)
        XCTAssertEqual(state.powerPauseReason, .battery)
        state.isOnBattery = false
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)
    }

    @MainActor
    func testURLCommandsHandlePowerPause() throws {
        let suite = "DecklePowerURLCommandsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.isEnabled = true
        state.pauseOnBattery = true
        state.isOnBattery = true
        XCTAssertTrue(state.isPowerPaused)

        // deckle://toggle while power-paused shows the paper instead of disabling Deckle.
        URLCommands.handle(try XCTUnwrap(URL(string: "deckle://toggle")), state: state)
        XCTAssertTrue(state.isEnabled)
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)

        // Calling toggle again pauses Deckle as usual.
        URLCommands.handle(try XCTUnwrap(URL(string: "deckle://toggle")), state: state)
        XCTAssertFalse(state.isEnabled)

        // Re-enter battery pause and verify deckle://on shows the paper.
        state.isEnabled = true
        XCTAssertTrue(state.isPowerPaused)
        URLCommands.handle(try XCTUnwrap(URL(string: "deckle://on")), state: state)
        XCTAssertTrue(state.isEnabled)
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)

        // Re-trigger battery transition and verify deckle://resume clears power pause.
        state.isOnBattery = false
        state.isOnBattery = true
        XCTAssertTrue(state.isPowerPaused)
        URLCommands.handle(try XCTUnwrap(URL(string: "deckle://resume")), state: state)
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)
    }

    @MainActor
    func testApplyingDeskSetupAndInactiveTogglePreserveOverride() throws {
        let suite = "DecklePowerSetupAndToggleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.isEnabled = true
        state.pauseOnBattery = true
        state.isOnBattery = true
        XCTAssertTrue(state.isPowerPaused)

        // Applying a Desk Setup while power-paused shows the setup immediately.
        let setup = try XCTUnwrap(state.deskSetups.first)
        XCTAssertTrue(state.apply(setup))
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)

        // Enabling an inactive power rule must not drop an active override.
        XCTAssertFalse(state.isLowPowerMode)
        state.pauseInLowPowerMode = true
        XCTAssertFalse(state.isPowerPaused)
        XCTAssertTrue(state.isEffectivelyActive)

        // Re-enabling a currently active power rule does re-engage the pause.
        state.pauseOnBattery = false
        state.pauseOnBattery = true
        XCTAssertTrue(state.isPowerPaused)
    }

    func testPowerStringsExistInAllLocalizationCatalogs() throws {
        let required = [
            "Pause in Low Power Mode",
            "Pause on battery power",
            "Paused in Low Power Mode",
            "Paused on battery",
        ]
        for language in AppLanguage.allCases {
            let path = try XCTUnwrap(language.bundle.path(forResource: "Localizable", ofType: "strings"))
            let catalog = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            for key in required {
                XCTAssertNotNil(catalog[key], "Missing '\(key)' in \(language.rawValue)")
            }
        }
    }
}
