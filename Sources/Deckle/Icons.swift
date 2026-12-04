import AppKit

/// Menu bar glyphs from the "1c — The Letter" icon concept: an italic serif
/// lowercase "d". Bold at full strength while the overlay is active; regular
/// at 40% while it's off — a glanceable state indicator. Drawn as template
/// images so they adapt to light/dark menu bars automatically.
enum Icons {
    static let menuOn = makeMenuIcon(active: true)
    static let menuOff = makeMenuIcon(active: false)

    @MainActor private static var labelled: [String: NSImage] = [:]

    /// The glyph with its VoiceOver name in `language`. The status item reads
    /// its accessibility name from the image, so each language needs its own
    /// copy; the drawing itself is shared.
    @MainActor
    static func menuIcon(active: Bool, language: AppLanguage) -> NSImage {
        let key = "\(active ? "on" : "off")-\(language.rawValue)"
        if let cached = labelled[key] { return cached }
        let base = active ? menuOn : menuOff
        let image = (base.copy() as? NSImage) ?? base
        image.accessibilityDescription = L(active ? "Deckle, paper on" : "Deckle, paper off", language: language)
        labelled[key] = image
        return image
    }

    private static func makeMenuIcon(active: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            // Newsreader in the design; Georgia is the design's own fallback
            // and ships with macOS.
            let fontName = active ? "Georgia-BoldItalic" : "Georgia-Italic"
            let font = NSFont(name: fontName, size: 16)
                ?? NSFont.systemFont(ofSize: 16, weight: active ? .bold : .regular)
            let letter = NSAttributedString(string: "d", attributes: [
                .font: font,
                .foregroundColor: NSColor.black.withAlphaComponent(active ? 1.0 : 0.4),
            ])
            let size = letter.size()
            letter.draw(at: NSPoint(
                x: (rect.width - size.width) / 2,
                y: (rect.height - size.height) / 2
            ))
            return true
        }
        image.isTemplate = true
        // The status item's VoiceOver name comes from its image; MenuBarExtra
        // ignores accessibility modifiers on the label view. `menuIcon`
        // supplies it in the selected language.
        return image
    }
}
