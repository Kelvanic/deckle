import AppKit
import Combine

/// Central observable state. The menu UI writes to it; the overlay controller
/// observes it and updates the on-screen windows.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var language: AppLanguage {
        didSet { defaults.set(language.rawValue, forKey: AppLanguage.preferenceKey) }
    }

    @Published var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.enabled)
            if !isEnabled {
                powerPauseOverridden = false
            } else {
                applyPendingAppearanceIfNeeded()
            }
            refreshActiveAppSetup()
        }
    }

    /// Overall overlay opacity (drives the overlay windows' alphaValue).
    @Published var intensity: Double {
        didSet {
            defaults.set(intensity, forKey: Keys.intensity)
            noteManualSettingChange()
        }
    }

    @Published var textureID: String {
        didSet {
            defaults.set(textureID, forKey: Keys.texture)
            noteManualSettingChange()
        }
    }

    /// While set to a future date, the overlay hides even if isEnabled.
    @Published var snoozeUntil: Date? {
        didSet {
            scheduleSnoozeExpiry()
            if !isSnoozed { applyPendingAppearanceIfNeeded() }
            refreshActiveAppSetup()
        }
    }

    /// Display IDs (as strings) the overlay should skip.
    @Published var excludedDisplays: Set<String> {
        didSet { defaults.set(Array(excludedDisplays), forKey: Keys.excluded) }
    }

    /// When on, overlay windows opt out of screen capture. macOS screenshots
    /// honour this; apps capturing through ScreenCaptureKit may not.
    @Published var hideFromCapture: Bool {
        didSet { defaults.set(hideFromCapture, forKey: Keys.hideFromCapture) }
    }

    /// When on, hides the paper overlay while macOS Low Power Mode is active.
    @Published var pauseInLowPowerMode: Bool {
        didSet {
            defaults.set(pauseInLowPowerMode, forKey: Keys.pauseInLowPowerMode)
            if pauseInLowPowerMode && isLowPowerMode { powerPauseOverridden = false }
            refreshActiveAppSetup()
        }
    }

    /// When on, hides the paper overlay while running on battery power.
    @Published var pauseOnBattery: Bool {
        didSet {
            defaults.set(pauseOnBattery, forKey: Keys.pauseOnBattery)
            if pauseOnBattery && isOnBattery { powerPauseOverridden = false }
            refreshActiveAppSetup()
        }
    }

    enum PowerPauseReason: Equatable {
        case lowPowerMode
        case battery
    }

    /// Live macOS power states updated by `OverlayController`; never persisted.
    @Published var isLowPowerMode = false {
        didSet {
            if isLowPowerMode != oldValue { powerPauseOverridden = false }
            refreshActiveAppSetup()
        }
    }

    @Published var isOnBattery = false {
        didSet {
            if isOnBattery != oldValue { powerPauseOverridden = false }
            refreshActiveAppSetup()
        }
    }

    /// Transient user override for the current power-pause condition; resets
    /// whenever the power state changes or Deckle is paused.
    @Published private(set) var powerPauseOverridden = false

    var powerPauseReason: PowerPauseReason? {
        guard !powerPauseOverridden else { return nil }
        if pauseInLowPowerMode && isLowPowerMode { return .lowPowerMode }
        if pauseOnBattery && isOnBattery { return .battery }
        return nil
    }

    var isPowerPaused: Bool { shouldShowOverlay && powerPauseReason != nil }

    /// True while the overlay is active and not hidden by comparison or power policy.
    var isEffectivelyActive: Bool { shouldShowOverlay && !isComparingOriginal && !isPowerPaused }

    func resumeFromPowerPause() {
        if powerPauseReason != nil {
            powerPauseOverridden = true
            refreshActiveAppSetup()
        }
    }

    /// Grain size multiplier (0.5 fine … 4 grainy), applied to every texture.
    @Published var grainScale: Double {
        didSet {
            defaults.set(grainScale, forKey: Keys.grainScale)
            noteManualSettingChange()
        }
    }

    /// Grain visibility multiplier (0.25 … 2), applied to every texture.
    @Published var grainStrength: Double {
        didSet {
            defaults.set(grainStrength, forKey: Keys.grainStrength)
            noteManualSettingChange()
        }
    }

    /// Matte finish strength: neutralizes bright highlights without adding visible grain.
    @Published var matteStrength: Double {
        didSet {
            defaults.set(matteStrength, forKey: Keys.matteStrength)
            noteManualSettingChange()
        }
    }

    var grainAdjustments: TextureRenderer.GrainAdjustments {
        .init(scale: grainScale, strength: grainStrength, matte: matteStrength)
    }

    // MARK: App rules

    enum AppRuleMode: String, CaseIterable {
        case everywhere, except, only
    }

    struct RuleApp: Codable, Equatable, Identifiable {
        var bundleID: String
        var name: String
        var id: String { bundleID }
    }

    /// Whether the overlay shows everywhere, everywhere except listed apps,
    /// or only while a listed app is frontmost.
    @Published var appRuleMode: AppRuleMode {
        didSet {
            defaults.set(appRuleMode.rawValue, forKey: Keys.appRuleMode)
            refreshActiveAppSetup()
        }
    }

    @Published var ruleApps: [RuleApp] {
        didSet {
            if let data = try? JSONEncoder().encode(ruleApps) {
                defaults.set(data, forKey: Keys.ruleApps)
            }
            refreshActiveAppSetup()
        }
    }

    /// Visibility verdict for the given frontmost app. Deckle itself is
    /// always allowed so the overlay stays visible while using our own UI.
    func appRuleAllows(frontmost bundleID: String?) -> Bool {
        guard appRuleMode != .everywhere else { return true }
        guard let bundleID, bundleID != Bundle.main.bundleIdentifier else { return true }
        let listed = ruleApps.contains { $0.bundleID == bundleID }
        switch appRuleMode {
        case .everywhere: return true
        case .except: return !listed
        case .only: return listed
        }
    }

    /// User-created papers, editable in the Paper Mill.
    @Published var customPapers: [CustomPaper] {
        didSet {
            if let data = try? JSONEncoder().encode(customPapers) {
                defaults.set(data, forKey: Keys.customPapers)
            }
            // If the active paper was deleted, fall back to the default.
            if !customPapers.contains(where: { $0.id == textureID }),
               textureID.hasPrefix("custom-"),
               TexturePreset.all.first(where: { $0.id == textureID }) == nil {
                textureID = TexturePreset.all[0].id
            }
            refreshActiveAppSetup()
        }
    }

    /// Draft paper the Paper Mill is previewing live on the real overlay
    /// windows. Deliberately not persisted and not written to `defaults` —
    /// it only ever lives as long as the editor window.
    @Published var previewPaper: CustomPaper? {
        didSet {
            if previewPaper == nil { applyPendingAppearanceIfNeeded() }
        }
    }

    /// Comparison never changes saved settings or a running snooze.
    @Published var isComparingOriginal = false

    // MARK: Pets

    /// Desktop companions are opt-in and independent of the paper overlay.
    @Published var petsEnabled: Bool {
        didSet { defaults.set(petsEnabled, forKey: Keys.petsEnabled) }
    }

    @Published var petKind: PetKind {
        didSet { defaults.set(petKind.rawValue, forKey: Keys.petKind) }
    }

    @Published var petMood: PetMood {
        didSet { defaults.set(petMood.rawValue, forKey: Keys.petMood) }
    }

    @Published var petSize: PetSize {
        didSet { defaults.set(petSize.rawValue, forKey: Keys.petSize) }
    }

    /// nil means "main display" — follow the first eligible screen.
    @Published var petDisplayID: String? {
        didSet { defaults.set(petDisplayID, forKey: Keys.petDisplay) }
    }

    /// Pet visibility follows its own enabled flag plus the same app rules
    /// and display exclusions as the paper. Snooze, comparison, and Paper
    /// Mill previews never affect it.
    func petsAreVisible(on displayID: String, frontmost bundleID: String?) -> Bool {
        petsEnabled && !excludedDisplays.contains(displayID)
            && appRuleAllows(frontmost: bundleID)
    }

    @Published var deskSetups: [DeskSetup] {
        didSet {
            if let data = try? JSONEncoder().encode(deskSetups) {
                defaults.set(data, forKey: Keys.deskSetups)
            }
            let validIDs = Set(deskSetups.map(\.id))
            if let id = lightModeSetupID, !validIDs.contains(id) { lightModeSetupID = nil }
            if let id = darkModeSetupID, !validIDs.contains(id) { darkModeSetupID = nil }
            let pruned = appDeskBindings.filter { validIDs.contains($0.setupID) }
            if pruned.count != appDeskBindings.count {
                appDeskBindings = pruned
            }
            refreshActiveAppSetup()
        }
    }

    enum SystemAppearance: String, Codable, Equatable {
        case light, dark
    }

    /// Optional desk setup applied automatically when macOS switches to Light appearance.
    @Published var lightModeSetupID: UUID? {
        didSet {
            defaults.set(lightModeSetupID?.uuidString, forKey: Keys.lightModeSetupID)
            if lightModeSetupID != oldValue, lightModeSetupID != nil, currentAppearance == .light {
                applyAppearanceSetup(for: .light, force: true)
            }
        }
    }

    /// Optional desk setup applied automatically when macOS switches to Dark appearance.
    @Published var darkModeSetupID: UUID? {
        didSet {
            defaults.set(darkModeSetupID?.uuidString, forKey: Keys.darkModeSetupID)
            if darkModeSetupID != oldValue, darkModeSetupID != nil, currentAppearance == .dark {
                applyAppearanceSetup(for: .dark, force: true)
            }
        }
    }

    /// Live macOS system appearance observed by `OverlayController`; never persisted.
    @Published private(set) var currentAppearance: SystemAppearance?

    /// Last appearance already processed, persisted so relaunching without a
    /// theme change never overwrites a manually chosen paper.
    private(set) var lastAppliedAppearance: SystemAppearance? {
        didSet {
            defaults.set(lastAppliedAppearance?.rawValue, forKey: Keys.lastAppliedAppearance)
        }
    }

    /// Records the current macOS appearance and applies its paired setup when
    /// the appearance differs from `lastAppliedAppearance`.
    @discardableResult
    func handleSystemAppearance(_ appearance: SystemAppearance) -> Bool {
        currentAppearance = appearance
        return applyPendingAppearanceIfNeeded()
    }

    /// Reapplies a deferred appearance switch once Deckle resumes from pause,
    /// snooze, or a Paper Mill preview.
    @discardableResult
    func applyPendingAppearanceIfNeeded() -> Bool {
        guard let appearance = currentAppearance else { return false }
        guard lastAppliedAppearance != appearance else { return false }
        return applyAppearanceSetup(for: appearance, force: false)
    }

    /// Applies the paired setup for `appearance`. Uses `isApplyingInternalSetup`
    /// so an active per-app override keeps higher priority
    /// (Preview > App setup > Appearance setup > Manual choice).
    @discardableResult
    private func applyAppearanceSetup(for appearance: SystemAppearance, force: Bool) -> Bool {
        if !force && lastAppliedAppearance == appearance { return false }
        guard let targetID = appearance == .dark ? darkModeSetupID : lightModeSetupID else {
            lastAppliedAppearance = appearance
            return false
        }
        guard previewPaper == nil, shouldShowOverlay else {
            if force { lastAppliedAppearance = nil }
            return false
        }
        guard let setup = deskSetups.first(where: { $0.id == targetID }),
              setup.hasValidSettings, paperExists(id: setup.textureID)
        else {
            lastAppliedAppearance = appearance
            return false
        }
        lastAppliedAppearance = appearance
        guard !matches(setup) else { return false }
        isApplyingInternalSetup = true
        defer { isApplyingInternalSetup = false }
        isComparingOriginal = false
        textureID = setup.textureID
        intensity = setup.intensity
        grainScale = setup.grainScale
        grainStrength = setup.grainStrength
        matteStrength = setup.matteStrength
        return true
    }

    struct AppDeskBinding: Codable, Equatable, Identifiable {
        var bundleID: String
        var appName: String
        var setupID: UUID
        var id: String { bundleID }
    }

    /// Per-app desk setup bindings applied as a transient overlay override when
    /// a listed app is frontmost. Never mutates saved paper/finish preferences.
    @Published var appDeskBindings: [AppDeskBinding] {
        didSet {
            if let data = try? JSONEncoder().encode(appDeskBindings) {
                defaults.set(data, forKey: Keys.appDeskBindings)
            }
            refreshActiveAppSetup()
        }
    }

    /// Transient per-app desk setup override currently shown on screen,
    /// including any slider adjustments. Never persisted to `UserDefaults`;
    /// cleared when leaving the bound app or when suspended by choosing a
    /// different paper or setup.
    @Published private(set) var activeAppSetup: DeskSetup?

    /// The app and saved setup `activeAppSetup` was loaded from. While these
    /// are unchanged, refreshes keep the temporary slider adjustments.
    private var activeAppSource: (bundleID: String, setup: DeskSetup)?

    /// Last non-Deckle frontmost app, so opening Deckle's own UI does not count
    /// as leaving a bound app.
    private(set) var activeAppBundleID: String?

    /// Bound app whose override was suspended by a manual change; clears only
    /// when switching to a different non-Deckle app.
    private(set) var suspendedAppBundleID: String?

    /// Internal guard so programmatic base-setting updates (e.g. appearance
    /// changes) do not count as a manual user change that suspends an active
    /// per-app override.
    private var isApplyingInternalSetup = false

    /// Active per-app binding corresponding to `activeAppSetup`, for menu status display.
    var activeAppBinding: AppDeskBinding? {
        guard activeAppSetup != nil, let bundleID = activeAppBundleID else { return nil }
        return appDeskBindings.first { $0.bundleID == bundleID }
    }

    /// Applies an intensity or finish edit from the menu. While an app setup is
    /// on screen the edit adjusts only that override and lasts until the user
    /// leaves the app; otherwise, or during a Paper Mill preview, it is saved.
    func adjustDisplayedSettings(
        intensity newIntensity: Double? = nil,
        grainScale newGrainScale: Double? = nil,
        grainStrength newGrainStrength: Double? = nil,
        matteStrength newMatteStrength: Double? = nil
    ) {
        if previewPaper == nil, var adjusted = activeAppSetup {
            if let newIntensity { adjusted.intensity = newIntensity }
            if let newGrainScale { adjusted.grainScale = newGrainScale }
            if let newGrainStrength { adjusted.grainStrength = newGrainStrength }
            if let newMatteStrength { adjusted.matteStrength = newMatteStrength }
            activeAppSetup = adjusted
        } else {
            if let newIntensity { intensity = newIntensity }
            if let newGrainScale { grainScale = newGrainScale }
            if let newGrainStrength { grainStrength = newGrainStrength }
            if let newMatteStrength { matteStrength = newMatteStrength }
        }
    }

    func setAppDeskBinding(bundleID: String, appName: String, setupID: UUID?) {
        guard let setupID else {
            appDeskBindings.removeAll { $0.bundleID == bundleID }
            if suspendedAppBundleID == bundleID { suspendedAppBundleID = nil }
            return
        }
        if let index = appDeskBindings.firstIndex(where: { $0.bundleID == bundleID }) {
            appDeskBindings[index].appName = appName
            appDeskBindings[index].setupID = setupID
        } else {
            appDeskBindings.append(AppDeskBinding(bundleID: bundleID, appName: appName, setupID: setupID))
        }
        if activeAppBundleID == bundleID {
            suspendedAppBundleID = nil
            refreshActiveAppSetup()
        }
    }

    /// Updates the active per-app override for the frontmost application.
    /// Activating Deckle itself never counts as leaving the current app.
    func updateFrontmostApp(_ bundleID: String?, selfBundleID: String? = Bundle.main.bundleIdentifier) {
        if let bundleID, let selfBundleID, bundleID == selfBundleID {
            return
        }
        if bundleID != activeAppBundleID {
            if suspendedAppBundleID != nil, bundleID != suspendedAppBundleID {
                suspendedAppBundleID = nil
            }
            activeAppBundleID = bundleID
        }
        refreshActiveAppSetup()
    }

    private func noteManualSettingChange() {
        guard !isApplyingInternalSetup else { return }
        if previewPaper == nil, let currentAppearance {
            lastAppliedAppearance = currentAppearance
        }
        if activeAppSetup != nil, let bundleID = activeAppBundleID {
            suspendedAppBundleID = bundleID
            clearActiveAppSetup()
        } else if previewPaper == nil,
                  let bundleID = activeAppBundleID,
                  appDeskBindings.contains(where: { $0.bundleID == bundleID }) {
            suspendedAppBundleID = bundleID
        }
    }

    private func clearActiveAppSetup() {
        activeAppSource = nil
        if activeAppSetup != nil { activeAppSetup = nil }
    }

    private func refreshActiveAppSetup() {
        guard shouldShowOverlay,
              !isPowerPaused,
              let bundleID = activeAppBundleID,
              bundleID != suspendedAppBundleID,
              appRuleAllows(frontmost: bundleID),
              let binding = appDeskBindings.first(where: { $0.bundleID == bundleID }),
              let setup = deskSetups.first(where: { $0.id == binding.setupID }),
              setup.hasValidSettings,
              paperExists(id: setup.textureID)
        else {
            clearActiveAppSetup()
            return
        }
        if let source = activeAppSource, source.bundleID == bundleID, source.setup == setup { return }
        activeAppSource = (bundleID, setup)
        activeAppSetup = setup
    }

    func paperExists(id: String) -> Bool {
        TexturePreset.all.contains { $0.id == id } || customPapers.contains { $0.id == id }
    }

    func matches(_ setup: DeskSetup) -> Bool {
        textureID == setup.textureID && abs(intensity - setup.intensity) < 0.00001
            && grainScale == setup.grainScale && abs(grainStrength - setup.grainStrength) < 0.00001
            && abs(matteStrength - setup.matteStrength) < 0.00001
    }

    /// Whether the desk shows `setup`, including through an active app setup.
    func isDisplaying(_ setup: DeskSetup) -> Bool {
        activeAppSetup?.hasSameSettings(as: setup) ?? matches(setup)
    }

    @discardableResult
    func apply(_ setup: DeskSetup) -> Bool {
        guard setup.hasValidSettings, paperExists(id: setup.textureID), previewPaper == nil else { return false }
        isComparingOriginal = false
        // Explicit setup choice supersedes any pending theme transition.
        if let currentAppearance { lastAppliedAppearance = currentAppearance }
        textureID = setup.textureID
        intensity = setup.intensity
        grainScale = setup.grainScale
        grainStrength = setup.grainStrength
        matteStrength = setup.matteStrength
        cancelSnooze()
        resumeFromPowerPause()
        isEnabled = true
        return true
    }

    @discardableResult
    func saveDeskSetup(name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, deskSetups.count < 8, previewPaper == nil else { return false }
        // Save what the menu and screen show, including an active app setup.
        let finish = effectiveGrainAdjustments
        let setup = DeskSetup(name: String(trimmed.prefix(32)),
                              textureID: activeAppSetup?.textureID ?? textureID,
                              intensity: effectiveIntensity, grainScale: finish.scale,
                              grainStrength: finish.strength, matteStrength: finish.matte)
        guard setup.hasValidSettings, paperExists(id: setup.textureID) else { return false }
        deskSetups.append(setup)
        return true
    }

    func powerPolicyAllows(lowPowerMode: Bool? = nil, onBattery: Bool? = nil) -> Bool {
        if powerPauseOverridden { return true }
        if pauseInLowPowerMode && (lowPowerMode ?? isLowPowerMode) { return false }
        if pauseOnBattery && (onBattery ?? isOnBattery) { return false }
        return true
    }

    func overlayIsVisible(
        on displayID: String,
        frontmost bundleID: String?,
        lowPowerMode: Bool? = nil,
        onBattery: Bool? = nil
    ) -> Bool {
        !excludedDisplays.contains(displayID) && !isComparingOriginal
            && (previewPaper != nil
                || (shouldShowOverlay
                    && appRuleAllows(frontmost: bundleID)
                    && powerPolicyAllows(lowPowerMode: lowPowerMode, onBattery: onBattery)))
    }

    func preset(for id: String) -> TexturePreset {
        if let custom = customPapers.first(where: { $0.id == id }) {
            return TexturePreset(custom: custom)
        }
        return TexturePreset.preset(id: id)
    }

    var texture: TexturePreset { preset(for: textureID) }

    /// The paper shown on the main desk card: matches an active per-app setup
    /// override when one is on screen, without showing unsaved Paper Mill drafts.
    var displayedTexture: TexturePreset {
        if let activeAppSetup, paperExists(id: activeAppSetup.textureID) {
            return preset(for: activeAppSetup.textureID)
        }
        return texture
    }

    /// What the overlay windows should render right now. Priority:
    /// Paper Mill preview > active per-app setup > appearance/saved selection.
    var effectiveTexture: TexturePreset {
        if let previewPaper { return TexturePreset(custom: previewPaper) }
        if let activeAppSetup, paperExists(id: activeAppSetup.textureID) {
            return preset(for: activeAppSetup.textureID)
        }
        return texture
    }

    var effectiveIntensity: Double {
        if previewPaper != nil { return intensity }
        if let activeAppSetup { return activeAppSetup.intensity }
        return intensity
    }

    var effectiveGrainAdjustments: TextureRenderer.GrainAdjustments {
        if previewPaper != nil { return grainAdjustments }
        if let activeAppSetup {
            return .init(scale: activeAppSetup.grainScale,
                         strength: activeAppSetup.grainStrength,
                         matte: activeAppSetup.matteStrength)
        }
        return grainAdjustments
    }

    var isSnoozed: Bool {
        guard let until = snoozeUntil else { return false }
        return until > Date()
    }

    var shouldShowOverlay: Bool { isEnabled && !isSnoozed }

    func snooze(minutes: Int) {
        snoozeUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
    }

    func cancelSnooze() {
        snoozeUntil = nil
    }

    // MARK: - Private

    private enum Keys {
        static let enabled = "isEnabled"
        static let intensity = "intensity"
        static let texture = "textureID"
        static let excluded = "excludedDisplays"
        static let hideFromCapture = "hideFromCapture"
        static let pauseInLowPowerMode = "pauseInLowPowerMode"
        static let pauseOnBattery = "pauseOnBattery"
        static let grainScale = "grainScale"
        static let grainStrength = "grainStrength"
        static let matteStrength = "matteStrength"
        static let appRuleMode = "appRuleMode"
        static let ruleApps = "ruleApps"
        static let customPapers = "customPapers"
        static let deskSetups = "deskSetups"
        static let lightModeSetupID = "lightModeSetupID"
        static let darkModeSetupID = "darkModeSetupID"
        static let lastAppliedAppearance = "lastAppliedAppearance"
        static let appDeskBindings = "appDeskBindings"
        static let petsEnabled = "petsEnabled"
        static let petKind = "petKind"
        static let petMood = "petMood"
        static let petSize = "petSize"
        static let petDisplay = "petDisplayID"
    }

    private let defaults: UserDefaults
    private var snoozeTimer: Timer?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        language = AppLanguage(rawValue: defaults.string(forKey: AppLanguage.preferenceKey) ?? "") ?? .english
        isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        intensity = defaults.object(forKey: Keys.intensity) as? Double ?? 0.22
        textureID = defaults.string(forKey: Keys.texture) ?? TexturePreset.all[0].id
        excludedDisplays = Set(defaults.stringArray(forKey: Keys.excluded) ?? [])
        hideFromCapture = defaults.bool(forKey: Keys.hideFromCapture)
        pauseInLowPowerMode = defaults.bool(forKey: Keys.pauseInLowPowerMode)
        pauseOnBattery = defaults.bool(forKey: Keys.pauseOnBattery)
        grainScale = defaults.object(forKey: Keys.grainScale) as? Double ?? 1.0
        grainStrength = defaults.object(forKey: Keys.grainStrength) as? Double ?? 1.0
        matteStrength = defaults.object(forKey: Keys.matteStrength) as? Double ?? 0.0
        appRuleMode = AppRuleMode(rawValue: defaults.string(forKey: Keys.appRuleMode) ?? "") ?? .everywhere
        ruleApps = Self.loadList(RuleApp.self, key: Keys.ruleApps, defaults: defaults) ?? []
        petKind = PetKind(rawValue: defaults.string(forKey: Keys.petKind) ?? "") ?? .cat
        petMood = PetMood(rawValue: defaults.string(forKey: Keys.petMood) ?? "") ?? .sleepy
        petSize = PetSize(rawValue: defaults.string(forKey: Keys.petSize) ?? "") ?? .medium
        petsEnabled = defaults.bool(forKey: Keys.petsEnabled)
        petDisplayID = defaults.string(forKey: Keys.petDisplay)
        customPapers = Self.loadCustomPapers(defaults: defaults)
        let loadedSetups = Self.loadList(DeskSetup.self, key: Keys.deskSetups, defaults: defaults)
            .map { Array($0.filter(\.hasValidSettings).prefix(8)) } ?? DeskSetup.starters
        deskSetups = loadedSetups
        let validSetupIDs = Set(loadedSetups.map(\.id))
        let savedLight = defaults.string(forKey: Keys.lightModeSetupID).flatMap(UUID.init(uuidString:))
        let savedDark = defaults.string(forKey: Keys.darkModeSetupID).flatMap(UUID.init(uuidString:))
        lightModeSetupID = savedLight.flatMap { validSetupIDs.contains($0) ? $0 : nil }
        darkModeSetupID = savedDark.flatMap { validSetupIDs.contains($0) ? $0 : nil }
        lastAppliedAppearance = defaults.string(forKey: Keys.lastAppliedAppearance)
            .flatMap(SystemAppearance.init(rawValue:))
        let loadedBindings = Self.loadList(AppDeskBinding.self, key: Keys.appDeskBindings, defaults: defaults) ?? []
        appDeskBindings = loadedBindings.filter { validSetupIDs.contains($0.setupID) }

        // Recover older preferences written by non-finite automation input.
        intensity = intensity.isFinite ? min(max(intensity, 0.05), 0.45) : 0.22
        grainScale = grainScale.isFinite
            ? [0.5, 1, 2, 4].min(by: { abs($0 - grainScale) < abs($1 - grainScale) }) ?? 1 : 1
        grainStrength = grainStrength.isFinite ? min(max(grainStrength, 0.25), 2) : 1
        matteStrength = matteStrength.isFinite ? min(max(matteStrength, 0), 1) : 0
    }

    // MARK: - Tolerant loading

    /// Decodes one list element without failing the whole list.
    private struct Lossy<Element: Decodable>: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws {
            value = try? Element(from: decoder)
        }
    }

    /// Key holding the raw bytes of a list that could not be fully read.
    static func unreadableKey(for key: String) -> String { "\(key).unreadable" }

    /// Loads a stored list element by element, so one entry this version
    /// can't read (a paper from a newer Deckle, or a damaged record) doesn't
    /// discard the rest. The original bytes are kept under a side key before
    /// the next save can overwrite them. Returns nil when nothing is stored.
    private static func loadList<Element: Decodable>(
        _ type: Element.Type, key: String, defaults: UserDefaults
    ) -> [Element]? {
        guard let data = defaults.data(forKey: key) else { return nil }
        // Keep the first preserved copy: it is the one closest to the data
        // the user actually had.
        func preserve() {
            if defaults.data(forKey: unreadableKey(for: key)) == nil {
                defaults.set(data, forKey: unreadableKey(for: key))
            }
        }
        guard let entries = try? JSONDecoder().decode([Lossy<Element>].self, from: data) else {
            preserve()
            return []
        }
        let readable = entries.compactMap(\.value)
        if readable.count != entries.count { preserve() }
        return readable
    }

    /// Custom papers also recover entries preserved by an earlier launch
    /// that this version can now read (for example after downgrading and
    /// upgrading again). The backup is dropped once nothing in it is lost.
    private static func loadCustomPapers(defaults: UserDefaults) -> [CustomPaper] {
        var papers = loadList(CustomPaper.self, key: Keys.customPapers, defaults: defaults) ?? []
        let backupKey = unreadableKey(for: Keys.customPapers)
        guard let backup = defaults.data(forKey: backupKey),
              let preserved = try? JSONDecoder().decode([Lossy<CustomPaper>].self, from: backup)
        else { return papers }
        let known = Set(papers.map(\.id))
        let recovered = preserved.compactMap(\.value).filter { !known.contains($0.id) }
        papers.append(contentsOf: recovered)
        if preserved.allSatisfy({ $0.value != nil }) {
            if !recovered.isEmpty, let data = try? JSONEncoder().encode(papers) {
                defaults.set(data, forKey: Keys.customPapers)
            }
            defaults.removeObject(forKey: backupKey)
        }
        return papers
    }

    private func scheduleSnoozeExpiry() {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        guard let until = snoozeUntil, until > Date() else { return }
        snoozeTimer = Timer.scheduledTimer(
            withTimeInterval: until.timeIntervalSinceNow,
            repeats: false
        ) { [weak self] _ in
            // Timer blocks are not actor-isolated; hop explicitly.
            Task { @MainActor [weak self] in self?.snoozeUntil = nil }
        }
        // A snooze ending seconds late is invisible; a coalesced CPU wakeup
        // is real battery savings.
        snoozeTimer?.tolerance = min(60, until.timeIntervalSinceNow * 0.1)
    }
}
