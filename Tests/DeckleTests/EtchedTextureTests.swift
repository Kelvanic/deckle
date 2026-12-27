import XCTest
import AppKit
import CoreGraphics
@testable import Deckle

/// Contract tests for the v5 `.etched` engine: a native tileable gradient-noise
/// base field in the style of SVG `feTurbulence type="fractalNoise"`, followed
/// by the existing v4 fiber-strand and surface-roughness postprocess.
final class EtchedTextureTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TextureRenderer.resetCaches()
    }

    override func tearDown() {
        TextureRenderer.resetCaches()
        super.tearDown()
    }

    // MARK: - Helpers

    private func etchedPreset(
        id: String = "etched-test",
        seed: UInt64,
        octaves: [(cell: Int, weight: Float)] = [(1, 0.5), (4, 0.3), (16, 0.2)],
        weave: (period: Int, amplitude: Float)? = nil,
        angle: Float = 0,
        fiberStrength: Float = 0,
        roughness: Float = 0
    ) -> TexturePreset {
        TexturePreset(
            id: id,
            name: "Etched Test",
            subtitle: "",
            tint: NSColor(srgbRed: 0.9, green: 0.88, blue: 0.84, alpha: 1),
            tintAlpha: 0.42,
            darkColor: NSColor(srgbRed: 0.38, green: 0.35, blue: 0.30, alpha: 1),
            lightColor: NSColor(srgbRed: 0.97, green: 0.96, blue: 0.93, alpha: 1),
            darkStrength: 0.45,
            lightStrength: 0.25,
            octaves: octaves,
            weave: weave,
            isDark: false,
            engineVersion: .etched,
            seed: seed,
            v3Config: TextureEngineConfig(
                fiberAngle: angle,
                fiberStrength: fiberStrength,
                surfaceRoughness: roughness
            )
        )
    }

    private func rawPixelBytes(_ image: NSImage) -> Data {
        guard
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let data = cgImage.dataProvider?.data
        else {
            XCTFail("expected a backing CGImage with pixel data")
            return Data()
        }
        return data as Data
    }

    /// Independent reference for one octave of the etched gradient-noise
    /// contract, written directly from the specification rather than sharing
    /// renderer code.
    private func referenceGradientField(
        size: Int,
        seed: UInt64,
        cell: Int,
        weight: Float,
        grainScale: Double
    ) -> [Float] {
        let rawGrid = 256.0 / (Double(cell) * grainScale)
        let grid = max(1, min(256, Int(rawGrid.rounded())))
        let nf = Float(size)
        let gridF = Float(grid)
        var out = [Float](repeating: 0, count: size * size)

        func gradient(_ x: Int, _ y: Int) -> (Float, Float) {
            var hash = seed
                ^ (UInt64(x) &* 0x9E37_79B9_7F4A_7C15)
                ^ (UInt64(y) &* 0xBF58_476D_1CE4_E5B9)
            hash ^= hash >> 30
            hash = hash &* 0x94D0_49BB_1331_11EB
            hash ^= hash >> 31
            let gx: Float = (hash & 1) != 0 ? -1 : 1
            let gy: Float = (hash & 2) != 0 ? -1 : 1
            return (gx, gy)
        }

        for y in 0..<size {
            let py = (Float(y) + 0.5) / nf * gridF
            let iy = Int(py.rounded(.down))
            let fy = py - Float(iy)
            let y0 = ((iy % grid) + grid) % grid
            let y1 = (y0 + 1) % grid
            let ty = fy * fy * (3 - 2 * fy)
            for x in 0..<size {
                let px = (Float(x) + 0.5) / nf * gridF
                let ix = Int(px.rounded(.down))
                let fx = px - Float(ix)
                let x0 = ((ix % grid) + grid) % grid
                let x1 = (x0 + 1) % grid
                let tx = fx * fx * (3 - 2 * fx)

                let g00 = gradient(x0, y0)
                let g10 = gradient(x1, y0)
                let g01 = gradient(x0, y1)
                let g11 = gradient(x1, y1)

                let d00 = g00.0 * fx + g00.1 * fy
                let d10 = g10.0 * (fx - 1) + g10.1 * fy
                let d01 = g01.0 * fx + g01.1 * (fy - 1)
                let d11 = g11.0 * (fx - 1) + g11.1 * (fy - 1)
                let top = d00 + (d10 - d00) * tx
                let bottom = d01 + (d11 - d01) * tx
                out[y * size + x] = (top + (bottom - top) * ty) * weight
            }
        }
        return out
    }

    // MARK: - Base field contract

    func testEtchedBaseFieldMatchesGradientNoiseContract() {
        let seed: UInt64 = 0x5EED_00E7_C4ED
        let cell = 16
        let grainScale = 1.0
        let preset = etchedPreset(seed: seed, octaves: [(cell, 1)])
        let field = TextureRenderer.grainField(
            for: preset,
            adjustments: TextureRenderer.GrainAdjustments(scale: grainScale),
            backingScale: 1
        )
        let reference = referenceGradientField(
            size: 256,
            seed: seed,
            cell: cell,
            weight: 1,
            grainScale: grainScale
        )

        XCTAssertEqual(field.count, reference.count)
        var maxDifference: Float = 0
        for i in 0..<field.count {
            let expected = min(1, max(0, reference[i] * 0.85 + 0.5))
            maxDifference = max(maxDifference, abs(field[i] - expected))
        }
        XCTAssertLessThan(maxDifference, 1e-5, "etched field must follow the gradient-noise contract")
    }

    func testEtchedGridCountClampsToOneAndWrapsCorners() {
        let seed: UInt64 = 0x1234_5678_9ABC_DEF0
        var hash = seed ^ (UInt64(0) &* 0x9E37_79B9_7F4A_7C15) ^ (UInt64(0) &* 0xBF58_476D_1CE4_E5B9)
        hash ^= hash >> 30
        hash = hash &* 0x94D0_49BB_1331_11EB
        hash ^= hash >> 31
        let gx: Float = (hash & 1) != 0 ? -1 : 1
        let gy: Float = (hash & 2) != 0 ? -1 : 1

        // A cell of 256 gives one grid cell; every corner wraps to (0, 0).
        let preset = etchedPreset(seed: seed, octaves: [(256, 1)])
        let field = TextureRenderer.grainField(for: preset, backingScale: 1)
        for (x, y) in [(0, 0), (17, 200), (255, 255)] {
            let fx = (Float(x) + 0.5) / 256
            let fy = (Float(y) + 0.5) / 256
            let tx = fx * fx * (3 - 2 * fx)
            let ty = fy * fy * (3 - 2 * fy)
            let noise = gx * (fx - tx) + gy * (fy - ty)
            let expected = min(1, max(0, noise * 0.85 + 0.5))
            XCTAssertEqual(field[y * 256 + x], expected, accuracy: 1e-5)
        }
    }

    func testEtchedFieldIsDeterministicBoundedAndSeedSensitive() {
        let a = etchedPreset(id: "etched-a", seed: 42)
        let b = etchedPreset(id: "etched-b", seed: 42)
        let c = etchedPreset(id: "etched-c", seed: 43)

        let fieldA = TextureRenderer.grainField(for: a)
        let fieldB = TextureRenderer.grainField(for: b)
        let fieldC = TextureRenderer.grainField(for: c)

        XCTAssertEqual(fieldA.count, 256 * 256)
        XCTAssertEqual(fieldA, fieldB, "same seed must ignore preset id")
        XCTAssertNotEqual(fieldA, fieldC, "different seeds must produce distinct grain")
        XCTAssertTrue(fieldA.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        XCTAssertEqual(TextureRenderer.grainField(for: a, backingScale: 2).count, 512 * 512)
    }

    func testEtchedGrainScaleCoarsensTheField() {
        let preset = etchedPreset(seed: 8, octaves: [(8, 1)])
        let fine = TextureRenderer.grainField(
            for: preset,
            adjustments: TextureRenderer.GrainAdjustments(scale: 0.5)
        )
        let coarse = TextureRenderer.grainField(
            for: preset,
            adjustments: TextureRenderer.GrainAdjustments(scale: 2)
        )
        XCTAssertNotEqual(fine, coarse)

        func meanHorizontalStep(_ field: [Float]) -> Double {
            var total = 0.0
            for y in 0..<256 {
                for x in 0..<256 {
                    total += Double(abs(field[y * 256 + x] - field[y * 256 + (x + 1) % 256]))
                }
            }
            return total / Double(256 * 256)
        }

        XCTAssertLessThan(
            meanHorizontalStep(coarse),
            meanHorizontalStep(fine) * 0.5,
            "fewer gradient cells (larger grain scale) must give a smoother field"
        )
    }

    func testEtchedFieldWrapsSeamlessly() {
        let preset = etchedPreset(seed: 99, octaves: [(4, 0.6), (16, 0.4)])
        let field = TextureRenderer.grainField(for: preset)
        let n = 256

        var seamMax: Float = 0
        var seamTotal: Float = 0
        var interiorMax: Float = 0
        var interiorTotal: Float = 0
        for y in 0..<n {
            for x in 0..<n {
                let value = field[y * n + x]
                let dx = abs(field[y * n + (x + 1) % n] - value)
                let dy = abs(field[((y + 1) % n) * n + x] - value)
                if x == n - 1 {
                    seamMax = max(seamMax, dx)
                    seamTotal += dx
                } else {
                    interiorMax = max(interiorMax, dx)
                    interiorTotal += dx
                }
                if y == n - 1 {
                    seamMax = max(seamMax, dy)
                    seamTotal += dy
                } else {
                    interiorMax = max(interiorMax, dy)
                    interiorTotal += dy
                }
            }
        }
        let seamMean = seamTotal / Float(2 * n)
        let interiorMean = interiorTotal / Float(2 * (n - 1) * n)
        XCTAssertLessThanOrEqual(seamMax, interiorMax * 3 + 1e-5, "wrapped seam must be no sharper than an interior step")
        XCTAssertLessThanOrEqual(seamMean, interiorMean * 2 + 1e-5, "wrapped seam must be continuous")
    }

    func testEtchedWeaveMatchesCrosshatchContract() {
        let preset = etchedPreset(seed: 1, octaves: [], weave: (period: 8, amplitude: 0.2))
        let field = TextureRenderer.grainField(for: preset)
        let n = 256
        let k = 2 * Float.pi * Float(32) / Float(n)

        for (x, y) in [(0, 0), (2, 0), (2, 2), (10, 6), (255, 130)] {
            let expected = min(1, max(0, 0.5 + (sin(Float(x) * k) + sin(Float(y) * k)) * 0.5 * 0.2))
            XCTAssertEqual(field[y * n + x], expected, accuracy: 1e-5)
        }
        XCTAssertNotEqual(
            TextureRenderer.grainField(for: etchedPreset(seed: 1)),
            TextureRenderer.grainField(for: etchedPreset(seed: 1, weave: (period: 8, amplitude: 0.2))),
            "woven crosshatch must modulate the etched field"
        )
    }

    // MARK: - Engine and Paper Mill postprocess behavior

    func testEtchedBaseIsDistinctFromSpectralBase() {
        let etched = etchedPreset(seed: 77)
        let spectral = TexturePreset(
            id: etched.id,
            name: etched.name,
            subtitle: etched.subtitle,
            tint: etched.tint,
            tintAlpha: etched.tintAlpha,
            darkColor: etched.darkColor,
            lightColor: etched.lightColor,
            darkStrength: etched.darkStrength,
            lightStrength: etched.lightStrength,
            octaves: etched.octaves,
            weave: etched.weave,
            isDark: etched.isDark,
            engineVersion: .spectralFiber,
            seed: etched.seed,
            v3Config: etched.v3Config
        )
        XCTAssertNotEqual(
            TextureRenderer.grainField(for: etched),
            TextureRenderer.grainField(for: spectral),
            "v5 must synthesize its own gradient-noise base instead of reusing the spectral field"
        )
    }

    func testPaperMillFiberAndRoughnessControlsOnlyDarkenEtchedField() {
        let basePreset = etchedPreset(seed: 31)
        let fiberPreset = etchedPreset(seed: 31, angle: 0.7, fiberStrength: 0.9)
        let roughPreset = etchedPreset(seed: 31, roughness: 0.9)
        let bothPreset = etchedPreset(seed: 31, angle: 0.7, fiberStrength: 0.8, roughness: 0.6)

        let base = TextureRenderer.grainField(for: basePreset)
        let fiber = TextureRenderer.grainField(for: fiberPreset)
        let rough = TextureRenderer.grainField(for: roughPreset)
        let both = TextureRenderer.grainField(for: bothPreset)

        XCTAssertTrue(zip(base, fiber).allSatisfy { $1 <= $0 + 1e-6 })
        XCTAssertTrue(zip(base, fiber).contains { $1 < $0 - 1e-4 }, "fiber strength must visibly darken the etched field")
        XCTAssertTrue(zip(base, rough).allSatisfy { $1 <= $0 + 1e-6 })
        XCTAssertTrue(zip(base, rough).contains { $1 < $0 - 1e-4 }, "surface roughness must visibly darken the etched field")
        XCTAssertTrue(zip(base, both).allSatisfy { $1 <= $0 + 1e-6 })
        XCTAssertTrue(both.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    func testPaperMillFiberAngleChangesEtchedFieldAndCacheSignature() {
        let horizontal = etchedPreset(id: "etched-h", seed: 7, angle: 0, fiberStrength: 0.8)
        let vertical = etchedPreset(id: "etched-v", seed: 7, angle: 1.57, fiberStrength: 0.8)
        XCTAssertNotEqual(horizontal.cacheSignature, vertical.cacheSignature)
        XCTAssertNotEqual(
            TextureRenderer.grainField(for: horizontal),
            TextureRenderer.grainField(for: vertical)
        )
    }

    // MARK: - Tile sizing, cache behavior, and built-in recipes

    func testEtchedTileSizesFollowBackingScaleWithoutReplication() {
        let preset = etchedPreset(seed: 12)
        let tile1x = TextureRenderer.tile(for: preset, backingScale: 1, cached: false)
        let tile2x = TextureRenderer.tile(for: preset, backingScale: 2, cached: false)
        XCTAssertEqual(tile1x.size, NSSize(width: 256, height: 256))
        XCTAssertEqual(tile2x.size, NSSize(width: 256, height: 256))

        guard
            let cg1x = tile1x.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let cg2x = tile2x.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return XCTFail("expected backing CGImages")
        }
        XCTAssertEqual(cg1x.width, 256)
        XCTAssertEqual(cg2x.width, 512)

        let bytes1x = [UInt8](rawPixelBytes(tile1x))
        let bytes2x = [UInt8](rawPixelBytes(tile2x))
        var replicated = true
        outer: for y in 0..<256 {
            for x in 0..<256 {
                let o1 = y * cg1x.bytesPerRow + x * 4
                let o2 = (y * 2) * cg2x.bytesPerRow + (x * 2) * 4
                if bytes1x[o1..<o1 + 4] != bytes2x[o2..<o2 + 4] {
                    replicated = false
                    break outer
                }
            }
        }
        XCTAssertFalse(replicated, "2x etched tile must resynthesize at backing resolution, not upsample the 1x raster")
    }

    func testEtchedCachedAndUncachedTilesMatchAndReuseFieldForStrength() {
        let preset = etchedPreset(seed: 21)
        let uncached = rawPixelBytes(TextureRenderer.tile(for: preset, cached: false))
        let cached = rawPixelBytes(TextureRenderer.tile(for: preset, cached: true))
        XCTAssertEqual(uncached, cached)

        TextureRenderer.resetCaches()
        let normal = TextureRenderer.GrainAdjustments(strength: 1.0)
        let soft = TextureRenderer.GrainAdjustments(strength: 0.5)
        let scaleChanged = TextureRenderer.GrainAdjustments(scale: 2.0, strength: 1.0)

        _ = TextureRenderer.tile(for: preset, adjustments: normal)
        let afterNormal = TextureRenderer.cacheMetrics
        let softBytes = rawPixelBytes(TextureRenderer.tile(for: preset, adjustments: soft))
        let afterSoft = TextureRenderer.cacheMetrics
        XCTAssertEqual(afterSoft.fieldMisses, afterNormal.fieldMisses, "strength changes must reuse the etched field")
        XCTAssertEqual(afterSoft.tileMisses, afterNormal.tileMisses + 1)
        XCTAssertNotEqual(rawPixelBytes(TextureRenderer.tile(for: preset, adjustments: normal)), softBytes)

        _ = TextureRenderer.tile(for: preset, adjustments: scaleChanged)
        let afterScale = TextureRenderer.cacheMetrics
        XCTAssertEqual(afterScale.fieldMisses, afterSoft.fieldMisses + 1, "grain scale changes must synthesize a new field")
    }

    func testChalkBloomAndEveryEtchedBuiltInRender() {
        let chalkBloom = TexturePreset.preset(id: "chalk-bloom")
        XCTAssertEqual(chalkBloom.id, "chalk-bloom")
        XCTAssertEqual(chalkBloom.engineVersion, .etched)
        XCTAssertTrue(chalkBloom.engineVersion.usesFiberConfig)
        XCTAssertNotNil(chalkBloom.v3Config)

        let etched = TexturePreset.all.filter { $0.engineVersion == .etched }
        XCTAssertTrue(etched.contains { $0.id == "chalk-bloom" })
        for preset in etched {
            XCTAssertNotNil(preset.v3Config, "\(preset.id) must carry its Paper Mill fiber config")
            let tile = TextureRenderer.tile(for: preset, backingScale: 1, cached: false)
            XCTAssertEqual(tile.size, NSSize(width: 256, height: 256), "\(preset.id) must render a full tile")
        }
    }
}
