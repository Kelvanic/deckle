import XCTest
@testable import Deckle

final class AppDeskBindingsTests: XCTestCase {
    @MainActor
    func testBindingsPersistUpdateRemoveAndPruneDeletedSetups() throws {
        let suite = "DeckleAppDeskBindingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        XCTAssertTrue(state.appDeskBindings.isEmpty)

        let read = try XCTUnwrap(state.deskSetups.first)
        let write = try XCTUnwrap(state.deskSetups.dropFirst().first)

        state.setAppDeskBinding(bundleID: "md.obsidian", appName: "Obsidian", setupID: read.id)
        XCTAssertEqual(state.appDeskBindings.count, 1)
        XCTAssertEqual(state.appDeskBindings.first?.setupID, read.id)

        // Updating an existing bundle ID replaces its setup without duplicating.
        state.setAppDeskBinding(bundleID: "md.obsidian", appName: "Obsidian", setupID: write.id)
        XCTAssertEqual(state.appDeskBindings.count, 1)
        XCTAssertEqual(state.appDeskBindings.first?.setupID, write.id)

        let reloaded = AppState(defaults: defaults)
        XCTAssertEqual(reloaded.appDeskBindings, state.appDeskBindings)

        // Deleting a bound setup prunes its dangling binding and clears any active override.
        reloaded.updateFrontmostApp("md.obsidian", selfBundleID: "app.deckle.Deckle")
        XCTAssertEqual(reloaded.activeAppSetup?.id, write.id)
        reloaded.deskSetups.removeAll { $0.id == write.id }
        XCTAssertTrue(reloaded.appDeskBindings.isEmpty)
        XCTAssertNil(reloaded.activeAppSetup)
    }

    @MainActor
    func testBoundToUnboundRestoresOriginalSettingsWithoutTouchingUserDefaults() throws {
        let suite = "DeckleAppDeskTransientTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.textureID = "recycled-kraft"
        state.intensity = 0.31
        state.grainScale = 2.0
        state.grainStrength = 1.4
        state.matteStrength = 0.25

        let read = DeskSetup(name: "Read", textureID: "book-cream", intensity: 0.22,
                             grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.0)
        state.deskSetups = [read]
        state.setAppDeskBinding(bundleID: "com.apple.Preview", appName: "Preview", setupID: read.id)

        // Snapshot saved UserDefaults before activating the bound app.
        let savedTexture = defaults.string(forKey: "textureID")
        let savedIntensity = defaults.double(forKey: "intensity")
        let savedScale = defaults.double(forKey: "grainScale")
        let savedStrength = defaults.double(forKey: "grainStrength")
        let savedMatte = defaults.double(forKey: "matteStrength")

        // Activating Preview overlays Read without changing saved preferences.
        state.updateFrontmostApp("com.apple.Preview", selfBundleID: "app.deckle.Deckle")
        XCTAssertEqual(state.activeAppSetup, read)
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")
        XCTAssertEqual(state.effectiveIntensity, 0.22, accuracy: 0.00001)
        XCTAssertEqual(state.effectiveGrainAdjustments, .init(scale: 1.0, strength: 1.0, matte: 0.0))

        XCTAssertEqual(state.textureID, "recycled-kraft")
        XCTAssertEqual(state.intensity, 0.31, accuracy: 0.00001)
        XCTAssertEqual(defaults.string(forKey: "textureID"), savedTexture)
        XCTAssertEqual(defaults.double(forKey: "intensity"), savedIntensity, accuracy: 0.00001)
        XCTAssertEqual(defaults.double(forKey: "grainScale"), savedScale, accuracy: 0.00001)
        XCTAssertEqual(defaults.double(forKey: "grainStrength"), savedStrength, accuracy: 0.00001)
        XCTAssertEqual(defaults.double(forKey: "matteStrength"), savedMatte, accuracy: 0.00001)

        // Moving to an unbound app restores original settings and still never writes UserDefaults.
        state.updateFrontmostApp("com.apple.Safari", selfBundleID: "app.deckle.Deckle")
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "recycled-kraft")
        XCTAssertEqual(state.effectiveIntensity, 0.31, accuracy: 0.00001)
        XCTAssertEqual(state.effectiveGrainAdjustments, .init(scale: 2.0, strength: 1.4, matte: 0.25))
        XCTAssertEqual(defaults.string(forKey: "textureID"), savedTexture)
        XCTAssertEqual(defaults.double(forKey: "intensity"), savedIntensity, accuracy: 0.00001)
    }

    @MainActor
    func testManualChangeInBoundAppSuspendsOverrideUntilLeavingForAnotherApp() throws {
        let suite = "DeckleAppDeskSuspendTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deckleID = "app.deckle.Deckle"
        let state = AppState(defaults: defaults)
        state.textureID = "recycled-kraft"
        state.intensity = 0.31

        let read = DeskSetup(name: "Read", textureID: "book-cream", intensity: 0.22,
                             grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.0)
        state.deskSetups = [read]
        state.setAppDeskBinding(bundleID: "com.apple.Preview", appName: "Preview", setupID: read.id)

        state.updateFrontmostApp("com.apple.Preview", selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")

        // Opening Deckle itself does not count as leaving Preview.
        state.updateFrontmostApp(deckleID, selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")

        // User manually picks Espresso while in Preview: saved and override suspended.
        state.textureID = "espresso"
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "espresso")
        XCTAssertEqual(defaults.string(forKey: "textureID"), "espresso")

        // Returning from Deckle to Preview does not overwrite the manual choice.
        state.updateFrontmostApp("com.apple.Preview", selfBundleID: deckleID)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "espresso")

        // Opening Deckle again and coming back to Preview still keeps it suspended.
        state.updateFrontmostApp(deckleID, selfBundleID: deckleID)
        state.updateFrontmostApp("com.apple.Preview", selfBundleID: deckleID)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "espresso")

        // Switching to another app clears suspension, so returning to Preview re-applies Read.
        state.updateFrontmostApp("com.apple.Safari", selfBundleID: deckleID)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "espresso")

        state.updateFrontmostApp("com.apple.Preview", selfBundleID: deckleID)
        XCTAssertEqual(state.activeAppSetup, read)
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")
    }

    @MainActor
    func testAppRulesAndPreviewPriority() throws {
        let suite = "DeckleAppDeskPriorityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        let read = DeskSetup(name: "Read", textureID: "book-cream", intensity: 0.22,
                             grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.0)
        state.deskSetups = [read]
        state.setAppDeskBinding(bundleID: "com.apple.Preview", appName: "Preview", setupID: read.id)

        // Excluded app rule prevents activeAppSetup from engaging.
        state.appRuleMode = .except
        state.ruleApps = [.init(bundleID: "com.apple.Preview", name: "Preview")]
        state.updateFrontmostApp("com.apple.Preview", selfBundleID: "app.deckle.Deckle")
        XCTAssertNil(state.activeAppSetup)

        state.appRuleMode = .everywhere
        XCTAssertEqual(state.activeAppSetup, read)

        // Paper Mill preview takes priority over activeAppSetup and restores it when closed.
        let draft = CustomPaper(name: "Draft")
        state.previewPaper = draft
        XCTAssertEqual(state.effectiveTexture.id, draft.id)
        XCTAssertEqual(state.effectiveIntensity, state.intensity, accuracy: 0.00001)
        state.previewPaper = nil
        XCTAssertEqual(state.effectiveTexture.id, "book-cream")
        XCTAssertEqual(state.effectiveIntensity, 0.22, accuracy: 0.00001)
    }

    @MainActor
    func testSliderAdjustmentInBoundAppIsTemporary() throws {
        let suite = "DeckleAppDeskDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deckleID = "app.deckle.Deckle"
        let state = AppState(defaults: defaults)
        state.textureID = "evening-shade"
        state.intensity = 0.22
        state.grainScale = 2.0
        state.grainStrength = 1.5
        state.matteStrength = 0.30

        let write = DeskSetup(name: "Write", textureID: "clear-veil", intensity: 0.18,
                              grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.10)
        state.deskSetups = [write]
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: write.id)

        // While Xcode is active, displayed paper and values match the active app setup.
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.displayedTexture.id, "clear-veil")
        XCTAssertEqual(state.activeAppBinding?.appName, "Xcode")
        XCTAssertEqual(state.effectiveIntensity, 0.18, accuracy: 0.00001)
        XCTAssertEqual(state.effectiveGrainAdjustments.matte, 0.10, accuracy: 0.00001)

        XCTAssertTrue(state.isDisplaying(write))

        // Sliders adjust the displayed setup without touching saved settings or the setup itself.
        state.adjustDisplayedSettings(intensity: 0.26)
        state.adjustDisplayedSettings(grainScale: 4, grainStrength: 1.2, matteStrength: 0.2)
        XCTAssertEqual(state.effectiveTexture.id, "clear-veil")
        XCTAssertEqual(state.effectiveIntensity, 0.26, accuracy: 0.00001)
        XCTAssertEqual(state.effectiveGrainAdjustments, .init(scale: 4, strength: 1.2, matte: 0.2))
        XCTAssertFalse(state.isDisplaying(write))
        XCTAssertEqual(state.deskSetups, [write])
        XCTAssertEqual(defaults.string(forKey: "textureID"), "evening-shade")
        XCTAssertEqual(defaults.double(forKey: "intensity"), 0.22, accuracy: 0.00001)
        XCTAssertEqual(defaults.double(forKey: "grainScale"), 2.0, accuracy: 0.00001)

        // Returning from Deckle to Xcode keeps the adjustment.
        state.updateFrontmostApp(deckleID, selfBundleID: deckleID)
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveIntensity, 0.26, accuracy: 0.00001)

        // Leaving restores the saved paper; coming back starts from the setup again.
        state.updateFrontmostApp("com.apple.Safari", selfBundleID: deckleID)
        XCTAssertEqual(state.effectiveTexture.id, "evening-shade")
        XCTAssertEqual(state.effectiveIntensity, 0.22, accuracy: 0.00001)
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.activeAppSetup, write)
    }

    @MainActor
    func testSaveCurrentStoresDisplayedAppSetup() throws {
        let suite = "DeckleAppDeskSaveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.textureID = "evening-shade"
        state.intensity = 0.31
        let write = DeskSetup(name: "Write", textureID: "clear-veil", intensity: 0.18,
                              grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.10)
        state.deskSetups = [write]
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: write.id)
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: "app.deckle.Deckle")
        state.adjustDisplayedSettings(intensity: 0.26)

        XCTAssertTrue(state.saveDeskSetup(name: "Mine"))
        let saved = try XCTUnwrap(state.deskSetups.last)
        XCTAssertEqual(saved.textureID, "clear-veil")
        XCTAssertEqual(saved.intensity, 0.26, accuracy: 0.00001)
        XCTAssertEqual(saved.matteStrength, 0.10, accuracy: 0.00001)
        XCTAssertTrue(state.isDisplaying(saved))
        XCTAssertEqual(state.textureID, "evening-shade")
    }

    @MainActor
    func testAdjustingDuringPreviewKeepsSavedPaper() throws {
        let suite = "DeckleAppDeskPreviewAdjustTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.textureID = "evening-shade"
        state.intensity = 0.31
        let write = DeskSetup(name: "Write", textureID: "clear-veil", intensity: 0.18,
                              grainScale: 1.0, grainStrength: 1.0)
        state.deskSetups = [write]
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: write.id)
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: "app.deckle.Deckle")

        state.previewPaper = CustomPaper(name: "Draft")
        state.adjustDisplayedSettings(intensity: 0.32)
        XCTAssertEqual(state.effectiveIntensity, 0.32, accuracy: 0.00001)
        state.previewPaper = nil
        XCTAssertEqual(state.textureID, "evening-shade")
        XCTAssertEqual(state.intensity, 0.32, accuracy: 0.00001)
    }

    @MainActor
    func testStarterSetupIDsAreDeterministicAcrossFreshDefaults() throws {
        let suite = "DeckleAppDeskStarterUUIDTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(
            DeskSetup.starters.map { $0.id.uuidString.lowercased() },
            [
                "00000000-0000-4000-8000-000000000001",
                "00000000-0000-4000-8000-000000000002",
                "00000000-0000-4000-8000-000000000003",
            ]
        )

        // Simulate a fresh install where `deskSetups` was never persisted to UserDefaults.
        let readID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let encoded = try JSONEncoder().encode([
            AppState.AppDeskBinding(bundleID: "md.obsidian", appName: "Obsidian", setupID: readID),
        ])
        defaults.set(encoded, forKey: "appDeskBindings")
        XCTAssertNil(defaults.data(forKey: "deskSetups"))

        let reloaded = AppState(defaults: defaults)
        XCTAssertEqual(reloaded.appDeskBindings.count, 1)
        XCTAssertEqual(reloaded.appDeskBindings.first?.setupID, readID)
    }

    @MainActor
    func testPausedSnoozedAndPowerPausedShowAndEditSavedSettingsInBoundApp() throws {
        let suite = "DeckleAppDeskInactiveStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deckleID = "app.deckle.Deckle"
        let state = AppState(defaults: defaults)
        state.textureID = "evening-shade"
        state.intensity = 0.31
        let write = DeskSetup(name: "Write", textureID: "clear-veil", intensity: 0.18,
                              grainScale: 1.0, grainStrength: 1.0, matteStrength: 0.10)
        state.deskSetups = [write]
        state.setAppDeskBinding(bundleID: "com.apple.dt.Xcode", appName: "Xcode", setupID: write.id)
        state.updateFrontmostApp("com.apple.dt.Xcode", selfBundleID: deckleID)
        XCTAssertEqual(state.activeAppSetup, write)

        // Snoozing hides the per-app override so menu chrome matches saved settings.
        state.snooze(minutes: 30)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.displayedTexture.id, "evening-shade")
        XCTAssertEqual(state.effectiveIntensity, 0.31, accuracy: 0.00001)
        state.cancelSnooze()
        XCTAssertEqual(state.activeAppSetup, write)

        // Power-pausing likewise shows saved settings and restores the app setup on resume.
        state.pauseOnBattery = true
        state.isOnBattery = true
        XCTAssertTrue(state.isPowerPaused)
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.displayedTexture.id, "evening-shade")
        state.resumeFromPowerPause()
        XCTAssertEqual(state.activeAppSetup, write)

        // Pausing shows saved settings; adjusting sliders or saving a setup while paused
        // operates on saved settings and suspends the app override upon re-enabling.
        state.isEnabled = false
        XCTAssertNil(state.activeAppSetup)
        XCTAssertTrue(state.saveDeskSetup(name: "Base Copy"))
        XCTAssertEqual(state.deskSetups.last?.textureID, "evening-shade")

        state.adjustDisplayedSettings(intensity: 0.36)
        XCTAssertEqual(state.intensity, 0.36, accuracy: 0.00001)
        state.isEnabled = true
        XCTAssertNil(state.activeAppSetup)
        XCTAssertEqual(state.effectiveTexture.id, "evening-shade")
        XCTAssertEqual(state.effectiveIntensity, 0.36, accuracy: 0.00001)
    }

    func testPerAppSetupStringsExistInAllLocalizationCatalogs() throws {
        let required = [
            "Add App Setup…",
            "App setups",
            "Automatically switch desk setup when a chosen app is active.",
            "Choose apps to pair with a desk setup",
            "Using %@ for %@",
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
