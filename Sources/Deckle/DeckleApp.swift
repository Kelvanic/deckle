import SwiftUI

@main
struct DeckleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(state)
                .environment(\.locale, Locale(identifier: state.language.rawValue))
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}

/// The status item glyph: a filled paper sheet while the overlay is showing,
/// an outline while it's off or snoozed.
struct MenuBarLabel: View {
    @ObservedObject private var state = AppState.shared

    var body: some View {
        Image(nsImage: Icons.menuIcon(active: state.shouldShowOverlay && !state.isComparingOriginal,
                                     language: state.language))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            URLCommands.handle(url)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only app: no Dock icon, no app switcher entry. The bundled
        // app also sets LSUIElement, but this covers `swift run` during
        // development.
        NSApp.setActivationPolicy(.accessory)
        OverlayController.shared.start()
        PetController.shared.start()
        HotKey.register()
        UpdateManager.shared.start()
    }
}
