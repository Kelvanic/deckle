import AppKit
import XCTest
@testable import Deckle

final class LocalizedSearchTests: XCTestCase {
    /// `L()` follows the persisted preference; restore it after each test.
    private func withLanguage(_ language: AppLanguage, _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: AppLanguage.preferenceKey)
        defer {
            if let original { defaults.set(original, forKey: AppLanguage.preferenceKey) }
            else { defaults.removeObject(forKey: AppLanguage.preferenceKey) }
        }
        defaults.set(language.rawValue, forKey: AppLanguage.preferenceKey)
        try body()
    }

    private func preset(_ id: String) throws -> TexturePreset {
        try XCTUnwrap(TexturePreset.all.first { $0.id == id })
    }

    func testSearchFindsTheTagACardShows() throws {
        try withLanguage(.french) {
            let bookCream = try preset("book-cream")
            XCTAssertTrue(PaperSearch.matches(bookCream, query: L("Quiet reading"), isCustom: false))
            XCTAssertTrue(PaperSearch.matches(bookCream, query: "lecture paisible", isCustom: false))
            XCTAssertTrue(PaperSearch.matches(try preset("clear-veil"), query: "sans grain", isCustom: false))
            let dark = try XCTUnwrap(TexturePreset.all.first(where: \.isDark))
            XCTAssertTrue(PaperSearch.matches(dark, query: "papier fonce", isCustom: false))
            XCTAssertFalse(PaperSearch.matches(bookCream, query: "papier fonce", isCustom: false))
        }
    }

    func testBuiltInNamesAreSearchableInEveryLanguage() throws {
        let clearVeil = try preset("clear-veil")
        try withLanguage(.english) {
            XCTAssertTrue(PaperSearch.matches(clearVeil, query: "クリアベール", isCustom: false))
            XCTAssertTrue(PaperSearch.matches(clearVeil, query: L("Clear Veil", language: .simplifiedChinese),
                                              isCustom: false))
        }
        try withLanguage(.japanese) {
            XCTAssertTrue(PaperSearch.matches(clearVeil, query: "clear veil", isCustom: false))
        }
    }

    @MainActor
    func testMenuBarVoiceOverNameFollowsTheSelectedLanguage() {
        XCTAssertEqual(Icons.menuIcon(active: true, language: .english).accessibilityDescription, "Deckle, paper on")
        XCTAssertEqual(Icons.menuIcon(active: false, language: .german).accessibilityDescription, "Deckle, Papier aus")
        XCTAssertEqual(Icons.menuIcon(active: true, language: .german).accessibilityDescription, "Deckle, Papier an")
        // The shared glyphs keep no language of their own.
        XCTAssertNil(Icons.menuOn.accessibilityDescription)
    }
}
