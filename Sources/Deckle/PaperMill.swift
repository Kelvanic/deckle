import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// A user-created paper: a tiny recipe the procedural engine renders exactly
/// like a built-in preset. Values are clamped on conversion so imported
/// files can't produce anything outside the app's visual range.
struct CustomPaper: Codable, Equatable, Identifiable {
    var id: String = "custom-\(UUID().uuidString.lowercased())"
    var name: String = "My Paper"
    var tintRed: Double = 0.96 {
        didSet { releaseTintDerivedAppearance(from: oldValue, to: tintRed) }
    }
    var tintGreen: Double = 0.94 {
        didSet { releaseTintDerivedAppearance(from: oldValue, to: tintGreen) }
    }
    var tintBlue: Double = 0.90 {
        didSet { releaseTintDerivedAppearance(from: oldValue, to: tintBlue) }
    }
    /// Tint wash opacity at full design strength.
    var wash: Double = 0.38
    /// Woven crosshatch amount; 0 disables the weave.
    var weave: Double = 0 {
        didSet { enableGrainIfEditingTexture(from: oldValue, to: weave) }
    }
    /// Coarse mottling mixed into the grain.
    var blotch: Double = 0 {
        didSet { enableGrainIfEditingTexture(from: oldValue, to: blotch) }
    }
    /// Procedural engine used to render this paper. Freshly created papers
    /// use the current engine; papers saved before this field existed
    /// decode as `.legacy` so they keep rendering with the original
    /// generator, unchanged.
    var engineVersion: TextureEngineVersion = .current
    /// Stable per-paper RNG seed. Generated once when the paper is created
    /// and stored from then on (it round-trips through export/import)
    /// rather than being recomputed on every render.
    var seed: UInt64 = .random(in: .min ... .max)

    // MARK: - v3 (spectral+) parameters

    /// Dominant fiber orientation in radians (0 = horizontal, π/2 = vertical).
    var fiberAngle: Float = 0.3
    /// How strongly oriented fibers modulate the grain field, 0…1.
    var fiberStrength: Float = 0.30 {
        didSet { enableGrainIfEditingTexture(from: oldValue, to: fiberStrength) }
    }
    /// Perlin surface roughness mixed into the field, 0…1.
    var surfaceRoughness: Float = 0.15 {
        didSet { enableGrainIfEditingTexture(from: oldValue, to: surfaceRoughness) }
    }

    /// Optional strengths preserve quiet built-ins when copied into Paper Mill.
    /// Missing values retain the historical custom-paper rendering exactly.
    var darkGrainStrength: Float?
    var lightGrainStrength: Float?

    // MARK: - Duplicated built-in recipe
    //
    // Optional so a copy of a built-in renders like its source, and absent
    // on ordinary custom papers (which derive all of these from the tint).

    /// Speckle colours. Normally derived from the tint.
    var darkColor: PaperRGB?
    var lightColor: PaperRGB?
    /// Grain octaves other than the 16-cell blotch octave `blotch` controls.
    var baseOctaves: [PaperOctave]?
    /// Weave period in grid pixels; 8 when absent.
    var weavePeriod: Int?
    /// Light/dark classification. Normally derived from tint luminance.
    var darkPaper: Bool?

    /// Explicit colours and classification belong to the source tint;
    /// once the tint changes, derive them from the new tint again.
    private mutating func releaseTintDerivedAppearance(from oldValue: Double, to newValue: Double) {
        guard oldValue != newValue else { return }
        darkColor = nil
        lightColor = nil
        darkPaper = nil
    }

    /// Grain-free built-ins carry explicit zero strengths when duplicated so
    /// their initial copy remains uniform. Once a texture-producing control
    /// changes, return to normal custom-paper strengths so the edit is visible.
    private mutating func enableGrainIfEditingTexture<T: Equatable>(from oldValue: T, to newValue: T) {
        guard oldValue != newValue, darkGrainStrength == 0, lightGrainStrength == 0 else { return }
        darkGrainStrength = nil
        lightGrainStrength = nil
    }

    var isDark: Bool {
        if let darkPaper { return darkPaper }
        // Classification must use the same clamped tint as the renderer.
        return 0.299 * min(max(tintRed, 0), 1)
            + 0.587 * min(max(tintGreen, 0), 1)
            + 0.114 * min(max(tintBlue, 0), 1) < 0.5
    }

    init(
        id: String = "custom-\(UUID().uuidString.lowercased())",
        name: String = "My Paper",
        tintRed: Double = 0.96,
        tintGreen: Double = 0.94,
        tintBlue: Double = 0.90,
        wash: Double = 0.38,
        weave: Double = 0,
        blotch: Double = 0,
        engineVersion: TextureEngineVersion = .current,
        seed: UInt64 = .random(in: .min ... .max),
        fiberAngle: Float = 0.3,
        fiberStrength: Float = 0.30,
        surfaceRoughness: Float = 0.15,
        darkGrainStrength: Float? = nil,
        lightGrainStrength: Float? = nil,
        darkColor: PaperRGB? = nil,
        lightColor: PaperRGB? = nil,
        baseOctaves: [PaperOctave]? = nil,
        weavePeriod: Int? = nil,
        darkPaper: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.tintRed = tintRed
        self.tintGreen = tintGreen
        self.tintBlue = tintBlue
        self.wash = wash
        self.weave = weave
        self.blotch = blotch
        self.engineVersion = engineVersion
        self.seed = seed
        self.fiberAngle = fiberAngle
        self.fiberStrength = fiberStrength
        self.surfaceRoughness = surfaceRoughness
        self.darkGrainStrength = darkGrainStrength
        self.lightGrainStrength = lightGrainStrength
        self.darkColor = darkColor
        self.lightColor = lightColor
        self.baseOctaves = baseOctaves
        self.weavePeriod = weavePeriod
        self.darkPaper = darkPaper
    }

    /// A Paper Mill draft that renders like `preset`: same colours, octave
    /// recipe, weave, strengths, engine and fiber settings. `compose(from:)`
    /// still assigns the fresh id and seed.
    init(duplicating preset: TexturePreset) {
        func rgb(_ color: NSColor) -> PaperRGB? {
            color.usingColorSpace(.sRGB).map {
                PaperRGB(red: Double($0.redComponent), green: Double($0.greenComponent), blue: Double($0.blueComponent))
            }
        }
        let tint = rgb(preset.tint) ?? PaperRGB(red: 0.96, green: 0.94, blue: 0.90)
        let blotch = preset.octaves.first { $0.cell == 16 }
        self.init(
            name: "\(preset.name) Copy",
            tintRed: tint.red,
            tintGreen: tint.green,
            tintBlue: tint.blue,
            wash: Double(preset.tintAlpha),
            weave: Double(preset.weave?.amplitude ?? 0),
            blotch: Double(blotch?.weight ?? 0),
            engineVersion: preset.engineVersion,
            seed: preset.seed,
            fiberAngle: preset.v3Config?.fiberAngle ?? 0.3,
            fiberStrength: preset.v3Config?.fiberStrength ?? 0.30,
            surfaceRoughness: preset.v3Config?.surfaceRoughness ?? 0.15,
            darkGrainStrength: preset.darkStrength,
            lightGrainStrength: preset.lightStrength,
            darkColor: rgb(preset.darkColor),
            lightColor: rgb(preset.lightColor),
            baseOctaves: preset.octaves.filter { $0.cell != 16 }.map { PaperOctave(cell: $0.cell, weight: Double($0.weight)) },
            weavePeriod: preset.weave?.period,
            darkPaper: preset.isDark
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, tintRed, tintGreen, tintBlue, wash, weave, blotch, engineVersion, seed
        case fiberAngle, fiberStrength, surfaceRoughness
        case darkGrainStrength, lightGrainStrength
        case darkColor, lightColor, baseOctaves, weavePeriod, darkPaper
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        tintRed = try container.decode(Double.self, forKey: .tintRed)
        tintGreen = try container.decode(Double.self, forKey: .tintGreen)
        tintBlue = try container.decode(Double.self, forKey: .tintBlue)
        wash = try container.decode(Double.self, forKey: .wash)
        weave = try container.decode(Double.self, forKey: .weave)
        blotch = try container.decode(Double.self, forKey: .blotch)
        // Version-less saves predate the v2 engine: keep them on the
        // original generator so previously exported papers render unchanged.
        engineVersion = try container.decodeIfPresent(TextureEngineVersion.self, forKey: .engineVersion) ?? .legacy
        // Seed-less saves predate stored seeds: derive one deterministically
        // from the paper's id so re-imports keep reproducing the same grain.
        seed = try container.decodeIfPresent(UInt64.self, forKey: .seed) ?? CustomPaper.legacySeed(from: id)
        // v3 parameters: default to zero (no fibers, no roughness) for
        // papers that predate v3.
        fiberAngle = try container.decodeIfPresent(Float.self, forKey: .fiberAngle) ?? 0
        fiberStrength = try container.decodeIfPresent(Float.self, forKey: .fiberStrength) ?? 0
        surfaceRoughness = try container.decodeIfPresent(Float.self, forKey: .surfaceRoughness) ?? 0
        darkGrainStrength = try container.decodeIfPresent(Float.self, forKey: .darkGrainStrength)
        lightGrainStrength = try container.decodeIfPresent(Float.self, forKey: .lightGrainStrength)
        darkColor = try container.decodeIfPresent(PaperRGB.self, forKey: .darkColor)
        lightColor = try container.decodeIfPresent(PaperRGB.self, forKey: .lightColor)
        baseOctaves = try container.decodeIfPresent([PaperOctave].self, forKey: .baseOctaves)
        weavePeriod = try container.decodeIfPresent(Int.self, forKey: .weavePeriod)
        darkPaper = try container.decodeIfPresent(Bool.self, forKey: .darkPaper)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(tintRed, forKey: .tintRed)
        try container.encode(tintGreen, forKey: .tintGreen)
        try container.encode(tintBlue, forKey: .tintBlue)
        try container.encode(wash, forKey: .wash)
        try container.encode(weave, forKey: .weave)
        try container.encode(blotch, forKey: .blotch)
        try container.encode(engineVersion, forKey: .engineVersion)
        try container.encode(seed, forKey: .seed)
        try container.encode(fiberAngle, forKey: .fiberAngle)
        try container.encode(fiberStrength, forKey: .fiberStrength)
        try container.encode(surfaceRoughness, forKey: .surfaceRoughness)
        try container.encodeIfPresent(darkGrainStrength, forKey: .darkGrainStrength)
        try container.encodeIfPresent(lightGrainStrength, forKey: .lightGrainStrength)
        try container.encodeIfPresent(darkColor, forKey: .darkColor)
        try container.encodeIfPresent(lightColor, forKey: .lightColor)
        try container.encodeIfPresent(baseOctaves, forKey: .baseOctaves)
        try container.encodeIfPresent(weavePeriod, forKey: .weavePeriod)
        try container.encodeIfPresent(darkPaper, forKey: .darkPaper)
    }

    /// djb2 hash — deterministic across launches, so a legacy paper decoded
    /// without a stored seed always derives the same one from its id.
    private static func legacySeed(from id: String) -> UInt64 {
        var hash: UInt64 = 5381
        for byte in id.utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return hash
    }
}

struct PaperRGB: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double
}

struct PaperOctave: Codable, Equatable {
    var cell: Int
    var weight: Double
}

extension TexturePreset {
    /// Renders a custom paper through the same engine as built-ins: colors
    /// derive from the tint, blotch adds a coarse octave, weave adds the
    /// crosshatch. Every input is clamped — imports are untrusted.
    init(custom paper: CustomPaper) {
        func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double {
            min(max(v, range.lowerBound), range.upperBound)
        }
        let r = clamp(paper.tintRed, 0...1)
        let g = clamp(paper.tintGreen, 0...1)
        let b = clamp(paper.tintBlue, 0...1)
        let wash = clamp(paper.wash, 0.10...0.60)
        let weave = clamp(paper.weave, 0...0.35)
        let blotch = clamp(paper.blotch, 0...0.40)
        let dark = paper.isDark

        func color(_ rgb: PaperRGB) -> NSColor {
            NSColor(srgbRed: clamp(rgb.red, 0...1), green: clamp(rgb.green, 0...1), blue: clamp(rgb.blue, 0...1), alpha: 1)
        }
        // Imported octaves are untrusted: bounded count, power-of-two cells
        // (anything else seams the legacy engine), and positive weights.
        let importedOctaves = (paper.baseOctaves ?? []).prefix(6).compactMap { octave -> (cell: Int, weight: Float)? in
            let weight = clamp(octave.weight, 0...1)
            guard weight > 0 else { return nil }
            let exponent = Int(log2(Double(min(max(octave.cell, 1), 64))).rounded())
            return (1 << exponent, Float(weight))
        }
        var octaves: [(cell: Int, weight: Float)] = importedOctaves.isEmpty
            ? [(1, 0.45), (2, 0.30), (4, 0.25)]
            : importedOctaves
        if blotch > 0.01 {
            let entry = (cell: 16, weight: Float(blotch))
            if let index = octaves.firstIndex(where: { $0.cell > 16 }) {
                octaves.insert(entry, at: index)
            } else {
                octaves.append(entry)
            }
        }

        self.init(
            id: paper.id,
            name: paper.name.isEmpty ? "My Paper" : paper.name,
            subtitle: "Custom paper",
            tint: NSColor(srgbRed: r, green: g, blue: b, alpha: 1),
            tintAlpha: wash,
            // Speckles: darkened tint for shadows, lightened for highlights —
            // keeps custom papers tonally coherent at any hue.
            darkColor: paper.darkColor.map(color)
                ?? NSColor(srgbRed: r * 0.30, green: g * 0.28, blue: b * 0.25, alpha: 1),
            lightColor: paper.lightColor.map(color)
                ?? NSColor(srgbRed: r + (1 - r) * 0.85, green: g + (1 - g) * 0.85, blue: b + (1 - b) * 0.85, alpha: 1),
            darkStrength: paper.darkGrainStrength.map { Float(clamp(Double($0), 0...1)) } ?? (dark ? 0.30 : 0.50),
            lightStrength: paper.lightGrainStrength.map { Float(clamp(Double($0), 0...1)) } ?? (dark ? 0.45 : 0.35),
            octaves: octaves,
            weave: weave > 0.01 ? (period: min(max(paper.weavePeriod ?? 8, 2), 64), amplitude: Float(weave)) : nil,
            isDark: dark,
            engineVersion: paper.engineVersion,
            seed: paper.seed,
            v3Config: paper.engineVersion.usesFiberConfig
                ? TextureEngineConfig(
                    fiberAngle: Float(clamp(Double(paper.fiberAngle), 0...(Double.pi / 2))),
                    fiberStrength: Float(clamp(Double(paper.fiberStrength), 0...1)),
                    surfaceRoughness: Float(clamp(Double(paper.surfaceRoughness), 0...1))
                )
                : nil
        )
    }
}

/// The Paper Mill: standalone editor window for creating and editing
/// custom papers, with live on-screen preview, eye-comfort readouts, and non-overlapping positioning.
@MainActor
final class PaperMill: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = PaperMill()
    @Published private(set) var isOpen: Bool = false
    private var window: NSWindow?

    func toggle(editing paper: CustomPaper? = nil) {
        if isOpen, window != nil {
            close()
        } else {
            open(editing: paper)
        }
    }

    func updateLanguage(isNew: Bool) {
        window?.title = L(isNew ? "New Paper" : "Edit Paper")
    }

    func close() {
        AppState.shared.previewPaper = nil
        window?.close()
        window = nil
        isOpen = false
    }

    func open(editing paper: CustomPaper? = nil) {
        present(
            draft: paper ?? CustomPaper(),
            isNew: paper == nil,
            title: paper == nil ? L("New Paper") : L("Edit Paper")
        )
    }

    /// Opens the editor pre-filled with `paper` as a brand-new unsaved draft:
    /// a fresh id and seed, and nothing written to `customPapers` until the
    /// user hits Create.
    func compose(from paper: CustomPaper) {
        var draft = paper
        draft.id = "custom-\(UUID().uuidString.lowercased())"
        draft.seed = .random(in: .min ... .max)
        present(
            draft: draft,
            isNew: true,
            title: L("New Paper")
        )
    }

    private func present(draft: CustomPaper, isNew: Bool, title: String) {
        window?.close()
        let editor = PaperMillView(
            draft: draft,
            isNew: isNew
        ) { [weak self] in
            self?.close()
        }
        let hosting = NSHostingController(rootView: editor)
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.minSize = NSSize(width: 400, height: 500)
        window.delegate = self

        // Position beside the actual MenuBarExtra content window. Generic
        // panels include the colour picker and the status-item host itself.
        if let menuWindow = NSApp.windows.first(where: {
            String(describing: type(of: $0)).contains("MenuBarExtra")
                && $0.isVisible
                && $0.frame.width > 100
        }) {
            let spacing: CGFloat = 12
            let screen = NSScreen.screens.first { $0.frame.intersects(menuWindow.frame) } ?? NSScreen.main
            let bounds = screen?.visibleFrame ?? menuWindow.frame
            let targetWidth = min(430, bounds.width)
            let targetHeight = min(bounds.height, min(720, max(580, menuWindow.frame.height)))
            let leftX = menuWindow.frame.minX - targetWidth - spacing
            let rightX = menuWindow.frame.maxX + spacing
            let targetX: CGFloat
            if leftX >= bounds.minX {
                targetX = leftX
            } else if rightX + targetWidth <= bounds.maxX {
                targetX = rightX
            } else {
                targetX = min(max(bounds.minX, leftX), bounds.maxX - targetWidth)
                menuWindow.orderOut(nil)
            }
            let targetY = min(
                max(bounds.minY, menuWindow.frame.maxY - targetHeight),
                bounds.maxY - targetHeight
            )
            window.setFrame(
                NSRect(x: targetX, y: targetY, width: targetWidth, height: targetHeight),
                display: true
            )
        } else {
            window.center()
        }

        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
        self.isOpen = true
    }

    /// Closing the editor by any route — Cancel, Save, Delete or the window's
    /// own close button — tears the preview down.
    func windowWillClose(_ notification: Notification) {
        AppState.shared.previewPaper = nil
        window = nil
        isOpen = false
    }
}

private struct PaperMillThumbnail: View, Equatable {
    let preset: TexturePreset
    let isAdjusting: Bool

    static func == (lhs: PaperMillThumbnail, rhs: PaperMillThumbnail) -> Bool {
        lhs.preset == rhs.preset && lhs.isAdjusting == rhs.isAdjusting
    }

    var body: some View {
        Image(nsImage: TextureRenderer.preview(
            for: preset,
            size: CGSize(width: 380, height: 130),
            backingScale: isAdjusting ? 1 : 2,
            cached: false
        ))
        .resizable()
        .aspectRatio(380.0 / 130.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.15)))
    }
}

/// Internal (not private) so StudioRenderTests can render it for the docs.
struct PaperMillView: View {
    @State var draft: CustomPaper
    let isNew: Bool
    let dismiss: () -> Void

    @ObservedObject var state = AppState.shared
    @State private var isPreviewing = false
    /// Set between a control change and the debounce firing. The thumbnail
    /// renders at 1x while it is true so a weave/blotch drag never stalls on a
    /// full 2x spectral synthesis.
    @State private var isAdjusting = false
    @State private var pushTask: Task<Void, Never>?

    private var previewPreset: TexturePreset { TexturePreset(custom: draft) }
    private var comfort: PaperComfort {
        PaperComfort.evaluate(paper: draft, intensity: state.intensity)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StudioBanner(eyebrow: isNew ? L("Paper Mill / New paper") : L("Paper Mill / Edit paper"),
                             title: L("Make it yours."), detail: L("Mix a finish. Try it on your screen. Save when it feels right."),
                             symbol: "scissors", color: StudioStyle.lilac)
                PaperMillThumbnail(preset: previewPreset, isAdjusting: isAdjusting)
                    .equatable()
                    .overlay(alignment: .bottomTrailing) {
                        Text(L("UNSAVED DRAFT")).font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .tracking(1).padding(7).background(.black.opacity(0.72), in: Capsule())
                            .foregroundStyle(.white).padding(10)
                    }

                // 2. On-Screen Live Preview Control Row
                HStack(spacing: 10) {
                    Button(action: togglePreview) {
                        HStack(spacing: 6) {
                            Image(systemName: isPreviewing ? "eye.slash.fill" : "eye.fill")
                            Text(isPreviewing ? L("Stop Preview") : L("Preview on Screen"))
                                .fontWeight(.medium)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isPreviewing ? .green : StudioStyle.rust)
                    .keyboardShortcut("p", modifiers: .command)

                    Text(isPreviewing
                         ? L("Live on screen — this window is under the overlay too.")
                         : L("Renders the draft on every display before you save it."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 3. Name Field
                StudioSectionTitle(number: "01", title: L("Give it a name"))
                TextField(L("Name"), text: $draft.name)
                    .textFieldStyle(.roundedBorder)

                // 4. Comfort Recipes Row
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("START WITH A RECIPE"))
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .tracking(1).foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        ForEach(PaperComfort.recipes) { recipe in
                            Button { recipe.apply(to: &draft) } label: {
                                Text(L(recipe.name)).font(.system(size: 11, weight: .medium))
                                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                                    .background(StudioStyle.lilac.opacity(0.55), in: Capsule())
                            }
                            .buttonStyle(StudioButtonStyle())
                            .controlSize(.small)
                            .help(L(recipe.detail))
                        }
                    }
                }

                // Keep the editor controls on one surface; all bindings remain the draft's.
                VStack(alignment: .leading, spacing: 14) {
                    StudioSectionTitle(number: "02", title: L("Build the texture"))
                    ColorPicker(L("Tint"), selection: tintBinding, supportsOpacity: false)

                    labeledSlider(L("Wash"), value: $draft.wash, range: 0.10...0.60)
                    labeledSlider(L("Weave"), value: $draft.weave, range: 0...0.35)
                    labeledSlider(L("Blotch"), value: $draft.blotch, range: 0...0.40)

                    if draft.engineVersion.usesFiberConfig {
                        labeledSlider(L("Fiber Strength"), value: fiberStrengthBinding, range: 0...1)
                        angleSlider(L("Fiber Angle"), value: fiberAngleBinding)
                        labeledSlider(L("Surface Roughness"), value: surfaceRoughnessBinding, range: 0...1)
                    }

                }
                .padding(14)
                .background(StudioStyle.panel, in: RoundedRectangle(cornerRadius: 16))

                // 6. Eye Comfort Evaluation Card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        StudioSectionTitle(number: "03", title: L("Appearance & contrast"))

                        Spacer()

                        Text(L(comfort.grade.rawValue))
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundStyle(gradeColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(gradeColor.opacity(0.12))
                            .clipShape(Capsule())
                    }

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            comfortMetric(label: L("Luminance"), value: "−\(Int((comfort.dimming * 100).rounded()))%")
                            comfortMetric(label: L("Black/white"), value: String(format: "%.1f:1", comfort.contrastRatio))
                            comfortMetric(label: L("Blue channel"), value: "−\(Int((comfort.blueReduction * 100).rounded()))%")
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 3) {
                            comfortMetric(label: L("Tint Temp"), value: "\(Int(comfort.temperature.rounded())) K (\(temperatureDescription))")
                            comfortMetric(label: L("Pattern Load"), value: "\(Int((comfort.patternLoad * 100).rounded()))%")
                            comfortMetric(label: L("Fiber Load"), value: "\(Int((comfort.fiberLoad * 100).rounded()))%")
                            comfortMetric(label: L("Veil Alpha"), value: "\(Int((comfort.veil * 100).rounded()))%")
                        }
                    }

                    Text(L("Tint-wash estimates only; they exclude Matte finish. Grain and actual app colors change the result. These are not eye-health scores."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if comfort.needsContrastWarning {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                            Text(L("This paper removes over 30% of bare-screen contrast — lower Wash or Intensity for crisper text."))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(14)
                .background(StudioStyle.sage.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // 7. Live Intensity Slider
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(L("Intensity"))
                            .font(.caption)
                        Spacer()
                        Text("\(Int(state.intensity * 100))%")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: $state.intensity,
                        in: 0.05...0.45,
                        onEditingChanged: { isAdjusting = $0 }
                    )
                    .accessibilityLabel(L("Intensity"))
                    .accessibilityValue(LF("%@ percent", String(Int(state.intensity * 100))))
                    Text(L("Shared with the menu — the level this paper will actually be seen at."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(18)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            editorActions
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(Color(nsColor: .windowBackgroundColor))
                .overlay(alignment: .top) { Divider() }
        }
        .tint(StudioStyle.rust)
        .frame(minWidth: 400, maxWidth: 600, minHeight: 500, maxHeight: 800)
        .onChange(of: state.language) { _ in
            PaperMill.shared.updateLanguage(isNew: isNew)
        }
        .onChange(of: previewPreset) { _ in
            schedulePreviewPush()
        }
        .onDisappear {
            pushTask?.cancel()
        }
    }

    private var editorActions: some View {
        HStack {
            if !isNew {
                Button(L("Delete"), role: .destructive) {
                    stopPreview()
                    AppState.shared.customPapers.removeAll { $0.id == draft.id }
                    dismiss()
                }
            }
            Spacer()
            Button(L("Cancel")) {
                stopPreview()
                dismiss()
            }
            Button(isNew ? L("Create") : L("Save")) {
                stopPreview()
                var papers = AppState.shared.customPapers
                if let index = papers.firstIndex(where: { $0.id == draft.id }) {
                    papers[index] = draft
                } else {
                    papers.append(draft)
                }
                AppState.shared.customPapers = papers
                AppState.shared.textureID = draft.id
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var gradeColor: Color {
        switch comfort.grade {
        case .excellent, .good: return .green
        case .reduced: return .orange
        case .poor: return .red
        }
    }

    private var temperatureDescription: String {
        if comfort.temperature < 3500 {
            return L("Warm")
        } else if comfort.temperature <= 5000 {
            return L("Neutral")
        } else {
            return L("Cool")
        }
    }

    private func comfortMetric(label: String, value: String) -> some View {
        HStack {
            Text(label + ":")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2)
                .fontWeight(.medium)
                .monospacedDigit()
        }
    }

    private func togglePreview() {
        isPreviewing.toggle()
        state.previewPaper = isPreviewing ? draft : nil
    }

    private func stopPreview() {
        pushTask?.cancel()
        isPreviewing = false
        state.previewPaper = nil
    }

    private func schedulePreviewPush() {
        isAdjusting = true
        pushTask?.cancel()
        pushTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            isAdjusting = false
            if isPreviewing {
                state.previewPaper = draft
            }
        }
    }

    private var tintBinding: Binding<Color> {
        Binding(
            get: {
                Color(.sRGB, red: draft.tintRed, green: draft.tintGreen, blue: draft.tintBlue)
            },
            set: { color in
                let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
                draft.tintRed = ns.redComponent
                draft.tintGreen = ns.greenComponent
                draft.tintBlue = ns.blueComponent
            }
        )
    }

    private var fiberStrengthBinding: Binding<Double> {
        Binding(
            get: { Double(draft.fiberStrength) },
            set: { draft.fiberStrength = Float($0) }
        )
    }

    private var fiberAngleBinding: Binding<Double> {
        Binding(
            get: { Double(draft.fiberAngle) },
            set: { draft.fiberAngle = Float($0) }
        )
    }

    private var surfaceRoughnessBinding: Binding<Double> {
        Binding(
            get: { Double(draft.surfaceRoughness) },
            set: { draft.surfaceRoughness = Float($0) }
        )
    }

    private func labeledSlider(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(.system(size: 11, weight: .medium))
                Spacer()
                Text("\(Int(value.wrappedValue * 100))%")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .accessibilityLabel(label)
                .accessibilityValue(LF("%@ percent", String(Int(value.wrappedValue * 100))))
        }
    }

    /// Fiber angle slider showing degrees (0…90°) instead of percent.
    private func angleSlider(_ label: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(.system(size: 11, weight: .medium))
                Spacer()
                Text("\(Int((value.wrappedValue * 180 / .pi).rounded()))°")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...(Double.pi / 2))
                .accessibilityLabel(label)
                .accessibilityValue(LF("%@ degrees", String(Int((value.wrappedValue * 180 / .pi).rounded()))))
        }
    }
}

// MARK: - Export / import

@MainActor
enum PaperFiles {
    static func export(_ paper: CustomPaper) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(paper.name).decklepaper.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(paper).write(to: url, options: .atomic)
        } catch {
            showError(LF("Couldn't export “%@”", paper.name), detail: error.localizedDescription)
        }
    }

    static func importPapers() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        panel.message = L("Choose .decklepaper.json files")
        guard panel.runModal() == .OK else { return }
        var rejected: [String] = []
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url),
                  var paper = try? JSONDecoder().decode(CustomPaper.self, from: data) else {
                rejected.append(url.lastPathComponent)
                continue
            }
            // Fresh id so an import can never silently overwrite a local paper.
            paper.id = "custom-\(UUID().uuidString.lowercased())"
            AppState.shared.customPapers.append(paper)
        }
        if !rejected.isEmpty {
            showError(
                rejected.count == 1 ? L("1 file wasn't a Deckle paper") : LF("%@ files weren't Deckle papers", String(rejected.count)),
                detail: rejected.joined(separator: "\n")
            )
        }
    }

    private static func showError(_ message: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.runModal()
    }
}
