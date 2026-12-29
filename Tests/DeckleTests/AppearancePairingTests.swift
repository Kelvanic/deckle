import XCTest
@testable import Deckle

final class AppearancePairingTests: XCTestCase {
    @MainActor
    func testAppearancePairingDefaultsPersistAndCleanUpOnDeletion() throws {
        let suite = "DeckleAppearancePairingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        XCTAssertNil(state.lightModeSetupID)
        XCTAssertNil(state.darkModeSetupID)

        let read = try XCTUnwrap(state.deskSetups.first)
        let unwind = try XCTUnwrap(state.deskSetups.last)
        state.lightModeSetupID = read.id
        state.darkModeSetupID = unwind.id

        let reloaded = AppState(defaults: defaults)
        XCTAssertEqual(reloaded.lightModeSetupID, read.id)
        XCTAssertEqual(reloaded.darkModeSetupID, unwind.id)

        // Removing a paired setup clears its dangling pairing reference.
        reloaded.deskSetups.removeAll { $0.id == unwind.id }
        XCTAssertEqual(reloaded.lightModeSetupID, read.id)
        XCTAssertNil(reloaded.darkModeSetupID)
    }

    @MainActor
    func testRelaunchWithUnchangedAppearancePreservesManualChoice() throws {
        let suite = "DeckleAppearanceRelaunchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 2, grainStrength: 1.25, matteStrength: 0.25)
        state.deskSetups = [lightSetup, darkSetup]
        state.lightModeSetupID = lightSetup.id
        state.darkModeSetupID = darkSetup.id

        // First observation applies Dark setup and records lastAppliedAppearance.
        XCTAssertTrue(state.handleSystemAppearance(.dark))
        XCTAssertTrue(state.matches(darkSetup))
        XCTAssertEqual(state.lastAppliedAppearance, .dark)

        // User manually overrides paper while in Dark mode.
        state.textureID = "carbon-ledger"
        state.intensity = 0.35

        // Relaunching while still in Dark mode does not overwrite the manual paper.
        let relaunched = AppState(defaults: defaults)
        XCTAssertEqual(relaunched.lastAppliedAppearance, .dark)
        XCTAssertFalse(relaunched.handleSystemAppearance(.dark))
        XCTAssertEqual(relaunched.textureID, "carbon-ledger")
        XCTAssertEqual(relaunched.intensity, 0.35, accuracy: 0.00001)

        // Switching to Light mode next morning applies Light setup.
        XCTAssertTrue(relaunched.handleSystemAppearance(.light))
        XCTAssertTrue(relaunched.matches(lightSetup))
        XCTAssertEqual(relaunched.lastAppliedAppearance, .light)
    }

    @MainActor
    func testChoosingSetupForCurrentAppearanceAppliesImmediately() throws {
        let suite = "DeckleAppearanceImmediateApplyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 1, grainStrength: 1)
        state.deskSetups = [lightSetup, darkSetup]

        // System is currently Dark (unpaired so far).
        XCTAssertFalse(state.handleSystemAppearance(.dark))
        XCTAssertEqual(state.currentAppearance, .dark)

        // Picking a Light setup while in Dark mode does not change the current desk.
        state.lightModeSetupID = lightSetup.id
        XCTAssertFalse(state.matches(lightSetup))

        // Picking a Dark setup while in Dark mode applies immediately.
        state.darkModeSetupID = darkSetup.id
        XCTAssertTrue(state.matches(darkSetup))
    }

    @MainActor
    func testDeferredAppearanceReappliesOnSnoozeEndResumeAndPreviewClose() throws {
        let suite = "DeckleAppearanceDeferredTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 2, grainStrength: 1.25)
        state.deskSetups = [lightSetup, darkSetup]
        state.lightModeSetupID = lightSetup.id
        state.darkModeSetupID = darkSetup.id

        // Start in Light mode.
        XCTAssertTrue(state.handleSystemAppearance(.light))
        XCTAssertTrue(state.matches(lightSetup))

        // 1. Sunset while snoozed -> deferred until snooze ends.
        state.snooze(minutes: 30)
        XCTAssertFalse(state.handleSystemAppearance(.dark))
        XCTAssertTrue(state.matches(lightSetup))
        state.cancelSnooze()
        XCTAssertTrue(state.matches(darkSetup), "Dark setup must apply when snooze ends")

        // 2. Sunrise while paused -> deferred until re-enabled.
        state.isEnabled = false
        XCTAssertFalse(state.handleSystemAppearance(.light))
        XCTAssertTrue(state.matches(darkSetup))
        state.isEnabled = true
        XCTAssertTrue(state.matches(lightSetup), "Light setup must apply when resuming from pause")

        // 3. Sunset while previewing a Paper Mill draft -> deferred until preview closes.
        state.previewPaper = CustomPaper(name: "Draft")
        XCTAssertFalse(state.handleSystemAppearance(.dark))
        XCTAssertTrue(state.matches(lightSetup))
        state.previewPaper = nil
        XCTAssertTrue(state.matches(darkSetup), "Dark setup must apply when Paper Mill preview closes")
    }

    @MainActor
    func testManualChangeWhileSnoozedOrPausedSupersedesPendingAppearance() throws {
        let suite = "DeckleAppearanceManualSupersedeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 2, grainStrength: 1.25)
        state.deskSetups = [lightSetup, darkSetup]
        state.lightModeSetupID = lightSetup.id
        state.darkModeSetupID = darkSetup.id

        // Start in Light mode.
        XCTAssertTrue(state.handleSystemAppearance(.light))
        XCTAssertTrue(state.matches(lightSetup))

        // Snooze -> switch to Dark -> pick recycled-kraft -> resume -> stays recycled-kraft.
        state.snooze(minutes: 30)
        XCTAssertFalse(state.handleSystemAppearance(.dark))
        state.textureID = "recycled-kraft"
        state.cancelSnooze()
        XCTAssertEqual(state.textureID, "recycled-kraft")
        XCTAssertEqual(state.lastAppliedAppearance, .dark)

        // Pause -> switch to Light -> tweak intensity/matte -> resume -> keeps manual finish.
        state.isEnabled = false
        XCTAssertFalse(state.handleSystemAppearance(.light))
        state.intensity = 0.33
        state.matteStrength = 0.40
        state.isEnabled = true
        XCTAssertEqual(state.textureID, "recycled-kraft")
        XCTAssertEqual(state.intensity, 0.33, accuracy: 0.00001)
        XCTAssertEqual(state.matteStrength, 0.40, accuracy: 0.00001)
        XCTAssertEqual(state.lastAppliedAppearance, .light)

        // Subsequent Dark transition still applies the paired Dark setup.
        XCTAssertTrue(state.handleSystemAppearance(.dark))
        XCTAssertTrue(state.matches(darkSetup))
    }

    @MainActor
    func testPriorityOrderAppSetupBeatsAppearanceSetupBeatsManualChoice() throws {
        let suite = "DeckleAppearancePriorityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deckleID = "app.deckle.Deckle"
        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 1, grainStrength: 1)
        let codeSetup = DeskSetup(name: "Code", textureID: "clear-veil", intensity: 0.14, grainScale: 0.5, grainStrength: 0.75)
        state.deskSetups = [lightSetup, darkSetup, codeSetup]
        state.lightModeSetupID = lightSetup.id
        state.darkModeSetupID = darkSetup.id
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: codeSetup.id)

        // Start in Light mode in an unbound app -> Light appearance setup shows.
        XCTAssertTrue(state.handleSystemAppearance(.light))
        state.updateFrontmostApp("com.apple.Safari", selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")

        // Enter bound app (Xcode) -> App setup takes priority over Light appearance.
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveTexture.id, "clear-veil")
        XCTAssertEqual(state.effectiveIntensity, 0.14, accuracy: 0.00001)

        // Sunset happens while inside Xcode: base updates to Dark setup, but Xcode's
        // active app setup stays on screen (App setup > Appearance setup).
        XCTAssertTrue(state.handleSystemAppearance(.dark))
        XCTAssertEqual(state.activeAppSetup, codeSetup)
        XCTAssertEqual(state.effectiveTexture.id, "clear-veil")
        XCTAssertEqual(state.effectiveIntensity, 0.14, accuracy: 0.00001)

        // Leaving Xcode for an unbound app reveals the new Dark appearance setup.
        state.updateFrontmostApp("com.apple.Safari", selfBundleID: deckleID)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "evening-shade")
        XCTAssertEqual(state.effectiveIntensity, 0.30, accuracy: 0.00001)
    }

    @MainActor
    func testStarterAppearancePairingsSurviveFreshDefaultsReload() throws {
        let suite = "DeckleAppearanceStarterUUIDTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let readID = "00000000-0000-4000-8000-000000000001"
        let unwindID = "00000000-0000-4000-8000-000000000003"
        defaults.set(readID, forKey: "lightModeSetupID")
        defaults.set(unwindID, forKey: "darkModeSetupID")
        XCTAssertNil(defaults.data(forKey: "deskSetups"))

        let reloaded = AppState(defaults: defaults)
        XCTAssertEqual(reloaded.lightModeSetupID?.uuidString.lowercased(), readID)
        XCTAssertEqual(reloaded.darkModeSetupID?.uuidString.lowercased(), unwindID)
    }

    @MainActor
    func testSliderChangeViaAdjustDisplayedSettingsWhilePausedInBoundAppSupersedesPendingAppearance() throws {
        let suite = "DeckleAppearanceBoundPausedAdjustTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deckleID = "app.deckle.Deckle"
        let state = AppState(defaults: defaults)
        let lightSetup = DeskSetup(name: "Day", textureID: "book-cream", intensity: 0.20, grainScale: 1, grainStrength: 1)
        let darkSetup = DeskSetup(name: "Night", textureID: "evening-shade", intensity: 0.30, grainScale: 1, grainStrength: 1)
        let codeSetup = DeskSetup(name: "Code", textureID: "clear-veil", intensity: 0.14, grainScale: 0.5, grainStrength: 0.75)
        state.deskSetups = [lightSetup, darkSetup, codeSetup]
        state.lightModeSetupID = lightSetup.id
        state.darkModeSetupID = darkSetup.id
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: codeSetup.id)

        XCTAssertTrue(state.handleSystemAppearance(.light))
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.activeAppSetup, codeSetup)

        // Pause while in Xcode -> sunset defers Dark setup -> drag slider via UI entry point.
        state.isEnabled = false
        XCTAssertFalse(state.handleSystemAppearance(.dark))
        state.adjustDisplayedSettings(intensity: 0.34, matteStrength: 0.45)

        // Resuming preserves the manual tweak instead of overwriting with Night or Code.
        state.isEnabled = true
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.textureID, "book-cream")
        XCTAssertEqual(state.intensity, 0.34, accuracy: 0.00001)
        XCTAssertEqual(state.matteStrength, 0.45, accuracy: 0.00001)
        XCTAssertEqual(state.lastAppliedAppearance, .dark)
    }

    func testAppearanceStringsExistInAllLocalizationCatalogs() throws {
        let required = ["Dark appearance", "Light appearance", "Off"]
        for language in AppLanguage.allCases {
            let path = try XCTUnwrap(language.bundle.path(forResource: "Localizable", ofType: "strings"))
            let catalog = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            for key in required {
                XCTAssertNotNil(catalog[key], "Missing '\(key)' in \(language.rawValue)")
            }
        }
    }
}
