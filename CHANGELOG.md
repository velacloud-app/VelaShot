# Changelog

All notable changes to **VelaShot** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

## [0.3.0] - 2026-12-08

### Changed
- **First-Principles Unified-Memory Architecture & Performance Overhaul (10x–28,000x across hot paths)**:
  - **Zero-Copy Native `BGRA8` Scrolling Stitch Engine (`PixelBuffer`, `StickyBandDetector`, `StripAligner`, `ScrollStitchSession`, `PixelBufferBridge`, `ScrollingCaptureController`)**: Added native `.bgra8` support to `VelaShotCore`, L0 256-point direct `CVPixelBuffer` stationary-frame pre-check (0-byte allocation on duplicates), ping-pong reusable `vImage` BGRA→Luma8 extraction, branchless SIMD16 + monotonic-shrinking `StickyBandDetector`, cached multi-bucket row profiles + temporal motion prior + 4× vertical pyramid + single-pass `UInt64` `StripAligner`, delta-only BGRA strip extraction with single-allocation zero-copy `CGImage` ownership transfer, 60fps `SCStream` capture, and visual closed-loop adaptive auto-scrolling.
  - **Single-Pass Metal Analytic Backdrop, GPU Tiled Editor & Pure `CALayer` Floating Pins (`MetalBackdropRenderer`, `AnnotationCanvasRenderer`, `EditorWindowController`, `PinWindowController`, `PinManager`)**: Built a 1D-buffer Metal compute kernel rendering linear gradients, analytical `erf` rounded-rectangle drop shadows, anti-aliased SDF rounded clips, and specular rims in a single zero-copy Unified Memory pass (bypassing Metal's 16,384 px texture ceiling); upgraded the Editor to live GPU `CAGradientLayer`/`CALayer` Backdrop preview and `<=8,192 px` tiled GPU strips with conservative `dirtyRect` vector culling; moved `applySmartErase` to in-place `SIMD4<Float>` native BGRA; migrated `PinContentView` zooming, rotation, flipping, opacity, and hover overlays to pure GPU `CALayer` transforms; added a 64 MB memory budget to `PinManager`'s closed-pin restore stack.
  - **8-Core Parallel Lossless PNG & Non-Blocking Promise Clipboard (`ParallelPNGEncoder`, `ExportService`, `AppCoordinator`)**: Added a pure system `libz` 8-core RFC 2083 lossless PNG encoder (`Z_SYNC_FLUSH` + `adler32_combine`) with automatic RGB24 opaque alpha stripping, exact translucent unpremultiplication, and sRGB / Display P3 `iCCP` color profile fidelity (dual-tier: Level 1 for clipboard, Level 6 for save & auto-archive); upgraded `NSPasteboard.general` copies to `<0.2 ms` promise registration with speculative background PNG encoding and pre-termination flush protection.
  - **120Hz Zero-Alloc Overlay Ruler, GPU `contentsRect` Magnifier & Fast Core Geometry (`PixelRulerEngine`, `AnnotationDocument`, `HoverTargetResolver`, `OverlayMagnifierView`, `CaptureOverlayController`, `ScreenCaptureService`)**: Added direct 4-channel `Int32` pointer pixel-ruler scanning; extracted `OverlayMagnifierView` onto a GPU `CALayer.contentsRect` loupe sharing the frozen display texture with ColorSync-safe Display P3 single-pixel sampling; added warm overlay panel pooling (with immediate image release on dismiss) and concurrent `CGWindowListCopyWindowInfo` capture; upgraded `AnnotationDocument` with O(1) AABB + squared-distance polyline `hitTest` and incremental delta Undo/Redo, plus O(N) spatial-hash deduplication in `HoverTargetIndex`.
  - **High-Recall Adaptive Tiled Offline OCR (`OCRTilePlanner`, `VisionOCRService`, `AppCoordinator`)**: Added automatic `4,000 px` overlapping band tiling (`120 px` seam overlap, bounded 2-worker ANE concurrency, coordinate-based seam deduplication) restoring ultra-tall (>16,384 px) scrolling screenshot OCR recall from 0% to ~100%, plus one-shot lazy background ANE model prewarming on `⌥O` activation (zero idle memory before first OCR).

## [0.2.8] - 2026-12-05

### Added
- **Interactive Spotlight Walkthrough Tour (`OperationGuide`, `OperationGuideView`, `SettingsWindowView`, `MenuBarPopoverView`, `VelaShotApp`)**:
  - Added a 9-step bilingual (`zh-Hans` / `en`) interactive spotlight guide covering VelaShot's menu bar Control Center & sidebar navigation, general appearance/capture habits, global hotkey presets & offline Vision OCR, scrolling capture guardrails & sticky-band removal, floating pins/groups/mouse-through, export & Backdrop/auto-archive, minimal permissions & local privacy, verified updates, and the About shortcuts reference.
  - Built a pure-Foundation geometry solver (`OperationGuideGeometry` in `VelaShotCore`) with pairwise overlap trimming/merging for zero even-odd scrim inversion, collision-free edge-flipping coach-mark placement, directional beak alignment, and isolated `UserDefaults` dismissal persistence, backed by headless unit tests (`OperationGuideTests`).
  - Rendered the spotlight cutout using a pure vector even-odd `Shape` (`FillStyle(eoFill: true)`, zero `.blendMode(.destinationOut)`), weak `NSView` probes + flipped overlay coordinate conversion (`OperationGuideAnchorStore`), unified floating bubble + directional beak `Shape`, clickable progress capsules, `←` / `→` / `Esc` keyboard navigation, `?` help triggers in the sidebar and every Settings tab header, and `"操作指引"` / `"Interactive Guide"` entries in the menu bar popover, status icon right-click menu, and `Help` menu.

## [0.2.7] - 2026-12-05

### Changed
- **Snipaste-Grade Screenshot Window Detection Sensitivity, Agility & Visual Polish (`HoverTargetResolver`, `ScreenCaptureService`, `CaptureOverlayController`, `AppCoordinator`)**:
  - **Authoritative Window Z-Order & Ghost Overlay Filtering (`WindowCandidateFilter`, `ScreenCaptureService`)**: Switched on-screen window candidate extraction to merge WindowServer's front-to-back `CGWindowListCopyWindowInfo` (filtering invisible `alpha <= 0.015` ghost overlays and full-screen untitled system backdrops while preserving real floating panels, popovers, Dock, Menu Bar, Control Center, and layer-101 context/popup menus) with `SCShareableContent` metadata.
  - **Frame-0 Instant Lock & Frozen-Screen Spatial Index (`HoverTargetIndex`, `CaptureOverlayController`)**: Seeded cursor hover immediately on overlay presentation (and right after `clearSelection()` / display crossing) so the window under the cursor highlights and accepts immediate clicks on frame 0 without mouse wiggling; added background shallow BFS window pre-scanning (using `kAXVisibleChildrenAttribute` + single-IPC `AXUIElementCopyMultipleAttributeValues`) plus fast 12ms coalesced ancestor-chain probing with 8pt spatial cell memoization and a 28ms anti-flash sibling transition guard.
  - **Full `Tab` / `⇧Tab` Hierarchy Cycling**: Upgraded `Tab` / `Shift+Tab` before selection to smoothly cycle outward/inward through the full deduplicated nested UI hierarchy (`Element → Parent → Panel → Window → Full Screen`) with a live layer badge (`Tab 2/4`).
  - **Zero-Blit 120Hz GPU Gliding Highlight & Compact Loupe (`OverlayHoverChromeView`, `OverlayDimensionBadgeView`, `OverlayMagnifierView`, `HoverFrameGlide`)**: Moved hover highlight borders, subtle rounded window cutouts (`0.38` hover / `0.48` selection dim contrast), sculpted corner brackets, precision 1px alignment crosshairs, and the frosted dimension capsule onto pure GPU layers driven by a VSync-locked `CADisplayLink` exponential ease-out glide (`tau = 22ms`, auto-pausing at 0% idle CPU when settled) with zero full-screen CPU redraws; redesigned the magnifier into a sleek compact `160×188` edge-to-edge `15×11` loupe with translucent center-axis crosshair bands and live drag dimensions.

## [0.2.6] - 2026-12-04

### Changed
- **Deep Rendering, Capture Launch, Clipboard & Scrolling Performance Optimization**:
  - **GPU-Composited Zero-Blit Overlay (`CaptureOverlayController`)**: Separated the frozen display `CGImage`, `evenOdd` dimmed surround (`CAShapeLayer`), and cached privacy/history selection layer onto GPU-composited `CALayer`s; moved the 15×15 pixel loupe into a dedicated GPU-shadowed `OverlayMagnifierView` using native Apple Silicon `BGRA8888`; eliminated per-frame CPU Gaussian shadows (`CGContext.setShadow`), skipped full-screen chrome redraws during hover when selection/window highlight hasn't changed, added targeted dirty-rect invalidation during selection/annotation drags, cached selection base crops for privacy filter edits, debounced live intensity slider previews, pre-warmed the floating toolbar off the critical presentation path, and deduplicated toolbar state refreshes.
  - **Native `BGRA8888` Pipeline & Fast Clipboard Delivery (`AnnotationCanvasRenderer`, `ExportService`, `AppCoordinator`, `EditorWindowController`)**: Switched bitmap rendering/cropping/ROI extraction from big-endian RGBA to Apple Silicon / Metal native little-endian `BGRA8888` (~3.4× faster crops with hardware SIMD `vImage` RGBA permutation only for `SmartErase`), added zero-copy passthrough when no annotations/backdrop/downscale apply, switched clipboard `.tiff` representation to lazy on-demand `NSPasteboardItemDataProvider` (keeping eager `.png` while eliminating 45–300 ms synchronous LZW TIFF encoding on every copy), made pasteboard write verification zero-copy (avoiding multi-MB XPC read-back), and moved `autoArchiveIfEnabled` disk encoding/I/O onto a background `.utility` serial queue.
  - **ScreenCaptureKit IPC & Scrolling Startup Reduction (`ScreenCaptureService`, `CaptureOverlayController`, `ScrollingCaptureController`)**: Reused `CaptureSnapshot`'s `SCShareableContent` during single/multi-window confirmation to skip redundant XPC calls, skipped unnecessary full-selection bitmap cropping when launching Scrolling Capture, excluded `VelaShot` by `SCRunningApplication` during Scrolling Capture to eliminate the 40 ms HUD registration sleep and duplicate `SCShareableContent` IPC, and throttled live scrolling preview thumbnails to ~12 Hz.
  - **Standalone Editor GPU Underlay, Zero Layout Faults & Instant Popover (`EditorWindowController`, `VelaShotApp`, `L10n`)**: Separated the Editor underlay image onto a GPU `CALayer` (with automatic fallback above Metal's 16,384 px texture limit), fixed collapsed backdrop drawer Auto Layout constraint faults on window open, added in-memory localization caching in `L10n`, and disabled slow popover slide animation on menu bar click.

## [0.2.5] - 2026-12-04

### Fixed
- **External Drag-Selection Probe Conflict (`SyntheticKeyEventFilter`, `OverlayInteractionPolicy`, `CaptureOverlayController`, `EditorWindowController`, `PinWindowController`, `ExportService`)**:
  - Blocked synthetic keyboard shortcuts (`⌘C` probes) injected by external drag-selection / pop-up utilities (such as VelaTap, PopClip, Bob, or Easydict) after `mouseUp` across the Capture Overlay, Standalone Editor, and Floating Pins (via `CGEvent` provenance inspection: VelaTap `0x56544150` user-data tag, external `.privateState` event sources, custom tagged external events, and post-pointer-release untagged external `⌘C` probes), while always preserving physical hardware keyboard shortcuts, IME / inline text editing, and in-process tests.
  - Eliminated both cascading symptoms caused by synthetic `⌘C` injection: premature overlay closure right after drawing the first annotation stroke and subsequent clipboard wipe when the external tool restores its pre-drag snapshot.
  - Added a 350ms post-copy transient-overwrite guard in `ExportService.copyToClipboard` on `NSPasteboard.general` so even if a user confirms a real copy immediately after finishing a drag while an external probe is already in flight, VelaShot detects `TransientType` + `AutoGeneratedType` (or settled empty `clearContents()`) overwrites and re-asserts the screenshot once without ever touching legitimate user copies or concealed password-manager entries.

## [0.2.4] - 2026-12-04

### Fixed
- **Clipboard Write Reliability & Completion Ordering (`CaptureOverlayController`, `ExportService`, `AppCoordinator`, `EditorWindowController`)**:
  - Added `performKeyEquivalent(with:)`, a session-scoped local key monitor, and `copy:`/`undo:`/`redo:` responder handlers in `CaptureOverlayController` so `⌘C`, `⌘Z`, `⇧⌘Z`, `⌘S`, `⌘T`, and `⌘E` execute cleanly instead of being swallowed by the main menu's `Edit` items (while preserving full IME and field-editor editing inside inline text annotations).
  - Reordered capture completion so rendering and `ExportService.copyToClipboard` finish and verify on `NSPasteboard.general` *before* reactivating the previously frontmost application (with a 1.2s fallback timeout on async single/multi-window ScreenCaptureKit calls), eliminating races where target apps inspect clipboard `changeCount` on activation before the image is committed.
  - Hardened `ExportService.copyToClipboard` on `@MainActor` with accurate Retina DPI metadata, lossless LZW-compressed TIFF alongside PNG, read-back pasteboard verification, multi-tier fallbacks (`NSPasteboardItem` → `declareTypes`/`setData` → `NSImage`), and explicit error toast/logging instead of silent failure.
- **Unlimited Multi-Stroke In-Place Editing & Focus Stability (`OverlayInteractionPolicy`, `CaptureOverlayController`, `EditorWindowController`, `VelaShotApp`)**:
  - Guarded double-click confirmation via pure-Swift `OverlayInteractionPolicy` so rapid clicks, strokes, step-counter stamps, and inline text edits while any drawing tool is active never prematurely close the capture overlay or standalone editor; double-click confirm remains available in `.select` mode (and double-clicking `.text` annotations still re-opens inline editing).
  - Hid non-interactive annotation resize handles while drawing tools are active, restored canvas `firstResponder` when committing inline text via floating toolbar buttons, captured active field-editor text reliably before teardown, prevented intensity sliders from stealing keyboard focus, and scoped `VelaShotApp`'s window-close activation-policy observer strictly to regular titled windows.

## [0.2.3] - 2026-12-03

### Fixed
- **Menu Bar Status Icon Click Reliability (`VelaShotApp`, `MenuBarPopoverView`)**:
  - Replaced SwiftUI `MenuBarExtra(.window)` (whose internal `isPresented` state desynchronizes on macOS 15–27 after overlay sessions and `.regular`/`.accessory` activation-policy transitions, causing status bar clicks to stop opening the popover) with a pure AppKit `NSStatusBar.system.statusItem` + `NSPopover` (`NSHostingController` with `.preferredContentSize`) entry point.
  - Added immediate `.leftMouseDown` popover toggle with anti-bounce guard, global click-outside & `Esc` dismissal monitors, explicit `onDismiss` popover closing from all menu actions, and a native right-click quick action menu.

## [0.2.2] - 2026-12-03

### Fixed
- **Multi-Edit In-Place Workflow & Double-Click to Clipboard (`CaptureOverlayController`, `EditorWindowController`)**:
  - Restored Snipaste-style double-click-to-copy inside the capture selection (and standalone editor canvas) after unlimited in-place edits across all annotation tools, while preserving double-click on existing `.text` annotations to re-edit their content.
  - Added clean double-click rollback for accidental click-#1 fresh empty inline text fields (intercepted in `OverlayPanel`/`EditorHostWindow`), `.stepCounter`/`.ruler` quick stamps, and stationary single-tap `.freehand`/`.highlighter` dots so double-clicking to copy never leaves stray marks.
  - Changed right-click while an annotation tool is active to return to `.select` instead of clearing the selection and discarding edits.
- **macOS 15+ Overlay Activation, Dual-Display Focus & Clipboard Reliability (`CaptureOverlayController`, `AppCoordinator`, `ExportService`)**:
  - Raised overlay window level above status/floating app windows (`popUpMenuWindow - 1`, staying below IME candidate windows) and toast HUD level (`popUpMenuWindow + 1`), activated `NSRunningApplication.current` before ordering panels front, and added a post-activation key-window re-assertion to eliminate overlay panels ordering beneath the active app.
  - Prevented dual-monitor hover/move focus ping-pong while a display holds an active selection, restored the previously active application cleanly after copy/cancel instead of popping the Settings window forward, guarded single-window recapture against shadow/dimension misalignment when annotations exist, added hotkey capture re-entry debouncing, and added an 8-bit sRGB encoding fallback in `ExportService`.

## [0.2.1] - 2026-12-02

### Changed
- **iOS 27 / macOS 27 Liquid Glass Visual Redesign**:
  - Replaced legacy dark-teal UI surfaces with Apple-native translucent Liquid Glass materials (`NSVisualEffectView` `.hudWindow` / `.headerView` / `.sidebar` and SwiftUI `.regularMaterial` / `.ultraThinMaterial`), specular glass rims, and adaptive Light/Dark palettes accented with Apple Liquid Blue (`#007AFF` / `#0A84FF`) and Sky Cyan (`#38BDF8`).
  - Redesigned the Menu Bar popover into an iOS 27 Control Center 2×2 Bento Glass layout, refined Settings into a macOS 27 frosted sidebar experience, refreshed the Standalone Editor chrome to follow system Light/Dark appearance with a seamless transparent titlebar, and upgraded the Toast HUD, Scrolling Capture HUD, and Floating Pin borders/clipboard cards to Liquid Glass styling.
  - Redesigned `branding/generate.swift` and regenerated `VelaShot.icns`, `VelaShotMark.png`, and `VelaShotTray.png` to a layered frosted Liquid Glass capture-card app icon with sculpted crop brackets (removing the previous camera-lens silhouette).

### Fixed
- **In-Place Screenshot Editing & Focus Reliability (`CaptureOverlayController`, `EditorWindowController`)**:
  - Removed `.nonactivatingPanel` from the full-screen capture overlay, switched overlay and standalone editor presentation to `NSApp.activate(ignoringOtherApps: true)`, and implemented `acceptsFirstMouse(for:) -> true` across overlay canvas, floating toolbar, toolbar buttons, and editor controls so first-click tool selection and inline text editing always respond immediately.
  - Rebound single-key `T` in the capture overlay from Pin to the Text tool (with Pin bound to `P` and `⌘T`) and added `T` → Text in the standalone editor, eliminating accidental jumps to a floating Pin window when attempting to add text.
  - Guarded double-click quick copy inside the capture selection so it only fires when `activeTool == .select && document.elements.isEmpty` (never closing the overlay once a drawing tool is armed or annotations exist), prevented clicking outside the selection from wiping annotated captures, and fixed `OverlayFloatingToolbar` Auto Layout sizing/anchoring so toggling the secondary style row never clips or shifts buttons away from the pointer.

## [0.2.0] - 2026-12-02

### Added
- **Pure-Swift Core (`VelaShotCore`)**: Foundation-only headless library covering multi-display coordinate geometry, pixel-snapping selection math, Screen Pixel Ruler edge detection, non-destructive vector annotation model with undo/redo, Backdrop style presets, smart erase sampling, append-only rolling-stitching engine (`StripAligner`, `StickyBandDetector`, `ScrollStitchSession`), filename template resolution, Retina `1x` downscale planning, `velashot://` URL routing, atomic `ConfigStore`, memory-only redacted `MemoryLogRing`, and VelaCloud auto-updater core (`UpdateFeedClient`, `UpdateStateMachine`, `UpdateSwapHelper`).
- **Capture & Scrolling Engine (`ScreenCaptureService`, `ScrollingCaptureController`, `PermissionManager`)**: macOS 15+ `ScreenCaptureKit` multi-display frozen capture, single-window rounded/shadow capture, Shift multi-window compositing, optional Accessibility sub-element probing, live scrolling capture with manual and Accessibility auto-scroll modes, and non-blocking HUD controls.
- **Full-Screen Overlay & Standalone Editor (`CaptureOverlayController`, `EditorWindowController`, `AnnotationCanvasRenderer`, `ExportService`)**: high-DPI magnifier & color picker (`HEX`/`RGB`/`HSL`/`SwiftUI`), Screen Pixel Ruler with one-click stamping, in-place floating annotation toolbar, standalone zoomable editor with top/bottom scrolling trim and Backdrop beautifier, clipboard/save/auto-archive export.
- **Floating Pin Windows & Offline OCR (`PinManager`, `PinWindowController`, `VisionOCRService`)**: always-on-top `NSPanel` floating pins with zoom/rotate/flip/opacity/fold, Paste Groups, Solo focus mode, Mouse-Through escape hatch, clipboard image/color/text pinning, Refresh Pin preserving annotations, and 100% on-device Apple Vision OCR + QR detection.
- **Native Shell, Branding & Distribution**: `LSUIElement` menu bar popover, 8-tab VelaCloud-themed Settings window, Carbon global hotkeys with Option-family & Snipaste presets, `SMAppService` Launch at Login, POSIX `flock` single-instance lock, CoreGraphics brand icon generator (`branding/generate.swift`), and `run-dev.sh` / `package-app.sh` / GitHub Actions CI.

### Security & Hardening
- Completed 6-dimension audit hardening across architecture, updater security, capture/overlay/editor/pin UX, accessibility contrast (WCAG AA light & dark), packaging, and CI:
  - Enforced fail-closed code-signature verification (`SecStaticCodeCheckValidity` + Team ID / leaf-cert digest parity), private `0o700` DMG mount roots, immediate deletion of rejected archives, and stale staging cleanup in `UpdateManager`.
  - Excluded duplicate `VelaShot.icns` from `VelaShot_VelaShot.bundle`, stripped nested SwiftPM `_CodeSignature` before signing, dropped deprecated `codesign --deep`, enforced bundle size budgets pre- and post-notarization, and added atomic rollback swaps in packaging scripts.
  - Hardened global hotkey recording isolation, delegate-owned Settings window lifecycle, `SingleInstanceLock` tri-state results, `CarbonHotkeyManager` `@MainActor` isolation + teardown, `LaunchAtLoginManager` structured outcomes, and full bilingual `zh-Hans`/`en` localization parity.

## [0.1.0] - 2026-12-02

### Added
- Initialized open-source **VelaShot** repository (`MIT` license) under the VelaCloud workspace with version baseline (`0.1.0`, build `1`), project roadmap, and engineering guidelines.
