import AppKit

/// One click-through paper panel per display. `OverlaySpace` keeps it in place
/// through Space swipes and native full-screen zooms; without those private
/// entry points it is still an ordinary cross-Space panel.
///
/// The paper must stay an AppKit layer. The ways we tried of creating the
/// window directly through SkyLight and showing the paper in it, drawn or bound
/// to a layer, all made WindowServer do several times more GPU work for every
/// small change anywhere on screen.
final class OverlayWindow: NSPanel {
    private let textureView = TextureView()
    let renderScale: CGFloat
    private var fadeTimer: Timer?
    /// Where the running fade is heading. Refreshes arrive many times a
    /// second while a slider drags; repeating a fade toward the same target
    /// must not restart its clock, or a fade-out never completes.
    private var fadeTarget: CGFloat?

    init(screen: NSScreen) {
        renderScale = screen.backingScaleFactor
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        // Hiding the app must not hide the paper. A panel in OverlaySpace
        // stayed on screen either way on macOS 27.3; without that space the
        // default hides it.
        canHide = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        level = .screenSaver
        // Join every app's Stage Manager set as well as every Space. The
        // nonactivating panel stays independent of the app being switched.
        // Keep it stationary during Mission Control and out of Cmd-`.
        collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .stationary,
            .fullScreenAuxiliary,
            .ignoresCycle,
        ]
        contentView = textureView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setIntensity(_ value: CGFloat) {
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeTarget = nil
        alphaValue = value
    }

    /// The timer exists only for a fade; nothing runs while the paper is still.
    func fade(to target: CGFloat, duration: TimeInterval = 0.4, completion: (() -> Void)? = nil) {
        if fadeTimer != nil, fadeTarget == target { return }
        fadeTimer?.invalidate()
        fadeTarget = target
        let initial = alphaValue
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let progress = min(1, (ProcessInfo.processInfo.systemUptime - started) / duration)
                let eased = progress * progress * (3 - 2 * progress)
                self.alphaValue = initial + (target - initial) * eased
                if progress == 1 {
                    timer.invalidate()
                    self.fadeTimer = nil
                    self.fadeTarget = nil
                    completion?()
                }
            }
        }
        fadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        OverlaySpace.shared?.attach(self)
    }

    override func close() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeTarget = nil
        super.close()
    }

    func apply(texture: TexturePreset, adjustments: TextureRenderer.GrainAdjustments) {
        textureView.apply(texture: texture, adjustments: adjustments)
    }
}

/// Shows the texture as a CALayer pattern background.
/// A drawn view forces AppKit to allocate window-sized backing stores
/// (~30 MB per buffer on a Retina display); a pattern background color is
/// tiled by the CoreAnimation render server from a single logical tile
/// (256×256 points, rendered at the view's backing scale), so the overlay
/// costs kilobytes of process memory regardless of screen size.
final class TextureView: NSView {
    private var texture: TexturePreset?
    private var adjustments: TextureRenderer.GrainAdjustments = .none
    private var backingScale: CGFloat = 2

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(texture: TexturePreset, adjustments: TextureRenderer.GrainAdjustments) {
        let scale = window?.backingScaleFactor ?? backingScale
        guard texture != self.texture || adjustments != self.adjustments || scale != backingScale else {
            return
        }
        self.texture = texture
        self.adjustments = adjustments
        self.backingScale = scale
        render()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? backingScale
        guard scale != backingScale else { return }
        backingScale = scale
        render()
    }

    private func render() {
        guard let texture else { return }
        let tile = TextureRenderer.compositeTile(
            for: texture, adjustments: adjustments, backingScale: backingScale)
        layer?.backgroundColor = NSColor(patternImage: tile).cgColor
    }
}
