import XCTest
import AppKit
@testable import Deckle

final class OverlayWindowTests: XCTestCase {
    @MainActor
    func testOverlayIsAnIndependentFullDisplayPanel() throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("No display attached")
        }
        _ = NSApplication.shared
        let window = OverlayWindow(screen: screen)
        defer { window.close() }

        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertFalse(window.canHide)
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.isOpaque)
        XCTAssertFalse(window.hasShadow)
        XCTAssertEqual(window.frame, screen.frame)
        XCTAssertEqual(window.level, .screenSaver)
        XCTAssertEqual(window.animationBehavior, .none)
        for behavior: NSWindow.CollectionBehavior in [
            .canJoinAllSpaces, .canJoinAllApplications, .stationary,
            .fullScreenAuxiliary, .ignoresCycle,
        ] {
            XCTAssertTrue(window.collectionBehavior.contains(behavior))
        }
    }

    @MainActor
    func testPresentedOverlayTracksAlphaVisibilityAndCaptureSetting() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("No display attached") }
        _ = NSApplication.shared
        let window = OverlayWindow(screen: screen)
        defer { window.close() }
        window.sharingType = .readOnly
        window.alphaValue = 0
        window.apply(texture: TexturePreset.all[0], adjustments: .none)
        window.orderFrontRegardless()
        XCTAssertTrue(window.isVisible)

        func info() throws -> [String: Any] {
            try XCTUnwrap((CGWindowListCopyWindowInfo(.optionAll, 0) as? [[String: Any]])?
                .first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == window.windowNumber })
        }
        // AppKit commits the panel's level to WindowServer on the next turn.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let first = try info()
        XCTAssertEqual(first[kCGWindowLayer as String] as? Int, 1000)
        XCTAssertEqual(first[kCGWindowSharingState as String] as? Int, 1)

        // An almost transparent test overlay does not change the user's screen.
        // Exercise the controller's fade path, not just its Swift property:
        // the value must reach the server window.
        window.fade(to: 0.002, duration: 0.05)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(try XCTUnwrap(try info()[kCGWindowAlpha as String] as? Double), 0.002, accuracy: 0.0001)

        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)
        window.orderFrontRegardless()
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(try info()[kCGWindowNumber as String] as? Int, window.windowNumber)
        let id = window.windowNumber
        window.close()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let closed = (CGWindowListCopyWindowInfo(.optionAll, 0) as? [[String: Any]] ?? [])
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == id }
        XCTAssertFalse(closed?[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    /// Hiding from capture rests entirely on AppKit passing `.none` on to
    /// WindowServer, so check the server's record, not the Swift property.
    @MainActor
    func testHiddenFromCaptureReachesWindowServer() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("No display attached") }
        _ = NSApplication.shared
        let window = OverlayWindow(screen: screen)
        defer { window.close() }
        window.sharingType = .none
        window.alphaValue = 0
        window.apply(texture: TexturePreset.all[0], adjustments: .none)
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))

        let info = try XCTUnwrap((CGWindowListCopyWindowInfo(.optionAll, 0) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == window.windowNumber })
        XCTAssertEqual(info[kCGWindowSharingState as String] as? Int, 0)
    }

    /// Refreshes repeat the hide fade while a slider drags; repeating it must
    /// not restart the clock, or the overlay never orders out.
    @MainActor
    func testRepeatedFadeOutStillCompletes() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("No display attached") }
        _ = NSApplication.shared
        let window = OverlayWindow(screen: screen)
        defer { window.close() }
        window.alphaValue = 0.002
        window.apply(texture: TexturePreset.all[0], adjustments: .none)
        window.orderFrontRegardless()

        var completions = 0
        let deadline = Date(timeIntervalSinceNow: 0.4)
        while Date() < deadline {
            window.fade(to: 0, duration: 0.1) { completions += 1 }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        XCTAssertGreaterThan(completions, 0, "A fade toward an unchanged target restarted instead of finishing")
        XCTAssertEqual(window.alphaValue, 0, accuracy: 0.0001)
    }
}
