import XCTest
import AppKit
@testable import Deckle

/// Engineering checks on rendered sRGB samples, not clinical comfort scores.
final class ReadingPresetTests: XCTestCase {
    struct Measurement {
        let dimming: Double
        let variation: Double
        let lightTextContrast: Double
        let darkTextContrast: Double
    }

    func testQuietCollectionHasMuchLessPatternVariationThanSoftWove() throws {
        let baseline = try measure(TexturePreset.preset(id: "classic-matte"), intensity: 0.22)
        for preset in TexturePreset.readingCollection {
            let result = try measure(preset, intensity: 0.22)
            XCTAssertLessThan(result.variation, baseline.variation * 0.20, preset.name)
            XCTAssertGreaterThan(result.dimming, 0.02, preset.name)
            XCTAssertLessThan(result.dimming, 0.22, preset.name)
            print(String(format: "READING %@: white dim %.2f%%; texture SD %.4f%%; gray/white %.2f:1; light/dark %.2f:1",
                         preset.name, result.dimming * 100, result.variation * 100,
                         result.lightTextContrast, result.darkTextContrast))
        }
        print(String(format: "READING Soft Wove baseline: texture SD %.4f%%", baseline.variation * 100))
    }

    func testReadableSamplePairsAtRecommendedIntensityAcrossBackingScales() throws {
        for scale: CGFloat in [1, 2] {
            for preset in TexturePreset.readingCollection {
                let result = try measure(preset, intensity: 0.22, backingScale: scale)
                // Conservative: foreground and background may fall on different
                // extrema of the tile. This tests these pairs, not every app.
                XCTAssertGreaterThanOrEqual(result.lightTextContrast, 4.5, preset.name)
                XCTAssertGreaterThanOrEqual(result.darkTextContrast, 7, preset.name)
            }
        }
    }

    func testClearVeilIsUniformAndQuietRecipesAreDeterministic() throws {
        for preset in TexturePreset.readingCollection {
            TextureRenderer.resetCaches()
            let first = try pixels(preset, backingScale: 1)
            TextureRenderer.resetCaches()
            XCTAssertEqual(first, try pixels(preset, backingScale: 1), preset.name)
        }
        let clear = try measure(TexturePreset.preset(id: "clear-veil"), intensity: 0.45)
        XCTAssertLessThan(clear.variation, 0.000001)
    }

    func testReadingPresetsKeepOriginalLibraryAndUniqueStableIDs() {
        XCTAssertEqual(TexturePreset.readingCollection.count, 4)
        XCTAssertEqual(TexturePreset.all.count, 36)
        XCTAssertEqual(TexturePreset.preset(id: "chalk-bloom").engineVersion, .etched)
        XCTAssertEqual(Set(TexturePreset.all.map(\.id)).count, TexturePreset.all.count)
        XCTAssertEqual(TexturePreset.preset(id: "classic-matte").name, "Soft Wove")
        for setup in DeskSetup.starters {
            XCTAssertTrue(TexturePreset.readingCollection.contains { $0.id == setup.textureID })
        }
    }

    func testDuplicatedBuiltInsRenderLikeTheirSource() throws {
        for preset in TexturePreset.all {
            let duplicate = CustomPaper(duplicating: preset)
            let saved = try JSONDecoder().decode(CustomPaper.self, from: JSONEncoder().encode(duplicate))
            XCTAssertEqual(saved, duplicate, preset.name)
            let copy = TexturePreset(custom: saved)
            XCTAssertEqual(copy.isDark, preset.isDark, preset.name)
            if preset.darkStrength > 0 || preset.lightStrength > 0 {
                XCTAssertEqual(copy.grainSignature, preset.grainSignature,
                               "\(preset.name): duplicate must keep identical grain signature for cache sharing")
            }
            XCTAssertEqual(try pixels(copy, backingScale: 1), try pixels(preset, backingScale: 1),
                           "\(preset.name): a duplicate must look like its source until edited")
        }
        let glacier = TexturePreset.preset(id: "glacier-film")
        let glacierCopy = TexturePreset(custom: CustomPaper(duplicating: glacier))
        XCTAssertEqual(try pixels(glacierCopy, backingScale: 2), try pixels(glacier, backingScale: 2))
    }

    func testEditingDuplicateTintDerivesAppearanceFromNewTint() {
        var draft = CustomPaper(duplicating: TexturePreset.preset(id: "clear-veil"))
        XCTAssertNotNil(draft.darkColor)
        XCTAssertEqual(draft.darkPaper, false)
        let unchangedRed = draft.tintRed
        draft.tintRed = unchangedRed
        XCTAssertNotNil(draft.darkColor, "re-setting an unchanged tint must keep the source appearance")
        draft.tintBlue = 0.9
        XCTAssertNil(draft.darkColor)
        XCTAssertNil(draft.lightColor)
        XCTAssertNil(draft.darkPaper)
        XCTAssertNotNil(draft.baseOctaves, "grain structure is independent of tint")
    }

    func testImportedRecipeFieldsAreClamped() {
        let paper = CustomPaper(
            seed: 5,
            darkColor: PaperRGB(red: -1, green: 2, blue: 0.5),
            baseOctaves: (0..<9).map { PaperOctave(cell: [3, 1000, -4, 2][$0 % 4], weight: [0.5, 7, 0.2, -1][$0 % 4]) },
            weavePeriod: 10_000
        )
        var withWeave = paper
        withWeave.weave = 0.2
        let preset = TexturePreset(custom: withWeave)
        let dark = preset.darkColor.usingColorSpace(.sRGB)
        XCTAssertEqual(dark?.redComponent, 0)
        XCTAssertEqual(dark?.greenComponent, 1)
        XCTAssertEqual(preset.octaves.map(\.cell), [4, 64, 1, 4, 64])
        XCTAssertTrue(preset.octaves.allSatisfy { (0...1).contains($0.weight) && $0.weight > 0 })
        XCTAssertEqual(preset.weave?.period, 64)
    }

    func testQuietGrainStrengthsRoundTripInCustomPapersAndClampImports() throws {
        let paper = CustomPaper(seed: 17, darkGrainStrength: 0, lightGrainStrength: 0)
        let decoded = try JSONDecoder().decode(CustomPaper.self, from: JSONEncoder().encode(paper))
        let preset = TexturePreset(custom: decoded)
        XCTAssertEqual(preset.darkStrength, 0)
        XCTAssertEqual(preset.lightStrength, 0)
        XCTAssertLessThan(try measure(preset, intensity: 0.22).variation, 0.000001)
        let imported = TexturePreset(custom: CustomPaper(seed: 17, darkGrainStrength: -10, lightGrainStrength: 20))
        XCTAssertEqual(imported.darkStrength, 0)
        XCTAssertEqual(imported.lightStrength, 1)
    }

    func testEachTextureControlEnablesGrainInClearVeilCopies() throws {
        let original = clearVeilCopy()
        let edits: [(String, (inout CustomPaper) -> Void)] = [
            ("Weave", { $0.weave = 0.35 }),
            ("Blotch", { $0.blotch = 0.40 }),
            ("Fiber Strength", { $0.fiberStrength = 1 }),
            ("Surface Roughness", { $0.surfaceRoughness = 1 })
        ]
        for (name, edit) in edits {
            var draft = original
            edit(&draft)
            XCTAssertNil(draft.darkGrainStrength, name)
            XCTAssertNil(draft.lightGrainStrength, name)
            XCTAssertEqual(draft.id, original.id)
            XCTAssertEqual(draft.seed, original.seed)
            XCTAssertEqual(draft.engineVersion, original.engineVersion)
            let saved = try JSONDecoder().decode(CustomPaper.self, from: JSONEncoder().encode(draft))
            XCTAssertEqual(saved, draft)
            for scale: CGFloat in [1, 2] {
                let before = try pixels(TexturePreset(custom: original), backingScale: scale)
                XCTAssertNotEqual(before, try pixels(TexturePreset(custom: saved), backingScale: scale), name)
                XCTAssertGreaterThan(try measure(TexturePreset(custom: saved), intensity: 0.22, backingScale: scale).variation,
                                     0.000001, name)
            }
        }
    }

    func testNonTextureEditsAndUnchangedControlsKeepClearVeilUniform() throws {
        var draft = clearVeilCopy()
        draft.name = "Renamed"
        draft.tintRed = 0.6
        draft.wash = 0.4
        draft.fiberAngle = 1
        draft.weave = 0
        draft.blotch = 0
        draft.fiberStrength = 0
        draft.surfaceRoughness = 0
        let decoded = try JSONDecoder().decode(CustomPaper.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(decoded.darkGrainStrength, 0)
        XCTAssertEqual(decoded.lightGrainStrength, 0)
        XCTAssertLessThan(try measure(TexturePreset(custom: decoded), intensity: 0.22).variation, 0.000001)
    }

    func testTextureEditsPreserveNonzeroAndHistoricalGrainStrengths() {
        for strengths: (Float?, Float?) in [(nil, nil), (0.035, 0.005), (0, 0.02)] {
            var draft = CustomPaper(seed: 17, darkGrainStrength: strengths.0, lightGrainStrength: strengths.1)
            draft.weave = 0.35
            draft.blotch = 0.4
            draft.fiberStrength = 1
            draft.surfaceRoughness = 1
            XCTAssertEqual(draft.darkGrainStrength, strengths.0)
            XCTAssertEqual(draft.lightGrainStrength, strengths.1)
        }
    }

    func testTexturedStartingRecipeEnablesGrainInClearVeilCopy() throws {
        var draft = clearVeilCopy()
        let recipe = try XCTUnwrap(PaperComfort.recipes.first { $0.id == "paper" })
        recipe.apply(to: &draft)
        XCTAssertNil(draft.darkGrainStrength)
        XCTAssertNil(draft.lightGrainStrength)
        XCTAssertGreaterThan(try measure(TexturePreset(custom: draft), intensity: 0.22).variation, 0.000001)
    }

    private func clearVeilCopy() -> CustomPaper {
        let preset = TexturePreset.preset(id: "clear-veil")
        return CustomPaper(name: "Clear Veil Copy",
                           tintRed: Double(preset.tint.redComponent),
                           tintGreen: Double(preset.tint.greenComponent),
                           tintBlue: Double(preset.tint.blueComponent),
                           wash: Double(preset.tintAlpha), weave: 0, blotch: 0,
                           engineVersion: preset.engineVersion, seed: 123,
                           fiberAngle: 0, fiberStrength: 0, surfaceRoughness: 0,
                           darkGrainStrength: preset.darkStrength, lightGrainStrength: preset.lightStrength)
    }

    private func pixels(_ preset: TexturePreset, backingScale: CGFloat) throws -> [UInt8] {
        let image = TextureRenderer.compositeTile(for: preset, backingScale: backingScale)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: cg.width, height: cg.height,
                                              bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let data = try XCTUnwrap(context.data)
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: cg.width * cg.height * 4))
    }

    private func measure(_ preset: TexturePreset, intensity: Double, backingScale: CGFloat = 1) throws -> Measurement {
        let bytes = try pixels(preset, backingScale: backingScale)
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var whites: [Double] = []
        var minWhite = 1.0, maxGray = 0.0, minLight = 1.0, maxDark = 0.0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let a = Double(bytes[offset + 3]) / 255 * intensity
            func luminance(over background: Double) -> Double {
                let r = Double(bytes[offset]) / 255 * intensity + background * (1 - a)
                let g = Double(bytes[offset + 1]) / 255 * intensity + background * (1 - a)
                let b = Double(bytes[offset + 2]) / 255 * intensity + background * (1 - a)
                return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            }
            let white = luminance(over: 1)
            whites.append(white)
            minWhite = min(minWhite, white)
            maxGray = max(maxGray, luminance(over: 0.42))
            minLight = min(minLight, luminance(over: 0.8))
            maxDark = max(maxDark, luminance(over: 0.1333))
        }
        let mean = whites.reduce(0, +) / Double(whites.count)
        let variance = whites.reduce(0) { $0 + pow($1 - mean, 2) } / Double(whites.count)
        return Measurement(dimming: 1 - mean, variation: sqrt(variance),
                           lightTextContrast: (minWhite + 0.05) / (maxGray + 0.05),
                           darkTextContrast: (minLight + 0.05) / (maxDark + 0.05))
    }
}
