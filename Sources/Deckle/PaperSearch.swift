import Foundation

/// Search metadata only; looking for a paper must not render its texture.
enum PaperSearch {
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func matches(_ preset: TexturePreset, query: String, isCustom: Bool) -> Bool {
        let tags = [preset.isDark ? "dark black" : "light white",
                    preset.weave != nil ? "weave woven cotton" : "smooth",
                    isCustom ? "custom my paper" : "built in",
                    preset.isQuietReading ? "quiet reading low pattern" : "",
                    preset.engineVersion == .etched ? "etched" : ""]
        // The tag words a card shows, so whatever is on screen can be typed.
        var cardTags = [preset.isDark ? "Dark paper" : "", preset.weave != nil ? "Woven" : "",
                        isCustom ? "Custom" : "", preset.isQuietReading ? "Quiet reading" : ""]
        if preset.id == "clear-veil" { cardTags.append("No grain") }
        cardTags.removeAll(where: \.isEmpty)
        // Built-in names and subtitles, and the card tags, are searchable in
        // every catalog: someone running the app in English can still type a
        // paper's name in their own language. Custom names are never
        // translated, so looking them up only finds the original text.
        var localizable = cardTags
        if !isCustom { localizable += [preset.name, preset.subtitle] }
        let translated = AppLanguage.allCases.flatMap { language in localizable.map { L($0, language: language) } }
        let metadata = [preset.name, preset.subtitle, preset.id] + translated
        let searchable = normalized((metadata + tags).joined(separator: " "))
        return normalized(query).split(separator: " ").allSatisfy { searchable.contains($0) }
    }
}
