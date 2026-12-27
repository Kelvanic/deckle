import AppKit
import Accelerate
import CoreGraphics

/// Generates tileable paper-grain images.
///
/// Versioned procedural engines render a preset's grain, selected by
/// `TexturePreset.engineVersion`:
///
/// - `.legacy` mimics SVG `feTurbulence type="fractalNoise" baseFrequency="1.5"
///   numOctaves="3"`: several octaves of tileable value noise summed together,
///   desaturated, then mapped to translucent dark/light speckles. Byte-for-byte
///   identical to the original generator — version-less saved custom papers
///   depend on this never changing.
/// - `.spectral` synthesizes a real-valued periodic field via a random-phase
///   frequency spectrum and an inverse 2D FFT (`vDSP_fft2d_zip`), then layers
///   in a deterministic woven crosshatch, toroidally wrapped elongated fiber
///   splats, and sparse flecks. Existing built-in presets stay on this path.
/// - `.spectralPlus` (v3) starts from the v2 spectrum and adds darkening
///   fiber bundles plus multi-octave surface roughness. Frozen for saved v3
///   papers: its bundles are clipped patches striped across the fiber.
/// - `.spectralFiber` (v4) keeps the v3 recipe but draws true strands that
///   run along the fiber angle and taper at both ends. Default for new
///   custom papers; spectral-fiber built-ins stay on it.
/// - `.etched` (v5) replaces the spectral base with a native tileable
///   gradient-noise field (SVG `feTurbulence type="fractalNoise"` style),
///   then reuses the v4 fiber-strand and surface-roughness postprocess.
///
/// All engines map their [0, 1] field to translucent dark/light speckles the
/// same way, and all composite over screen content like a paper sheet would.
enum TextureRenderer {
    /// Logical size (in grid points) of the field both engines synthesize.
    /// Legacy renders it 1:1 as 256 pixels; spectral renders it as 256 points
    /// backing-scale-aware (256 px at 1x, 512 px at 2x).
    private static let fieldSize = 256

    // MARK: - Caches

    /// Diagnostic counters for the renderer's caches, exposed so tests can
    /// assert on cache behavior (hits, misses, bypass) without reaching into
    /// private storage.
    struct CacheMetrics: Equatable {
        var fieldHits = 0
        var fieldMisses = 0
        var tileHits = 0
        var tileMisses = 0
        var compositeHits = 0
        var compositeMisses = 0
        var previewHits = 0
        var previewMisses = 0
    }

    static private(set) var cacheMetrics = CacheMetrics()

    /// Small bounded LRU caches, all confined to the main thread by existing
    /// call patterns (menu UI, overlay windows) — no locking, no actors.
    ///
    /// A 2x field, grain tile, or composite is 1 MB each, so those caches
    /// hold only the overlay's working set: enough for a slider drag to reuse
    /// its field and tile, and for two displays at different backing scales.
    /// Library thumbnails stay cheap to revisit through the preview cache,
    /// which keeps only the small finished swatch (about 75 KB each). Swatches
    /// never pass through the overlay caches, so browsing the library cannot
    /// evict the overlay's field mid-drag. The preview cache holds every
    /// built-in swatch plus room for custom papers: a cache smaller than the
    /// library misses on every visit, re-rendering each swatch's field.
    private static var fieldCache = LRUCache<String, [Float]>(capacity: 2)
    private static var tileCache = LRUCache<String, NSImage>(capacity: 2)
    private static var compositeCache = LRUCache<String, NSImage>(capacity: 2)
    private static var previewCache = LRUCache<String, NSImage>(capacity: 48)

    /// Clears every cache and resets diagnostic counters. Exposed for tests
    /// that need isolation between cases.
    static func resetCaches() {
        fieldCache.removeAll()
        tileCache.removeAll()
        compositeCache.removeAll()
        previewCache.removeAll()
        cacheMetrics = CacheMetrics()
    }

    /// Bytes of field and pixel storage the caches currently retain. Exposed
    /// so tests can hold the renderer to a memory budget.
    static var cachedByteCount: Int {
        let fields = fieldCache.values.reduce(0) { $0 + $1.count * MemoryLayout<Float>.stride }
        let images = [tileCache, compositeCache, previewCache].reduce(0) { total, cache in
            cache.values.reduce(total) { sum, image in
                let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                return sum + (cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
            }
        }
        return fields + images
    }

    /// User-tunable grain adjustments, applied on top of any preset.
    /// `scale` multiplies the noise cell sizes (snapped to powers of two so
    /// tiles stay seamless); `strength` multiplies speckle visibility.
    struct GrainAdjustments: Equatable {
        var scale: Double = 1.0
        var strength: Double = 1.0
        var matte: Double = 0.0

        static let none = GrainAdjustments()
        /// Key for the synthesized noise field. Only scale changes its shape.
        var fieldCacheKey: String {
            "s\(scale.bitPattern)"
        }

        /// Key for the translucent grain tile. Strength changes pixel alpha,
        /// but matte only affects the later tint composite.
        var tileCacheKey: String {
            "\(fieldCacheKey)-k\(strength.bitPattern)"
        }

        /// Key for the final overlay tile, including the tint-only matte pass.
        /// Exact bit patterns prevent stale output for sub-step changes.
        var cacheKey: String {
            "\(tileCacheKey)-m\(matte.bitPattern)"
        }
    }

    /// Snaps an arbitrary backing scale factor to the only two resolutions
    /// the renderer supports: 1x and 2x. macOS only ever reports these two in
    /// practice, but any oddball value degrades gracefully to the nearer one.
    private static func normalizedScale(_ backingScale: CGFloat) -> CGFloat {
        backingScale > 1.5 ? 2 : 1
    }

    /// A small seamless tile; Core Graphics pattern fill repeats it across the
    /// screen, so a huge display costs the same memory as this one tile.
    /// `.legacy` presets always render at the original fixed 256×256 px /
    /// 128×128 pt size, ignoring `backingScale`. `.spectral` presets render a
    /// 256×256 pt tile whose backing pixel size follows `backingScale`.
    static func tile(
        for preset: TexturePreset,
        adjustments: GrainAdjustments = .none,
        backingScale: CGFloat = 2,
        cached: Bool = true
    ) -> NSImage {
        let scale = normalizedScale(backingScale)
        let key = "\(preset.cacheSignature)|\(adjustments.tileCacheKey)|bs\(scale)"
        if cached, let hit = tileCache.get(key) {
            cacheMetrics.tileHits += 1
            return hit
        }
        if cached { cacheMetrics.tileMisses += 1 }

        let image: NSImage
        switch preset.engineVersion {
        case .legacy:
            image = legacyTile(preset: preset, adjustments: adjustments, cached: cached)
        case .spectral, .spectralPlus, .spectralFiber, .etched:
            image = spectralTile(preset: preset, adjustments: adjustments, scale: scale, cached: cached)
        }

        if cached { tileCache.set(key, image) }
        return image
    }

    /// The overlay tile: grain composited over the preset's tint wash, so a
    /// single pattern image carries the whole texture. Tiled directly into the
    /// compositor window, or used as a CALayer background on the fallback path.
    /// Rendered eagerly into a
    /// full-resolution bitmap (not a lazily-drawn NSImage) so retina displays
    /// get a sharp pattern at the view's actual backing scale.
    static func compositeTile(
        for preset: TexturePreset,
        adjustments: GrainAdjustments = .none,
        backingScale: CGFloat = 2,
        cached: Bool = true
    ) -> NSImage {
        let scale = normalizedScale(backingScale)
        let key = "\(preset.cacheSignature)|\(adjustments.cacheKey)|bs\(scale)"
        if cached, let hit = compositeCache.get(key) {
            cacheMetrics.compositeHits += 1
            return hit
        }
        if cached { cacheMetrics.compositeMisses += 1 }

        let grain = tile(for: preset, adjustments: adjustments, backingScale: scale, cached: cached)
        let pointSize = grain.size
        let pixelWidth = max(1, Int((pointSize.width * scale).rounded()))
        let pixelHeight = max(1, Int((pointSize.height * scale).rounded()))

        guard
            let grainImage = grain.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return grain
        }

        if let tintColor = preset.tint.usingColorSpace(.sRGB) {
            let matte = CGFloat(min(max(adjustments.matte, 0), 1))
            let red = tintColor.redComponent * (1 - matte) + 0.5 * matte
            let green = tintColor.greenComponent * (1 - matte) + 0.5 * matte
            let blue = tintColor.blueComponent * (1 - matte) + 0.5 * matte
            context.setFillColor(
                red: red,
                green: green,
                blue: blue,
                alpha: min(1, preset.tintAlpha + 0.18 * matte)
            )
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        }
        context.draw(grainImage, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let image = context.makeImage().map { NSImage(cgImage: $0, size: pointSize) } ?? grain
        if cached { compositeCache.set(key, image) }
        return image
    }

    /// Swatch used in the menu texture picker: the texture drawn over a plain
    /// background, boosted so it is recognizable at thumbnail size. Rendered
    /// eagerly into a full-resolution bitmap sized for `backingScale`.
    static func preview(
        for preset: TexturePreset,
        size: CGSize,
        backingScale: CGFloat = 2,
        cached: Bool = true
    ) -> NSImage {
        let scale = normalizedScale(backingScale)
        let sizeKey = "\(Double(size.width).bitPattern)x\(Double(size.height).bitPattern)"
        let key = "\(preset.cacheSignature)|\(sizeKey)|bs\(scale)"
        if cached, let hit = previewCache.get(key) {
            cacheMetrics.previewHits += 1
            return hit
        }
        if cached { cacheMetrics.previewMisses += 1 }

        // The finished swatch is what gets cached; its grain stays out of the
        // overlay's two-entry tile and field caches.
        let grain = tile(for: preset, backingScale: scale, cached: false)
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))
        let backdrop: NSColor = preset.isDark
            ? NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            : .white

        guard
            let grainImage = grain.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let backdropColor = backdrop.usingColorSpace(.sRGB)
        else {
            return NSImage(size: size)
        }

        context.setFillColor(
            red: backdropColor.redComponent,
            green: backdropColor.greenComponent,
            blue: backdropColor.blueComponent,
            alpha: 1
        )
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        if let tintColor = preset.tint.usingColorSpace(.sRGB) {
            context.setFillColor(
                red: tintColor.redComponent,
                green: tintColor.greenComponent,
                blue: tintColor.blueComponent,
                alpha: min(0.9, preset.tintAlpha * 1.7)
            )
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        }

        drawTiled(grainImage, tileWidth: grainImage.width, tileHeight: grainImage.height,
                  in: context, pixelWidth: pixelWidth, pixelHeight: pixelHeight)

        guard let composed = context.makeImage() else { return NSImage(size: size) }
        let image = NSImage(cgImage: composed, size: size)
        if cached { previewCache.set(key, image) }
        return image
    }

    /// Swatch for a quiet reading paper: the real 1x overlay tile at the
    /// given intensity over a plain backdrop, never boosted. Cached with the
    /// other swatches; rendering it bypasses the overlay caches.
    static func readingSwatch(
        for preset: TexturePreset,
        size: CGSize,
        intensity: CGFloat = 0.22,
        backingScale: CGFloat = 2
    ) -> NSImage {
        let scale = normalizedScale(backingScale)
        let sizeKey = "\(Double(size.width).bitPattern)x\(Double(size.height).bitPattern)"
        let key = "\(preset.cacheSignature)|reading\(Double(intensity).bitPattern)|\(sizeKey)|bs\(scale)"
        if let hit = previewCache.get(key) {
            cacheMetrics.previewHits += 1
            return hit
        }
        cacheMetrics.previewMisses += 1

        let overlay = compositeTile(for: preset, backingScale: 1, cached: false)
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))
        let backdrop: NSColor = preset.isDark
            ? NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            : .white

        guard
            let overlayImage = overlay.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let backdropColor = backdrop.usingColorSpace(.sRGB)
        else {
            return NSImage(size: size)
        }

        context.setFillColor(
            red: backdropColor.redComponent,
            green: backdropColor.greenComponent,
            blue: backdropColor.blueComponent,
            alpha: 1
        )
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        // The 1x tile keeps its point size, so it is upsampled on 2x swatches
        // exactly as the tiled SwiftUI image it replaces was.
        context.setAlpha(min(max(intensity, 0), 1))
        drawTiled(overlayImage,
                  tileWidth: max(1, Int((overlay.size.width * scale).rounded())),
                  tileHeight: max(1, Int((overlay.size.height * scale).rounded())),
                  in: context, pixelWidth: pixelWidth, pixelHeight: pixelHeight)

        guard let composed = context.makeImage() else { return NSImage(size: size) }
        let image = NSImage(cgImage: composed, size: size)
        previewCache.set(key, image)
        return image
    }

    /// Tiles a seamless image across a swatch by hand — a raw CGContext has
    /// no AppKit pattern-color fill, and the tile is small enough that a
    /// manual draw loop is cheap.
    private static func drawTiled(
        _ image: CGImage, tileWidth: Int, tileHeight: Int,
        in context: CGContext, pixelWidth: Int, pixelHeight: Int
    ) {
        guard tileWidth > 0, tileHeight > 0 else { return }
        var y = 0
        while y < pixelHeight {
            var x = 0
            while x < pixelWidth {
                context.draw(image, in: CGRect(x: x, y: y, width: tileWidth, height: tileHeight))
                x += tileWidth
            }
            y += tileHeight
        }
    }

    // MARK: - Field (shared cache across both engines)

    /// Returns the deterministic [0, 1] noise/spectrum field driving a
    /// preset's grain, generating it if the cache doesn't already have it.
    /// Keyed by `grainSignature` (structure/engine/seed) plus grain scale
    /// and, for the spectral engine only, backing scale — the field's shape
    /// changes with all three; legacy ignores backing scale entirely (it
    /// always renders at the fixed 256px size), so its key omits it and
    /// every scale shares one cached field. Never keyed by color or
    /// strength, so edits to those reuse the same field.
    private static func field(for preset: TexturePreset, adjustments: GrainAdjustments, scale: CGFloat, cached: Bool) -> [Float] {
        let backingFactor = max(1, Int(scale.rounded()))
        let key: String
        switch preset.engineVersion {
        case .legacy:
            key = "\(preset.grainSignature)|\(adjustments.fieldCacheKey)"
        case .spectral, .spectralPlus, .spectralFiber, .etched:
            key = "\(preset.grainSignature)|\(adjustments.fieldCacheKey)|bs\(backingFactor)"
        }
        if cached, let hit = fieldCache.get(key) {
            cacheMetrics.fieldHits += 1
            return hit
        }
        if cached { cacheMetrics.fieldMisses += 1 }

        let value: [Float]
        switch preset.engineVersion {
        case .legacy:
            value = legacyFractalNoise(size: fieldSize, preset: preset, adjustments: adjustments)
        case .spectral:
            value = spectralField(size: fieldSize * backingFactor, backingFactor: backingFactor, preset: preset, adjustments: adjustments)
        case .spectralPlus:
            value = fiberSpectralField(size: fieldSize * backingFactor, backingFactor: backingFactor, preset: preset, adjustments: adjustments, strands: false)
        case .spectralFiber:
            value = fiberSpectralField(size: fieldSize * backingFactor, backingFactor: backingFactor, preset: preset, adjustments: adjustments, strands: true)
        case .etched:
            value = etchedSpectralField(size: fieldSize * backingFactor, backingFactor: backingFactor, preset: preset, adjustments: adjustments)
        }

        if cached { fieldCache.set(key, value) }
        return value
    }

    // MARK: - Legacy engine (byte-for-byte original generator)

    /// Renders the original 256×256 px / 128×128 pt tile exactly as the very
    /// first generator did. `backingScale` is intentionally not consulted —
    /// version-less saved/exported custom papers must keep decoding to
    /// `.legacy` and rendering pixel-identical output forever.
    private static func legacyTile(preset: TexturePreset, adjustments: GrainAdjustments, cached: Bool) -> NSImage {
        let pixelSize = fieldSize
        let noise = field(for: preset, adjustments: adjustments, scale: 1, cached: cached)

        guard
            let dark = preset.darkColor.usingColorSpace(.sRGB),
            let light = preset.lightColor.usingColorSpace(.sRGB)
        else {
            return NSImage(size: NSSize(width: pixelSize / 2, height: pixelSize / 2))
        }
        let darkR = dark.redComponent, darkG = dark.greenComponent, darkB = dark.blueComponent
        let lightR = light.redComponent, lightG = light.greenComponent, lightB = light.blueComponent
        let darkStrength = min(1, preset.darkStrength * Float(adjustments.strength))
        let lightStrength = min(1, preset.lightStrength * Float(adjustments.strength))

        let image = rgbaImage(pixelSize: pixelSize) { pixels in
            for i in 0..<(pixelSize * pixelSize) {
                let delta = noise[i] - 0.5
                let r: CGFloat
                let g: CGFloat
                let b: CGFloat
                let alpha: Float
                if delta < 0 {
                    r = darkR; g = darkG; b = darkB
                    alpha = min(1, -delta * 2) * darkStrength
                } else {
                    r = lightR; g = lightG; b = lightB
                    alpha = min(1, delta * 2) * lightStrength
                }
                // Premultiplied RGBA
                let a = CGFloat(alpha)
                pixels[i * 4 + 0] = UInt8(r * a * 255)
                pixels[i * 4 + 1] = UInt8(g * a * 255)
                pixels[i * 4 + 2] = UInt8(b * a * 255)
                pixels[i * 4 + 3] = UInt8(a * 255)
            }
        }
        // Report the tile at half its pixel size so grain stays fine on
        // Retina displays (2 device pixels per point).
        let pointSize = NSSize(width: pixelSize / 2, height: pixelSize / 2)
        return image.map { NSImage(cgImage: $0, size: pointSize) } ?? NSImage(size: pointSize)
    }

    /// Fills a square premultiplied RGBA8 sRGB bitmap in place. Writing into
    /// Core Graphics' own buffer avoids a second full-size copy: an image
    /// made from caller-owned bytes must be copied, and the freed Swift array
    /// would stay in the process footprint. `fill` must write every byte.
    private static func rgbaImage(pixelSize: Int, fill: (UnsafeMutablePointer<UInt8>) -> Void) -> CGImage? {
        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelSize,
                height: pixelSize,
                bitsPerComponent: 8,
                bytesPerRow: pixelSize * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let data = context.data
        else {
            return nil
        }
        fill(data.bindMemory(to: UInt8.self, capacity: pixelSize * pixelSize * 4))
        return context.makeImage()
    }

    /// Sums the preset's octaves of tileable value noise (plus optional weave
    /// modulation) into a [0, 1] field. Untouched since the original engine —
    /// this is the function the legacy SHA-256 fixture pins down.
    ///
    /// The original generator seeded from djb2(id). A version-less paper
    /// decodes with exactly that value as its stored seed, so seeding from
    /// `preset.seed` is byte-identical while keeping the grain stable when an
    /// import assigns a fresh id — and matches the field cache key, which
    /// covers the seed but not the id.
    private static func legacyFractalNoise(
        size: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments
    ) -> [Float] {
        var rng = SplitMix64(seed: preset.seed)
        var out = [Float](repeating: 0, count: size * size)
        let totalWeight = preset.octaves.reduce(Float(0)) { $0 + $1.weight }

        for octave in preset.octaves {
            // Snap scaled cells to powers of two: only divisors of the tile
            // size wrap cleanly, anything else would show a seam.
            let scaled = Double(octave.cell) * adjustments.scale
            let cell = 1 << max(0, min(6, Int(log2(max(1, scaled)).rounded())))
            let layer = valueNoise(size: size, cell: cell, rng: &rng)
            let w = octave.weight / totalWeight
            for i in 0..<out.count {
                out[i] += layer[i] * w
            }
        }

        if let weave = preset.weave {
            // Whole cycles across the tile, or the weave itself would seam.
            let period = Double(weave.period) * adjustments.scale
            let cycles = max(1, (Double(size) / period).rounded())
            let k = 2 * Float.pi * Float(cycles) / Float(size)
            for y in 0..<size {
                let sy = sin(Float(y) * k)
                for x in 0..<size {
                    let sx = sin(Float(x) * k)
                    let i = y * size + x
                    out[i] = min(1, max(0, out[i] + (sx + sy) * 0.5 * weave.amplitude))
                }
            }
        }
        return out
    }

    /// Tileable value noise: random values on a coarse grid, smoothly
    /// interpolated, with indices wrapping at the edges (the equivalent of
    /// feTurbulence's stitchTiles="stitch").
    private static func valueNoise(size: Int, cell: Int, rng: inout SplitMix64) -> [Float] {
        if cell <= 1 {
            return (0..<size * size).map { _ in rng.unitFloat() }
        }
        let g = max(1, size / cell)
        var grid = [Float](repeating: 0, count: g * g)
        for i in 0..<grid.count { grid[i] = rng.unitFloat() }

        func smooth(_ t: Float) -> Float { t * t * (3 - 2 * t) }

        var out = [Float](repeating: 0, count: size * size)
        for y in 0..<size {
            let fy = Float(y) / Float(cell)
            let y0 = Int(fy) % g
            let y1 = (y0 + 1) % g
            let ty = smooth(fy - fy.rounded(.down))
            for x in 0..<size {
                let fx = Float(x) / Float(cell)
                let x0 = Int(fx) % g
                let x1 = (x0 + 1) % g
                let tx = smooth(fx - fx.rounded(.down))
                let a = grid[y0 * g + x0]
                let b = grid[y0 * g + x1]
                let c = grid[y1 * g + x0]
                let d = grid[y1 * g + x1]
                let top = a + (b - a) * tx
                let bottom = c + (d - c) * tx
                out[y * size + x] = top + (bottom - top) * ty
            }
        }
        return out
    }

    // MARK: - Spectral engine (v2)

    /// Renders a 256×256 pt tile whose backing pixel size follows `scale`
    /// (256 px at 1x, 512 px at 2x). The field is synthesized directly at
    /// that backing-pixel resolution (see `spectralField`), so every device
    /// pixel gets its own independently synthesized sample — there is no
    /// upsampling or block replication here.
    private static func spectralTile(
        preset: TexturePreset,
        adjustments: GrainAdjustments,
        scale: CGFloat,
        cached: Bool
    ) -> NSImage {
        let logical = fieldSize
        let factor = max(1, Int(scale.rounded()))
        let pixelSize = logical * factor
        let noise = field(for: preset, adjustments: adjustments, scale: scale, cached: cached)

        guard
            let dark = preset.darkColor.usingColorSpace(.sRGB),
            let light = preset.lightColor.usingColorSpace(.sRGB)
        else {
            return NSImage(size: NSSize(width: logical, height: logical))
        }
        let darkR = dark.redComponent, darkG = dark.greenComponent, darkB = dark.blueComponent
        let lightR = light.redComponent, lightG = light.greenComponent, lightB = light.blueComponent
        let darkStrength = min(1, preset.darkStrength * Float(adjustments.strength))
        let lightStrength = min(1, preset.lightStrength * Float(adjustments.strength))

        let image = rgbaImage(pixelSize: pixelSize) { pixels in
            for py in 0..<pixelSize {
                for px in 0..<pixelSize {
                    let delta = noise[py * pixelSize + px] - 0.5
                    let r: CGFloat
                    let g: CGFloat
                    let b: CGFloat
                    let alpha: Float
                    if delta < 0 {
                        r = darkR; g = darkG; b = darkB
                        alpha = min(1, -delta * 2) * darkStrength
                    } else {
                        r = lightR; g = lightG; b = lightB
                        alpha = min(1, delta * 2) * lightStrength
                    }
                    let a = CGFloat(alpha)
                    let o = (py * pixelSize + px) * 4
                    pixels[o + 0] = UInt8(r * a * 255)
                    pixels[o + 1] = UInt8(g * a * 255)
                    pixels[o + 2] = UInt8(b * a * 255)
                    pixels[o + 3] = UInt8(a * 255)
                }
            }
        }
        let pointSize = NSSize(width: logical, height: logical)
        return image.map { NSImage(cgImage: $0, size: pointSize) } ?? NSImage(size: pointSize)
    }

    /// Synthesizes the v2 grain field directly at `size` × `size` samples —
    /// `size` is the backing-pixel resolution (256 at 1x, 512 at 2x; see
    /// `spectralTile`), not a fixed logical size upsampled afterward, so
    /// Retina tiles are a genuine higher-resolution synthesis rather than a
    /// replicated 2×2 block per logical sample. `backingFactor` (1 or 2,
    /// i.e. `size / 256`) scales every octave cell size, weave period, and
    /// fiber dimension below, so the field's *logical* (256×256 pt)
    /// structure — the same cell sizes, weave cycles, and fiber lengths
    /// relative to the tile — stays identical across backing scales; only
    /// the sampling density changes.
    ///
    /// Builds a random-phase frequency spectrum with exact Hermitian
    /// (conjugate) symmetry: every off-axis bin's mirror partner
    /// `((n - u) % n, (n - v) % n)` is set to its exact complex conjugate,
    /// and the four bins that are their own mirror (DC and, since `n` is
    /// always even, the three Nyquist bins) are constructed with zero
    /// imaginary part — so the inverse FFT is guaranteed real by
    /// construction, with no imaginary component ever discarded. The
    /// result is inverse-transformed via `vDSP_fft2d_zip` (whose inverse
    /// transform is not itself normalized) and divided by `n * n`, then
    /// empirically normalized into a signed field, and layered with a
    /// deterministic weave, toroidally wrapped fiber splats, and sparse
    /// flecks.
    ///
    /// `preset.octaves` drive the spectrum's radial energy profile (coarser
    /// cells concentrate energy at lower spatial frequencies); `preset.weave`
    /// drives both the crosshatch and, when present, the fiber splats; the
    /// coarsest octave's weight drives the flecks. Everything is seeded from
    /// `preset.seed`, so the same seed always reproduces the same field
    /// regardless of the preset's id, color, or strength.
    private static func spectralField(
        size: Int,
        backingFactor: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments
    ) -> [Float] {
        let n = size
        let log2n = vDSP_Length(log2(Double(n)))
        var rng = SplitMix64(seed: preset.seed)
        let factor = Double(backingFactor)

        let totalWeight = preset.octaves.reduce(Float(0)) { $0 + $1.weight }
        let safeTotalWeight = totalWeight > 0 ? totalWeight : 1
        // Each octave contributes a Gaussian bump of spectral energy centered
        // on the cycle count its cell size implies — a coarser cell (bigger
        // `cell`) sits at a lower characteristic frequency, mirroring how the
        // legacy engine's grid resolution scaled with cell size. Cell size is
        // scaled by `backingFactor` (in addition to the grain-scale
        // adjustment) so the characteristic frequency, expressed in cycles
        // per logical 256pt tile, is identical at every backing scale.
        let bands: [(k0: Float, sigma: Float, weight: Float)] = preset.octaves.map { octave in
            let cell = max(1.0, Double(octave.cell) * adjustments.scale * factor)
            let k0 = Float(min(Double(n) / 2, Double(n) / (2 * cell)))
            let sigma = max(1, k0 * 0.6)
            return (k0, sigma, octave.weight / safeTotalWeight)
        }

        func amplitude(_ u: Int, _ v: Int) -> Float {
            let fv = Float(min(v, n - v))
            let fu = Float(min(u, n - u))
            let r = (fu * fu + fv * fv).squareRoot()
            var power: Float = 0
            for band in bands {
                let d = (r - band.k0) / band.sigma
                power += band.weight * exp(-0.5 * d * d)
            }
            return power > 0 ? power.squareRoot() : 0
        }

        var realp = [Float](repeating: 0, count: n * n)
        var imagp = [Float](repeating: 0, count: n * n)

        // Draws a random amplitude/phase coefficient at (u, v).
        func assignRandom(_ u: Int, _ v: Int) {
            let amp = amplitude(u, v)
            let phase = rng.unitFloat() * 2 * Float.pi
            let idx = v * n + u
            realp[idx] = amp * cos(phase)
            imagp[idx] = amp * sin(phase)
        }

        // Sets (u, v)'s conjugate mirror partner ((n - u) % n, (n - v) % n)
        // from its already-assigned coefficient.
        func mirrorConjugate(_ u: Int, _ v: Int) {
            let idx = v * n + u
            let midx = ((n - v) % n) * n + (n - u) % n
            realp[midx] = realp[idx]
            imagp[midx] = -imagp[idx]
        }

        // A bin that is its own mirror partner (DC and, since n is always
        // even here, the three Nyquist bins) must be purely real, or the
        // spectrum isn't Hermitian and the inverse transform isn't real.
        func assignSelfConjugate(_ u: Int, _ v: Int) {
            let amp = amplitude(u, v)
            let sign: Float = rng.unitFloat() < 0.5 ? -1 : 1
            let idx = v * n + u
            realp[idx] = amp * sign
            imagp[idx] = 0
        }

        let half = n / 2

        // DC is left at zero rather than drawn from the band profile — an
        // unbounded low-frequency band could otherwise inject a large
        // constant offset that dwarfs the rest of the spectrum for very
        // coarse, heavily scaled-up octaves. (realp/imagp already zeroed.)

        // Row v = 0: (u, 0)'s mirror partner is (n - u, 0), also in row 0.
        for u in 1..<half {
            assignRandom(u, 0)
            mirrorConjugate(u, 0)
        }
        assignSelfConjugate(half, 0)

        // Row v = half (the Nyquist row): same within-row self-mirroring.
        for u in 1..<half {
            assignRandom(u, half)
            mirrorConjugate(u, half)
        }
        assignSelfConjugate(0, half)
        assignSelfConjugate(half, half)

        // Rows v = 1..<half are free; each row's conjugate partner is the
        // entire row (n - v), which is never independently drawn.
        for v in 1..<half {
            for u in 0..<n {
                assignRandom(u, v)
            }
            for u in 0..<n {
                mirrorConjugate(u, v)
            }
        }

        if let setup = fftSetup(log2n: log2n) {
            let transformed = realp.withUnsafeMutableBufferPointer { rp -> Bool in
                imagp.withUnsafeMutableBufferPointer { ip -> Bool in
                    guard let realAddress = rp.baseAddress, let imagAddress = ip.baseAddress else { return false }
                    var split = DSPSplitComplex(realp: realAddress, imagp: imagAddress)
                    // Row-major layout (index = v * n + u): consecutive u
                    // (dimension 0) are contiguous, so its stride is 1;
                    // consecutive v (dimension 1) advance a whole row, so
                    // its stride is n.
                    vDSP_fft2d_zip(setup, &split, 1, vDSP_Stride(n), log2n, log2n, FFTDirection(FFT_INVERSE))
                    return true
                }
            }
            if transformed {
                // vDSP_fft2d_zip's inverse transform is not normalized —
                // undo its implicit ×(n·n) gain before the field's values
                // are meaningful.
                var divisor = Float(n * n)
                inPlace(&realp) { vDSP_vsdiv($0, 1, &divisor, $0, 1, $1) }
            }
        }

        // Hand the real half over without a copy-on-write duplicate, and drop
        // the imaginary half: the allocator keeps freed megabyte buffers in
        // the process footprint, so every extra field-sized array raises the
        // app's resident memory for good.
        imagp = []
        var base = realp
        realp = []

        // Empirical signed-field normalization: center on the field's actual
        // mean, then scale by its actual peak deviation, so the visible
        // contrast stays consistent regardless of how the octave weights
        // happened to distribute spectral energy.
        var mean: Float = 0
        vDSP_meanv(base, 1, &mean, vDSP_Length(base.count))
        var negativeMean = -mean
        inPlace(&base) { vDSP_vsadd($0, 1, &negativeMean, $0, 1, $1) }
        var maxDeviation: Float = 0
        vDSP_maxmgv(base, 1, &maxDeviation, vDSP_Length(base.count))
        if maxDeviation > 0 {
            var divisor = maxDeviation
            inPlace(&base) { vDSP_vsdiv($0, 1, &divisor, $0, 1, $1) }
        }
        for i in 0..<base.count {
            base[i] = base[i] * 0.5 + 0.5
        }

        if let weave = preset.weave {
            // Deterministic weave: whole cycles across the tile, or the
            // crosshatch itself would seam. The period is scaled by
            // `backingFactor` alongside `n`, so the cycle count — and thus
            // the weave's appearance relative to the logical tile — is
            // identical at every backing scale.
            let period = max(1.0, Double(weave.period) * adjustments.scale * factor)
            let cycles = max(1, (Double(n) / period).rounded())
            let k = 2 * Float.pi * Float(cycles) / Float(n)
            for y in 0..<n {
                let sy = sin(Float(y) * k)
                for x in 0..<n {
                    let sx = sin(Float(x) * k)
                    let i = y * n + x
                    base[i] = min(1, max(0, base[i] + (sx + sy) * 0.5 * weave.amplitude))
                }
            }
            stampFibers(
                into: &base,
                size: n,
                amplitude: weave.amplitude,
                scale: Float(adjustments.scale),
                pixelScale: Float(backingFactor),
                rng: &rng
            )
        }

        if let coarse = preset.octaves.max(by: { $0.cell < $1.cell }), coarse.cell > 1 {
            stampFlecks(
                into: &base,
                size: n,
                weight: coarse.weight / safeTotalWeight,
                pixelScale: Float(backingFactor),
                rng: &rng
            )
        }

        return base
    }

    /// Test seam: the uncached [0, 1] grain field exactly as the tile
    /// renderer consumes it, row-major at the backing-pixel resolution.
    static func grainField(
        for preset: TexturePreset,
        adjustments: GrainAdjustments = .none,
        backingScale: CGFloat = 1
    ) -> [Float] {
        field(for: preset, adjustments: adjustments, scale: normalizedScale(backingScale), cached: false)
    }

    // MARK: - Spectral+ (v3) and spectral fiber (v4) engines

    /// Builds on the v2 spectral field by layering three physically
    /// motivated passes:
    ///
    /// 1. **V2 spectral base** — the same Hermitian-symmetric random-phase
    ///    spectrum that drives every v2 preset. This gives the field its
    ///    broadband paper-grain texture.
    /// 2. **Oriented fiber modulation** — a set of Gabor-like sinusoidal
    ///    carriers aligned along `v3Config.fiberAngle`. Each carrier is
    ///    amplitude-modulated by a slowly varying Gaussian envelope so the
    ///    fibers appear as discrete strands rather than a uniform stripe.
    ///    `fiberStrength` scales the modulation depth. Fibers darken the
    ///    field (never brighten it) — real paper fibers scatter and absorb
    ///    light — which is what gives v3 its glare-reduction advantage over
    ///    v2 at identical intensity.
    /// 3. **Perlin surface roughness** — an independent multi-octave
    ///    value-noise layer whose amplitude is controlled by
    ///    `surfaceRoughness`. This fills in the micro-texture between
    ///    fibers, simulating the pulp irregularities of real handmade
    ///    paper.
    ///
    /// All three layers are synthesized at the target backing-pixel
    /// resolution (`size × size`) so Retina tiles get genuine detail,
    /// and the result is deterministically seeded from `preset.seed`.
    ///
    /// `strands` selects the v4 fiber pass (`stampFiberStrands`). When false
    /// the original v3 bundle pass runs unchanged — its carrier varies along
    /// the fiber, so it draws rungs across it, and its square stamp clips the
    /// ends — because saved v3 papers must keep rendering byte-for-byte.
    private static func fiberSpectralField(
        size: Int,
        backingFactor: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments,
        strands: Bool
    ) -> [Float] {
        // 1. V2 spectral base
        var base = spectralField(
            size: size,
            backingFactor: backingFactor,
            preset: preset,
            adjustments: adjustments
        )
        applyingFiberPostprocess(
            to: &base,
            size: size,
            backingFactor: backingFactor,
            preset: preset,
            adjustments: adjustments,
            strands: strands
        )
        return base
    }

    /// Reuses the v4 fiber-strand and surface-roughness passes over an
    /// already synthesized base field. Shared by v3, v4 and v5 so Paper Mill's
    /// fiber controls behave identically for every fiber-config engine.
    private static func applyingFiberPostprocess(
        to base: inout [Float],
        size: Int,
        backingFactor: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments,
        strands: Bool
    ) {
        let n = size
        let config = preset.v3Config ?? .default

        // 2. Oriented fiber modulation
        let fiberStrength = max(0, min(1, config.fiberStrength))
        if fiberStrength > 0.001, strands {
            var fiberRng = SplitMix64(seed: preset.seed &+ 0xA5B9_C4E3_D2F1_0678)
            stampFiberStrands(
                into: &base,
                size: n,
                angle: config.fiberAngle,
                strength: fiberStrength,
                scale: Float(adjustments.scale),
                pixelScale: Float(backingFactor),
                rng: &fiberRng
            )
        } else if fiberStrength > 0.001 {
            var fiberRng = SplitMix64(seed: preset.seed &+ 0xA5B9_C4E3_D2F1_0678)
            let angle = config.fiberAngle
            // Number of fiber bundles scales with strength.
            let bundleCount = max(1, Int((fiberStrength * 12).rounded()))
            let factor = Float(backingFactor)
            let nf = Float(n)

            for _ in 0..<bundleCount {
                // Each bundle has a random origin, a small angular jitter,
                // and a Gaussian envelope that confines its visibility to
                // a narrow stripe.
                let cx = fiberRng.unitFloat() * nf
                let cy = fiberRng.unitFloat() * nf
                let jitter = (fiberRng.unitFloat() - 0.5) * 0.3
                let bCos = cos(angle + jitter)
                let bSin = sin(angle + jitter)
                // Envelope sigma perpendicular to the fiber direction,
                // in pixels. Tighter stripes at lower strength.
                let envelopeSigma = (3.0 + fiberRng.unitFloat() * 6.0) * max(0.25, Float(adjustments.scale)) * factor
                // Carrier frequency along the fiber direction: one full
                // cycle every `carrierPeriod` pixels.
                let carrierPeriod = max(4.0, (8.0 + fiberRng.unitFloat() * 20.0) * max(0.25, Float(adjustments.scale)) * factor)
                let carrierK = 2 * Float.pi / carrierPeriod
                // Per-bundle intensity. Fibers are darkening: real paper
                // fibers scatter and absorb light, so the carrier is
                // mapped to a 0…1 envelope that darkens (never brightens)
                // the field along the strand — this is what makes v3
                // actually cut glare instead of only adding texture.
                let amplitude = fiberStrength * (0.25 + fiberRng.unitFloat() * 0.30)
                let twoSigmaSq = 2 * envelopeSigma * envelopeSigma

                // Stamp this bundle across the tile.
                let radius = Int((envelopeSigma * 3).rounded())
                for dy in -radius...radius {
                    for dx in -radius...radius {
                        // Rotate into fiber-local coordinates.
                        let fdx = Float(dx) * bCos + Float(dy) * bSin
                        let fdy = -Float(dx) * bSin + Float(dy) * bCos
                        // Gaussian envelope perpendicular to fiber.
                        let env = exp(-fdy * fdy / twoSigmaSq)
                        guard env > 0.01 else { continue }
                        // Asymmetric darkening: carrier is biased to
                        // 0…1 (mean ½) so a fiber reads as a soft,
                        // shadowed strand rather than an equal
                        // bright/dark fringe pair.
                        let strand = (sin(fdx * carrierK) + 1) * 0.5
                        let sx = ((Int(cx) + dx) % n + n) % n
                        let sy = ((Int(cy) + dy) % n + n) % n
                        let idx = sy * n + sx
                        base[idx] = max(0, base[idx] - amplitude * env * strand)
                    }
                }
            }
        }

        // 3. Perlin surface roughness
        let roughness = max(0, min(1, config.surfaceRoughness))
        if roughness > 0.001 {
            let surface = perlinSurfaceNoise(
                size: n,
                seed: preset.seed &+ 0x7E3D_A1B8_C9F0_5246,
                scale: adjustments.scale,
                backingFactor: backingFactor
            )
            for i in 0..<base.count {
                // Roughness is a paper-to-screen veil, not a light source:
                // retain only the non-positive half of the signed field so
                // v3 can never brighten a pixel relative to v2.
                let darkening = min(0, surface[i]) * roughness * 0.35
                base[i] = max(0, base[i] + darkening)
            }
        }
    }

    // MARK: - Etched (v5) engine

    /// Native tileable gradient-noise base field in the style of SVG
    /// `feTurbulence type="fractalNoise"`, followed by the existing v4
    /// fiber and surface-roughness postprocess.
    private static func etchedSpectralField(
        size: Int,
        backingFactor: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments
    ) -> [Float] {
        var base = etchedField(
            size: size,
            backingFactor: backingFactor,
            preset: preset,
            adjustments: adjustments
        )
        applyingFiberPostprocess(
            to: &base,
            size: size,
            backingFactor: backingFactor,
            preset: preset,
            adjustments: adjustments,
            strands: true
        )
        return base
    }

    /// Tileable fractal gradient noise over the preset's octaves.
    ///
    /// Each octave's grid count is `round(256 / (cell * grainScale))`, clamped
    /// to 1…256, so the logical tile structure is the same at 1x and 2x while
    /// the sample density follows the backing scale. Samples sit at pixel
    /// centers and wrap periodically at the grid edges. Corner gradients are
    /// unnormalized diagonals whose signs come from the low two bits of a
    /// seeded SplitMix-style hash of the wrapped corner coordinate; the four
    /// corner dot products are interpolated with cubic smoothstep. The weighted
    /// octave sum is divided by the total weight, scaled by 0.85, offset by
    /// 0.5, and clamped to 0…1.
    private static func etchedField(
        size: Int,
        backingFactor: Int,
        preset: TexturePreset,
        adjustments: GrainAdjustments
    ) -> [Float] {
        let n = size
        let nf = Float(n)
        let grainScale = max(1e-6, adjustments.scale)
        let totalWeight = preset.octaves.reduce(Float(0)) { $0 + $1.weight }
        let safeTotalWeight = totalWeight > 0 ? totalWeight : 1
        var out = [Float](repeating: 0, count: n * n)

        for octave in preset.octaves {
            let cell = max(1, octave.cell)
            let rawGrid = 256.0 / (Double(cell) * grainScale)
            let grid = rawGrid.isFinite
                ? max(1, min(256, Int(rawGrid.rounded())))
                : 256
            let gridF = Float(grid)
            let weight = octave.weight

            // Corner gradients depend only on the preset seed and the
            // wrapped grid coordinate, so hash each corner once per octave.
            var gradX = [Float](repeating: 0, count: grid * grid)
            var gradY = [Float](repeating: 0, count: grid * grid)
            for cy in 0..<grid {
                for cx in 0..<grid {
                    var hash = preset.seed
                        ^ (UInt64(cx) &* 0x9E37_79B9_7F4A_7C15)
                        ^ (UInt64(cy) &* 0xBF58_476D_1CE4_E5B9)
                    hash ^= hash >> 30
                    hash = hash &* 0x94D0_49BB_1331_11EB
                    hash ^= hash >> 31
                    let index = cy * grid + cx
                    gradX[index] = (hash & 1) != 0 ? -1 : 1
                    gradY[index] = (hash & 2) != 0 ? -1 : 1
                }
            }

            for y in 0..<n {
                let py = (Float(y) + 0.5) / nf * gridF
                let iy = Int(py.rounded(.down))
                let fy = py - Float(iy)
                let y0 = ((iy % grid) + grid) % grid
                let y1 = (y0 + 1) % grid
                let ty = fy * fy * (3 - 2 * fy)
                let row = y * n
                let row0 = y0 * grid
                let row1 = y1 * grid

                for x in 0..<n {
                    let px = (Float(x) + 0.5) / nf * gridF
                    let ix = Int(px.rounded(.down))
                    let fx = px - Float(ix)
                    let x0 = ((ix % grid) + grid) % grid
                    let x1 = (x0 + 1) % grid
                    let tx = fx * fx * (3 - 2 * fx)

                    let i00 = row0 + x0
                    let i10 = row0 + x1
                    let i01 = row1 + x0
                    let i11 = row1 + x1
                    let d00 = gradX[i00] * fx + gradY[i00] * fy
                    let d10 = gradX[i10] * (fx - 1) + gradY[i10] * fy
                    let d01 = gradX[i01] * fx + gradY[i01] * (fy - 1)
                    let d11 = gradX[i11] * (fx - 1) + gradY[i11] * (fy - 1)
                    let top = d00 + (d10 - d00) * tx
                    let bottom = d01 + (d11 - d01) * tx
                    let noise = top + (bottom - top) * ty
                    out[row + x] += noise * weight
                }
            }
        }

        for i in 0..<out.count {
            out[i] = min(1, max(0, out[i] / safeTotalWeight * 0.85 + 0.5))
        }

        if let weave = preset.weave {
            // Whole cycles across the logical tile, matching the legacy
            // crosshatch, so the weave itself never seams.
            let period = max(1.0, Double(weave.period) * adjustments.scale * Double(backingFactor))
            let cycles = max(1, (Double(n) / period).rounded())
            let k = 2 * Float.pi * Float(cycles) / nf
            for y in 0..<n {
                let sy = sin(Float(y) * k)
                let row = y * n
                for x in 0..<n {
                    let sx = sin(Float(x) * k)
                    let i = row + x
                    out[i] = min(1, max(0, out[i] + (sx + sy) * 0.5 * weave.amplitude))
                }
            }
        }
        return out
    }

    /// v4 fiber strands. Each strand is a Gabor patch whose carrier varies
    /// across the fiber, so its fine fibrils run parallel to `angle`. A
    /// Gaussian cross-profile bounds its width and a raised-cosine taper
    /// fades it to zero at both ends; the loop covers the strand's whole
    /// rotated bounding box, so no edge is clipped. Like v3, strands only
    /// darken the field. Wraps toroidally so the tile stays seamless.
    private static func stampFiberStrands(
        into field: inout [Float],
        size n: Int,
        angle: Float,
        strength: Float,
        scale: Float,
        pixelScale: Float,
        rng: inout SplitMix64
    ) {
        let nf = Float(n)
        let grain = max(0.25, scale) * pixelScale
        let count = max(1, Int((strength * 16).rounded()))
        for _ in 0..<count {
            let cx = Int(rng.unitFloat() * nf)
            let cy = Int(rng.unitFloat() * nf)
            let jitter = (rng.unitFloat() - 0.5) * 0.3
            let dirX = cos(angle + jitter)
            let dirY = sin(angle + jitter)
            // Capped below the tile size so a strand never overlaps itself.
            let halfLength = min(nf * 0.45, (24 + rng.unitFloat() * 48) * grain)
            let width = (2 + rng.unitFloat() * 3) * grain
            let halfWidth = 3 * width
            let twoWidthSq = 2 * width * width
            let fibrilK = 2 * Float.pi / max(2.5, (3 + rng.unitFloat() * 3) * grain)
            let phase = rng.unitFloat() * 2 * Float.pi
            let amplitude = strength * (0.25 + rng.unitFloat() * 0.30)

            let extentX = Int((abs(dirX) * halfLength + abs(dirY) * halfWidth).rounded(.up))
            let extentY = Int((abs(dirY) * halfLength + abs(dirX) * halfWidth).rounded(.up))
            for dy in -extentY...extentY {
                for dx in -extentX...extentX {
                    let along = Float(dx) * dirX + Float(dy) * dirY
                    let across = Float(dy) * dirX - Float(dx) * dirY
                    guard abs(along) < halfLength, abs(across) < halfWidth else { continue }
                    let taper = 0.5 + 0.5 * cos(Float.pi * along / halfLength)
                    let profile = exp(-across * across / twoWidthSq)
                    let fibrils = (cos(across * fibrilK + phase) + 1) * 0.5
                    let darkening = amplitude * taper * profile * fibrils
                    guard darkening > 0.0005 else { continue }
                    let sx = ((cx + dx) % n + n) % n
                    let sy = ((cy + dy) % n + n) % n
                    let idx = sy * n + sx
                    field[idx] = max(0, field[idx] - darkening)
                }
            }
        }
    }

    /// Multi-octave tileable Perlin-style value noise for surface
    /// roughness. Uses Hermite interpolation (smootherstep) on a
    /// coarse random grid, toroidally wrapped so the result tiles
    /// seamlessly. Four octaves at ratios 1:½:¼:⅛ give a good
    /// balance between broad undulation and fine grain.
    private static func perlinSurfaceNoise(
        size: Int,
        seed: UInt64,
        scale: Double,
        backingFactor: Int
    ) -> [Float] {
        let scaleF = max(0.25, Float(scale))
        var rng = SplitMix64(seed: seed)
        var out = [Float](repeating: 0, count: size * size)
        let factor = max(1, Int(backingFactor))
        let octaves: [(cell: Int, weight: Float)] = [
            (max(1, Int((4 * scaleF * Float(factor)).rounded())), 0.40),
            (max(1, Int((8 * scaleF * Float(factor)).rounded())), 0.30),
            (max(1, Int((16 * scaleF * Float(factor)).rounded())), 0.20),
            (max(1, Int((32 * scaleF * Float(factor)).rounded())), 0.10),
        ]
        let totalWeight = octaves.reduce(Float(0)) { $0 + $1.weight }
        for octave in octaves {
            let cell = octave.cell
            let g = max(1, size / cell)
            var grid = [Float](repeating: 0, count: g * g)
            for i in 0..<grid.count { grid[i] = rng.unitFloat() * 2 - 1 }
            let w = octave.weight / totalWeight
            for y in 0..<size {
                let fy = Float(y) / Float(cell)
                let y0 = Int(fy) % g
                let y1 = (y0 + 1) % g
                let ty = fy - Float(Int(fy))
                let sy = ty * ty * (3 - 2 * ty)
                for x in 0..<size {
                    let fx = Float(x) / Float(cell)
                    let x0 = Int(fx) % g
                    let x1 = (x0 + 1) % g
                    let tx = fx - Float(Int(fx))
                    let sx = tx * tx * (3 - 2 * tx)
                    let a = grid[y0 * g + x0]
                    let b = grid[y0 * g + x1]
                    let c = grid[y1 * g + x0]
                    let d = grid[y1 * g + x1]
                    let top = a + (b - a) * sx
                    let bottom = c + (d - c) * sx
                    out[y * size + x] += (top + (bottom - top) * sy) * w
                }
            }
        }
        return out
    }

    /// Lazily created, permanently retained FFT setups, keyed by size — the
    /// field is always 256×256 or 512×512 (log2n 8 or 9), so this never
    /// grows past two entries.
    private static var fftSetups: [vDSP_Length: FFTSetup] = [:]

    private static func fftSetup(log2n: vDSP_Length) -> FFTSetup? {
        if let cached = fftSetups[log2n] { return cached }
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        fftSetups[log2n] = setup
        return setup
    }

    /// Runs an element-wise vDSP operation with one pointer as both input and
    /// output. Passing `array` and `&array` to the same call makes Swift copy
    /// the whole buffer first.
    private static func inPlace(
        _ values: inout [Float],
        _ operation: (UnsafeMutablePointer<Float>, vDSP_Length) -> Void
    ) {
        values.withUnsafeMutableBufferPointer { buffer in
            guard let address = buffer.baseAddress else { return }
            operation(address, vDSP_Length(buffer.count))
        }
    }

    /// Scatters deterministic, toroidally wrapped elongated fiber splats
    /// across the field, standing in for the visible fiber strands of real
    /// paper. Count and intensity are driven by the weave's amplitude, so
    /// papers with no weave (or a faint one) show few or no fibers.
    /// `pixelScale` (the backing-scale factor: 1 or 2) scales fiber length
    /// and splat radius/sigma so a fiber occupies the same physical extent
    /// of the tile regardless of backing scale.
    private static func stampFibers(
        into field: inout [Float],
        size: Int,
        amplitude: Float,
        scale: Float,
        pixelScale: Float,
        rng: inout SplitMix64
    ) {
        guard amplitude > 0.001 else { return }
        let count = min(48, max(0, Int((amplitude * 32).rounded())))
        guard count > 0 else { return }
        let n = Float(size)
        for _ in 0..<count {
            let cx = rng.unitFloat() * n
            let cy = rng.unitFloat() * n
            let angle = rng.unitFloat() * 2 * Float.pi
            let length = (24 + rng.unitFloat() * 40) * max(0.25, scale) * pixelScale
            let sign: Float = rng.unitFloat() < 0.5 ? -1 : 1
            let intensity = sign * amplitude * (0.35 + rng.unitFloat() * 0.55)
            let dx = cos(angle)
            let dy = sin(angle)
            let steps = max(4, Int(length / 0.75))
            for step in 0...steps {
                let t = Float(step) / Float(steps)
                let distance = (t - 0.5) * length
                let px = cx + dx * distance
                let py = cy + dy * distance
                // Fade in/out along the fiber's length instead of stopping
                // abruptly at its ends.
                let taper = sin(Float.pi * t)
                splat(
                    into: &field,
                    size: size,
                    x: px,
                    y: py,
                    radius: max(1, Int((2 * pixelScale).rounded())),
                    sigma: 1.1 * pixelScale,
                    intensity: intensity * taper
                )
            }
        }
    }

    /// Scatters deterministic, toroidally wrapped sparse flecks — tiny
    /// bright/dark inclusions like the mottling in real handmade paper.
    /// Count and intensity are driven by the coarsest octave's weight.
    /// `pixelScale` scales splat radius/sigma so a fleck occupies the same
    /// physical extent of the tile regardless of backing scale.
    private static func stampFlecks(
        into field: inout [Float],
        size: Int,
        weight: Float,
        pixelScale: Float,
        rng: inout SplitMix64
    ) {
        guard weight > 0.001 else { return }
        let count = min(120, max(0, Int((weight * 90).rounded())))
        guard count > 0 else { return }
        let n = Float(size)
        for _ in 0..<count {
            let px = rng.unitFloat() * n
            let py = rng.unitFloat() * n
            let sign: Float = rng.unitFloat() < 0.5 ? -1 : 1
            let intensity = sign * weight * (0.5 + rng.unitFloat() * 0.8)
            splat(
                into: &field,
                size: size,
                x: px,
                y: py,
                radius: max(1, Int((1 * pixelScale).rounded())),
                sigma: 0.7 * pixelScale,
                intensity: intensity
            )
        }
    }

    /// Adds a small Gaussian-falloff bump centered at a fractional (x, y),
    /// wrapping toroidally at the field's edges so splats near one edge
    /// continue seamlessly from the opposite one.
    private static func splat(
        into field: inout [Float],
        size: Int,
        x: Float,
        y: Float,
        radius: Int,
        sigma: Float,
        intensity: Float
    ) {
        guard intensity != 0 else { return }
        let ix = Int(x.rounded(.down))
        let iy = Int(y.rounded(.down))
        let twoSigmaSquared = 2 * sigma * sigma
        for dy in -radius...radius {
            let wy = Float(dy) - (y - Float(iy))
            for dx in -radius...radius {
                let wx = Float(dx) - (x - Float(ix))
                let distanceSquared = wx * wx + wy * wy
                let weight = exp(-distanceSquared / twoSigmaSquared)
                guard weight > 0.01 else { continue }
                let sx = ((ix + dx) % size + size) % size
                let sy = ((iy + dy) % size + size) % size
                let index = sy * size + sx
                field[index] = min(1, max(0, field[index] + intensity * weight))
            }
        }
    }
}

/// Small deterministic RNG so a texture looks identical on every launch.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func unitFloat() -> Float {
        Float(next() >> 40) / Float(1 << 24)
    }
}

/// A tiny bounded LRU cache. Not thread-safe by design — every caller in this
/// file runs on the main thread (menu UI, overlay windows), matching how the
/// renderer has always been used.
private struct LRUCache<Key: Hashable, Value> {
    private let capacity: Int
    private var storage: [Key: Value] = [:]
    /// Least-recently-used first.
    private var order: [Key] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    var values: Dictionary<Key, Value>.Values { storage.values }

    mutating func get(_ key: Key) -> Value? {
        guard let value = storage[key] else { return nil }
        touch(key)
        return value
    }

    mutating func set(_ key: Key, _ value: Value) {
        if storage[key] == nil {
            order.append(key)
        } else {
            touch(key)
        }
        storage[key] = value
        evictIfNeeded()
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }

    private mutating func touch(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    private mutating func evictIfNeeded() {
        while storage.count > capacity, !order.isEmpty {
            let oldest = order.removeFirst()
            storage.removeValue(forKey: oldest)
        }
    }
}
