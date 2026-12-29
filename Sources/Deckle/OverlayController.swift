import AppKit
import Combine
import IOKit.ps

/// Owns one OverlayWindow per display and keeps them in sync with AppState
/// and with display configuration changes (plug/unplug, resolution change).
@MainActor
final class OverlayController {
    static let shared = OverlayController()

    private var windows: [CGDirectDisplayID: OverlayWindow] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var frontmostBundleID: String?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var appearanceObservation: NSKeyValueObservation?

    private init() {}

    private var refreshScheduled = false

    /// Coalesces refresh bursts (e.g. every tick of a slider drag) into at
    /// most ~30 refreshes/second — regenerating the grain tile on every
    /// mouse-move event is the app's only real CPU burst.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    func start() {
        // objectWillChange fires before the mutation lands; the coalescing
        // delay also guarantees we read post-mutation values.
        AppState.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Observer blocks are not actor-isolated; hop explicitly.
            Task { @MainActor [weak self] in self?.refresh() }
        }

        // Event-driven Low Power Mode and battery state: zero polling.
        AppState.shared.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        AppState.shared.isOnBattery = Self.detectBatteryPower()
        NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in
                AppState.shared.isLowPowerMode = lowPower
                self?.refresh()
            }
        }
        if powerSourceRunLoopSource == nil,
           let source = IOPSNotificationCreateRunLoopSource({ _ in
               Task { @MainActor in
                   OverlayController.shared.handlePowerSourceChange()
               }
           }, nil)?.takeRetainedValue() {
            powerSourceRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        // Event-driven per-app rules: no polling, we only hear about
        // activations. The listener is always on (cheap) so switching the
        // rule mode takes effect without restructuring observers.
        frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        AppState.shared.updateFrontmostApp(frontmostBundleID)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                self?.frontmostBundleID = bundleID
                AppState.shared.updateFrontmostApp(bundleID)
                self?.refresh()
            }
        }

        // Apply current appearance synchronously before the initial refresh so
        // launch never synthesizes or flashes a stale theme's tile first; KVO
        // handles subsequent live Light/Dark switches with zero polling.
        _ = AppState.shared.handleSystemAppearance(Self.currentSystemAppearance())
        appearanceObservation = NSApplication.shared.observe(
            \.effectiveAppearance,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                if AppState.shared.handleSystemAppearance(Self.currentSystemAppearance()) {
                    self?.refresh()
                }
            }
        }

        refresh()
    }

    private static func currentSystemAppearance() -> AppState.SystemAppearance {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .dark
            : .light
    }

    private func handlePowerSourceChange() {
        let onBattery = Self.detectBatteryPower()
        guard onBattery != AppState.shared.isOnBattery else { return }
        AppState.shared.isOnBattery = onBattery
        refresh()
    }

    private static func detectBatteryPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        return withExtendedLifetime(info) {
            guard let rawType = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
                return false
            }
            return (rawType as String) == kIOPSBatteryPowerValue
        }
    }

    func refresh() {
        let state = AppState.shared
        var seen: Set<CGDirectDisplayID> = []

        for screen in NSScreen.screens {
            guard let displayID = screen.displayID else { continue }
            seen.insert(displayID)

            // A Paper Mill preview overrides both the on/off state and app rules —
            // you have to be able to judge a draft while the overlay is off — but
            // still honours per-display exclusions, so the preview lands exactly
            // where the finished paper would.
            let visible = state.overlayIsVisible(on: String(displayID), frontmost: frontmostBundleID)

            // .none removes the overlay from screenshots/recordings while it
            // stays visible on the physical display. Changing sharingType on
            // an onscreen window doesn't reliably reach the window server, so
            // it is only ever set before a window first orders front — when
            // the setting changes, the window is rebuilt.
            let sharing: NSWindow.SharingType = state.hideFromCapture ? .none : .readOnly
            if let existing = windows[displayID],
               existing.sharingType != sharing || existing.frame != screen.frame
                || existing.renderScale != screen.backingScaleFactor {
                existing.close()
                windows.removeValue(forKey: displayID)
            }

            let window = windows[displayID] ?? {
                let created = OverlayWindow(screen: screen)
                created.sharingType = sharing
                windows[displayID] = created
                return created
            }()

            if visible {
                // Only visible overlays render: browsing papers or dragging
                // grain controls while paused costs no tile synthesis. The
                // texture is applied before a hidden window is shown.
                window.apply(texture: state.effectiveTexture, adjustments: state.effectiveGrainAdjustments)
                let targetIntensity = CGFloat(state.effectiveIntensity)
                if window.isVisible {
                    // Already showing (e.g. slider drag): track directly,
                    // animating every tick would lag behind the slider.
                    window.setIntensity(targetIntensity)
                } else {
                    window.alphaValue = 0
                    window.orderFrontRegardless()
                    window.fade(to: targetIntensity)
                }
            } else if window.isVisible {
                window.fade(to: 0, completion: { [weak window] in
                    // Only detach if nothing re-showed it mid-fade (a re-show
                    // would have restored a non-zero alpha).
                    if let window, window.alphaValue == 0 {
                        window.orderOut(nil)
                    }
                })
            }
        }

        // Drop windows for displays that went away.
        for (displayID, window) in windows where !seen.contains(displayID) {
            window.close()
            windows.removeValue(forKey: displayID)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (deviceDescription[key] as? NSNumber)?.uint32Value
    }
}
