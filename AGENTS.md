# AGENTS.md

Deckle is a focused macOS menu-bar app that overlays deterministic paper texture on every display. Keep it small, native, energy-efficient, and compatible with macOS 13. A Windows preview of the core lives in `windows/`; see [Windows port](#windows-port).

## Project facts

- Language: Swift 5.9 package
- UI: SwiftUI plus AppKit where window behavior matters
- Minimum platform: macOS 13
- Dependencies: none outside Apple frameworks
- Product shape: menu-bar accessory app; no Dock or app-switcher entry
- Build system: Swift Package Manager plus the root `Makefile`

Run commands from this repository root. Do not assume tools or dependencies from sibling projects in the parent workspace.

## Commands

```sh
swift build                         # Debug compile
swift test                          # Full test suite
swift test --filter PaperComfortTests
swift run                           # Unbundled development run
make app                            # Release build + ad-hoc signed dist/Deckle.app
make build UNIVERSAL=1              # arm64 + x86_64 release compile
make dmg                            # Local DMG
```

Before shipping a code change, run `swift test`. For release-sensitive changes, also run `make build UNIVERSAL=1`: a universal release build can expose actor-isolation errors that a local single-architecture build misses.

CI and releases use `macos-15` with Xcode 16.4. `.github/workflows/ci.yml` runs on every PR and push to `main`; its `changes` job skips the macOS job for changes confined to docs, Markdown, or `windows/`, and the Windows job unless `windows/` changed. Any workflow change runs both. `retry-unstarted.yml` re-runs jobs that GitHub cancelled because no hosted runner picked them up; it acts only once the file is on the default branch. Keep source compatible with Swift 5.9: inside a `[weak self]` callback, give the hop its own capture — `Task { @MainActor [weak self] in self?.work() }` — because Xcode 15 rejects `self?` from the outer closure as a captured `var`.

## Source map

| Area | Files | Responsibility |
|---|---|---|
| App entry and state | `DeckleApp.swift`, `AppState.swift`, `DeskSetup.swift` | MenuBarExtra, application lifecycle, persisted settings and desk setups, tolerant loading, transient preview state |
| Overlay | `OverlayController.swift`, `OverlayWindow.swift`, `OverlaySpace.swift` | One click-through retained-mode window per display, kept in a separate compositor space |
| Rendering | `TexturePreset.swift`, `TextureRenderer.swift` | Versioned texture recipes, legacy/spectral/fiber engines, bounded caches |
| Main menu | `MenuView.swift`, `HeroCardView.swift`, `PaperBallView.swift`, `DeskSetupsView.swift`, `PresetCardView.swift`, `PaperSearch.swift`, `QuickControlsView.swift`, `MenuPopover.swift`, `MenuDismiss.swift`, `StudioStyle.swift`, `PetsView.swift` | Status, desk setups, search, paper library, pets panel, controls, popover sizing and dismissal, Echo companion animation, shared palette, paper samples, and studio controls |
| Pets | `Pet.swift`, `PetArtwork.swift`, `PetController.swift` | Pet kind/mood/size/display state, deterministic motion cycles, layered paper-cut artwork, and the single small click-through pet window |
| Paper creation | `PaperMill.swift`, `PaperComfort.swift` | Custom paper editing, live preview, comfort estimates, import/export |
| Updates | `UpdateManager.swift` | GitHub release updates |
| Automation | `HotKey.swift`, `URLCommands.swift` | Global shortcut and `deckle://` commands |
| Assets and packaging | `Icons.swift`, `Support/Info.plist`, `scripts/GenerateIcon.swift`, `Makefile` | Menu glyph, app metadata, app bundle, DMG |

## Architectural invariants

### State and persistence

- `AppState.shared` is the single source of truth for user-facing settings.
- Persistent properties write through to `UserDefaults` in `didSet`; keep keys stable unless a migration is implemented.
- Transient state must not be persisted. `previewPaper` exists only while Paper Mill previews an unsaved draft.
- `texture` means the saved selection. `effectiveTexture` may temporarily resolve to the Paper Mill preview. Do not conflate them in menu chrome or automation.
- Keep `shouldShowOverlay` tied to enabled/snoozed state. Preview visibility is handled separately by `OverlayController`.

### Overlay windows

- Maintain one `OverlayWindow` per connected display.
- Overlay windows must remain borderless, transparent, click-through, retained-mode, and at `.screenSaver` level.
- Preserve `canJoinAllSpaces`, `.stationary`, `.fullScreenAuxiliary`, and `.ignoresCycle` behavior.
- The paper must be a layer in an AppKit panel. Never create its window directly through SkyLight: that made WindowServer's GPU work several times higher. Private entry points belong only in `OverlaySpace.swift`, and the panel must still show when they are missing.
- Per-display exclusions always win, including during Paper Mill preview.
- A Paper Mill preview may override enabled, snoozed, and app-rule visibility so an unsaved paper can be judged on screen.
- Do not allocate display-sized texture bitmaps. `TextureView` must continue using a small tiled layer pattern.
- Pets live in one small `PetWindow`, not the overlay. They share the same click-through/Spaces/level contract, honor `excludedDisplays`, `appRuleAllows`, and `hideFromCapture`, are opt-in (default off), and never appear because a paper or preview is showing.
- `PetMotion` is a pure deterministic function of kind, mood, time, bounds, and cursor. Behavior looks random but comes from seeded plans (`PetDice`, splitmix64), indexed directly by time:
  - Each fixed-length cat plan starts where the previous one ended, sitting.
  - Fish tricks bend path time with warps that integrate to zero.
  - Postures, facing, and position join continuously.
  - Do not add wall-clock reads, system randomness, or `hashValue`.
- Pet animation is one ~30 Hz timer updating retained layer transforms and a small window frame. Stop it when pets are off/hidden, the display sleeps, or the session is inactive; under Reduce Motion or Low Power Mode the pet stays visible but settles into a grounded still pose. Do not render textures or rebuild artwork per frame.
- Every pet layer is canvas-sized with an explicit pivot, so all paths share one canvas space and anchor rotations work.
- Pet volume comes from `PetArtwork.piece`/`fanPiece`: a soft `shadowPath` cast shadow plus `volume(_:)` form shading — translucent bands built at build time by subtracting the path from copies slid along `PetArtwork.light`. No masks, filters, or gradients. The shading layer has `zPosition` 1 so details added later sit under it; anything that must draw above a piece's shading inside the same group (a nested piece like the tail tip, eye glints, a pupil) needs `zPosition` 2.
- `PetRig` never writes the host-owned `root` transform; hosts size it with `place(in:)`. Overlays (sleep z's, bubbles) live unflipped in root space.
- No pose may draw outside the 160 × 120 canvas; `PetArtworkTests` sweeps every mood to enforce it.
- Keep posture arithmetic in short typed terms (`weigh`). Xcode 15 can time out on long literal `CGFloat` expressions.

### Renderer compatibility and performance

- Renderer versions are a compatibility boundary:
  - `.legacy` must remain byte-compatible for version-less historical custom papers. It seeds from the stored `seed` (which equals djb2 of the original id), never from the current id.
  - `.spectral` remains available for v2 custom papers and compatibility fixtures.
  - `.spectralPlus` (v3) must remain byte-compatible for saved v3 papers (pinned hash). Its fiber bundles are known to render as clipped patches striped across the fiber; do not fix them in place.
  - `.spectralFiber` (v4, `TextureEngineVersion.current`) is used by the original 26 built-in presets and newly created papers; it keeps the v3 recipe but draws tapered strands whose fibrils run along `fiberAngle`.
  - `.etched` (v5) is used by the 10 etched built-in presets and custom papers duplicated from them; it replaces the spectral base with periodic gradient noise and shares the v4 fiber-strand and surface-roughness postprocess.
- Stable seeds must round-trip through JSON. Never use Swift `hashValue` for deterministic output.
- Preserve Hermitian symmetry, inverse-FFT normalization, seamless wrapping, and backing-scale behavior in the spectral engine. The v3 and v4 fiber passes build on `spectralField` unchanged and only darken the resulting field, so they inherit these invariants.
- Renderer caches are bounded LRUs and intentionally main-thread-only. Do not call them concurrently without redesigning synchronization.
- Cache keys must include every render-relevant input and exclude irrelevant metadata such as a paper name.
- Avoid uncached 2x spectral rendering directly in a parent SwiftUI body that observes unrelated state. Isolate expensive thumbnails in equatable child views, use 1x while dragging, and debounce full overlay pushes.
- Any renderer change needs deterministic tests. The pinned byte hashes for legacy and v3 output must remain unchanged unless compatibility is intentionally broken.

### Paper Mill

- A draft is not saved until Create or Save is pressed.
- `compose(from:)` must create a fresh ID and seed; cancelling a duplicated built-in must leave `customPapers` unchanged.
- `CustomPaper(duplicating:)` must render pixel-identically to its built-in source until edited. Changing the tint releases the copied speckle colours and light/dark classification.
- Live preview must render through the production overlay pipeline, not a separate approximation.
- Clear `AppState.previewPaper` on every exit path: Stop Preview, Cancel, Save, Delete, programmatic close, and `windowWillClose`.
- Paper Mill window state and the menu's Paper Mill/Close Mill label must agree even when the window is miniaturized.
- Position the editor against the actual MenuBarExtra content window only. Never identify it using generic `Panel` or `StatusBar` class-name matches.
- Clamp window placement to the owning screen's `visibleFrame`; display coordinates may be negative.
- `PaperComfort` is design guidance, not a medical claim. Keep labels precise: contrast retention, luminance change, black/white contrast, blue-channel reduction, tint temperature, pattern load, fiber load, and veil alpha. Estimates model the tint wash only and exclude grain and Matte finish.

### Menu and secondary windows

- Keep the popover compact and usable at 370 points wide.
- The menu shows one mode at a time: Your desk, Paper library, or Controls and settings. Never stack them.
- Search operates across built-in and custom papers. Normalize case, accents, and whitespace, and search render-independent metadata only; searching must never render textures.
- Category filters must include matching custom papers and reset to All when the library is left.
- A horizontally scrolling row needs an explicit overflow affordance, and every item in it must be reachable by clicking. The five control tabs fit at 370 points without scrolling; do not add a fade or paging arrow unless they overflow.
- Preserve stable entry points for New and Import. A dismissible promo card is not sufficient navigation.
- `MenuDismiss` may dismiss MenuBarExtra/popover content only. It must not order out `NSColorPanel`, `NSStatusBarWindow`, or arbitrary nonactivating panels, and it must never send a generic `performClose:` down the responder chain.
- AppKit and observable UI singletons are `@MainActor`. Stored callback closures are not automatically actor-isolated; hop explicitly with `Task { @MainActor in ... }` before calling them.

## Windows port

`windows/` is a self-contained Rust crate (`deckle-windows`). It is a port of the macOS core, not a shared codebase: the Swift app stays the reference.

- Dependencies: `windows-sys` only, and only on Windows. Do not add crates for behavior the standard library or Win32 provides.
- Everything outside `src/win/` is platform-independent and must keep building and testing on macOS and Linux. Keep Win32 calls inside `src/win/`.
- `src/papers.rs` mirrors the built-ins in `TexturePreset.swift`. When a built-in's id, seed, or recipe changes, change both.
- `src/renderer.rs` ports the v4 spectral fiber engine. Keep its constants and the order of every random draw identical to `TextureRenderer.swift`; output need not be byte-identical across platforms.
- Overlays follow the macOS contract: one click-through, never-activating, topmost window per monitor; render only when visible; keep only the small tile in process memory.
- Win32 can re-enter the window procedure (the tray menu runs a modal loop). Borrow the app state briefly and never across `TrackPopupMenuEx`.
- Commands, from `windows/`: `cargo test`, `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and on non-Windows hosts `cargo clippy --all-targets --target x86_64-pc-windows-msvc -- -D warnings` to type-check `src/win/`. CI runs the first three on `windows-latest`, uploads `deckle.exe`, then runs `scripts/smoke.ps1`. That script launches the app over Notepad, fails unless the overlay and tray windows appear and change the screen, and uploads screenshots. Refresh `docs/windows-*.png` from those screenshots when the Windows UI changes.

## Testing expectations

Tests live in `Tests/DeckleTests` and use XCTest with `@testable import Deckle`.

Add or update tests when changing:

- renderer determinism, resolution, normalization, caches, or legacy fidelity
- custom paper coding, engine versions, or seed behavior
- comfort calculations, clamping, grade thresholds, or recipe identity preservation
- any pure state transition that has a deterministic test seam

Prefer observable contract tests over source-shape tests. Use tolerances for floating-point values and fixed seeds for renderer output.

UI and AppKit window behavior often lack a useful unit-test seam. For those changes:

1. Build `dist/Deckle.app` with `make app`.
2. Launch the bundled app, not only `swift run`.
3. Exercise the changed path through the real menu-bar UI.
4. Verify the resulting accessibility state and visible window geometry.
5. Capture updated screenshots for meaningful UI changes.

## Code style

- Match the surrounding Swift style: four-space indentation, explicit names, small focused helpers.
- Prefer boring code and existing patterns over new abstractions.
- Comments explain constraints, compatibility, or non-obvious lifecycle behavior—not the next statement.
- Keep AppKit operations on the main actor.
- Avoid force unwraps for external data and window discovery.
- Imported paper JSON and release metadata are untrusted. Keep numeric clamping and fixed-host HTTPS restrictions intact.
- Do not suppress errors or warnings to hide a root cause.
- Do not add dependencies for behavior available in Foundation, AppKit, SwiftUI, CoreGraphics, Combine, ServiceManagement, Accelerate, or Carbon.

## Documentation

- Update `README.md` when visible behavior, installation, automation, or architecture changes.
- UI screenshots live under `docs/`; use descriptive alt text and avoid user-specific or private content.
- Keep `CONTRIBUTING.md` concise and consistent with this guide.

## Pull requests

- `main` is protected: use a focused branch and PR for normal changes.
- Keep one coherent feature or fix per PR.
- Include the exact verification commands and results.
- Include screenshots for UI work.
- Do not commit `.build/`, `build/`, `dist/`, `windows/target/`, local preferences, exported private papers, or signing credentials.

## Releases

Releases are tag-driven through `.github/workflows/release.yml`.

1. Update both `CFBundleShortVersionString` and monotonically increasing `CFBundleVersion` in `Support/Info.plist`.
2. Run `plutil -lint Support/Info.plist`, `swift test`, and `make build UNIVERSAL=1`.
3. Commit the version bump.
4. Create an annotated `vX.Y.Z` tag with message `Deckle X.Y.Z`.
5. Push the commit and tag.
6. Verify the workflow builds the universal DMG, signs, notarizes, staples, generates the checksum, and publishes both assets. Signing and notarization run only when the Developer ID secrets are configured; without them the workflow publishes an ad-hoc build, which the in-app updater refuses to install. A second job then builds the unsigned Windows preview and uploads `Deckle-X.Y.Z-windows-x64.exe` with its checksum to the same release.

Never move an already published release tag. If a tag-triggered workflow fails before publishing assets, choose explicitly between correcting the unpublished tag and issuing a new patch version.
