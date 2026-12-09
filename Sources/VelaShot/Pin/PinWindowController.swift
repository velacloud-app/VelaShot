import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import VelaShotCore

// MARK: - PinWindowController

/// Floating Snipaste Pro-grade borderless `NSPanel` controller for a single pinned item.
@MainActor
public final class PinWindowController: NSObject, NSWindowDelegate {
    private static let foldedCardSize = NSSize(width: 84, height: 84)
    private static let minDisplaySide: CGFloat = 24
    private static let hudDisplayDurationNs: UInt64 = 1_100_000_000
    private static let shadowDebounceDurationNs: UInt64 = 100_000_000
    private static let displayLayoutService = ScreenCaptureService()

    // MARK: Public State

    public private(set) var metadata: PinItemMetadata
    public private(set) var baseImage: CGImage

    /// CoreGraphics window identifier for excluding active pins from ScreenCaptureKit captures.
    public var windowID: CGWindowID {
        let num = panel.windowNumber
        return num > 0 ? CGWindowID(num) : 0
    }

    public var isVisible: Bool {
        panel.isVisible
    }

    public var panelFrame: NSRect {
        panel.frame
    }

    public var isKeyPanel: Bool {
        panel.isKeyWindow
    }

    // MARK: Decoupled Callbacks

    public var onRenderAnnotatedImage: ((CGImage, CGSize, Double, [AnnotationElement]) -> CGImage?)?
    public var onMetadataChanged: ((PinItemMetadata) -> Void)?
    public var onRequestEditAnnotations: ((UUID) -> Void)?
    public var onRequestOpenBackdropEditor: (() -> Void)?
    public var onRequestRefresh: ((UUID) -> Void)?
    public var onRequestCopy: ((UUID, CGImage) -> Void)?
    public var onRequestCopyText: ((UUID, String) -> Void)?
    public var onRequestSave: ((UUID, CGImage) -> Void)?
    public var onRequestOCR: ((UUID, CGImage) -> Void)?
    public var onRequestToggleMouseThrough: ((UUID) -> Void)?
    public var onRequestToggleSolo: ((UUID) -> Void)?
    public var onRequestMoveToGroup: ((UUID, UUID) -> Void)?
    public var onRequestCreateGroupAndMove: ((UUID) -> Void)?
    public var onRequestClose: ((UUID) -> Void)?
    public var onRequestHide: ((UUID) -> Void)?
    public var onDidFocus: ((UUID) -> Void)?

    /// Dynamic providers queried when building the right-click context menu.
    public var groupsProvider: (() -> [PinGroup])?
    public var isSoloProvider: ((UUID) -> Bool)?

    // MARK: Private Properties

    private let panel: PinPanel
    private let pinView: PinContentView
    private var config: ShotConfig
    private var annotatedCompositeImage: CGImage
    private var hudDismissTask: Task<Void, Never>?
    private var shadowInvalidateTask: Task<Void, Never>?
    private var isClosed: Bool = false

    // MARK: Initialization

    public init(
        image: CGImage,
        metadata: PinItemMetadata,
        config: ShotConfig = ShotConfig(),
        initialFrameOrigin: NSPoint? = nil,
        onRenderAnnotatedImage: ((CGImage, CGSize, Double, [AnnotationElement]) -> CGImage?)? = nil
    ) {
        self.baseImage = image
        self.metadata = metadata
        self.config = config
        self.onRenderAnnotatedImage = onRenderAnnotatedImage
        self.annotatedCompositeImage = image

        let initialSize = Self.targetWindowSize(for: metadata)
        let resolvedOrigin = Self.resolveInitialOrigin(
            metadata: metadata,
            windowSize: initialSize,
            explicitOrigin: initialFrameOrigin
        )
        let initialFrame = NSRect(origin: resolvedOrigin, size: initialSize)

        let panel = PinPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none

        let contentView = PinContentView(frame: NSRect(origin: .zero, size: initialSize))
        contentView.autoresizingMask = [.width, .height]
        panel.contentView = contentView

        self.panel = panel
        self.pinView = contentView

        super.init()

        panel.delegate = self
        wirePanelAndViewHandlers()
        recomputeCompositeImage()
        applySpacesBehavior()
        applyMouseThroughState()
        syncViewPresentation()
    }

    // MARK: Public API

    /// Updates live user config (e.g., double-click behavior, language override).
    public func updateConfig(_ config: ShotConfig) {
        self.config = config
    }

    /// Atomically replaces both the base image and metadata with a single composite re-render.
    public func updateBaseImage(_ image: CGImage, metadata newMetadata: PinItemMetadata) {
        guard !isClosed else { return }
        let foldChanged = metadata.isFolded != newMetadata.isFolded
        let logicalSizeChanged = metadata.logicalSize != newMetadata.logicalSize
        let sizeAffectingTransformChanged =
            abs(metadata.transform.scale - newMetadata.transform.scale) > 1e-6 ||
            metadata.transform.rotationDegrees != newMetadata.transform.rotationDegrees

        baseImage = image
        metadata = newMetadata

        recomputeCompositeImage()
        applySpacesBehavior()
        applyMouseThroughState()

        let needsResize = foldChanged || sizeAffectingTransformChanged || logicalSizeChanged
        if needsResize {
            let targetSize = Self.targetWindowSize(for: metadata)
            resizePanelPreservingCenter(to: targetSize, animated: foldChanged)
        }

        syncViewPresentation(invalidateShadow: !needsResize)
    }

    /// Replaces the underlying image (e.g., after Refresh Pin or Editor save), optionally preserving vector annotations.
    public func updateBaseImage(_ image: CGImage, preservingAnnotations: Bool) {
        guard !isClosed else { return }
        baseImage = image
        if !preservingAnnotations {
            metadata.annotations = []
            let safeScale = max(1.0, metadata.captureScale)
            metadata.logicalSize = Size2D(
                width: max(1, Double(image.width) / safeScale),
                height: max(1, Double(image.height) / safeScale)
            )
        }
        recomputeCompositeImage()
        let resized = !preservingAnnotations && !metadata.isFolded
        if resized {
            resizePanelPreservingCenter(to: Self.targetWindowSize(for: metadata), animated: false)
        }
        syncViewPresentation(invalidateShadow: !resized)
        onMetadataChanged?(metadata)
    }

    /// Replaces the non-destructive annotation list and immediately re-renders the composite image.
    public func updateAnnotations(_ annotations: [AnnotationElement]) {
        guard !isClosed else { return }
        metadata.annotations = annotations
        recomputeCompositeImage()
        syncViewPresentation(invalidateShadow: true)
        onMetadataChanged?(metadata)
    }

    /// Applies externally updated metadata (e.g., from `PinManager` group/mouse-through changes) without re-emitting change loops.
    public func applyMetadata(_ newMetadata: PinItemMetadata) {
        guard !isClosed else { return }
        let annotationsChanged = metadata.annotations != newMetadata.annotations
        let captureScaleChanged = abs(metadata.captureScale - newMetadata.captureScale) > 1e-6
        let logicalSizeChanged = metadata.logicalSize != newMetadata.logicalSize
        let foldChanged = metadata.isFolded != newMetadata.isFolded
        let mouseThroughChanged = metadata.isMouseThrough != newMetadata.isMouseThrough
        let flipChanged =
            metadata.transform.flipHorizontal != newMetadata.transform.flipHorizontal ||
            metadata.transform.flipVertical != newMetadata.transform.flipVertical
        let sizeAffectingTransformChanged =
            abs(metadata.transform.scale - newMetadata.transform.scale) > 1e-6 ||
            metadata.transform.rotationDegrees != newMetadata.transform.rotationDegrees

        metadata = newMetadata

        if annotationsChanged || captureScaleChanged || logicalSizeChanged {
            recomputeCompositeImage()
        }

        applySpacesBehavior()
        applyMouseThroughState()

        let needsResize = foldChanged || sizeAffectingTransformChanged || logicalSizeChanged
        if needsResize {
            let targetSize = Self.targetWindowSize(for: metadata)
            resizePanelPreservingCenter(to: targetSize, animated: foldChanged)
        }

        let needsShadow = !needsResize && (annotationsChanged || mouseThroughChanged || flipChanged)
        syncViewPresentation(invalidateShadow: needsShadow)
    }

    /// Shows or hides the floating pin panel without stealing focus from external applications.
    public func setVisible(_ visible: Bool) {
        guard !isClosed else { return }
        if visible {
            applySpacesBehavior()
            panel.orderFrontRegardless()
            panel.invalidateShadow()
        } else {
            panel.orderOut(nil)
        }
    }

    /// Permanently closes the floating panel and releases transient HUD/image resources.
    public func close() {
        guard !isClosed else { return }
        isClosed = true

        hudDismissTask?.cancel()
        hudDismissTask = nil
        shadowInvalidateTask?.cancel()
        shadowInvalidateTask = nil

        panel.delegate = nil
        panel.onKeyEvent = nil
        pinView.clearHandlersAndImage()
        panel.orderOut(nil)
        panel.close()
    }

    /// Displays a brief translucent HUD pill inside the pin window.
    public func showHUD(_ text: String) {
        guard !isClosed else { return }
        pinView.hudText = text

        hudDismissTask?.cancel()
        hudDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.hudDisplayDurationNs)
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            self.pinView.hudText = nil
        }
    }

    /// Returns the annotated composite with rotation and flip transforms baked in for Copy / Save / OCR.
    public func renderExportImage() -> CGImage {
        let rot = ((metadata.transform.rotationDegrees % 360) + 360) % 360
        let flipH = metadata.transform.flipHorizontal
        let flipV = metadata.transform.flipVertical
        if rot == 0 && !flipH && !flipV {
            return annotatedCompositeImage
        }

        let srcW = annotatedCompositeImage.width
        let srcH = annotatedCompositeImage.height
        guard srcW > 0, srcH > 0 else { return annotatedCompositeImage }

        let swapped = (rot == 90 || rot == 270)
        let outW = swapped ? srcH : srcW
        let outH = swapped ? srcW : srcH
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return annotatedCompositeImage
        }

        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
        ctx.scaleBy(x: flipH ? -1.0 : 1.0, y: flipV ? -1.0 : 1.0)
        ctx.rotate(by: -CGFloat(rot) * .pi / 180.0)
        ctx.draw(
            annotatedCompositeImage,
            in: CGRect(
                x: -CGFloat(srcW) * 0.5,
                y: -CGFloat(srcH) * 0.5,
                width: CGFloat(srcW),
                height: CGFloat(srcH)
            )
        )

        return ctx.makeImage() ?? annotatedCompositeImage
    }

    // MARK: NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        pinView.isWindowKey = true
        onDidFocus?(metadata.id)
    }

    public func windowDidResignKey(_ notification: Notification) {
        pinView.isWindowKey = false
    }

    // MARK: Wiring & Event Handling

    private func wirePanelAndViewHandlers() {
        panel.onKeyEvent = { [weak self] event in
            guard let self else { return false }
            return self.handleKeyEvent(event)
        }

        pinView.onFocus = { [weak self] in
            guard let self else { return }
            self.onDidFocus?(self.metadata.id)
        }

        pinView.onDoubleClick = { [weak self] in
            self?.handleDoubleClick()
        }

        pinView.onScrollZoom = { [weak self] factor, screenPoint in
            self?.adjustZoom(byFactor: factor, anchorScreenPoint: screenPoint)
        }

        pinView.onScrollOpacity = { [weak self] delta in
            self?.adjustOpacity(byDelta: delta)
        }

        pinView.onBuildContextMenu = { [weak self] in
            self?.buildContextMenu()
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard !isClosed else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let hasCommand = flags.contains(.command)
        let hasControl = flags.contains(.control)
        let hasOption = flags.contains(.option)
        let hasShift = flags.contains(.shift)
        let keyCode = event.keyCode
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Command shortcuts
        if hasCommand && !hasControl && !hasOption {
            switch chars {
            case "c" where !hasShift:
                triggerCopy()
                return true
            case "s" where !hasShift:
                triggerSave()
                return true
            case "r" where !hasShift:
                triggerRefresh()
                return true
            case "0" where !hasShift:
                resetTransform()
                return true
            case "=", "+":
                adjustZoom(byFactor: 1.15, anchorScreenPoint: nil)
                return true
            case "-" where !hasShift:
                adjustZoom(byFactor: 1.0 / 1.15, anchorScreenPoint: nil)
                return true
            default:
                return false
            }
        }

        guard flags.isEmpty else {
            return false
        }

        // Escape
        if keyCode == 53 {
            handleEscape()
            return true
        }

        // Space -> Open Annotation Editor
        if keyCode == 49 {
            triggerAnnotate()
            return true
        }

        switch chars {
        case "1":
            rotate(byQuarterTurns: -1)
            return true
        case "2":
            rotate(byQuarterTurns: 1)
            return true
        case "3":
            toggleFlipHorizontal()
            return true
        case "4":
            toggleFlipVertical()
            return true
        case "x":
            toggleMouseThrough()
            return true
        case "0":
            resetTransform()
            return true
        default:
            return false
        }
    }

    private func handleDoubleClick() {
        guard !isClosed else { return }
        if metadata.isFolded {
            setFolded(false)
            return
        }
        switch config.pinDoubleClickAction {
        case .foldThumbnail:
            setFolded(true)
        case .closeOrHide:
            if let onRequestHide {
                onRequestHide(metadata.id)
            } else if let onRequestClose {
                onRequestClose(metadata.id)
            } else {
                close()
            }
        }
    }

    private func handleEscape() {
        guard !isClosed else { return }
        if let onRequestHide {
            onRequestHide(metadata.id)
        } else if let onRequestClose {
            onRequestClose(metadata.id)
        } else {
            close()
        }
    }

    // MARK: Transform & Mode Operations

    private func adjustZoom(byFactor factor: Double, anchorScreenPoint: NSPoint?) {
        guard !isClosed, !metadata.isFolded, factor.isFinite, factor > 0 else { return }
        var next = metadata.transform
        let oldScale = next.scale
        next.zoom(factor: factor)
        guard abs(next.scale - oldScale) > 1e-5 else { return }

        metadata.transform = next
        let newSize = Self.targetWindowSize(for: metadata)
        resizePanel(to: newSize, anchorScreenPoint: anchorScreenPoint, animated: false, debounceShadow: true)
        syncViewPresentation(invalidateShadow: false)
        onMetadataChanged?(metadata)
        showHUD("\(Int((metadata.transform.scale * 100.0).rounded()))%")
    }

    private func setZoom(scale: Double) {
        guard !isClosed else { return }
        if metadata.isFolded {
            metadata.isFolded = false
        }
        metadata.transform.scale = min(8.0, max(0.1, scale))
        let newSize = Self.targetWindowSize(for: metadata)
        resizePanelPreservingCenter(to: newSize, animated: false)
        syncViewPresentation(invalidateShadow: false)
        onMetadataChanged?(metadata)
        showHUD("\(Int((metadata.transform.scale * 100.0).rounded()))%")
    }

    private func adjustOpacity(byDelta delta: Double) {
        guard !isClosed, delta.isFinite else { return }
        var next = metadata.transform
        let oldOpacity = next.opacity
        next.adjustOpacity(delta: delta)
        guard abs(next.opacity - oldOpacity) > 1e-4 else {
            showHUD("\(Int((next.opacity * 100.0).rounded()))%")
            return
        }
        metadata.transform = next
        syncViewPresentation(invalidateShadow: false)
        onMetadataChanged?(metadata)
        showHUD("\(Int((metadata.transform.opacity * 100.0).rounded()))%")
    }

    private func rotate(byQuarterTurns turns: Int) {
        guard !isClosed else { return }
        metadata.transform.rotate(byQuarterTurns: turns)
        let resized = !metadata.isFolded
        if resized {
            let newSize = Self.targetWindowSize(for: metadata)
            resizePanelPreservingCenter(to: newSize, animated: false)
        }
        syncViewPresentation(invalidateShadow: !resized)
        onMetadataChanged?(metadata)
        showHUD("\(metadata.transform.rotationDegrees)°")
    }

    private func toggleFlipHorizontal() {
        guard !isClosed else { return }
        metadata.transform.flipHorizontal.toggle()
        syncViewPresentation(invalidateShadow: true)
        onMetadataChanged?(metadata)
        showHUD(tr("pin.flip_horizontal"))
    }

    private func toggleFlipVertical() {
        guard !isClosed else { return }
        metadata.transform.flipVertical.toggle()
        syncViewPresentation(invalidateShadow: true)
        onMetadataChanged?(metadata)
        showHUD(tr("pin.flip_vertical"))
    }

    private func resetTransform() {
        guard !isClosed else { return }
        let wasFolded = metadata.isFolded
        metadata.isFolded = false
        metadata.transform = PinTransform(
            scale: 1.0,
            rotationDegrees: 0,
            flipHorizontal: false,
            flipVertical: false,
            opacity: 1.0
        )
        let newSize = Self.targetWindowSize(for: metadata)
        resizePanelPreservingCenter(to: newSize, animated: wasFolded)
        syncViewPresentation(invalidateShadow: false)
        onMetadataChanged?(metadata)
        showHUD("100% · 0°")
    }

    private func setFolded(_ folded: Bool) {
        guard !isClosed, metadata.isFolded != folded else { return }
        metadata.isFolded = folded
        let targetSize = Self.targetWindowSize(for: metadata)
        resizePanelPreservingCenter(to: targetSize, animated: true)
        syncViewPresentation(invalidateShadow: false)
        onMetadataChanged?(metadata)
    }

    private func toggleMouseThrough() {
        guard !isClosed else { return }
        if let onRequestToggleMouseThrough {
            onRequestToggleMouseThrough(metadata.id)
        } else {
            metadata.isMouseThrough.toggle()
            applyMouseThroughState()
            syncViewPresentation(invalidateShadow: true)
            onMetadataChanged?(metadata)
        }
    }

    private func toggleFollowAllSpaces() {
        guard !isClosed else { return }
        metadata.isPinnedToAllSpaces.toggle()
        applySpacesBehavior()
        onMetadataChanged?(metadata)
        let label = metadata.isPinnedToAllSpaces
            ? tr("pin.follow_all_spaces")
            : tr("pin.lock_current_space")
        showHUD(label)
    }

    private func triggerCopy() {
        let image = renderExportImage()
        onRequestCopy?(metadata.id, image)
        showHUD(tr("common.copied"))
    }

    private func triggerCopyText() {
        guard let text = metadata.textContent, !text.isEmpty else { return }
        if let onRequestCopyText {
            onRequestCopyText(metadata.id, text)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        showHUD(tr("common.copied"))
    }

    private func triggerCopyColor() {
        guard let hex = metadata.colorHex, !hex.isEmpty else { return }
        if let onRequestCopyText {
            onRequestCopyText(metadata.id, hex)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(hex, forType: .string)
        }
        showHUD(tr("common.copied"))
    }

    private func triggerSave() {
        let image = renderExportImage()
        onRequestSave?(metadata.id, image)
    }

    private func triggerAnnotate() {
        onRequestEditAnnotations?(metadata.id)
    }

    private func triggerOpenBackdropEditor() {
        onRequestOpenBackdropEditor?()
    }

    private func triggerRefresh() {
        guard metadata.canRefreshFromScreen else { return }
        onRequestRefresh?(metadata.id)
    }

    private func triggerOCR() {
        let image = renderExportImage()
        onRequestOCR?(metadata.id, image)
    }

    // MARK: Context Menu

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Core actions
        menu.addItem(makeMenuItem(
            title: tr("pin.copy_image"),
            action: #selector(handleMenuCopy(_:)),
            keyEquivalent: "c",
            modifiers: [.command]
        ))
        if metadata.contentKind == .plainText, let text = metadata.textContent, !text.isEmpty {
            menu.addItem(makeMenuItem(
                title: tr("pin.copy_text"),
                action: #selector(handleMenuCopyText(_:)),
                keyEquivalent: "",
                modifiers: []
            ))
        }
        if metadata.contentKind == .colorSwatch, let hex = metadata.colorHex, !hex.isEmpty {
            menu.addItem(makeMenuItem(
                title: tr("pin.copy_color"),
                action: #selector(handleMenuCopyColor(_:)),
                keyEquivalent: "",
                modifiers: []
            ))
        }
        menu.addItem(makeMenuItem(
            title: tr("pin.save_as"),
            action: #selector(handleMenuSave(_:)),
            keyEquivalent: "s",
            modifiers: [.command]
        ))
        menu.addItem(makeMenuItem(
            title: tr("pin.annotate"),
            action: #selector(handleMenuAnnotate(_:)),
            keyEquivalent: " ",
            modifiers: []
        ))
        menu.addItem(makeMenuItem(
            title: tr("pin.backdrop"),
            action: #selector(handleMenuOpenBackdropEditor(_:)),
            keyEquivalent: "",
            modifiers: []
        ))

        let refreshItem = makeMenuItem(
            title: tr("pin.refresh"),
            action: #selector(handleMenuRefresh(_:)),
            keyEquivalent: "r",
            modifiers: [.command]
        )
        refreshItem.isEnabled = metadata.canRefreshFromScreen
        menu.addItem(refreshItem)

        menu.addItem(makeMenuItem(
            title: tr("pin.ocr"),
            action: #selector(handleMenuOCR(_:)),
            keyEquivalent: "",
            modifiers: []
        ))

        menu.addItem(.separator())

        // Transform actions
        menu.addItem(makeMenuItem(
            title: "\(tr("pin.zoom_reset")) / 0°",
            action: #selector(handleMenuResetTransform(_:)),
            keyEquivalent: "0",
            modifiers: []
        ))

        let zoomMenuItem = NSMenuItem(title: tr("pin.zoom"), action: nil, keyEquivalent: "")
        let zoomSubmenu = NSMenu()
        zoomSubmenu.autoenablesItems = false
        for preset in [0.5, 1.0, 2.0] {
            let pct = Int((preset * 100.0).rounded())
            let item = makeMenuItem(
                title: "\(pct)%",
                action: #selector(handleMenuSetZoom(_:)),
                keyEquivalent: "",
                modifiers: []
            )
            item.representedObject = NSNumber(value: preset)
            if !metadata.isFolded && abs(metadata.transform.scale - preset) < 0.01 {
                item.state = .on
            }
            zoomSubmenu.addItem(item)
        }
        zoomMenuItem.submenu = zoomSubmenu
        menu.addItem(zoomMenuItem)

        menu.addItem(makeMenuItem(
            title: tr("pin.rotate_cw"),
            action: #selector(handleMenuRotateCW(_:)),
            keyEquivalent: "2",
            modifiers: []
        ))
        menu.addItem(makeMenuItem(
            title: tr("pin.rotate_ccw"),
            action: #selector(handleMenuRotateCCW(_:)),
            keyEquivalent: "1",
            modifiers: []
        ))
        menu.addItem(makeMenuItem(
            title: tr("pin.flip_horizontal"),
            action: #selector(handleMenuFlipHorizontal(_:)),
            keyEquivalent: "3",
            modifiers: []
        ))
        menu.addItem(makeMenuItem(
            title: tr("pin.flip_vertical"),
            action: #selector(handleMenuFlipVertical(_:)),
            keyEquivalent: "4",
            modifiers: []
        ))

        menu.addItem(.separator())

        // Window behavior toggles
        let mouseThroughItem = makeMenuItem(
            title: metadata.isMouseThrough
                ? tr("pin.mouse_through_disable")
                : tr("pin.mouse_through"),
            action: #selector(handleMenuToggleMouseThrough(_:)),
            keyEquivalent: "x",
            modifiers: []
        )
        mouseThroughItem.state = metadata.isMouseThrough ? .on : .off
        menu.addItem(mouseThroughItem)

        let spacesItem = makeMenuItem(
            title: tr("pin.follow_all_spaces"),
            action: #selector(handleMenuToggleAllSpaces(_:)),
            keyEquivalent: "",
            modifiers: []
        )
        spacesItem.state = metadata.isPinnedToAllSpaces ? .on : .off
        menu.addItem(spacesItem)

        let foldTitle = metadata.isFolded
            ? tr("pin.unfold")
            : tr("pin.fold")
        menu.addItem(makeMenuItem(
            title: foldTitle,
            action: #selector(handleMenuToggleFold(_:)),
            keyEquivalent: "",
            modifiers: []
        ))

        menu.addItem(.separator())

        // Groups & Solo
        let moveGroupItem = NSMenuItem(title: tr("pin.move_to_group"), action: nil, keyEquivalent: "")
        let groupSubmenu = NSMenu()
        groupSubmenu.autoenablesItems = false
        let availableGroups = groupsProvider?() ?? []
        for group in availableGroups {
            let displayName = (group.name == PinGroupStore.defaultGroupName)
                ? tr("pin.group.default")
                : group.name
            let groupItem = makeMenuItem(
                title: displayName,
                action: #selector(handleMenuMoveToGroup(_:)),
                keyEquivalent: "",
                modifiers: []
            )
            groupItem.representedObject = group.id
            groupItem.state = (group.id == metadata.groupId) ? .on : .off
            groupSubmenu.addItem(groupItem)
        }
        if !availableGroups.isEmpty {
            groupSubmenu.addItem(.separator())
        }
        groupSubmenu.addItem(makeMenuItem(
            title: tr("pin.group.new"),
            action: #selector(handleMenuCreateGroupAndMove(_:)),
            keyEquivalent: "",
            modifiers: []
        ))
        moveGroupItem.submenu = groupSubmenu
        menu.addItem(moveGroupItem)

        let isSolo = isSoloProvider?(metadata.id) ?? false
        let soloItem = makeMenuItem(
            title: isSolo
                ? tr("pin.exit_solo")
                : tr("pin.solo"),
            action: #selector(handleMenuToggleSolo(_:)),
            keyEquivalent: "",
            modifiers: []
        )
        soloItem.state = isSolo ? .on : .off
        menu.addItem(soloItem)

        menu.addItem(.separator())

        menu.addItem(makeMenuItem(
            title: tr("pin.close"),
            action: #selector(handleMenuClose(_:)),
            keyEquivalent: "\u{1B}",
            modifiers: []
        ))

        return menu
    }

    private func makeMenuItem(
        title: String,
        action: Selector,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        if !keyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }

    // MARK: Context Menu Selectors

    @objc private func handleMenuCopy(_ sender: NSMenuItem) {
        triggerCopy()
    }

    @objc private func handleMenuCopyText(_ sender: NSMenuItem) {
        triggerCopyText()
    }

    @objc private func handleMenuCopyColor(_ sender: NSMenuItem) {
        triggerCopyColor()
    }

    @objc private func handleMenuSave(_ sender: NSMenuItem) {
        triggerSave()
    }

    @objc private func handleMenuAnnotate(_ sender: NSMenuItem) {
        triggerAnnotate()
    }

    @objc private func handleMenuOpenBackdropEditor(_ sender: NSMenuItem) {
        triggerOpenBackdropEditor()
    }

    @objc private func handleMenuRefresh(_ sender: NSMenuItem) {
        triggerRefresh()
    }

    @objc private func handleMenuOCR(_ sender: NSMenuItem) {
        triggerOCR()
    }

    @objc private func handleMenuResetTransform(_ sender: NSMenuItem) {
        resetTransform()
    }

    @objc private func handleMenuSetZoom(_ sender: NSMenuItem) {
        guard let scale = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        setZoom(scale: scale)
    }

    @objc private func handleMenuRotateCW(_ sender: NSMenuItem) {
        rotate(byQuarterTurns: 1)
    }

    @objc private func handleMenuRotateCCW(_ sender: NSMenuItem) {
        rotate(byQuarterTurns: -1)
    }

    @objc private func handleMenuFlipHorizontal(_ sender: NSMenuItem) {
        toggleFlipHorizontal()
    }

    @objc private func handleMenuFlipVertical(_ sender: NSMenuItem) {
        toggleFlipVertical()
    }

    @objc private func handleMenuToggleMouseThrough(_ sender: NSMenuItem) {
        toggleMouseThrough()
    }

    @objc private func handleMenuToggleAllSpaces(_ sender: NSMenuItem) {
        toggleFollowAllSpaces()
    }

    @objc private func handleMenuToggleFold(_ sender: NSMenuItem) {
        setFolded(!metadata.isFolded)
    }

    @objc private func handleMenuMoveToGroup(_ sender: NSMenuItem) {
        guard let groupId = sender.representedObject as? UUID else { return }
        onRequestMoveToGroup?(metadata.id, groupId)
    }

    @objc private func handleMenuCreateGroupAndMove(_ sender: NSMenuItem) {
        onRequestCreateGroupAndMove?(metadata.id)
    }

    @objc private func handleMenuToggleSolo(_ sender: NSMenuItem) {
        onRequestToggleSolo?(metadata.id)
    }

    @objc private func handleMenuClose(_ sender: NSMenuItem) {
        if let onRequestClose {
            onRequestClose(metadata.id)
        } else if let onRequestHide {
            onRequestHide(metadata.id)
        } else {
            close()
        }
    }

    // MARK: Rendering & Geometry Helpers

    private func recomputeCompositeImage() {
        guard !metadata.annotations.isEmpty, let renderer = onRenderAnnotatedImage else {
            annotatedCompositeImage = baseImage
            return
        }
        let logicalCGSize = CGSize(
            width: max(1, metadata.logicalSize.width),
            height: max(1, metadata.logicalSize.height)
        )
        if let rendered = renderer(baseImage, logicalCGSize, metadata.captureScale, metadata.annotations) {
            annotatedCompositeImage = rendered
        } else {
            annotatedCompositeImage = baseImage
        }
    }

    private func applySpacesBehavior() {
        if metadata.isPinnedToAllSpaces {
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        } else {
            panel.collectionBehavior = [.moveToActiveSpace]
        }
    }

    private func applyMouseThroughState() {
        panel.ignoresMouseEvents = metadata.isMouseThrough
        if metadata.isMouseThrough && panel.isKeyWindow {
            panel.resignKey()
        }
    }

    private func syncViewPresentation(invalidateShadow: Bool = true) {
        pinView.updatePresentation(
            image: annotatedCompositeImage,
            transform: metadata.transform,
            isMouseThrough: metadata.isMouseThrough,
            isFolded: metadata.isFolded,
            isWindowKey: panel.isKeyWindow
        )
        if invalidateShadow {
            shadowInvalidateTask?.cancel()
            panel.invalidateShadow()
        }
    }

    private func scheduleDebouncedShadowInvalidation() {
        shadowInvalidateTask?.cancel()
        shadowInvalidateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.shadowDebounceDurationNs)
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            self.panel.invalidateShadow()
        }
    }

    private func resizePanelPreservingCenter(to newSize: NSSize, animated: Bool) {
        resizePanel(to: newSize, anchorScreenPoint: nil, animated: animated, debounceShadow: false)
    }

    private func resizePanel(
        to newSize: NSSize,
        anchorScreenPoint: NSPoint?,
        animated: Bool,
        debounceShadow: Bool = false
    ) {
        let oldFrame = panel.frame
        let newOrigin: NSPoint
        if let anchor = anchorScreenPoint, oldFrame.width > 0, oldFrame.height > 0 {
            let relX = max(0, min(1, (anchor.x - oldFrame.minX) / oldFrame.width))
            let relY = max(0, min(1, (anchor.y - oldFrame.minY) / oldFrame.height))
            newOrigin = NSPoint(
                x: anchor.x - relX * newSize.width,
                y: anchor.y - relY * newSize.height
            )
        } else {
            newOrigin = NSPoint(
                x: oldFrame.midX - newSize.width * 0.5,
                y: oldFrame.midY - newSize.height * 0.5
            )
        }

        let targetFrame = NSRect(origin: newOrigin, size: newSize)
        if animated {
            shadowInvalidateTask?.cancel()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: false)
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, !self.isClosed else { return }
                    self.pinView.syncAllPresentationLayers()
                    self.panel.invalidateShadow()
                }
            }
        } else {
            panel.setFrame(targetFrame, display: false)
            pinView.syncAllPresentationLayers()
            if debounceShadow {
                scheduleDebouncedShadowInvalidation()
            } else {
                shadowInvalidateTask?.cancel()
                panel.invalidateShadow()
            }
        }
    }

    private static func targetWindowSize(for metadata: PinItemMetadata) -> NSSize {
        if metadata.isFolded {
            return foldedCardSize
        }
        let rot = ((metadata.transform.rotationDegrees % 360) + 360) % 360
        let swapped = (rot == 90 || rot == 270)
        let baseW = max(1.0, metadata.logicalSize.width)
        let baseH = max(1.0, metadata.logicalSize.height)
        let unscaledW = swapped ? baseH : baseW
        let unscaledH = swapped ? baseW : baseH
        let scaledW = max(minDisplaySide, CGFloat(unscaledW * metadata.transform.scale))
        let scaledH = max(minDisplaySide, CGFloat(unscaledH * metadata.transform.scale))
        return NSSize(width: scaledW.rounded(), height: scaledH.rounded())
    }

    private static func resolveInitialOrigin(
        metadata: PinItemMetadata,
        windowSize: NSSize,
        explicitOrigin: NSPoint?
    ) -> NSPoint {
        let screens = NSScreen.screens
        let rawOrigin: NSPoint
        if let explicitOrigin {
            rawOrigin = explicitOrigin
        } else if let sourceRect = metadata.sourceGlobalRect, !sourceRect.isEmpty {
            let layout = displayLayoutService.currentDisplayLayout()
            let appKitRect = layout.toAppKit(DisplayGlobalRect(sourceRect))
            rawOrigin = NSPoint(x: appKitRect.x, y: appKitRect.y)
        } else {
            let mouse = NSEvent.mouseLocation
            rawOrigin = NSPoint(
                x: mouse.x - windowSize.width * 0.5,
                y: mouse.y - windowSize.height * 0.5
            )
        }

        guard !screens.isEmpty else {
            return NSPoint(x: rawOrigin.x.rounded(), y: rawOrigin.y.rounded())
        }

        let candidateRect = NSRect(origin: rawOrigin, size: windowSize)
        let targetScreen = resolveContainingOrFallbackScreen(
            for: candidateRect,
            preferredDisplayID: explicitOrigin == nil ? metadata.sourceDisplayID : nil,
            screens: screens
        )
        let visibleFrame = targetScreen.visibleFrame

        let clampedX: CGFloat
        if windowSize.width <= visibleFrame.width {
            let maxX = visibleFrame.maxX - windowSize.width
            clampedX = min(maxX, max(visibleFrame.minX, rawOrigin.x))
        } else {
            let minX = visibleFrame.maxX - windowSize.width
            clampedX = min(visibleFrame.minX, max(minX, rawOrigin.x))
        }

        let clampedY: CGFloat
        if windowSize.height <= visibleFrame.height {
            let maxY = visibleFrame.maxY - windowSize.height
            clampedY = min(maxY, max(visibleFrame.minY, rawOrigin.y))
        } else if explicitOrigin == nil {
            // Align tall pins (e.g. scrolling captures) to the top of visibleFrame so the top edge stays visible.
            clampedY = visibleFrame.maxY - windowSize.height
        } else {
            let minY = visibleFrame.maxY - windowSize.height
            clampedY = min(visibleFrame.minY, max(minY, rawOrigin.y))
        }

        return NSPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    private static func resolveContainingOrFallbackScreen(
        for candidateRect: NSRect,
        preferredDisplayID: UInt32?,
        screens: [NSScreen]
    ) -> NSScreen {
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

        var bestOverlapScreen: NSScreen?
        var bestOverlapArea: CGFloat = 0
        for screen in screens {
            let intersection = candidateRect.intersection(screen.frame)
            if !intersection.isNull && !intersection.isEmpty {
                let area = intersection.width * intersection.height
                if area > bestOverlapArea {
                    bestOverlapArea = area
                    bestOverlapScreen = screen
                }
            }
        }
        if let bestOverlapScreen {
            return bestOverlapScreen
        }

        if let preferredDisplayID,
           let matched = screens.first(where: {
               ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == preferredDisplayID
           }) {
            return matched
        }

        let mouse = NSEvent.mouseLocation
        if let mouseScreen = screens.first(where: { $0.frame.contains(mouse) }) {
            return mouseScreen
        }
        if let main = NSScreen.main {
            return main
        }
        let mainDisplayID = CGMainDisplayID()
        if let primary = screens.first(where: {
            ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == mainDisplayID
        }) {
            return primary
        }
        return screens[0]
    }

    private func tr(_ key: String) -> String {
        L10n.tr(key, languageOverride: config.languageOverride)
    }
}

// MARK: - Custom Non-Activating Floating Panel

private final class PinPanel: NSPanel {
    var onKeyEvent: ((NSEvent) -> Bool)?
    var lastPointerUpUptime: TimeInterval?

    override var canBecomeKey: Bool {
        !ignoresMouseEvents
    }

    override var canBecomeMain: Bool {
        false
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if SyntheticKeyEventFilter.shouldSwallow(event: event, lastPointerUpUptime: lastPointerUpUptime) {
            return true
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.contains(.command) || event.keyCode == 53 {
            if onKeyEvent?(event) == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if SyntheticKeyEventFilter.shouldSwallow(event: event, lastPointerUpUptime: lastPointerUpUptime) {
            return
        }
        if onKeyEvent?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Pure GPU CALayer Pin Rendering & Interaction View

@MainActor
private final class PinContentView: NSView {
    private static let maxTileDimension = 8_192

    fileprivate static let deepGraphiteColor = NSColor(srgbRed: 17.0 / 255.0, green: 19.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0) // #111318
    fileprivate static let liquidGlassDarkFill = NSColor(srgbRed: 20.0 / 255.0, green: 22.0 / 255.0, blue: 28.0 / 255.0, alpha: 0.78) // rgba(20, 22, 28, 0.78)
    fileprivate static let liquidBlueColor = NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // #0A84FF
    fileprivate static let iceBlueColor = NSColor(srgbRed: 90.0 / 255.0, green: 200.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0) // #5AC8FA
    fileprivate static let foldedCornerRadius: CGFloat = 16.0

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "contents": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
        "cornerRadius": NSNull(),
        "masksToBounds": NSNull(),
        "backgroundColor": NSNull(),
        "colors": NSNull(),
        "startPoint": NSNull(),
        "endPoint": NSNull(),
        "path": NSNull(),
        "strokeColor": NSNull(),
        "fillColor": NSNull(),
        "lineWidth": NSNull(),
        "lineDashPattern": NSNull(),
        "lineCap": NSNull(),
        "magnificationFilter": NSNull(),
        "minificationFilter": NSNull(),
        "sublayers": NSNull()
    ]

    fileprivate static let expandGlyphImage: NSImage? = makeTintedSymbol(
        name: "arrow.up.left.and.arrow.down.right",
        pointSize: 9.5,
        weight: .semibold,
        tint: liquidBlueColor,
        canvasSize: NSSize(width: 12, height: 12)
    )

    fileprivate static let mouseThroughGlyphImage: NSImage? = makeTintedSymbol(
        name: "hand.raised.slash",
        pointSize: 10,
        weight: .semibold,
        tint: liquidBlueColor,
        canvasSize: NSSize(width: 14, height: 12)
    )

    private static func makeTintedSymbol(
        name: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tint: NSColor,
        canvasSize: NSSize
    ) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let configured = symbol.withSymbolConfiguration(config) ?? symbol
        let tinted = NSImage(size: canvasSize, flipped: false) { drawRect in
            let srcSize = configured.size
            let fitRect: NSRect
            if srcSize.width > 0 && srcSize.height > 0 {
                let scale = min(drawRect.width / srcSize.width, drawRect.height / srcSize.height)
                let w = srcSize.width * scale
                let h = srcSize.height * scale
                fitRect = NSRect(
                    x: drawRect.midX - w * 0.5,
                    y: drawRect.midY - h * 0.5,
                    width: w,
                    height: h
                )
            } else {
                fitRect = drawRect
            }
            configured.draw(in: fitRect)
            tint.set()
            drawRect.fill(using: .sourceAtop)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    private struct ImageTile {
        let layer: CALayer
        let pixelRect: CGRect
    }

    // MARK: State

    private var currentImage: CGImage?
    private var transform: PinTransform = PinTransform()
    private var isMouseThrough: Bool = false
    private var isFolded: Bool = false
    private var _isWindowKey: Bool = false

    var isWindowKey: Bool {
        get { _isWindowKey }
        set {
            guard _isWindowKey != newValue else { return }
            _isWindowKey = newValue
            syncBorderAndBadgeChrome()
        }
    }

    var hudText: String? {
        didSet {
            guard hudText != oldValue else { return }
            syncHUDPill()
        }
    }

    var onFocus: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onScrollZoom: ((Double, NSPoint) -> Void)?
    var onScrollOpacity: ((Double) -> Void)?
    var onBuildContextMenu: (() -> NSMenu?)?

    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    // Pure GPU Core Animation layer hierarchy (image pixels NEVER touch CPU `draw(_:)`).
    private let imageContainerLayer = CALayer()
    private let foldedBackdropLayer = CALayer()
    private let imageLayer = CALayer()
    private let foldedGlazeLayer = CAGradientLayer()
    private let outerBorderLayer = CAShapeLayer()
    private let innerBorderLayer = CAShapeLayer()
    private var imageTiles: [ImageTile] = []

    // Tiny tightly-sized chrome overlays (0 bytes allocated when hidden!).
    private let foldedChromeView = PinFoldedChromeView(frame: .zero)
    private let mouseThroughBadgeView = PinMouseThroughBadgeView(frame: .zero)
    private let hudPillView = PinHUDPillView(frame: .zero)

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = Self.disabledActions
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        imageContainerLayer.actions = Self.disabledActions
        imageContainerLayer.masksToBounds = true
        imageContainerLayer.zPosition = 0

        foldedBackdropLayer.actions = Self.disabledActions
        foldedBackdropLayer.backgroundColor = Self.deepGraphiteColor.cgColor
        foldedBackdropLayer.isHidden = true

        imageLayer.actions = Self.disabledActions
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear

        foldedGlazeLayer.actions = Self.disabledActions
        foldedGlazeLayer.colors = [
            NSColor.white.withAlphaComponent(0.16).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ]
        foldedGlazeLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        foldedGlazeLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        foldedGlazeLayer.isHidden = true

        imageContainerLayer.addSublayer(foldedBackdropLayer)
        imageContainerLayer.addSublayer(imageLayer)
        imageContainerLayer.addSublayer(foldedGlazeLayer)

        outerBorderLayer.actions = Self.disabledActions
        outerBorderLayer.fillColor = nil
        outerBorderLayer.zPosition = 20

        innerBorderLayer.actions = Self.disabledActions
        innerBorderLayer.fillColor = nil
        innerBorderLayer.zPosition = 21

        layer?.addSublayer(imageContainerLayer)
        layer?.addSublayer(outerBorderLayer)
        layer?.addSublayer(innerBorderLayer)

        foldedChromeView.isHidden = true
        foldedChromeView.layer?.zPosition = 10
        addSubview(foldedChromeView)

        mouseThroughBadgeView.isHidden = true
        mouseThroughBadgeView.layer?.zPosition = 30
        addSubview(mouseThroughBadgeView)

        hudPillView.isHidden = true
        hudPillView.layer?.zPosition = 40
        addSubview(hudPillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncBorderAndBadgeChrome()
    }

    override func layout() {
        super.layout()
        syncAllPresentationLayers()
    }

    func updatePresentation(
        image: CGImage?,
        transform: PinTransform,
        isMouseThrough: Bool,
        isFolded: Bool,
        isWindowKey: Bool
    ) {
        self.transform = transform
        self.isMouseThrough = isMouseThrough
        self.isFolded = isFolded
        self._isWindowKey = isWindowKey

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if image !== currentImage {
            rebuildImageContent(for: image)
        }

        syncImageLayers()
        syncBorderAndBadgeChrome()
        syncHUDPill()

        CATransaction.commit()
    }

    func syncAllPresentationLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncImageLayers()
        syncBorderAndBadgeChrome()
        syncHUDPill()
        CATransaction.commit()
    }

    func clearHandlersAndImage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildImageContent(for: nil)
        foldedChromeView.isHidden = true
        mouseThroughBadgeView.isHidden = true
        hudPillView.isHidden = true
        CATransaction.commit()

        hudText = nil
        onFocus = nil
        onDoubleClick = nil
        onScrollZoom = nil
        onScrollOpacity = nil
        onBuildContextMenu = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        if !isMouseThrough, NSApp?.keyWindow != nil {
            window?.makeKey()
        }
        syncBorderAndBadgeChrome()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        syncBorderAndBadgeChrome()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isMouseThrough else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        onFocus?()

        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }

        window?.performDrag(with: event)
        (window as? PinPanel)?.lastPointerUpUptime = ProcessInfo.processInfo.systemUptime
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isMouseThrough else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        onFocus?()
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isMouseThrough else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        onFocus?()
        return onBuildContextMenu?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isMouseThrough else { return }
        let deltaY = Double(event.scrollingDeltaY)
        guard abs(deltaY) > 1e-4 else { return }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isOpacityModifier = flags.contains(.command) || flags.contains(.control)

        if isOpacityModifier {
            let step: Double
            if event.hasPreciseScrollingDeltas {
                step = max(-0.08, min(0.08, deltaY * 0.004))
            } else {
                step = deltaY > 0 ? 0.05 : -0.05
            }
            onScrollOpacity?(step)
        } else {
            let factor: Double
            if event.hasPreciseScrollingDeltas {
                factor = max(0.85, min(1.18, exp(deltaY * 0.008)))
            } else {
                factor = deltaY > 0 ? 1.1 : (1.0 / 1.1)
            }
            let screenPoint = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            onScrollZoom?(factor, screenPoint)
        }
    }

    override func magnify(with event: NSEvent) {
        guard !isMouseThrough else { return }
        let factor = max(0.5, min(2.0, 1.0 + Double(event.magnification)))
        let screenPoint = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        onScrollZoom?(factor, screenPoint)
    }

    // MARK: GPU Layer Synchronization

    private func syncContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageContainerLayer.contentsScale = scale
        foldedGlazeLayer.contentsScale = scale
        outerBorderLayer.contentsScale = scale
        innerBorderLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func rebuildImageContent(for image: CGImage?) {
        for tile in imageTiles {
            tile.layer.contents = nil
            tile.layer.removeFromSuperlayer()
        }
        imageTiles.removeAll(keepingCapacity: false)
        imageLayer.contents = nil
        currentImage = image

        guard let image, image.width > 0, image.height > 0 else { return }

        let imgW = image.width
        let imgH = image.height
        if imgW <= Self.maxTileDimension && imgH <= Self.maxTileDimension {
            imageLayer.contents = image
            return
        }

        // Zero-copy tiled GPU strips for pinned ultra-tall scrolling captures (> 8,192 px).
        var ty = 0
        while ty < imgH {
            let th = min(Self.maxTileDimension, imgH - ty)
            var tx = 0
            while tx < imgW {
                let tw = min(Self.maxTileDimension, imgW - tx)
                let cropRect = CGRect(x: tx, y: ty, width: tw, height: th)
                if let slice = image.cropping(to: cropRect) {
                    let tileLayer = CALayer()
                    tileLayer.actions = Self.disabledActions
                    tileLayer.contentsGravity = .resize
                    tileLayer.contents = slice
                    tileLayer.magnificationFilter = .linear
                    tileLayer.minificationFilter = .trilinear
                    imageLayer.addSublayer(tileLayer)
                    imageTiles.append(ImageTile(layer: tileLayer, pixelRect: cropRect))
                }
                tx += tw
            }
            ty += th
        }
    }

    private func syncImageLayers() {
        let containerRect = isFolded ? bounds.insetBy(dx: 0.5, dy: 0.5) : bounds
        guard containerRect.width > 0.5, containerRect.height > 0.5 else { return }

        let opacityF = Float(transform.opacity)
        let localBounds = CGRect(origin: .zero, size: containerRect.size)

        imageContainerLayer.frame = containerRect
        imageContainerLayer.cornerRadius = isFolded
            ? min(Self.foldedCornerRadius, min(containerRect.width, containerRect.height) * 0.5)
            : 0.0
        imageContainerLayer.masksToBounds = true

        foldedBackdropLayer.isHidden = !isFolded
        if isFolded {
            foldedBackdropLayer.frame = localBounds
            foldedBackdropLayer.opacity = opacityF
        }

        foldedGlazeLayer.isHidden = !isFolded
        if isFolded {
            let sheenH = containerRect.height * 0.36
            foldedGlazeLayer.frame = CGRect(
                x: 0,
                y: containerRect.height - sheenH,
                width: containerRect.width,
                height: sheenH
            )
        }

        let rot = ((transform.rotationDegrees % 360) + 360) % 360
        let swapped = (rot == 90 || rot == 270)
        let drawW: CGFloat
        let drawH: CGFloat

        if isFolded, let image = currentImage {
            let imgW = CGFloat(max(1, image.width))
            let imgH = CGFloat(max(1, image.height))
            let orientedW = swapped ? imgH : imgW
            let orientedH = swapped ? imgW : imgH
            let fillScale = max(containerRect.width / orientedW, containerRect.height / orientedH)
            drawW = imgW * fillScale
            drawH = imgH * fillScale
        } else {
            drawW = swapped ? containerRect.height : containerRect.width
            drawH = swapped ? containerRect.width : containerRect.height
        }

        // Exact match to `CGContext` order: rotate first, then screen-space flip.
        let affine = CGAffineTransform(rotationAngle: -CGFloat(rot) * .pi / 180.0)
            .concatenating(
                CGAffineTransform(
                    scaleX: transform.flipHorizontal ? -1.0 : 1.0,
                    y: transform.flipVertical ? -1.0 : 1.0
                )
            )

        // Never set `frame` on a transformed CALayer — update `bounds`, `position`, and `transform` directly.
        imageLayer.bounds = CGRect(x: 0, y: 0, width: drawW, height: drawH)
        imageLayer.position = CGPoint(x: containerRect.width * 0.5, y: containerRect.height * 0.5)
        imageLayer.transform = CATransform3DMakeAffineTransform(affine)
        imageLayer.opacity = opacityF

        if !imageTiles.isEmpty, let src = currentImage, src.width > 0, src.height > 0 {
            let imgW = CGFloat(src.width)
            let imgH = CGFloat(src.height)
            for tile in imageTiles {
                let r = tile.pixelRect
                let x0 = drawW * (r.minX / imgW)
                let x1 = drawW * (r.maxX / imgW)
                let topY = drawH * (r.minY / imgH)
                let botY = drawH * (r.maxY / imgH)
                let y0 = drawH - botY
                let y1 = drawH - topY
                tile.layer.frame = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            }
        }
    }

    private func syncBorderAndBadgeChrome() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let radius: CGFloat = isFolded ? Self.foldedCornerRadius : 2.0
        outerBorderLayer.frame = bounds
        innerBorderLayer.frame = bounds

        // Folded 84x84 chrome overlay (expand glyph badge + optional Liquid Glass rim when not mouse-through).
        if isFolded {
            let wasHidden = foldedChromeView.isHidden
            foldedChromeView.frame = bounds
            foldedChromeView.isHidden = false
            foldedChromeView.update(
                drawGlassRim: !isMouseThrough,
                isHovered: isHovered,
                isWindowKey: _isWindowKey,
                forceDisplay: wasHidden
            )
        } else {
            foldedChromeView.isHidden = true
        }

        if isMouseThrough {
            let borderRect = bounds.insetBy(dx: 1.8, dy: 1.8)
            let borderPath = Self.safeRoundedRectPath(borderRect, radius: radius)
            let isDarkAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

            // High-contrast Deep Graphite (#111318, 0.80 alpha, 3.6pt) backing stroke
            outerBorderLayer.isHidden = (borderPath == nil)
            outerBorderLayer.path = borderPath
            outerBorderLayer.lineWidth = 3.6
            outerBorderLayer.lineDashPattern = nil
            outerBorderLayer.lineCap = .butt
            outerBorderLayer.strokeColor = Self.deepGraphiteColor.withAlphaComponent(0.80).cgColor

            // Crisp Apple Liquid Blue (#0A84FF) / Ice Blue (#5AC8FA) 2.0pt dashed border indicator
            innerBorderLayer.isHidden = (borderPath == nil)
            innerBorderLayer.path = borderPath
            innerBorderLayer.lineWidth = 2.0
            innerBorderLayer.lineDashPattern = [6.0, 4.0]
            innerBorderLayer.lineCap = .round
            innerBorderLayer.strokeColor = (isDarkAppearance ? Self.iceBlueColor : Self.liquidBlueColor).cgColor

            // Sleek frosted Liquid Glass capsule indicator in top-right corner
            if !isFolded && bounds.width >= 88 && bounds.height >= 40 {
                let pad = PinMouseThroughBadgeView.shadowPadding
                mouseThroughBadgeView.frame = NSRect(
                    x: bounds.maxX - 34 - pad,
                    y: bounds.maxY - 26 - pad,
                    width: 26 + pad * 2,
                    height: 18 + pad * 2
                )
                mouseThroughBadgeView.isHidden = false
            } else {
                mouseThroughBadgeView.isHidden = true
            }

            CATransaction.commit()
            return
        }

        mouseThroughBadgeView.isHidden = true

        if isFolded {
            outerBorderLayer.isHidden = true
            innerBorderLayer.isHidden = true
            CATransaction.commit()
            return
        }

        // Normal border: crisp Apple Liquid Blue accent when hovered or key, dual hairline when unfocused
        if isHovered || isWindowKey {
            let borderRect = bounds.insetBy(dx: 1.0, dy: 1.0)
            let borderPath = Self.safeRoundedRectPath(borderRect, radius: radius)
            outerBorderLayer.isHidden = (borderPath == nil)
            outerBorderLayer.path = borderPath
            outerBorderLayer.lineWidth = 1.5
            outerBorderLayer.lineDashPattern = nil
            outerBorderLayer.lineCap = .butt
            outerBorderLayer.strokeColor = Self.liquidBlueColor.withAlphaComponent(isWindowKey ? 0.88 : 0.62).cgColor
            innerBorderLayer.isHidden = true
        } else {
            // Dual hairline: outer graphite rgba(17,19,24,0.22) + inner luminous white rgba(255,255,255,0.30)
            let outerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let outerPath = Self.safeRoundedRectPath(outerRect, radius: radius)
            outerBorderLayer.isHidden = (outerPath == nil)
            outerBorderLayer.path = outerPath
            outerBorderLayer.lineWidth = 1.0
            outerBorderLayer.lineDashPattern = nil
            outerBorderLayer.lineCap = .butt
            outerBorderLayer.strokeColor = Self.deepGraphiteColor.withAlphaComponent(0.22).cgColor

            let innerRect = bounds.insetBy(dx: 1.5, dy: 1.5)
            if innerRect.width > 2 && innerRect.height > 2,
               let innerPath = Self.safeRoundedRectPath(innerRect, radius: max(0.0, radius - 1.0)) {
                innerBorderLayer.isHidden = false
                innerBorderLayer.path = innerPath
                innerBorderLayer.lineWidth = 1.0
                innerBorderLayer.lineDashPattern = nil
                innerBorderLayer.lineCap = .butt
                innerBorderLayer.strokeColor = NSColor.white.withAlphaComponent(0.30).cgColor
            } else {
                innerBorderLayer.isHidden = true
            }
        }

        CATransaction.commit()
    }

    private func syncHUDPill() {
        guard let text = hudText, !text.isEmpty else {
            hudPillView.isHidden = true
            return
        }

        guard let layout = PinHUDPillView.measureLayout(text: text, isFolded: isFolded, in: bounds) else {
            hudPillView.isHidden = true
            return
        }

        let pad = PinHUDPillView.shadowPadding
        hudPillView.frame = layout.pillRect.insetBy(dx: -pad, dy: -pad)
        hudPillView.configure(
            attributedText: layout.attributedText,
            textSize: layout.textSize,
            padH: layout.padH,
            padV: layout.padV
        )
        hudPillView.isHidden = false
    }

    private static func safeRoundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath? {
        guard rect.width > 0.5, rect.height > 0.5 else { return nil }
        let safeR = max(0.0, min(radius, min(rect.width, rect.height) * 0.5))
        return CGPath(roundedRect: rect, cornerWidth: safeR, cornerHeight: safeR, transform: nil)
    }

    fileprivate static func drawSpecularRim(
        in ctx: CGContext,
        rect: CGRect,
        radius: CGFloat,
        lineWidth: CGFloat,
        topColor: NSColor,
        bottomColor: NSColor
    ) {
        guard rect.width > 2, rect.height > 2 else { return }
        let safeRadius = max(0.0, min(radius, min(rect.width, rect.height) * 0.5))
        let cgPath = CGPath(roundedRect: rect, cornerWidth: safeRadius, cornerHeight: safeRadius, transform: nil)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        ctx.saveGState()
        ctx.addPath(cgPath)
        ctx.setLineWidth(lineWidth)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
            locations: nil
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()
    }
}

// MARK: - Lightweight Tightly-Sized Chrome Subviews (Zero Full-Window Backing Store)

@MainActor
private final class PinFoldedChromeView: NSView {
    private var drawGlassRim: Bool = true
    private var isHovered: Bool = false
    private var isWindowKey: Bool = false

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(drawGlassRim: Bool, isHovered: Bool, isWindowKey: Bool, forceDisplay: Bool = false) {
        let changed =
            forceDisplay ||
            self.drawGlassRim != drawGlassRim ||
            self.isHovered != isHovered ||
            self.isWindowKey != isWindowKey
        self.drawGlassRim = drawGlassRim
        self.isHovered = isHovered
        self.isWindowKey = isWindowKey
        if changed {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let cardRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = PinContentView.foldedCornerRadius

        // 1. Frosted Liquid Glass expand glyph badge in bottom-right corner (clipped to rounded card).
        ctx.saveGState()
        let clipPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
        clipPath.addClip()

        let badgeSize: CGFloat = 22
        let badgeRect = NSRect(
            x: cardRect.maxX - badgeSize - 6,
            y: cardRect.minY + 6,
            width: badgeSize,
            height: badgeSize
        )
        let badgeCircle = NSBezierPath(ovalIn: badgeRect)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5),
            blur: 5.0,
            color: NSColor.black.withAlphaComponent(0.28).cgColor
        )
        PinContentView.liquidGlassDarkFill.setFill()
        badgeCircle.fill()
        ctx.restoreGState()

        PinContentView.liquidBlueColor.withAlphaComponent(0.14).setFill()
        badgeCircle.fill()
        if let badgeSheen = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.16),
            ending: NSColor.white.withAlphaComponent(0.0)
        ) {
            badgeSheen.draw(in: badgeCircle, angle: -90)
        }

        let badgeRim = NSBezierPath(ovalIn: badgeRect.insetBy(dx: 0.5, dy: 0.5))
        NSColor.white.withAlphaComponent(0.32).setStroke()
        badgeRim.lineWidth = 1.0
        badgeRim.stroke()

        drawExpandGlyph(in: badgeRect.insetBy(dx: 5, dy: 5))
        ctx.restoreGState()

        // 2. Crisp frosted Liquid Glass rim & hover/key focus accent on 84x84 card.
        if drawGlassRim {
            let outerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: radius, yRadius: radius)
            outerPath.lineWidth = 1.0
            PinContentView.deepGraphiteColor.withAlphaComponent(0.34).setStroke()
            outerPath.stroke()

            let glassRimRect = bounds.insetBy(dx: 1.25, dy: 1.25)
            PinContentView.drawSpecularRim(
                in: ctx,
                rect: glassRimRect,
                radius: max(0.0, radius - 0.75),
                lineWidth: 1.25,
                topColor: NSColor.white.withAlphaComponent(0.52),
                bottomColor: NSColor.white.withAlphaComponent(0.16)
            )

            if isHovered || isWindowKey {
                let focusRect = bounds.insetBy(dx: 1.0, dy: 1.0)
                let focusPath = NSBezierPath(roundedRect: focusRect, xRadius: radius, yRadius: radius)
                focusPath.lineWidth = 1.5
                PinContentView.liquidBlueColor.withAlphaComponent(isWindowKey ? 0.85 : 0.55).setStroke()
                focusPath.stroke()
            }
        }
    }

    private func drawExpandGlyph(in rect: NSRect) {
        if let glyph = PinContentView.expandGlyphImage {
            glyph.draw(in: rect)
            return
        }

        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.move(to: NSPoint(x: rect.minX, y: rect.maxY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        path.move(to: NSPoint(x: rect.minX, y: rect.maxY - 4))
        path.line(to: NSPoint(x: rect.minX, y: rect.maxY))
        path.line(to: NSPoint(x: rect.minX + 4, y: rect.maxY))
        path.move(to: NSPoint(x: rect.maxX - 4, y: rect.minY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY + 4))
        PinContentView.liquidBlueColor.setStroke()
        path.stroke()
    }
}

@MainActor
private final class PinMouseThroughBadgeView: NSView {
    static let shadowPadding: CGFloat = 6.0

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let pillRect = bounds.insetBy(dx: Self.shadowPadding, dy: Self.shadowPadding)
        guard pillRect.width > 4, pillRect.height > 4 else { return }
        let capsuleRadius = pillRect.height * 0.5
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: capsuleRadius, yRadius: capsuleRadius)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -1.5),
            blur: 5.0,
            color: NSColor.black.withAlphaComponent(0.28).cgColor
        )
        PinContentView.liquidGlassDarkFill.setFill()
        pillPath.fill()
        ctx.restoreGState()

        if let sheen = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.14),
            ending: NSColor.white.withAlphaComponent(0.0)
        ) {
            sheen.draw(in: pillPath, angle: -90)
        }

        let rimRect = pillRect.insetBy(dx: 0.5, dy: 0.5)
        PinContentView.drawSpecularRim(
            in: ctx,
            rect: rimRect,
            radius: rimRect.height * 0.5,
            lineWidth: 1.0,
            topColor: NSColor.white.withAlphaComponent(0.32),
            bottomColor: NSColor.white.withAlphaComponent(0.12)
        )

        let glyphRect = pillRect.insetBy(dx: 6, dy: 3)
        if let symbol = PinContentView.mouseThroughGlyphImage {
            symbol.draw(in: glyphRect)
        } else {
            let slash = NSBezierPath()
            slash.lineWidth = 1.4
            slash.lineCapStyle = .round
            slash.move(to: NSPoint(x: glyphRect.minX + 1, y: glyphRect.minY + 1))
            slash.line(to: NSPoint(x: glyphRect.maxX - 1, y: glyphRect.maxY - 1))
            PinContentView.liquidBlueColor.setStroke()
            slash.stroke()
        }
    }
}

@MainActor
private final class PinHUDPillView: NSView {
    static let shadowPadding: CGFloat = 10.0

    struct Layout {
        let pillRect: NSRect
        let attributedText: NSAttributedString
        let textSize: NSSize
        let padH: CGFloat
        let padV: CGFloat
    }

    private var attributedText = NSAttributedString()
    private var textSize: NSSize = .zero
    private var padH: CGFloat = 12
    private var padV: CGFloat = 5

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func measureLayout(text: String, isFolded: Bool, in containerBounds: NSRect) -> Layout? {
        let font = NSFont.monospacedDigitSystemFont(ofSize: isFolded ? 10.5 : 12.0, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()

        let padH: CGFloat = isFolded ? 7 : 12
        let padV: CGFloat = isFolded ? 4 : 5
        let pillW = min(containerBounds.width - 12, textSize.width + padH * 2)
        let pillH = textSize.height + padV * 2
        guard pillW > 16, pillH < containerBounds.height - 6 else { return nil }

        let pillY: CGFloat = isFolded
            ? (containerBounds.midY - pillH * 0.5)
            : min(containerBounds.midY - pillH * 0.5, max(10, containerBounds.height * 0.14))
        let pillRect = NSRect(
            x: (containerBounds.midX - pillW * 0.5).rounded(),
            y: pillY.rounded(),
            width: pillW.rounded(),
            height: pillH.rounded()
        )
        return Layout(
            pillRect: pillRect,
            attributedText: attrStr,
            textSize: textSize,
            padH: padH,
            padV: padV
        )
    }

    func configure(attributedText: NSAttributedString, textSize: NSSize, padH: CGFloat, padV: CGFloat) {
        self.attributedText = attributedText
        self.textSize = textSize
        self.padH = padH
        self.padV = padV
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let pillRect = bounds.insetBy(dx: Self.shadowPadding, dy: Self.shadowPadding)
        guard pillRect.width > 4, pillRect.height > 4 else { return }
        let capsuleRadius = pillRect.height * 0.5
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: capsuleRadius, yRadius: capsuleRadius)

        // Liquid Glass dark frosted capsule fill with soft drop shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2.0),
            blur: 8.0,
            color: NSColor.black.withAlphaComponent(0.30).cgColor
        )
        PinContentView.liquidGlassDarkFill.setFill()
        pillPath.fill()
        ctx.restoreGState()

        // Subtle top glass curvature highlight
        if let sheen = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.12),
            ending: NSColor.white.withAlphaComponent(0.0)
        ) {
            sheen.draw(in: pillPath, angle: -90)
        }

        // Luminous 1pt specular rim rgba(255,255,255,0.26)
        let rimRect = pillRect.insetBy(dx: 0.5, dy: 0.5)
        let rimRadius = rimRect.height * 0.5
        let rimPath = NSBezierPath(roundedRect: rimRect, xRadius: rimRadius, yRadius: rimRadius)
        NSColor.white.withAlphaComponent(0.26).setStroke()
        rimPath.lineWidth = 1.0
        rimPath.stroke()

        let drawRect = NSRect(
            x: pillRect.minX + padH,
            y: pillRect.minY + padV,
            width: pillRect.width - padH * 2,
            height: textSize.height
        )
        attributedText.draw(in: drawRect)
    }
}
