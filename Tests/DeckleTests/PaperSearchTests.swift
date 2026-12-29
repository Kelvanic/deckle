import XCTest
@testable import Deckle

final class PaperSearchTests: XCTestCase {
    func testSearchHandlesRepeatedWhitespaceAndReorderedMaterialTerms() {
        let paper = TexturePreset.preset(id: "classic-matte")
        XCTAssertTrue(PaperSearch.matches(paper, query: "  SOFT  \n WOVE ", isCustom: false))
        XCTAssertTrue(PaperSearch.matches(paper, query: "smooth soft", isCustom: false))
        XCTAssertFalse(PaperSearch.matches(paper, query: "soft dark", isCustom: false))
    }

    func testSearchIncludesCustomMetadataWithoutLosingAccents() {
        let paper = TexturePreset(custom: CustomPaper(name: "Crème", seed: 5))
        XCTAssertTrue(PaperSearch.matches(paper, query: "creme custom", isCustom: true))
        XCTAssertFalse(PaperSearch.matches(paper, query: "built in", isCustom: true))
    }

    func testSearchFindsEtchedBuiltInAndDuplicatedPapers() {
        let chalk = TexturePreset.preset(id: "chalk-bloom")
        let softWove = TexturePreset.preset(id: "classic-matte")
        let copied = TexturePreset(custom: CustomPaper(duplicating: chalk))
        XCTAssertTrue(PaperSearch.matches(chalk, query: "etched", isCustom: false))
        XCTAssertTrue(PaperSearch.matches(copied, query: "etched custom", isCustom: true))
        XCTAssertFalse(PaperSearch.matches(softWove, query: "etched", isCustom: false))
    }
}
