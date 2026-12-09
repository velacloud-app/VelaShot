import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import VelaShotCore

/// Launch payload passed to `EditorWindowController.open(request:config:)`.
public struct EditorLaunchRequest {
    public let image: CGImage
    public let sourceDisplayID: UInt32?
    public let sourceGlobalRect: DisplayGlobalRect?
    public let captureScale: Double
    public let initialAnnotations: [AnnotationElement]
    public let initialBackdrop: BackdropStyle
    public let isScrollingResult: Bool
    public let sourceAppName: String?
    /// Callback committing edits back to an originating Pin (`updatedBaseImage`, `outputScale`, `updatedAnnotations`, `clearsSourceRect`).
    public let onCommitEdits: ((CGImage, Double, [AnnotationElement], Bool) -> Void)?

    public init(
        image: CGImage,
        sourceDisplayID: UInt32? = nil,
        sourceGlobalRect: DisplayGlobalRect? = nil,
        captureScale: Double = 2.0,
        initialAnnotations: [AnnotationElement] = [],
        initialBackdrop: BackdropStyle = BackdropStyle(),
        isScrollingResult: Bool = false,
        sourceAppName: String? = nil,
        onCommitEdits: ((CGImage, Double, [AnnotationElement], Bool) -> Void)? = nil
    ) {
        self.image = image
        self.sourceDisplayID = sourceDisplayID
        self.sourceGlobalRect = sourceGlobalRect
        self.captureScale = captureScale > 0 ? captureScale : 1.0
        self.initialAnnotations = initialAnnotations
        self.initialBackdrop = initialBackdrop
        self.isScrollingResult = isScrollingResult
        self.sourceAppName = sourceAppName
        self.onCommitEdits = onCommitEdits
    }
}

/// Standalone scrollable & zoomable annotation, scrolling-trim, and Backdrop beautification editor window.
@MainActor
public final class EditorWindowController: NSObject, NSWindowDelegate {
    private struct KeyEventSnapshot: Sendable {
        let windowNumber: Int
        let keyCode: UInt16
        let modifierRawValue: UInt
        let charactersIgnoringModifiers: String?
    }

    // MARK: - Design Constants (iOS 27 / macOS 27 Liquid Glass Tokens)

    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    fileprivate static let liquidBlue = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
            : NSColor(srgbRed: 0.0, green: 122.0 / 255.0, blue: 1.0, alpha: 1.0)
    }
    fileprivate static let liquidBlueHover = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 46.0 / 255.0, green: 154.0 / 255.0, blue: 1.0, alpha: 1.0)
            : NSColor(srgbRed: 0.0, green: 105.0 / 255.0, blue: 235.0 / 255.0, alpha: 1.0)
    }

    // MARK: - Injected Callbacks

    public var onPin: ((CGImage, DisplayGlobalRect?, UInt32?, Double, [AnnotationElement]) -> Void)?
    public var onRunOCR: ((CGImage) async -> Void)?
    public var onShowToast: ((String) -> Void)?

    // MARK: - State

    private var window: NSWindow?
    private var currentRequest: EditorLaunchRequest?
    private var currentConfig: ShotConfig = ShotConfig()
    private var document: AnnotationDocument = AnnotationDocument()

    private var activeTool: AnnotationToolKind = .arrow
    private var activeColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    private var activeStrokeWidth: Double = 3.0
    private var activeFontSize: Double = 16.0
    private var activeFilled: Bool = false
    private var activeIntensity: Double = 0.65
    private var downscaleTo1x: Bool = false
    private var backdropStyle: BackdropStyle = BackdropStyle()
    private var isBackdropDrawerVisible: Bool = false

    private var trimTopPixels: Int = 0
    private var trimBottomPixels: Int = 0
    private var appliedTrimTopPixels: Int = 0
    private var appliedTrimBottomPixels: Int = 0
    private var isTrimDragging: Bool = false
    private var trimmedBaseImage: CGImage?
    private var cachedUnderlayImage: CGImage?

    private var intensityPreviewTask: Task<Void, Never>?

    private var zoomScale: CGFloat = 1.0
    private nonisolated(unsafe) var keyMonitor: Any?
    private var lastPointerUpUptime: TimeInterval?

    // MARK: - UI Controls

    private var rootView: NSView?
    private var toolButtons: [AnnotationToolKind: EditorGlassButton] = [:]
    private var colorSwatchButtons: [(color: RGBA8Color, button: EditorGlassButton)] = []
    private var strokeSizeLabel: NSTextField?
    private var filledToggleButton: EditorGlassButton?
    private var intensityContainer: NSView?
    private var intensitySlider: NSSlider?
    private var downscaleButton: EditorGlassButton?
    private var backdropToggleButton: EditorGlassButton?
    private var undoButton: EditorGlassButton?
    private var redoButton: EditorGlassButton?
    private var zoomLabel: NSTextField?
    private var commitPinButton: EditorGlassButton?

    private var trimBarView: NSView?
    private var trimTopSlider: NSSlider?
    private var trimTopValueLabel: NSTextField?
    private var trimBottomSlider: NSSlider?
    private var trimBottomValueLabel: NSTextField?

    private var scrollView: NSScrollView?
    private var canvasView: EditorCanvasView?
    private var backdropDrawerView: NSView?
    private var backdropDrawerWidthConstraint: NSLayoutConstraint?
    private var backdropEnableSwitch: NSSwitch?
    private var backdropPresetButtons: [(preset: BackdropStyle, button: EditorGlassButton)] = []
    private var backdropPaddingSlider: NSSlider?
    private var backdropPaddingLabel: NSTextField?
    private var backdropRadiusSlider: NSSlider?
    private var backdropRadiusLabel: NSTextField?
    private var backdropShadowSlider: NSSlider?
    private var backdropShadowLabel: NSTextField?
    private var backdropOpacitySlider: NSSlider?
    private var backdropOpacityLabel: NSTextField?
    private var backdropAngleSlider: NSSlider?
    private var backdropAngleLabel: NSTextField?

    private static let paletteColors: [RGBA8Color] = [
        RGBA8Color(hex: 0xFF3B30), // iOS Red
        RGBA8Color(hex: 0x007AFF), // Apple Blue
        RGBA8Color(hex: 0xFF9500), // Amber
        RGBA8Color(hex: 0x34C759), // Emerald
        RGBA8Color(hex: 0x5856D6), // Indigo
        RGBA8Color(hex: 0xFF2D55), // Pink
        .white,                    // Pure White
        RGBA8Color(hex: 0x1C1C1E)  // Graphite
    ]

    public override init() {
        super.init()
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Public Lifecycle

    public func open(request: EditorLaunchRequest, config: ShotConfig) {
        close()

        currentRequest = request
        currentConfig = config
        document = AnnotationDocument(elements: request.initialAnnotations)
        downscaleTo1x = config.downscaleRetinaTo1x
        backdropStyle = request.initialBackdrop
        isBackdropDrawerVisible = request.initialBackdrop.enabled
        trimTopPixels = 0
        trimBottomPixels = 0
        appliedTrimTopPixels = 0
        appliedTrimBottomPixels = 0
        isTrimDragging = false
        trimmedBaseImage = request.image
        cachedUnderlayImage = nil
        activeTool = request.initialAnnotations.isEmpty ? .arrow : .select

        buildWindow(for: request, config: config)
        rebuildUnderlayAndRefreshCanvas()
        window?.contentView?.layoutSubtreeIfNeeded()
        fitCanvasToViewport()
        updateToolbarState()
        installKeyMonitor()

        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if let canvas = canvasView {
            window?.makeFirstResponder(canvas)
        }
    }

    public func close() {
        teardownWindowResources(closeWindow: true)
    }

    public func windowWillClose(_ notification: Notification) {
        teardownWindowResources(closeWindow: false)
    }

    private func teardownWindowResources(closeWindow: Bool) {
        removeKeyMonitor()
        intensityPreviewTask?.cancel()
        intensityPreviewTask = nil

        if closeWindow {
            canvasView?.commitActiveTextIfNeeded()
        }
        canvasView?.releaseResources()

        if let existing = window {
            existing.delegate = nil
            existing.contentView = nil
            if closeWindow {
                existing.orderOut(nil)
                existing.close()
            }
        }

        window = nil
        rootView = nil
        scrollView = nil
        canvasView = nil
        toolButtons.removeAll()
        colorSwatchButtons.removeAll()
        backdropPresetButtons.removeAll()

        strokeSizeLabel = nil
        filledToggleButton = nil
        intensityContainer = nil
        intensitySlider = nil
        downscaleButton = nil
        backdropToggleButton = nil
        undoButton = nil
        redoButton = nil
        zoomLabel = nil
        commitPinButton = nil

        trimBarView = nil
        trimTopSlider = nil
        trimTopValueLabel = nil
        trimBottomSlider = nil
        trimBottomValueLabel = nil

        backdropDrawerView = nil
        backdropDrawerWidthConstraint = nil
        backdropEnableSwitch = nil
        backdropPaddingSlider = nil
        backdropPaddingLabel = nil
        backdropRadiusSlider = nil
        backdropRadiusLabel = nil
        backdropShadowSlider = nil
        backdropShadowLabel = nil
        backdropOpacitySlider = nil
        backdropOpacityLabel = nil
        backdropAngleSlider = nil
        backdropAngleLabel = nil

        document = AnnotationDocument()
        currentRequest = nil
        trimmedBaseImage = nil
        cachedUnderlayImage = nil
        trimTopPixels = 0
        trimBottomPixels = 0
        appliedTrimTopPixels = 0
        appliedTrimBottomPixels = 0
        isTrimDragging = false
        lastPointerUpUptime = nil
    }

    // MARK: - Window & Layout Construction

    private func buildWindow(for request: EditorLaunchRequest, config: ShotConfig) {
        let screenFrame = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 100, y: 100, width: 1280, height: 800)

        let logicalW = CGFloat(Double(request.image.width) / request.captureScale)
        let logicalH = CGFloat(Double(request.image.height) / request.captureScale)
        let drawerExtra: CGFloat = isBackdropDrawerVisible ? 248 : 0
        let trimExtra: CGFloat = request.isScrollingResult ? 44 : 0

        let desiredW = min(screenFrame.width * 0.88, max(900, logicalW + 120 + drawerExtra))
        let desiredH = min(screenFrame.height * 0.88, max(600, logicalH + 170 + trimExtra))
        let originX = screenFrame.midX - desiredW * 0.5
        let originY = screenFrame.midY - desiredH * 0.5

        let win = EditorHostWindow(
            contentRect: NSRect(x: originX, y: originY, width: desiredW, height: desiredH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 840, height: 520)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.titleVisibility = .visible
        win.titlebarAppearsTransparent = true
        applyAppearance(config.appearanceMode, to: win)

        let container = NSView(frame: win.contentRect(forFrameRect: win.frame))
        container.autoresizingMask = [.width, .height]
        win.contentView = container
        rootView = container

        // Unified Liquid Glass backdrop flowing seamlessly behind the transparent macOS titlebar & header chrome.
        let headerBackdrop = NSVisualEffectView()
        headerBackdrop.translatesAutoresizingMaskIntoConstraints = false
        headerBackdrop.material = .headerView
        headerBackdrop.blendingMode = .withinWindow
        headerBackdrop.state = .followsWindowActiveState

        // Top Tool + Action Chrome Bar & Style/Zoom Bar
        let topBar = buildPrimaryToolBar(hasPinCommit: request.onCommitEdits != nil)
        let styleBar = buildStyleAndZoomBar()

        let headerStack = NSStackView(views: [topBar, styleBar])
        headerStack.orientation = .vertical
        headerStack.spacing = 0
        headerStack.alignment = .leading
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        if request.isScrollingResult {
            let trimBar = buildScrollingTrimBar(totalHeightPx: request.image.height)
            trimBarView = trimBar
            headerStack.addArrangedSubview(trimBar)
            NSLayoutConstraint.activate([
                trimBar.widthAnchor.constraint(equalTo: headerStack.widthAnchor)
            ])
        }

        let headerBottomHairline = AdaptiveHairlineView()

        // Main Workspace: Scrollable Canvas + Collapsible Liquid Glass Backdrop Drawer
        let workspace = NSView()
        workspace.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0x13 / 255.0, green: 0x15 / 255.0, blue: 0x1B / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 0xF3 / 255.0, green: 0xF5 / 255.0, blue: 0xF9 / 255.0, alpha: 1.0)
        }
        let clipView = CenteredClipView()
        clipView.drawsBackground = false
        scroll.contentView = clipView

        let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        canvas.delegate = self
        canvas.languageOverride = config.languageOverride
        scroll.documentView = canvas
        scrollView = scroll
        canvasView = canvas

        let drawer = buildBackdropDrawer()
        backdropDrawerView = drawer
        let drawerWidth = drawer.widthAnchor.constraint(equalToConstant: isBackdropDrawerVisible ? 248 : 0)
        backdropDrawerWidthConstraint = drawerWidth
        drawer.isHidden = !isBackdropDrawerVisible

        workspace.addSubview(scroll)
        workspace.addSubview(drawer)

        container.addSubview(workspace)
        container.addSubview(headerBackdrop)
        container.addSubview(headerStack)
        container.addSubview(headerBottomHairline)

        let headerTopAnchor = (win.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? container.topAnchor

        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: headerTopAnchor),
            headerStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            topBar.widthAnchor.constraint(equalTo: headerStack.widthAnchor),
            styleBar.widthAnchor.constraint(equalTo: headerStack.widthAnchor),

            headerBackdrop.topAnchor.constraint(equalTo: container.topAnchor),
            headerBackdrop.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerBackdrop.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerBackdrop.bottomAnchor.constraint(equalTo: headerStack.bottomAnchor),

            headerBottomHairline.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
            headerBottomHairline.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerBottomHairline.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            headerBottomHairline.heightAnchor.constraint(equalToConstant: 1),

            workspace.topAnchor.constraint(equalTo: headerBottomHairline.bottomAnchor),
            workspace.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            workspace.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            workspace.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            scroll.topAnchor.constraint(equalTo: workspace.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: workspace.leadingAnchor),
            scroll.bottomAnchor.constraint(equalTo: workspace.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: drawer.leadingAnchor),

            drawer.topAnchor.constraint(equalTo: workspace.topAnchor),
            drawer.trailingAnchor.constraint(equalTo: workspace.trailingAnchor),
            drawer.bottomAnchor.constraint(equalTo: workspace.bottomAnchor),
            drawerWidth
        ])

        window = win
        updateWindowTitle()
    }

    private func buildPrimaryToolBar(hasPinCommit: Bool) -> NSView {
        let bar = NSVisualEffectView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.material = .headerView
        bar.blendingMode = .withinWindow
        bar.state = .followsWindowActiveState

        let leftStack = NSStackView()
        leftStack.orientation = .horizontal
        leftStack.spacing = 2
        leftStack.alignment = .centerY
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let toolSpecs: [(AnnotationToolKind, String, String)] = [
            (.select, "cursorarrow", "\(tr("tool.select")) (V)"),
            (.rectangle, "rectangle", "\(tr("tool.rect")) (1)"),
            (.ellipse, "circle", "\(tr("tool.ellipse")) (2)"),
            (.line, "line.diagonal", "\(tr("tool.line")) (3)"),
            (.arrow, "arrow.up.right", "\(tr("tool.arrow")) (4)"),
            (.freehand, "pencil.tip", "\(tr("tool.freehand")) (5)"),
            (.highlighter, "highlighter", "\(tr("tool.highlighter")) (6)"),
            (.text, "textformat", "\(tr("tool.text")) (T)"),
            (.stepCounter, "1.circle", "\(tr("tool.step")) (8)"),
            (.mosaic, "checkerboard.rectangle", "\(tr("tool.mosaic")) (9)"),
            (.gaussianBlur, "drop.halffull", "\(tr("tool.blur")) (0)"),
            (.spotlight, "flashlight.on.fill", tr("tool.spotlight")),
            (.smartErase, "eraser.line.dashed", tr("tool.smart_erase")),
            (.curtain, "eye.slash", tr("tool.curtain")),
            (.ruler, "ruler", "\(tr("tool.ruler")) (R)")
        ]

        for (kind, symbol, tooltip) in toolSpecs {
            let btn = makeIconButton(symbolName: symbol, tooltip: tooltip, action: #selector(handleToolButtonClicked(_:)))
            btn.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
            toolButtons[kind] = btn
            leftStack.addArrangedSubview(btn)
        }

        let rightStack = NSStackView()
        rightStack.orientation = .horizontal
        rightStack.spacing = 4
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        let undoBtn = makeIconButton(symbolName: "arrow.uturn.backward", tooltip: "\(tr("tool.undo")) (⌘Z)", action: #selector(handleUndo))
        let redoBtn = makeIconButton(symbolName: "arrow.uturn.forward", tooltip: "\(tr("tool.redo")) (⇧⌘Z)", action: #selector(handleRedo))
        undoButton = undoBtn
        redoButton = redoBtn
        rightStack.addArrangedSubview(undoBtn)
        rightStack.addArrangedSubview(redoBtn)
        rightStack.addArrangedSubview(makeVerticalSeparator())

        let scaleBtn = makePillButton(title: "1x", tooltip: tr("tool.downscale_1x"), action: #selector(handleToggleDownscale))
        downscaleButton = scaleBtn
        rightStack.addArrangedSubview(scaleBtn)

        let bdBtn = makeIconButton(symbolName: "sparkles.rectangle.stack", tooltip: tr("tool.backdrop"), action: #selector(handleToggleBackdropDrawer))
        backdropToggleButton = bdBtn
        rightStack.addArrangedSubview(bdBtn)

        let ocrBtn = makeIconButton(symbolName: "text.viewfinder", tooltip: tr("tool.ocr"), action: #selector(handleRunOCR))
        rightStack.addArrangedSubview(ocrBtn)

        if !hasPinCommit {
            let pinBtn = makeIconButton(symbolName: "pin", tooltip: "\(tr("tool.pin")) (⌘T)", action: #selector(handlePin))
            rightStack.addArrangedSubview(pinBtn)
        }

        let saveBtn = makeIconButton(symbolName: "square.and.arrow.down", tooltip: "\(tr("tool.save")) (⌘S)", action: #selector(handleSave))
        rightStack.addArrangedSubview(saveBtn)

        if hasPinCommit {
            let applyBtn = makeAccentButton(
                title: tr("common.done"),
                tooltip: "\(tr("common.done")) (Enter / ⌘T)",
                action: #selector(handleCommitToPin)
            )
            commitPinButton = applyBtn
            rightStack.addArrangedSubview(applyBtn)

            let copyBtn = makePillButton(
                title: tr("tool.copy"),
                tooltip: "\(tr("tool.copy")) (⌘C)",
                action: #selector(handleCopy)
            )
            rightStack.addArrangedSubview(copyBtn)
        } else {
            let copyBtn = makeAccentButton(
                title: tr("tool.copy"),
                tooltip: "\(tr("tool.copy")) (Enter / ⌘C)",
                action: #selector(handleCopy)
            )
            rightStack.addArrangedSubview(copyBtn)
        }

        let bottomSep = AdaptiveHairlineView()

        bar.addSubview(leftStack)
        bar.addSubview(rightStack)
        bar.addSubview(bottomSep)

        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 42),
            leftStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            rightStack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),
            bottomSep.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            bottomSep.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            bottomSep.heightAnchor.constraint(equalToConstant: 1)
        ])
        return bar
    }

    private func buildStyleAndZoomBar() -> NSView {
        let bar = NSVisualEffectView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.material = .headerView
        bar.blendingMode = .withinWindow
        bar.state = .followsWindowActiveState

        let subtleTint = AdaptiveTintOverlayView(tintColor: NSColor.labelColor.withAlphaComponent(0.025))
        bar.addSubview(subtleTint)

        let leftStack = NSStackView()
        leftStack.orientation = .horizontal
        leftStack.spacing = 6
        leftStack.alignment = .centerY
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        // Refined iOS 27 Color Swatches
        for (idx, swatchColor) in Self.paletteColors.enumerated() {
            let btn = EditorGlassButton(style: .swatch)
            btn.swatchColor = swatchColor
            btn.tag = idx
            btn.target = self
            btn.action = #selector(handleColorSwatchClicked(_:))
            btn.layer?.cornerRadius = 9
            let hex = ColorFormatter.format(swatchColor, as: .hex)
            let swatchLabel = trFormat("a11y.color_swatch", hex)
            btn.toolTip = swatchLabel
            btn.setAccessibilityLabel(swatchLabel)
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 18),
                btn.heightAnchor.constraint(equalToConstant: 18)
            ])
            colorSwatchButtons.append((swatchColor, btn))
            leftStack.addArrangedSubview(btn)
        }

        leftStack.addArrangedSubview(makeVerticalSeparator())

        // Stroke / Font Size Stepper
        let decBtn = makeSmallControlButton(title: "−", tooltip: tr("a11y.decrease_size"), action: #selector(handleDecreaseSize))
        let sizeLbl = NSTextField(labelWithString: "3 px")
        sizeLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sizeLbl.textColor = .labelColor
        sizeLbl.alignment = .center
        sizeLbl.translatesAutoresizingMaskIntoConstraints = false
        sizeLbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        strokeSizeLabel = sizeLbl
        let incBtn = makeSmallControlButton(title: "+", tooltip: tr("a11y.increase_size"), action: #selector(handleIncreaseSize))
        leftStack.addArrangedSubview(decBtn)
        leftStack.addArrangedSubview(sizeLbl)
        leftStack.addArrangedSubview(incBtn)

        // Fill Toggle
        let fillBtn = makePillButton(title: tr("tool.fill"), tooltip: tr("tool.fill_tooltip"), action: #selector(handleToggleFilled))
        filledToggleButton = fillBtn
        leftStack.addArrangedSubview(fillBtn)

        // Intensity Slider (for Mosaic / Blur / Spotlight / Curtain)
        let intStack = NSStackView()
        intStack.orientation = .horizontal
        intStack.spacing = 5
        intStack.alignment = .centerY
        let strengthLabelText = tr("tool.strength")
        let intTitle = NSTextField(labelWithString: strengthLabelText)
        intTitle.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        intTitle.textColor = .secondaryLabelColor
        let slider = NSSlider(value: activeIntensity, minValue: 0.1, maxValue: 0.95, target: self, action: #selector(handleIntensityChanged(_:)))
        slider.controlSize = .small
        slider.isContinuous = true
        slider.refusesFirstResponder = true
        slider.toolTip = strengthLabelText
        slider.setAccessibilityLabel(strengthLabelText)
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.widthAnchor.constraint(equalToConstant: 92).isActive = true
        intensitySlider = slider
        intStack.addArrangedSubview(intTitle)
        intStack.addArrangedSubview(slider)
        intensityContainer = intStack
        leftStack.addArrangedSubview(intStack)

        // Right Zoom Controls
        let rightStack = NSStackView()
        rightStack.orientation = .horizontal
        rightStack.spacing = 4
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        let zoomOutBtn = makeSmallControlButton(title: "−", tooltip: tr("a11y.zoom_out"), action: #selector(handleZoomOut))
        let zLbl = NSTextField(labelWithString: "100%")
        zLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        zLbl.textColor = .labelColor
        zLbl.alignment = .center
        zLbl.translatesAutoresizingMaskIntoConstraints = false
        zLbl.widthAnchor.constraint(equalToConstant: 44).isActive = true
        zoomLabel = zLbl
        let zoomInBtn = makeSmallControlButton(title: "+", tooltip: tr("a11y.zoom_in"), action: #selector(handleZoomIn))
        let fitBtn = makePillButton(
            title: tr("editor.fit_short"),
            tooltip: "\(tr("editor.zoom_fit")) (⌘0)",
            action: #selector(handleZoomFit)
        )
        let actualBtn = makePillButton(
            title: "100%",
            tooltip: "\(tr("editor.zoom_actual")) (⌘1)",
            action: #selector(handleZoomActual)
        )

        rightStack.addArrangedSubview(zoomOutBtn)
        rightStack.addArrangedSubview(zLbl)
        rightStack.addArrangedSubview(zoomInBtn)
        rightStack.addArrangedSubview(fitBtn)
        rightStack.addArrangedSubview(actualBtn)

        bar.addSubview(leftStack)
        bar.addSubview(rightStack)

        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 38),
            subtleTint.topAnchor.constraint(equalTo: bar.topAnchor),
            subtleTint.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            subtleTint.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            subtleTint.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            leftStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            rightStack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8)
        ])
        return bar
    }

    private func buildScrollingTrimBar(totalHeightPx: Int) -> NSView {
        let bar = NSVisualEffectView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.material = .headerView
        bar.blendingMode = .withinWindow
        bar.state = .followsWindowActiveState

        let topSep = AdaptiveHairlineView()
        let tintOverlay = AdaptiveTintOverlayView(tintColor: Self.liquidBlue.withAlphaComponent(0.06))
        bar.addSubview(tintOverlay)
        bar.addSubview(topSep)

        let maxTrim = Double(max(1, min(totalHeightPx / 2, totalHeightPx - 20)))

        let topLabelText = tr("editor.crop_top")
        let topTitle = NSTextField(labelWithString: topLabelText)
        topTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        topTitle.textColor = .labelColor
        let topSlider = NSSlider(value: 0, minValue: 0, maxValue: maxTrim, target: self, action: #selector(handleTrimSliderChanged(_:)))
        topSlider.controlSize = .small
        topSlider.isContinuous = true
        topSlider.toolTip = topLabelText
        topSlider.setAccessibilityLabel(topLabelText)
        topSlider.translatesAutoresizingMaskIntoConstraints = false
        topSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        let topPrefW = topSlider.widthAnchor.constraint(equalToConstant: 112)
        topPrefW.priority = .defaultHigh
        topPrefW.isActive = true
        let topVal = NSTextField(labelWithString: "0 px")
        topVal.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        topVal.textColor = .secondaryLabelColor
        topVal.alignment = .right
        topVal.translatesAutoresizingMaskIntoConstraints = false
        topVal.widthAnchor.constraint(equalToConstant: 48).isActive = true
        trimTopSlider = topSlider
        trimTopValueLabel = topVal

        let topDec10 = makeTrimStepButton(title: "-10", delta: -10, tooltip: "\(topLabelText) -10 px", action: #selector(handleFineTrimTop(_:)))
        let topDec1 = makeTrimStepButton(title: "-1", delta: -1, tooltip: "\(topLabelText) -1 px", action: #selector(handleFineTrimTop(_:)))
        let topInc1 = makeTrimStepButton(title: "+1", delta: 1, tooltip: "\(topLabelText) +1 px", action: #selector(handleFineTrimTop(_:)))
        let topInc10 = makeTrimStepButton(title: "+10", delta: 10, tooltip: "\(topLabelText) +10 px", action: #selector(handleFineTrimTop(_:)))

        let bottomLabelText = tr("editor.crop_bottom")
        let bottomTitle = NSTextField(labelWithString: bottomLabelText)
        bottomTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        bottomTitle.textColor = .labelColor
        let bottomSlider = NSSlider(value: 0, minValue: 0, maxValue: maxTrim, target: self, action: #selector(handleTrimSliderChanged(_:)))
        bottomSlider.controlSize = .small
        bottomSlider.isContinuous = true
        bottomSlider.toolTip = bottomLabelText
        bottomSlider.setAccessibilityLabel(bottomLabelText)
        bottomSlider.translatesAutoresizingMaskIntoConstraints = false
        bottomSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        let bottomPrefW = bottomSlider.widthAnchor.constraint(equalToConstant: 112)
        bottomPrefW.priority = .defaultHigh
        bottomPrefW.isActive = true
        let bottomVal = NSTextField(labelWithString: "0 px")
        bottomVal.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        bottomVal.textColor = .secondaryLabelColor
        bottomVal.alignment = .right
        bottomVal.translatesAutoresizingMaskIntoConstraints = false
        bottomVal.widthAnchor.constraint(equalToConstant: 48).isActive = true
        trimBottomSlider = bottomSlider
        trimBottomValueLabel = bottomVal

        let botDec10 = makeTrimStepButton(title: "-10", delta: -10, tooltip: "\(bottomLabelText) -10 px", action: #selector(handleFineTrimBottom(_:)))
        let botDec1 = makeTrimStepButton(title: "-1", delta: -1, tooltip: "\(bottomLabelText) -1 px", action: #selector(handleFineTrimBottom(_:)))
        let botInc1 = makeTrimStepButton(title: "+1", delta: 1, tooltip: "\(bottomLabelText) +1 px", action: #selector(handleFineTrimBottom(_:)))
        let botInc10 = makeTrimStepButton(title: "+10", delta: 10, tooltip: "\(bottomLabelText) +10 px", action: #selector(handleFineTrimBottom(_:)))

        let resetBtn = makePillButton(
            title: tr("common.reset"),
            tooltip: tr("editor.trim.reset"),
            action: #selector(handleResetTrim)
        )

        let stack = NSStackView(views: [
            topTitle, topDec10, topDec1, topSlider, topInc1, topInc10, topVal,
            makeVerticalSeparator(),
            bottomTitle, botDec10, botDec1, bottomSlider, botInc1, botInc10, bottomVal,
            resetBtn
        ])
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)

        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 36),
            tintOverlay.topAnchor.constraint(equalTo: bar.topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            topSep.topAnchor.constraint(equalTo: bar.topAnchor),
            topSep.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            topSep.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            topSep.heightAnchor.constraint(equalToConstant: 1),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    private func buildBackdropDrawer() -> NSView {
        let drawer = NSVisualEffectView()
        drawer.translatesAutoresizingMaskIntoConstraints = false
        drawer.material = .sidebar
        drawer.blendingMode = .withinWindow
        drawer.state = .followsWindowActiveState

        let leadingHairline = AdaptiveHairlineView()
        drawer.addSubview(leadingHairline)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Header + Enable Switch
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        let titleText = tr("backdrop.title")
        let titleLbl = NSTextField(labelWithString: titleText)
        titleLbl.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLbl.textColor = .labelColor
        let sw = NSSwitch()
        sw.state = backdropStyle.enabled ? .on : .off
        sw.target = self
        sw.action = #selector(handleBackdropSwitchChanged(_:))
        sw.toolTip = titleText
        sw.setAccessibilityLabel(titleText)
        backdropEnableSwitch = sw
        headerRow.addArrangedSubview(titleLbl)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)
        headerRow.addArrangedSubview(sw)
        stack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Preset Swatches
        let presetTitle = NSTextField(labelWithString: tr("backdrop.preset"))
        presetTitle.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        presetTitle.textColor = .secondaryLabelColor
        stack.addArrangedSubview(presetTitle)

        let presetRow = NSStackView()
        presetRow.orientation = .horizontal
        presetRow.spacing = 8
        for (idx, preset) in BackdropStyle.presets.enumerated() {
            let btn = EditorGlassButton(style: .backdropPreset)
            btn.tag = idx
            btn.target = self
            btn.action = #selector(handleBackdropPresetClicked(_:))
            btn.configurePresetGradient(
                startColor: AnnotationCanvasRenderer.cgColor(from: preset.startColor),
                endColor: AnnotationCanvasRenderer.cgColor(from: preset.endColor)
            )
            btn.layer?.cornerRadius = 7
            let localizedName = localizedBackdropPresetName(for: preset.presetId)
            btn.toolTip = localizedName
            btn.setAccessibilityLabel(localizedName)
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 36),
                btn.heightAnchor.constraint(equalToConstant: 26)
            ])
            backdropPresetButtons.append((preset, btn))
            presetRow.addArrangedSubview(btn)
        }
        stack.addArrangedSubview(presetRow)

        // Sliders
        let (padRow, padSlider, padLbl) = makeDrawerSliderRow(
            title: tr("backdrop.padding"),
            value: backdropStyle.padding,
            min: 0,
            max: 160,
            unit: "pt",
            action: #selector(handleBackdropParamChanged(_:))
        )
        backdropPaddingSlider = padSlider
        backdropPaddingLabel = padLbl
        stack.addArrangedSubview(padRow)
        padRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let (radRow, radSlider, radLbl) = makeDrawerSliderRow(
            title: tr("backdrop.corner_radius"),
            value: backdropStyle.cornerRadius,
            min: 0,
            max: 48,
            unit: "pt",
            action: #selector(handleBackdropParamChanged(_:))
        )
        backdropRadiusSlider = radSlider
        backdropRadiusLabel = radLbl
        stack.addArrangedSubview(radRow)
        radRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let (shdRow, shdSlider, shdLbl) = makeDrawerSliderRow(
            title: tr("backdrop.shadow"),
            value: backdropStyle.shadowRadius,
            min: 0,
            max: 64,
            unit: "pt",
            action: #selector(handleBackdropParamChanged(_:))
        )
        backdropShadowSlider = shdSlider
        backdropShadowLabel = shdLbl
        stack.addArrangedSubview(shdRow)
        shdRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let (opRow, opSlider, opLbl) = makeDrawerSliderRow(
            title: tr("backdrop.shadow_opacity"),
            value: backdropStyle.shadowOpacity * 100.0,
            min: 0,
            max: 85,
            unit: "%",
            action: #selector(handleBackdropParamChanged(_:))
        )
        backdropOpacitySlider = opSlider
        backdropOpacityLabel = opLbl
        stack.addArrangedSubview(opRow)
        opRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let (angRow, angSlider, angLbl) = makeDrawerSliderRow(
            title: tr("backdrop.angle"),
            value: backdropStyle.angleDegrees,
            min: 0,
            max: 360,
            unit: "°",
            action: #selector(handleBackdropParamChanged(_:))
        )
        backdropAngleSlider = angSlider
        backdropAngleLabel = angLbl
        stack.addArrangedSubview(angRow)
        angRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        drawer.clipsToBounds = true
        drawer.addSubview(stack)
        // Lower trailing priority so collapsing `drawerWidth` to 0 never triggers Auto Layout constraint conflicts or state dumps.
        let stackTrailing = stack.trailingAnchor.constraint(equalTo: drawer.trailingAnchor, constant: -14)
        stackTrailing.priority = NSLayoutConstraint.Priority(749)
        let stackNominalWidth = stack.widthAnchor.constraint(equalToConstant: 219)
        stackNominalWidth.priority = NSLayoutConstraint.Priority(748)
        NSLayoutConstraint.activate([
            leadingHairline.topAnchor.constraint(equalTo: drawer.topAnchor),
            leadingHairline.bottomAnchor.constraint(equalTo: drawer.bottomAnchor),
            leadingHairline.leadingAnchor.constraint(equalTo: drawer.leadingAnchor),
            leadingHairline.widthAnchor.constraint(equalToConstant: 1),
            stack.topAnchor.constraint(equalTo: drawer.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: drawer.leadingAnchor, constant: 15),
            stackTrailing,
            stackNominalWidth
        ])
        return drawer
    }

    // MARK: - Rendering & Canvas Sync

    private var contentLogicalSize: CGSize {
        guard let img = trimmedBaseImage, let req = currentRequest else { return .zero }
        return CGSize(
            width: Double(img.width) / req.captureScale,
            height: Double(img.height) / req.captureScale
        )
    }

    private func rebuildUnderlayAndRefreshCanvas(
        intensityPreviewOverride: (id: UUID, intensity: Double)? = nil
    ) {
        guard let baseImg = trimmedBaseImage, let req = currentRequest else { return }
        let logical = contentLogicalSize

        // Pre-render ONLY content (base + pixel-mutating/spotlight elements, WITHOUT backdrop) into cached underlay;
        // Backdrop gradient/shadow/rounded clip run live at 120Hz on GPU in `EditorUnderlayLayerView`,
        // and vector elements draw live on top.
        var underlayElements = document.elements.filter {
            AnnotationCanvasRenderer.isPixelMutatingKind($0.kind) || $0.kind == .spotlight
        }
        if let override = intensityPreviewOverride,
           let idx = underlayElements.firstIndex(where: { $0.id == override.id }) {
            underlayElements[idx].intensity = override.intensity
        }

        if underlayElements.isEmpty {
            // Zero-copy fast path even when Backdrop is enabled!
            cachedUnderlayImage = baseImg
        } else {
            cachedUnderlayImage = AnnotationCanvasRenderer.render(
                baseImage: baseImg,
                logicalSize: logical,
                captureScale: req.captureScale,
                elements: underlayElements,
                backdrop: nil,
                downscaleTo1x: false
            )
        }

        syncCanvasView()
        updateWindowTitle()
    }

    private func syncCanvasView() {
        guard let canvas = canvasView, let req = currentRequest else { return }
        let logical = contentLogicalSize
        let pad = backdropStyle.enabled ? CGFloat(max(0.0, backdropStyle.padding)) : 0.0
        let totalLogical = CGSize(width: logical.width + pad * 2, height: logical.height + pad * 2)

        canvas.underlayImage = cachedUnderlayImage
        canvas.backdropStyle = backdropStyle
        canvas.contentLogicalSize = logical
        canvas.contentOffset = CGPoint(x: pad, y: pad)
        canvas.backdropCornerRadius = backdropStyle.enabled ? CGFloat(max(0.0, backdropStyle.cornerRadius)) : 0.0
        canvas.captureScale = req.captureScale
        canvas.zoomScale = zoomScale
        canvas.document = document
        canvas.activeTool = activeTool
        canvas.activeColor = activeColor
        canvas.activeStrokeWidth = activeStrokeWidth
        canvas.activeFontSize = activeFontSize
        canvas.activeFilled = activeFilled
        canvas.activeIntensity = activeIntensity
        canvas.languageOverride = currentConfig.languageOverride

        let scaledSize = NSSize(
            width: max(1, (totalLogical.width * zoomScale).rounded()),
            height: max(1, (totalLogical.height * zoomScale).rounded())
        )
        canvas.setFrameSize(scaledSize)
        canvas.syncUnderlayPresentation()
        window?.invalidateCursorRects(for: canvas)
        canvas.refreshCanvasDisplay()
    }

    private func renderFinalExportImage() -> CGImage? {
        canvasView?.commitActiveTextIfNeeded()
        flushPendingTrimIfNeeded()
        guard let baseImg = trimmedBaseImage, let req = currentRequest else { return nil }
        return AnnotationCanvasRenderer.render(
            baseImage: baseImg,
            logicalSize: contentLogicalSize,
            captureScale: req.captureScale,
            elements: document.elements,
            backdrop: backdropStyle.enabled ? backdropStyle : nil,
            downscaleTo1x: downscaleTo1x
        )
    }

    private func buildPinPayload() -> (baseImage: CGImage, outputScale: Double, annotations: [AnnotationElement], clearsSourceRect: Bool)? {
        canvasView?.commitActiveTextIfNeeded()
        flushPendingTrimIfNeeded()
        guard let baseImg = trimmedBaseImage, let req = currentRequest else { return nil }

        let targetScale = (downscaleTo1x && req.captureScale > 1.0) ? 1.0 : req.captureScale

        if backdropStyle.enabled {
            guard let renderedWithBackdrop = AnnotationCanvasRenderer.render(
                baseImage: baseImg,
                logicalSize: contentLogicalSize,
                captureScale: req.captureScale,
                elements: document.elements,
                backdrop: backdropStyle,
                downscaleTo1x: downscaleTo1x
            ) else {
                return nil
            }
            return (renderedWithBackdrop, targetScale, [], true)
        }

        let baseForPin: CGImage
        let outputScale: Double
        if downscaleTo1x && req.captureScale > 1.0,
           let downscaled = AnnotationCanvasRenderer.render(
               baseImage: baseImg,
               logicalSize: contentLogicalSize,
               captureScale: req.captureScale,
               elements: [],
               backdrop: nil,
               downscaleTo1x: true
           ) {
            baseForPin = downscaled
            outputScale = 1.0
        } else {
            baseForPin = baseImg
            outputScale = req.captureScale
        }

        let clearsSourceRect = req.isScrollingResult || appliedTrimTopPixels > 0 || appliedTrimBottomPixels > 0
        return (baseForPin, outputScale, document.elements, clearsSourceRect)
    }

    private func fitCanvasToViewport() {
        guard let scroll = scrollView else { return }
        let logical = contentLogicalSize
        let pad = backdropStyle.enabled ? CGFloat(max(0.0, backdropStyle.padding)) : 0.0
        let totalW = max(1, logical.width + pad * 2)
        let totalH = max(1, logical.height + pad * 2)

        let viewport = scroll.contentView.bounds.size
        guard viewport.width > 40, viewport.height > 40 else {
            zoomScale = 1.0
            syncCanvasView()
            updateZoomLabel()
            return
        }

        let availW = viewport.width - 32
        let availH = viewport.height - 32

        // For tall scrolling screenshots, fit width cleanly so user can scroll vertically at readable scale.
        let isVeryTall = totalH > totalW * 2.2
        let targetZoom: CGFloat
        if isVeryTall {
            targetZoom = min(1.0, availW / totalW)
        } else {
            targetZoom = min(1.0, min(availW / totalW, availH / totalH))
        }
        zoomScale = max(0.1, min(4.0, targetZoom))
        syncCanvasView()
        updateZoomLabel()
    }

    // MARK: - Actions

    private func selectTool(_ kind: AnnotationToolKind) {
        canvasView?.commitActiveTextIfNeeded()
        activeTool = kind
        updateToolbarState()
        syncCanvasView()
    }

    @objc private func handleToolButtonClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let kind = AnnotationToolKind(rawValue: raw) else { return }
        selectTool(kind)
    }

    @objc private func handleColorSwatchClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.paletteColors.count else { return }
        activeColor = Self.paletteColors[sender.tag]
        canvasView?.syncActiveTextEditorStyle(color: activeColor)
        if let selectedID = document.selectedID, document.setColor(id: selectedID, color: activeColor) {
            rebuildUnderlayAndRefreshCanvas()
        } else {
            syncCanvasView()
        }
        updateToolbarState()
    }

    @objc private func handleDecreaseSize() {
        adjustSize(delta: -1)
    }

    @objc private func handleIncreaseSize() {
        adjustSize(delta: 1)
    }

    private func adjustSize(delta: Double) {
        let editingText = canvasView?.isEditingInlineText == true
        if editingText || activeTool == .text || activeTool == .stepCounter || document.selectedElement?.kind == .text || document.selectedElement?.kind == .stepCounter {
            let baseSize = editingText ? (canvasView?.currentInlineTextFontSize ?? activeFontSize) : activeFontSize
            activeFontSize = min(96.0, max(10.0, baseSize + delta * 2.0))
            canvasView?.syncActiveTextEditorStyle(fontSize: activeFontSize)
            if let id = document.selectedID, !editingText {
                document.setFontSize(id: id, size: activeFontSize)
            }
        } else {
            activeStrokeWidth = min(32.0, max(1.0, activeStrokeWidth + delta))
            if let id = document.selectedID {
                document.setStrokeWidth(id: id, width: activeStrokeWidth)
            }
        }
        updateToolbarState()
        syncCanvasView()
    }

    @objc private func handleToggleFilled() {
        activeFilled.toggle()
        canvasView?.syncActiveTextEditorStyle(filled: activeFilled)
        if var selected = document.selectedElement,
           (selected.kind == .rectangle || selected.kind == .ellipse || selected.kind == .text) {
            selected.filled = activeFilled
            document.update(selected)
        }
        updateToolbarState()
        syncCanvasView()
    }

    @objc private func handleIntensityChanged(_ sender: NSSlider) {
        activeIntensity = min(0.95, max(0.1, sender.doubleValue))
        let eventType = NSApp.currentEvent?.type
        let isDragging = (eventType == .leftMouseDragged || eventType == .leftMouseDown)

        if let id = document.selectedID,
           let el = document.element(id: id),
           (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
            if isDragging {
                let previewIntensity = activeIntensity
                intensityPreviewTask?.cancel()
                intensityPreviewTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 33_000_000)
                    guard let self, !Task.isCancelled else { return }
                    self.rebuildUnderlayAndRefreshCanvas(intensityPreviewOverride: (id: id, intensity: previewIntensity))
                }
                return
            }

            // Gesture ended (mouse-up or discrete step): push ONLY ONE Undo entry and render final underlay.
            intensityPreviewTask?.cancel()
            intensityPreviewTask = nil
            _ = document.setIntensity(id: id, intensity: activeIntensity)
            rebuildUnderlayAndRefreshCanvas()
            updateToolbarState()
            return
        }

        syncCanvasView()
    }

    @objc private func handleUndo() {
        canvasView?.commitActiveTextIfNeeded()
        if document.undo() {
            rebuildUnderlayAndRefreshCanvas()
            updateToolbarState()
        }
    }

    @objc private func handleRedo() {
        canvasView?.commitActiveTextIfNeeded()
        if document.redo() {
            rebuildUnderlayAndRefreshCanvas()
            updateToolbarState()
        }
    }

    @objc private func handleToggleDownscale() {
        downscaleTo1x.toggle()
        updateToolbarState()
        updateWindowTitle()
    }

    @objc private func handleToggleBackdropDrawer() {
        isBackdropDrawerVisible.toggle()
        backdropDrawerView?.isHidden = !isBackdropDrawerVisible
        backdropDrawerWidthConstraint?.constant = isBackdropDrawerVisible ? 248 : 0
        if isBackdropDrawerVisible && !backdropStyle.enabled {
            backdropStyle.enabled = true
            backdropEnableSwitch?.state = .on
            syncCanvasView()
            updateWindowTitle()
        }
        updateToolbarState()
    }

    @objc private func handleBackdropSwitchChanged(_ sender: NSSwitch) {
        backdropStyle.enabled = (sender.state == .on)
        syncCanvasView()
        updateWindowTitle()
        updateToolbarState()
    }

    @objc private func handleBackdropPresetClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < BackdropStyle.presets.count else { return }
        let preset = BackdropStyle.presets[sender.tag]
        backdropStyle.enabled = true
        backdropStyle.presetId = preset.presetId
        backdropStyle.startColor = preset.startColor
        backdropStyle.endColor = preset.endColor
        backdropStyle.angleDegrees = preset.angleDegrees
        backdropEnableSwitch?.state = .on
        backdropAngleSlider?.doubleValue = preset.angleDegrees
        backdropAngleLabel?.stringValue = "\(Int(preset.angleDegrees.rounded()))°"
        syncCanvasView()
        updateWindowTitle()
        updateToolbarState()
    }

    @objc private func handleBackdropParamChanged(_ sender: NSSlider) {
        if let s = backdropPaddingSlider {
            backdropStyle.padding = s.doubleValue.rounded()
            backdropPaddingLabel?.stringValue = "\(Int(backdropStyle.padding)) pt"
        }
        if let s = backdropRadiusSlider {
            backdropStyle.cornerRadius = s.doubleValue.rounded()
            backdropRadiusLabel?.stringValue = "\(Int(backdropStyle.cornerRadius)) pt"
        }
        if let s = backdropShadowSlider {
            backdropStyle.shadowRadius = s.doubleValue.rounded()
            backdropShadowLabel?.stringValue = "\(Int(backdropStyle.shadowRadius)) pt"
        }
        if let s = backdropOpacitySlider {
            backdropStyle.shadowOpacity = s.doubleValue / 100.0
            backdropOpacityLabel?.stringValue = "\(Int(s.doubleValue.rounded()))%"
        }
        if let s = backdropAngleSlider {
            backdropStyle.angleDegrees = s.doubleValue.rounded()
            backdropAngleLabel?.stringValue = "\(Int(backdropStyle.angleDegrees))°"
        }
        if !backdropStyle.enabled {
            backdropStyle.enabled = true
            backdropEnableSwitch?.state = .on
        }

        // Pure GPU live update (<0.05 ms) — never re-runs pixel filters or rasterizes Backdrop on CPU/GPU!
        syncCanvasView()
        updateWindowTitle()
        updateToolbarState()
    }

    @objc private func handleTrimSliderChanged(_ sender: NSSlider) {
        guard let original = currentRequest?.image, let req = currentRequest else { return }
        var top = max(0, Int((trimTopSlider?.doubleValue ?? 0).rounded()))
        var bottom = max(0, Int((trimBottomSlider?.doubleValue ?? 0).rounded()))
        let maxSum = max(0, original.height - 20)
        if top + bottom > maxSum {
            if sender === trimTopSlider {
                top = max(0, maxSum - bottom)
                trimTopSlider?.doubleValue = Double(top)
            } else {
                bottom = max(0, maxSum - top)
                trimBottomSlider?.doubleValue = Double(bottom)
            }
        }
        trimTopPixels = top
        trimBottomPixels = bottom
        trimTopValueLabel?.stringValue = "\(top) px"
        trimBottomValueLabel?.stringValue = "\(bottom) px"

        let eventType = NSApp.currentEvent?.type
        let isDragging = (eventType == .leftMouseDragged || eventType == .leftMouseDown)
        if isDragging {
            isTrimDragging = true
            // Draw lightweight horizontal dashed crop guide lines at 60/120Hz without re-slicing or re-rendering underlay!
            let topGuideLogical = max(0, CGFloat(top - appliedTrimTopPixels) / CGFloat(req.captureScale))
            let bottomGuideLogical = max(0, CGFloat(bottom - appliedTrimBottomPixels) / CGFloat(req.captureScale))
            canvasView?.showTrimGuides = true
            canvasView?.trimPreviewTopLogical = topGuideLogical
            canvasView?.trimPreviewBottomLogical = bottomGuideLogical
            canvasView?.refreshCanvasDisplay()
        } else {
            applyCommittedTrim()
        }
    }

    @objc private func handleFineTrimTop(_ sender: NSButton) {
        adjustTrim(topDelta: sender.tag, bottomDelta: 0)
    }

    @objc private func handleFineTrimBottom(_ sender: NSButton) {
        adjustTrim(topDelta: 0, bottomDelta: sender.tag)
    }

    private func adjustTrim(topDelta: Int, bottomDelta: Int) {
        guard let original = currentRequest?.image else { return }
        let maxEach = max(1, min(original.height / 2, original.height - 20))
        let maxSum = max(0, original.height - 20)

        var nextTop = max(0, min(maxEach, trimTopPixels + topDelta))
        var nextBottom = max(0, min(maxEach, trimBottomPixels + bottomDelta))
        if nextTop + nextBottom > maxSum {
            if topDelta != 0 {
                nextTop = max(0, maxSum - nextBottom)
            } else {
                nextBottom = max(0, maxSum - nextTop)
            }
        }

        trimTopPixels = nextTop
        trimBottomPixels = nextBottom
        trimTopSlider?.doubleValue = Double(nextTop)
        trimBottomSlider?.doubleValue = Double(nextBottom)
        trimTopValueLabel?.stringValue = "\(nextTop) px"
        trimBottomValueLabel?.stringValue = "\(nextBottom) px"
        applyCommittedTrim()
    }

    @objc private func handleResetTrim() {
        trimTopPixels = 0
        trimBottomPixels = 0
        trimTopSlider?.doubleValue = 0
        trimBottomSlider?.doubleValue = 0
        trimTopValueLabel?.stringValue = "0 px"
        trimBottomValueLabel?.stringValue = "0 px"
        applyCommittedTrim()
    }

    private func flushPendingTrimIfNeeded() {
        if isTrimDragging || trimTopPixels != appliedTrimTopPixels || trimBottomPixels != appliedTrimBottomPixels {
            applyCommittedTrim()
        }
    }

    private func applyCommittedTrim() {
        guard let original = currentRequest?.image, let req = currentRequest else { return }
        let deltaTopPx = trimTopPixels - appliedTrimTopPixels
        let didChange = (trimTopPixels != appliedTrimTopPixels) || (trimBottomPixels != appliedTrimBottomPixels)

        isTrimDragging = false
        canvasView?.showTrimGuides = false
        canvasView?.trimPreviewTopLogical = 0
        canvasView?.trimPreviewBottomLogical = 0

        guard didChange else {
            canvasView?.refreshCanvasDisplay()
            return
        }

        // Keep annotations pixel-aligned with image content when top trim shifts the canvas origin (without Undo spam).
        if deltaTopPx != 0 && !document.elements.isEmpty {
            let dy = -Double(deltaTopPx) / req.captureScale
            let prevSelected = document.selectedID
            let shifted = document.elements.map { el -> AnnotationElement in
                var copy = el
                copy.rect = el.rect.offsetBy(dx: 0, dy: dy)
                copy.startPoint = el.startPoint.offset(dx: 0, dy: dy)
                copy.endPoint = el.endPoint.offset(dx: 0, dy: dy)
                if !el.points.isEmpty {
                    copy.points = el.points.map { $0.offset(dx: 0, dy: dy) }
                }
                return copy
            }
            document = AnnotationDocument(elements: shifted)
            document.selectedID = prevSelected
        }

        appliedTrimTopPixels = trimTopPixels
        appliedTrimBottomPixels = trimBottomPixels
        trimmedBaseImage = AnnotationCanvasRenderer.trimVertical(
            image: original,
            trimTopPixels: appliedTrimTopPixels,
            trimBottomPixels: appliedTrimBottomPixels
        ) ?? original
        rebuildUnderlayAndRefreshCanvas()
        updateToolbarState()
    }

    @objc private func handleZoomIn() {
        zoomScale = min(6.0, zoomScale * 1.25)
        syncCanvasView()
        updateZoomLabel()
    }

    @objc private func handleZoomOut() {
        zoomScale = max(0.1, zoomScale / 1.25)
        syncCanvasView()
        updateZoomLabel()
    }

    @objc private func handleZoomFit() {
        fitCanvasToViewport()
    }

    @objc private func handleZoomActual() {
        zoomScale = 1.0
        syncCanvasView()
        updateZoomLabel()
    }

    @objc private func handleRunOCR() {
        guard let rendered = renderFinalExportImage(), let callback = onRunOCR else { return }
        Task { [weak self] in
            guard self != nil else { return }
            await callback(rendered)
        }
    }

    @objc private func handleCopy() {
        guard let rendered = renderFinalExportImage() else {
            onShowToast?(tr("editor.export.copy_failed"))
            return
        }
        let baseScale = currentRequest?.captureScale ?? 1.0
        let outputScale = (downscaleTo1x && baseScale > 1.0) ? 1.0 : baseScale
        let ok = ExportService.copyToClipboard(image: rendered, scale: outputScale)
        ExportService.autoArchiveInBackgroundIfEnabled(
            image: rendered,
            config: currentConfig,
            appName: currentRequest?.sourceAppName
        )
        if ok {
            onShowToast?(tr("editor.export.copied"))
        } else {
            onShowToast?(tr("editor.export.copy_failed"))
        }
    }

    @objc private func handleSave() {
        guard let rendered = renderFinalExportImage() else { return }
        let suggested = FileNameTemplate.resolve(
            template: currentConfig.fileNameTemplate,
            date: Date(),
            width: rendered.width,
            height: rendered.height,
            appName: currentRequest?.sourceAppName,
            format: currentConfig.exportFormat
        )
        if let savedURL = ExportService.saveWithPanel(
            image: rendered,
            suggestedFileName: suggested,
            format: currentConfig.exportFormat,
            jpegQuality: currentConfig.jpegQuality,
            parentWindow: window
        ) {
            let msg = trFormat("editor.export.saved", savedURL.lastPathComponent)
            onShowToast?(msg)
        }
    }

    @objc private func handlePin() {
        // When editing an existing Pin, ⌘T commits back to that Pin instead of spawning a duplicate!
        if currentRequest?.onCommitEdits != nil {
            handleCommitToPin()
            return
        }
        guard let req = currentRequest, let payload = buildPinPayload() else { return }
        let pinSourceRect: DisplayGlobalRect? = payload.clearsSourceRect ? nil : req.sourceGlobalRect
        onPin?(payload.baseImage, pinSourceRect, req.sourceDisplayID, payload.outputScale, payload.annotations)
        close()
    }

    @objc private func handleCommitToPin() {
        guard let commit = currentRequest?.onCommitEdits, let payload = buildPinPayload() else { return }
        commit(payload.baseImage, payload.outputScale, payload.annotations, payload.clearsSourceRect)
        close()
    }

    // MARK: - Keyboard Handling (IME-Safe, Zero Sendable Warning)

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] event in
            if event.type == .leftMouseUp {
                MainActor.assumeIsolated {
                    if let self, let win = self.window, event.windowNumber == win.windowNumber {
                        let now = ProcessInfo.processInfo.systemUptime
                        self.lastPointerUpUptime = now
                        (win as? EditorHostWindow)?.lastPointerUpUptime = now
                    }
                }
                return event
            }
            let snapshot = KeyEventSnapshot(
                windowNumber: event.windowNumber,
                keyCode: event.keyCode,
                modifierRawValue: event.modifierFlags.rawValue,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            )
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self, let win = self.window else { return false }
                let matchesWindow = (snapshot.windowNumber == win.windowNumber) || win.isKeyWindow
                if matchesWindow,
                   !(win.firstResponder is NSTextView),
                   SyntheticKeyEventFilter.shouldSwallow(event: event, lastPointerUpUptime: self.lastPointerUpUptime) {
                    return true
                }
                return self.handleLocalKeyEvent(snapshot)
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func handleLocalKeyEvent(_ snapshot: KeyEventSnapshot) -> Bool {
        guard let win = window, snapshot.windowNumber == win.windowNumber else { return false }

        // IME safety: never steal keys while inline text field is composing or active.
        if let textView = win.firstResponder as? NSTextView {
            if textView.hasMarkedText() {
                return false
            }
            return false
        }

        // Mask strictly to command/option/control/shift so Caps Lock & Numpad flags never break shortcuts.
        let mods = NSEvent.ModifierFlags(rawValue: snapshot.modifierRawValue).intersection(Self.relevantModifiers)
        let chars = snapshot.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods == .command {
            switch chars {
            case "z":
                handleUndo()
                return true
            case "c":
                handleCopy()
                return true
            case "s":
                handleSave()
                return true
            case "t":
                handlePin()
                return true
            case "0":
                handleZoomFit()
                return true
            case "1":
                handleZoomActual()
                return true
            case "=", "+":
                handleZoomIn()
                return true
            case "-":
                handleZoomOut()
                return true
            default:
                break
            }
        } else if mods == [.command, .shift] && chars == "z" {
            handleRedo()
            return true
        }

        switch snapshot.keyCode {
        case 51, 117: // Backspace / Forward Delete
            if let id = document.selectedID, document.remove(id: id) {
                rebuildUnderlayAndRefreshCanvas()
                updateToolbarState()
                return true
            }
        case 36, 76: // Return / Numpad Enter
            if mods.isEmpty {
                if currentRequest?.onCommitEdits != nil {
                    handleCommitToPin()
                } else {
                    handleCopy()
                }
                return true
            }
        case 53: // Escape
            if document.selectedID != nil {
                document.selectedID = nil
                syncCanvasView()
                return true
            }
            close()
            return true
        case 123, 124, 125, 126: // Arrow keys nudge selected annotation (1px / ⇧ 10px)
            if (mods.isEmpty || mods == .shift), let id = document.selectedID {
                let scale = max(1.0, currentRequest?.captureScale ?? 1.0)
                let stepLogical = (mods.contains(.shift) ? 10.0 : 1.0) / scale
                let dx: Double
                let dy: Double
                switch snapshot.keyCode {
                case 123: dx = -stepLogical; dy = 0
                case 124: dx = stepLogical; dy = 0
                case 126: dx = 0; dy = -stepLogical
                case 125: dx = 0; dy = stepLogical
                default: dx = 0; dy = 0
                }
                if document.move(id: id, dx: dx, dy: dy) {
                    if let el = document.element(id: id),
                       (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
                        rebuildUnderlayAndRefreshCanvas()
                    } else {
                        syncCanvasView()
                    }
                    updateToolbarState()
                    return true
                }
            }
        default:
            break
        }

        // Single-key tool shortcuts (when not editing text and no modifiers held).
        if mods.isEmpty {
            let shortcutTool: AnnotationToolKind?
            switch chars {
            case "v": shortcutTool = .select
            case "t": shortcutTool = .text
            case "r": shortcutTool = .ruler
            case "1": shortcutTool = .rectangle
            case "2": shortcutTool = .ellipse
            case "3": shortcutTool = .line
            case "4": shortcutTool = .arrow
            case "5": shortcutTool = .freehand
            case "6": shortcutTool = .highlighter
            case "7": shortcutTool = .text
            case "8": shortcutTool = .stepCounter
            case "9": shortcutTool = .mosaic
            case "0": shortcutTool = .gaussianBlur
            default: shortcutTool = nil
            }
            if let kind = shortcutTool {
                selectTool(kind)
                return true
            }
        }

        // Option + 1..9 adjusts intensity for mosaic / blur / spotlight / curtain.
        if mods == .option, let digit = Int(chars), digit >= 1, digit <= 9 {
            activeIntensity = Double(digit) / 10.0
            intensitySlider?.doubleValue = activeIntensity
            if let id = document.selectedID,
               let el = document.element(id: id),
               (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
                if document.setIntensity(id: id, intensity: activeIntensity) {
                    rebuildUnderlayAndRefreshCanvas()
                }
            }
            updateToolbarState()
            return true
        }

        return false
    }

    // MARK: - Helpers

    private func updateToolbarState() {
        for (kind, btn) in toolButtons {
            btn.isActiveState = (kind == activeTool)
        }

        for (color, btn) in colorSwatchButtons {
            btn.isActiveState = (color == activeColor)
        }

        let isTextMode = activeTool == .text || activeTool == .stepCounter || canvasView?.isEditingInlineText == true
        strokeSizeLabel?.stringValue = isTextMode
            ? "\(Int(activeFontSize.rounded())) pt"
            : "\(Int(activeStrokeWidth.rounded())) px"

        filledToggleButton?.isActiveState = activeFilled
        downscaleButton?.isActiveState = downscaleTo1x
        backdropToggleButton?.isActiveState = isBackdropDrawerVisible || backdropStyle.enabled

        let showIntensity = AnnotationCanvasRenderer.isPixelMutatingKind(activeTool) || activeTool == .spotlight
        intensityContainer?.isHidden = !showIntensity
        intensitySlider?.doubleValue = activeIntensity

        undoButton?.isEnabled = document.canUndo
        redoButton?.isEnabled = document.canRedo

        for (preset, btn) in backdropPresetButtons {
            btn.isActiveState = backdropStyle.enabled && backdropStyle.presetId == preset.presetId
        }
    }

    private func updateZoomLabel() {
        zoomLabel?.stringValue = "\(Int((zoomScale * 100.0).rounded()))%"
    }

    private func updateWindowTitle() {
        guard let win = window, let img = trimmedBaseImage, let req = currentRequest else { return }
        let baseTitle = tr("editor.window_title")
        let plan = DownscalePlanner.planWithBackdrop(
            sourceWidthPx: img.width,
            sourceHeightPx: img.height,
            captureScale: req.captureScale,
            downscaleRetinaTo1x: downscaleTo1x,
            backdrop: backdropStyle
        )
        let suffix = downscaleTo1x ? " · 1x" : ""
        win.title = "\(baseTitle) — \(plan.targetPixelSize.width) × \(plan.targetPixelSize.height) px\(suffix)"
    }

    private func applyAppearance(_ mode: AppAppearanceMode, to window: NSWindow) {
        switch mode {
        case .system:
            window.appearance = nil
        case .light:
            window.appearance = NSAppearance(named: .aqua)
        case .dark:
            window.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func makeIconButton(symbolName: String, tooltip: String, action: Selector) -> EditorGlassButton {
        let btn = EditorGlassButton(style: .icon)
        btn.layer?.cornerRadius = 7.5
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.target = self
        btn.action = action
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?.withSymbolConfiguration(config)
        btn.imagePosition = .imageOnly
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 26),
            btn.heightAnchor.constraint(equalToConstant: 26)
        ])
        return btn
    }

    private func makePillButton(title: String, tooltip: String, action: Selector) -> EditorGlassButton {
        let btn = EditorGlassButton(style: .pill, horizontalPadding: 9)
        btn.configureTitle(title, font: NSFont.systemFont(ofSize: 11, weight: .semibold))
        btn.target = self
        btn.action = action
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 8
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 24),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 34)
        ])
        return btn
    }

    private func makeAccentButton(title: String, tooltip: String, action: Selector) -> EditorGlassButton {
        let btn = EditorGlassButton(style: .accent, horizontalPadding: 12)
        btn.configureTitle(title, font: NSFont.systemFont(ofSize: 12, weight: .semibold))
        btn.target = self
        btn.action = action
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 9
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 26),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 56)
        ])
        return btn
    }

    private func makeSmallControlButton(title: String, tooltip: String, action: Selector) -> EditorGlassButton {
        let btn = EditorGlassButton(style: .smallControl)
        btn.configureTitle(title, font: NSFont.systemFont(ofSize: 12, weight: .bold))
        btn.target = self
        btn.action = action
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 6
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 22),
            btn.heightAnchor.constraint(equalToConstant: 22)
        ])
        return btn
    }

    private func makeTrimStepButton(title: String, delta: Int, tooltip: String, action: Selector) -> EditorGlassButton {
        let btn = EditorGlassButton(style: .trimStep, horizontalPadding: 4)
        btn.configureTitle(title, font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold))
        btn.target = self
        btn.action = action
        btn.tag = delta
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 5
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 20),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: abs(delta) >= 10 ? 28 : 22)
        ])
        return btn
    }

    private func makeVerticalSeparator() -> NSView {
        let sep = AdaptiveHairlineView()
        NSLayoutConstraint.activate([
            sep.widthAnchor.constraint(equalToConstant: 1),
            sep.heightAnchor.constraint(equalToConstant: 18)
        ])
        return sep
    }

    private func makeDrawerSliderRow(
        title: String,
        value: Double,
        min: Double,
        max: Double,
        unit: String,
        action: Selector
    ) -> (NSView, NSSlider, NSTextField) {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 4

        let header = NSStackView()
        header.orientation = .horizontal
        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleLbl.textColor = .secondaryLabelColor
        let valLbl = NSTextField(labelWithString: "\(Int(value.rounded())) \(unit)".trimmingCharacters(in: .whitespaces))
        valLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        valLbl.textColor = .labelColor
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        header.addArrangedSubview(titleLbl)
        header.addArrangedSubview(spacer)
        header.addArrangedSubview(valLbl)

        let slider = NSSlider(value: value, minValue: min, maxValue: max, target: self, action: action)
        slider.controlSize = .small
        slider.isContinuous = true
        slider.toolTip = title
        slider.setAccessibilityLabel(title)

        container.addArrangedSubview(header)
        container.addArrangedSubview(slider)
        header.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        slider.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        return (container, slider, valLbl)
    }

    private func localizedBackdropPresetName(for presetId: String) -> String {
        let key: String
        switch presetId {
        case "vela-ocean":
            key = "backdrop.preset.vela_ocean"
        case "sea-mist":
            key = "backdrop.preset.sea_mist"
        case "midnight-slate":
            key = "backdrop.preset.midnight_slate"
        case "sunset-coral":
            key = "backdrop.preset.sunset_coral"
        case "aurora-violet":
            key = "backdrop.preset.aurora_violet"
        default:
            return presetId
        }
        return tr(key)
    }

    private func tr(_ key: String) -> String {
        L10n.tr(key, languageOverride: currentConfig.languageOverride)
    }

    private func trFormat(_ key: String, _ arguments: CVarArg...) -> String {
        let pattern = L10n.tr(key, languageOverride: currentConfig.languageOverride)
        return String(format: pattern, locale: Locale.current, arguments: arguments)
    }
}

// MARK: - Adaptive Liquid Glass Chrome Helpers

@MainActor
private final class AdaptiveHairlineView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.separatorColor.cgColor
    }
}

@MainActor
private final class AdaptiveTintOverlayView: NSView {
    private let tintColor: NSColor
    override var wantsUpdateLayer: Bool { true }

    init(tintColor: NSColor) {
        self.tintColor = tintColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        layer?.backgroundColor = tintColor.cgColor
    }
}

@MainActor
private final class EditorGlassButton: NSButton {
    enum VisualStyle {
        case icon
        case pill
        case accent
        case smallControl
        case trimStep
        case swatch
        case backdropPreset
    }

    let visualStyle: VisualStyle
    private let horizontalPadding: CGFloat
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered: Bool = false
    private var styledTitleText: String?
    private var styledTitleFont: NSFont?
    private var presetGradientLayer: CAGradientLayer?

    var isActiveState: Bool = false {
        didSet { refreshAppearance() }
    }

    var swatchColor: RGBA8Color? {
        didSet { refreshAppearance() }
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isHovered = false
            }
            refreshAppearance()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(style: VisualStyle, horizontalPadding: CGFloat = 0) {
        self.visualStyle = style
        self.horizontalPadding = horizontalPadding
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        refusesFirstResponder = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureTitle(_ title: String, font: NSFont) {
        styledTitleText = title
        styledTitleFont = font
        refreshAppearance()
    }

    func configurePresetGradient(startColor: CGColor, endColor: CGColor) {
        let grad = presetGradientLayer ?? CAGradientLayer()
        grad.colors = [startColor, endColor]
        grad.startPoint = CGPoint(x: 0, y: 1)
        grad.endPoint = CGPoint(x: 1, y: 0)
        grad.cornerRadius = 7
        grad.frame = bounds
        if grad.superlayer == nil {
            layer?.insertSublayer(grad, at: 0)
        }
        presetGradientLayer = grad
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if horizontalPadding > 0 {
            size.width += horizontalPadding * 2.0
        }
        return size
    }

    override func layout() {
        super.layout()
        presetGradientLayer?.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    private func applyAttributedTitle(color: NSColor) {
        guard let text = styledTitleText, let font = styledTitleFont else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
        )
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accentColor = EditorWindowController.liquidBlue
            let accentHover = EditorWindowController.liquidBlueHover

            switch visualStyle {
            case .icon:
                if isActiveState {
                    layer?.backgroundColor = accentColor.cgColor
                    layer?.borderWidth = 0.5
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
                    contentTintColor = .white
                } else if !isEnabled {
                    layer?.backgroundColor = NSColor.clear.cgColor
                    layer?.borderWidth = 0
                    contentTintColor = NSColor.labelColor.withAlphaComponent(0.28)
                } else if isHovered {
                    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
                    layer?.borderWidth = 0
                    contentTintColor = .labelColor
                } else {
                    layer?.backgroundColor = NSColor.clear.cgColor
                    layer?.borderWidth = 0
                    contentTintColor = NSColor.labelColor.withAlphaComponent(0.84)
                }

            case .accent:
                layer?.backgroundColor = isHovered ? accentHover.cgColor : accentColor.cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
                applyAttributedTitle(color: .white)

            case .pill, .smallControl, .trimStep:
                if isActiveState {
                    layer?.backgroundColor = isHovered ? accentHover.cgColor : accentColor.cgColor
                    layer?.borderWidth = 0.5
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
                    applyAttributedTitle(color: .white)
                } else {
                    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.13 : 0.075).cgColor
                    layer?.borderWidth = 0.5
                    layer?.borderColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.16 : 0.10).cgColor
                    applyAttributedTitle(color: .labelColor)
                }

            case .swatch:
                if let c = swatchColor {
                    layer?.backgroundColor = AnnotationCanvasRenderer.cgColor(from: c)
                    let isAppleBlueSwatch = (c.r < 30 && c.g > 100 && c.g < 150 && c.b > 235)
                    if isActiveState {
                        layer?.borderColor = isAppleBlueSwatch
                            ? NSColor.labelColor.cgColor
                            : accentColor.cgColor
                        layer?.borderWidth = 2.25
                    } else if isHovered {
                        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.55).cgColor
                        layer?.borderWidth = 1.5
                    } else {
                        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.22).cgColor
                        layer?.borderWidth = 1.0
                    }
                }

            case .backdropPreset:
                if isActiveState {
                    layer?.borderColor = accentColor.cgColor
                    layer?.borderWidth = 2.25
                } else if isHovered {
                    layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.45).cgColor
                    layer?.borderWidth = 1.25
                } else {
                    layer?.borderColor = NSColor.separatorColor.cgColor
                    layer?.borderWidth = 1.0
                }
            }
        }
    }
}

// MARK: - EditorCanvasViewDelegate Conformance

@MainActor
extension EditorWindowController: EditorCanvasViewDelegate {
    fileprivate func canvasDidMutateDocument(needsUnderlayRebuild: Bool) {
        if needsUnderlayRebuild {
            rebuildUnderlayAndRefreshCanvas()
        } else {
            syncCanvasView()
        }
        updateToolbarState()
    }

    fileprivate func canvasDidAdjustWheel(delta: Double, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            if delta > 0 {
                handleZoomIn()
            } else if delta < 0 {
                handleZoomOut()
            }
            return
        }
        if modifiers.contains(.option) {
            adjustSize(delta: delta > 0 ? 1 : -1)
            return
        }
        // When the canvas fits vertically without scrolling, wheel adjusts stroke/font size directly.
        if let scroll = scrollView, let docView = scroll.documentView {
            let needsVerticalScroll = docView.frame.height > scroll.contentView.bounds.height + 2
            if !needsVerticalScroll {
                adjustSize(delta: delta > 0 ? 1 : -1)
            }
        }
    }

    fileprivate func canvasMeasureRuler(at logicalPoint: Point2D) -> PixelRulerMeasurement? {
        guard let img = trimmedBaseImage, let req = currentRequest else { return nil }
        let px = Int((logicalPoint.x * req.captureScale).rounded())
        let py = Int((logicalPoint.y * req.captureScale).rounded())
        return AnnotationCanvasRenderer.measureRulerCross(
            in: img,
            atX: px,
            y: py,
            scaleFactor: req.captureScale
        )
    }

    fileprivate func canvasDidRequestDoubleClickConfirm() {
        if currentRequest?.onCommitEdits != nil {
            handleCommitToPin()
        } else {
            handleCopy()
            close()
        }
    }

    fileprivate func canvasDidRequestCopy() {
        handleCopy()
    }

    fileprivate func canvasDidRequestUndo() {
        handleUndo()
    }

    fileprivate func canvasDidRequestRedo() {
        handleRedo()
    }
}

// MARK: - Editor Host Window

@MainActor
private final class EditorHostWindow: NSWindow {
    var lastPointerUpUptime: TimeInterval?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !(firstResponder is NSTextView),
           SyntheticKeyEventFilter.shouldSwallow(event: event, lastPointerUpUptime: lastPointerUpUptime) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Centered Clip View

private final class CenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        if let docFrame = documentView?.frame {
            if rect.size.width > docFrame.size.width {
                rect.origin.x = (docFrame.size.width - rect.size.width) * 0.5
            }
            if rect.size.height > docFrame.size.height {
                rect.origin.y = (docFrame.size.height - rect.size.height) * 0.5
            }
        }
        return rect
    }
}

// MARK: - Interactive Flipped Annotation Canvas View

@MainActor
fileprivate protocol EditorCanvasViewDelegate: AnyObject {
    func canvasDidMutateDocument(needsUnderlayRebuild: Bool)
    func canvasDidAdjustWheel(delta: Double, modifiers: NSEvent.ModifierFlags)
    func canvasMeasureRuler(at logicalPoint: Point2D) -> PixelRulerMeasurement?
    func canvasDidRequestDoubleClickConfirm()
    func canvasDidRequestCopy()
    func canvasDidRequestUndo()
    func canvasDidRequestRedo()
}

@MainActor
private final class EditorUnderlayLayerView: NSView {
    private static let maxTileDimension = 8_192

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "magnificationFilter": NSNull(),
        "minificationFilter": NSNull(),
        "colors": NSNull(),
        "startPoint": NSNull(),
        "endPoint": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "cornerRadius": NSNull(),
        "masksToBounds": NSNull(),
        "borderWidth": NSNull(),
        "borderColor": NSNull(),
        "shadowColor": NSNull(),
        "shadowOpacity": NSNull(),
        "shadowRadius": NSNull(),
        "shadowOffset": NSNull(),
        "shadowPath": NSNull(),
        "sublayers": NSNull()
    ]

    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let shadowBlackCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0, 0, 0, 1]) ?? CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    private static let rimHighlightCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 0.2]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.2)

    private struct ImageTile {
        let layer: CALayer
        let pixelRect: CGRect
    }

    private let gradientLayer = CAGradientLayer()
    private let shadowHostLayer = CALayer()
    private let contentClipLayer = CALayer()
    private var tiles: [ImageTile] = []
    private var currentSourceImage: CGImage?

    private var currentBackdrop: BackdropStyle = BackdropStyle()
    private var currentContentLogicalSize: CGSize = .zero
    private var currentContentOffset: CGPoint = .zero
    private var currentZoomScale: CGFloat = 1.0
    private var currentNearestMagnification: Bool = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = Self.disabledActions
        layer?.masksToBounds = false

        gradientLayer.actions = Self.disabledActions
        gradientLayer.isHidden = true

        shadowHostLayer.actions = Self.disabledActions
        shadowHostLayer.masksToBounds = false
        shadowHostLayer.shadowColor = Self.shadowBlackCG

        contentClipLayer.actions = Self.disabledActions
        contentClipLayer.masksToBounds = false

        shadowHostLayer.addSublayer(contentClipLayer)
        layer?.addSublayer(gradientLayer)
        layer?.addSublayer(shadowHostLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
    }

    override func layout() {
        super.layout()
        applyGeometryAndStyle()
    }

    func update(
        image: CGImage?,
        backdrop: BackdropStyle,
        contentLogicalSize: CGSize,
        contentOffset: CGPoint,
        zoomScale: CGFloat,
        nearestMagnification: Bool
    ) {
        currentBackdrop = backdrop
        currentContentLogicalSize = contentLogicalSize
        currentContentOffset = contentOffset
        currentZoomScale = zoomScale
        currentNearestMagnification = nearestMagnification

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if image !== currentSourceImage {
            rebuildImageTiles(for: image)
        }

        let magFilter: CALayerContentsFilter = nearestMagnification ? .nearest : .linear
        for tile in tiles {
            tile.layer.magnificationFilter = magFilter
            tile.layer.minificationFilter = .trilinear
        }

        applyGeometryAndStyle()
        CATransaction.commit()
    }

    func releaseResources() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildImageTiles(for: nil)
        gradientLayer.isHidden = true
        shadowHostLayer.shadowOpacity = 0
        shadowHostLayer.shadowPath = nil
        CATransaction.commit()
    }

    private func syncContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.contentsScale = scale
        shadowHostLayer.contentsScale = scale
        contentClipLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func rebuildImageTiles(for image: CGImage?) {
        for tile in tiles {
            tile.layer.contents = nil
            tile.layer.removeFromSuperlayer()
        }
        tiles.removeAll(keepingCapacity: false)
        currentSourceImage = image

        guard let image, image.width > 0, image.height > 0 else { return }

        let imgW = image.width
        let imgH = image.height
        let magFilter: CALayerContentsFilter = currentNearestMagnification ? .nearest : .linear

        if imgW <= Self.maxTileDimension && imgH <= Self.maxTileDimension {
            let tileLayer = CALayer()
            tileLayer.actions = Self.disabledActions
            tileLayer.contentsGravity = .resize
            tileLayer.contents = image
            tileLayer.magnificationFilter = magFilter
            tileLayer.minificationFilter = .trilinear
            contentClipLayer.addSublayer(tileLayer)
            tiles.append(ImageTile(layer: tileLayer, pixelRect: CGRect(x: 0, y: 0, width: imgW, height: imgH)))
            return
        }

        // Zero-copy tiled GPU strips for ultra-tall scrolling screenshots (up to 60,000+ px) or ultra-wide panoramas.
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
                    tileLayer.magnificationFilter = magFilter
                    tileLayer.minificationFilter = .trilinear
                    contentClipLayer.addSublayer(tileLayer)
                    tiles.append(ImageTile(layer: tileLayer, pixelRect: cropRect))
                }
                tx += tw
            }
            ty += th
        }
    }

    private func applyGeometryAndStyle() {
        let viewBounds = bounds
        let backdrop = currentBackdrop
        let zoom = max(0.05, currentZoomScale)

        let contentW = currentContentLogicalSize.width * zoom
        let contentH = currentContentLogicalSize.height * zoom
        let contentFrame: CGRect
        if contentW > 0.5 && contentH > 0.5 {
            contentFrame = CGRect(
                x: currentContentOffset.x * zoom,
                y: currentContentOffset.y * zoom,
                width: contentW,
                height: contentH
            )
        } else {
            contentFrame = viewBounds
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Live GPU Linear Gradient (exact CSS angle mapping preserving pixel-space angle at any aspect ratio).
        if backdrop.enabled {
            gradientLayer.isHidden = false
            gradientLayer.frame = viewBounds
            gradientLayer.colors = [
                AnnotationCanvasRenderer.cgColor(from: backdrop.startColor, alphaOverride: 1.0),
                AnnotationCanvasRenderer.cgColor(from: backdrop.endColor, alphaOverride: 1.0)
            ]
            let (startPt, endPt) = Self.gradientEndpoints(
                angleDegrees: backdrop.angleDegrees,
                width: viewBounds.width,
                height: viewBounds.height
            )
            gradientLayer.startPoint = startPt
            gradientLayer.endPoint = endPt
        } else {
            gradientLayer.isHidden = true
        }

        // 2. Shadow host layer & rounded content clip layer.
        shadowHostLayer.frame = contentFrame
        let localContentRect = CGRect(origin: .zero, size: contentFrame.size)
        contentClipLayer.frame = localContentRect

        let scaledCorner: CGFloat
        if backdrop.enabled {
            let rawCorner = CGFloat(max(0.0, backdrop.cornerRadius)) * zoom
            scaledCorner = min(rawCorner, min(contentFrame.width, contentFrame.height) * 0.5)
        } else {
            scaledCorner = 0
        }

        contentClipLayer.cornerRadius = scaledCorner
        contentClipLayer.masksToBounds = backdrop.enabled && scaledCorner > 0.5
        if backdrop.enabled && scaledCorner > 0.5 {
            contentClipLayer.borderColor = Self.rimHighlightCG
            contentClipLayer.borderWidth = max(1.0, zoom)
        } else {
            contentClipLayer.borderWidth = 0
            contentClipLayer.borderColor = nil
        }

        if backdrop.enabled {
            let shadowRadiusPt = CGFloat(max(0.0, backdrop.shadowRadius)) * zoom
            let shadowAlpha = Float(min(1.0, max(0.0, backdrop.shadowOpacity)))
            if shadowRadiusPt > 0.1 && shadowAlpha > 0.005 && localContentRect.width > 0.5 && localContentRect.height > 0.5 {
                shadowHostLayer.shadowOpacity = shadowAlpha
                // Core Animation `shadowRadius` is Gaussian sigma; matches CoreGraphics `blur: B` (`sigma ≈ B * 0.5`).
                shadowHostLayer.shadowRadius = shadowRadiusPt * 0.5
                // In Core Animation on macOS, negative height shifts shadow downward (matching OverlayMagnifierView).
                shadowHostLayer.shadowOffset = CGSize(width: 0, height: -shadowRadiusPt * 0.32)
                shadowHostLayer.shadowPath = CGPath(
                    roundedRect: localContentRect,
                    cornerWidth: scaledCorner,
                    cornerHeight: scaledCorner,
                    transform: nil
                )
            } else {
                shadowHostLayer.shadowOpacity = 0
                shadowHostLayer.shadowPath = nil
            }
        } else {
            shadowHostLayer.shadowOpacity = 0
            shadowHostLayer.shadowPath = nil
        }

        // 3. Position GPU image tile(s) inside `contentClipLayer` (standard bottom-left CALayer geometry).
        if let src = currentSourceImage, src.width > 0, src.height > 0 {
            let imgW = CGFloat(src.width)
            let imgH = CGFloat(src.height)
            let cW = localContentRect.width
            let cH = localContentRect.height

            if tiles.count == 1 {
                tiles[0].layer.frame = localContentRect
            } else {
                for tile in tiles {
                    let r = tile.pixelRect
                    let x0 = cW * (r.minX / imgW)
                    let x1 = cW * (r.maxX / imgW)
                    let topY = cH * (r.minY / imgH)
                    let botY = cH * (r.maxY / imgH)
                    // Flip top-left pixel rows into `contentClipLayer`'s bottom-left coordinate space.
                    let y0 = cH - botY
                    let y1 = cH - topY
                    tile.layer.frame = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                }
            }
        }

        CATransaction.commit()
    }

    /// Computes normalized `CAGradientLayer` endpoints (bottom-left `(0,0)` → top-right `(1,1)`) that reproduce
    /// `AnnotationCanvasRenderer.applyBackdrop`'s exact pixel-space linear gradient at any aspect ratio.
    private static func gradientEndpoints(
        angleDegrees: Double,
        width: CGFloat,
        height: CGFloat
    ) -> (CGPoint, CGPoint) {
        let w = Double(max(1, width))
        let h = Double(max(1, height))
        let radians = ((angleDegrees.isFinite ? angleDegrees : 135.0) - 90.0) * .pi / 180.0
        let dx = cos(radians)
        let dy = -sin(radians) // Bottom-left CALayer coordinate space (+Y up)
        let halfDiag = hypot(w, h) * 0.5

        let kx = dx * w
        let ky = dy * h
        let denom = kx * kx + ky * ky
        guard denom > 1e-6 else {
            return (CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0))
        }

        let a = (halfDiag * kx) / denom
        let b = (halfDiag * ky) / denom
        return (
            CGPoint(x: 0.5 - a, y: 0.5 - b),
            CGPoint(x: 0.5 + a, y: 0.5 + b)
        )
    }
}

@MainActor
private final class EditorVectorOverlayView: NSView {
    var onDraw: ((CGContext, NSRect) -> Void)?

    override var isFlipped: Bool { true }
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
        onDraw?(ctx, dirtyRect)
    }
}

@MainActor
private final class EditorCanvasView: NSView, NSTextFieldDelegate {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    weak var delegate: EditorCanvasViewDelegate?

    var underlayImage: CGImage?
    var backdropStyle: BackdropStyle = BackdropStyle()
    var contentLogicalSize: CGSize = .zero
    var contentOffset: CGPoint = .zero
    var backdropCornerRadius: CGFloat = 0
    var captureScale: Double = 2.0
    var zoomScale: CGFloat = 1.0
    var document: AnnotationDocument = AnnotationDocument()
    var languageOverride: String?

    var activeTool: AnnotationToolKind = .arrow
    var activeColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    var activeStrokeWidth: Double = 3.0
    var activeFontSize: Double = 16.0
    var activeFilled: Bool = false
    var activeIntensity: Double = 0.65

    // Lightweight drag-time trim guide preview (avoids 60Hz image re-slicing).
    var showTrimGuides: Bool = false
    var trimPreviewTopLogical: CGFloat = 0
    var trimPreviewBottomLogical: CGFloat = 0

    var isEditingInlineText: Bool { inlineTextField != nil }
    var currentInlineTextFontSize: Double { editingTextFontSize }

    private let underlayLayerView: EditorUnderlayLayerView
    private let vectorOverlayView: EditorVectorOverlayView

    private var draftElement: AnnotationElement?
    private var dragOriginLogical: Point2D?
    private var draggingSelectedID: UUID?
    private var draggingResizeHandle: ResizeHandle?
    private var dragSnapshotElement: AnnotationElement?
    private var liveRulerMeasurement: PixelRulerMeasurement?

    private var inlineTextField: NSTextField?
    private var editingTextElementID: UUID?
    private var editingTextAnchor: Point2D?
    private var editingTextColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    private var editingTextFontSize: Double = 16.0
    private var editingTextFilled: Bool = false
    private var preciseWheelAccumulator: Double = 0
    private var trackingArea: NSTrackingArea?

    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let handleHaloDarkCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0, 0, 0, 0.28])
        ?? CGColor(red: 0, green: 0, blue: 0, alpha: 0.28)
    private static let pureWhiteCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 1])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)

    private static func liquidBlueCG(alpha: CGFloat = 1.0) -> CGColor {
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, alpha])
            ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: alpha)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        let localBounds = NSRect(origin: .zero, size: frameRect.size)
        self.underlayLayerView = EditorUnderlayLayerView(frame: localBounds)
        self.vectorOverlayView = EditorVectorOverlayView(frame: localBounds)
        super.init(frame: frameRect)
        wantsLayer = true

        underlayLayerView.autoresizingMask = [.width, .height]
        vectorOverlayView.autoresizingMask = [.width, .height]
        vectorOverlayView.onDraw = { [weak self] ctx, dirtyRect in
            self?.drawVectorContent(in: ctx, dirtyRect: dirtyRect)
        }
        addSubview(underlayLayerView)
        addSubview(vectorOverlayView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshCanvasDisplay() {
        vectorOverlayView.needsDisplay = true
    }

    func syncUnderlayPresentation() {
        underlayLayerView.update(
            image: underlayImage,
            backdrop: backdropStyle,
            contentLogicalSize: contentLogicalSize,
            contentOffset: contentOffset,
            zoomScale: zoomScale,
            nearestMagnification: zoomScale >= 2.0
        )
    }

    @objc func copy(_ sender: Any?) {
        let lastUp = (window as? EditorHostWindow)?.lastPointerUpUptime
        if SyntheticKeyEventFilter.isCurrentAppEventSynthetic(lastPointerUpUptime: lastUp) {
            return
        }
        delegate?.canvasDidRequestCopy()
    }

    @objc func undo(_ sender: Any?) {
        delegate?.canvasDidRequestUndo()
    }

    @objc func redo(_ sender: Any?) {
        delegate?.canvasDidRequestRedo()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor
        switch activeTool {
        case .select:
            cursor = .openHand
        case .text:
            cursor = .iBeam
        default:
            cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func releaseResources() {
        removeInlineTextField()
        underlayImage = nil
        underlayLayerView.releaseResources()
        vectorOverlayView.onDraw = nil
        draftElement = nil
        liveRulerMeasurement = nil
        showTrimGuides = false
    }

    func syncActiveTextEditorStyle(
        color: RGBA8Color? = nil,
        fontSize: Double? = nil,
        filled: Bool? = nil
    ) {
        guard let tf = inlineTextField else { return }
        if let color {
            editingTextColor = color
            tf.textColor = AnnotationCanvasRenderer.nsColor(from: color)
        }
        if let fontSize {
            editingTextFontSize = fontSize
            tf.font = NSFont.systemFont(ofSize: max(11, CGFloat(fontSize) * zoomScale), weight: .semibold)
        }
        if let filled {
            editingTextFilled = filled
        }
        resizeInlineTextFieldToFit()
    }

    func commitActiveTextIfNeeded() {
        guard let tf = inlineTextField else { return }
        let rawText = tf.currentEditor()?.string ?? tf.stringValue
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = editingTextAnchor ?? Point2D(x: 16, y: 16)
        let editID = editingTextElementID
        let commitColor = editingTextColor
        let commitFontSize = editingTextFontSize
        let commitFilled = editingTextFilled
        removeInlineTextField()

        let maxLogicalWidth = max(120.0, contentLogicalSize.width - CGFloat(anchor.x) - 8.0)

        if let editID {
            if trimmed.isEmpty {
                document.remove(id: editID)
            } else if var existing = document.element(id: editID) {
                let measured = AnnotationCanvasRenderer.measureTextSize(
                    text: trimmed,
                    fontSize: commitFontSize,
                    filled: commitFilled,
                    maxWidth: maxLogicalWidth
                )
                existing.text = trimmed
                existing.color = commitColor
                existing.fontSize = commitFontSize
                existing.filled = commitFilled
                existing.rect = Rect2D(
                    x: anchor.x,
                    y: anchor.y,
                    width: Double(measured.width),
                    height: Double(measured.height)
                )
                document.update(existing)
            }
            delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)
        } else if !trimmed.isEmpty {
            let measured = AnnotationCanvasRenderer.measureTextSize(
                text: trimmed,
                fontSize: commitFontSize,
                filled: commitFilled,
                maxWidth: maxLogicalWidth
            )
            let box = Rect2D(
                x: anchor.x,
                y: anchor.y,
                width: Double(measured.width),
                height: Double(measured.height)
            )
            let element = AnnotationElement(
                kind: .text,
                rect: box,
                color: commitColor,
                strokeWidth: activeStrokeWidth,
                fontSize: commitFontSize,
                text: trimmed,
                filled: commitFilled
            )
            document.add(element)
            delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)
        }
    }

    // MARK: - Drawing (100% GPU-Composited Tiled Underlay & Backdrop + DirtyRect-Culled Vector Overlay)

    private func drawVectorContent(in ctx: CGContext, dirtyRect: NSRect) {
        // 1. Draw vector annotations in content-local logical coordinates (clipped to rounded content card if backdrop active).
        //    Underlay image (even 60,000+ px scrolling captures) & Backdrop gradient/shadow/clip are 100% GPU-composited by `underlayLayerView`.
        ctx.saveGState()
        ctx.scaleBy(x: zoomScale, y: zoomScale)
        ctx.translateBy(x: contentOffset.x, y: contentOffset.y)

        let invZoom = 1.0 / max(0.05, zoomScale)
        let localDirtyRect = CGRect(
            x: dirtyRect.minX * invZoom - contentOffset.x,
            y: dirtyRect.minY * invZoom - contentOffset.y,
            width: dirtyRect.width * invZoom,
            height: dirtyRect.height * invZoom
        )

        let contentRect = CGRect(origin: .zero, size: contentLogicalSize)
        if backdropCornerRadius > 0.5 {
            let clipPath = CGPath(
                roundedRect: contentRect,
                cornerWidth: backdropCornerRadius,
                cornerHeight: backdropCornerRadius,
                transform: nil
            )
            ctx.addPath(clipPath)
            ctx.clip()
        } else {
            ctx.clip(to: contentRect)
        }

        for element in document.elements {
            if AnnotationCanvasRenderer.isPixelMutatingKind(element.kind) || element.kind == .spotlight {
                continue
            }
            if element.id == editingTextElementID {
                continue
            }
            if let draft = draftElement, draft.id == element.id {
                continue
            }
            if let drawBounds = conservativeDrawBounds(for: element), !drawBounds.intersects(localDirtyRect) {
                continue
            }
            AnnotationCanvasRenderer.drawVectorElement(element, in: ctx, logicalSize: contentLogicalSize)
        }

        // 2. Draw active draft element (vector or preview outline for pixel-mutating tools).
        if let draft = draftElement {
            if AnnotationCanvasRenderer.isPixelMutatingKind(draft.kind) || draft.kind == .spotlight {
                if draft.kind == .curtain {
                    AnnotationCanvasRenderer.drawCurtain(draft, in: ctx)
                } else {
                    drawEffectDraftPreview(draft, in: ctx)
                }
            } else {
                AnnotationCanvasRenderer.drawVectorElement(draft, in: ctx, logicalSize: contentLogicalSize)
            }
        }

        // 3. Draw live Screen Pixel Ruler preview when .ruler tool is active.
        if activeTool == .ruler, let ruler = liveRulerMeasurement {
            let hEl = ruler.makeHorizontalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11)
            let vEl = ruler.makeVerticalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11)
            AnnotationCanvasRenderer.drawVectorElement(hEl, in: ctx, logicalSize: contentLogicalSize)
            AnnotationCanvasRenderer.drawVectorElement(vEl, in: ctx, logicalSize: contentLogicalSize)
        }

        // 4. Draw selection box and resize handles for selected element only in `.select` mode.
        if activeTool == .select, let selected = document.selectedElement, selected.id != editingTextElementID {
            let displayed = (draftElement?.id == selected.id) ? (draftElement ?? selected) : selected
            drawSelectionChrome(for: displayed, in: ctx)
        }

        // 5. Lightweight horizontal dashed trim guide lines during continuous trim slider drag.
        if showTrimGuides {
            drawTrimPreviewGuides(in: ctx, contentRect: contentRect)
        }

        ctx.restoreGState()
    }

    /// Returns a conservative content-local bounding rect for dirtyRect culling, or `nil` when an element
    /// (such as an unmeasured text node) must not be culled.
    private func conservativeDrawBounds(for element: AnnotationElement) -> CGRect? {
        if element.kind == .text {
            let r = element.rect.standardized
            guard r.width > 12.0, r.height > 12.0 else { return nil }
            let margin = CGFloat(max(24.0, element.strokeWidth * 4.0 + element.fontSize * 2.5))
            return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
                .insetBy(dx: -margin, dy: -margin)
        }

        let b = element.boundingBox
        let margin: CGFloat
        if element.kind == .ruler {
            margin = CGFloat(max(120.0, element.strokeWidth * 4.0 + element.fontSize * 8.0))
        } else {
            margin = CGFloat(max(24.0, element.strokeWidth * 5.0 + element.fontSize * 2.0))
        }
        return CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            .insetBy(dx: -margin, dy: -margin)
    }

    private func drawTrimPreviewGuides(in ctx: CGContext, contentRect: CGRect) {
        let invZoom = 1.0 / max(0.25, zoomScale)
        let dimFill = CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
        let guideColor = Self.liquidBlueCG(alpha: 0.95)

        ctx.saveGState()
        if trimPreviewTopLogical > 0.25 {
            let topH = min(contentRect.height, trimPreviewTopLogical)
            ctx.setFillColor(dimFill)
            ctx.fill(CGRect(x: 0, y: 0, width: contentRect.width, height: topH))

            ctx.setStrokeColor(guideColor)
            ctx.setLineWidth(1.5 * invZoom)
            ctx.setLineDash(phase: 0, lengths: [6 * invZoom, 4 * invZoom])
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: topH))
            ctx.addLine(to: CGPoint(x: contentRect.width, y: topH))
            ctx.strokePath()
        }

        if trimPreviewBottomLogical > 0.25 {
            let botH = min(contentRect.height, trimPreviewBottomLogical)
            let botY = max(0, contentRect.height - botH)
            ctx.setFillColor(dimFill)
            ctx.fill(CGRect(x: 0, y: botY, width: contentRect.width, height: botH))

            ctx.setStrokeColor(guideColor)
            ctx.setLineWidth(1.5 * invZoom)
            ctx.setLineDash(phase: 0, lengths: [6 * invZoom, 4 * invZoom])
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: botY))
            ctx.addLine(to: CGPoint(x: contentRect.width, y: botY))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawEffectDraftPreview(_ element: AnnotationElement, in ctx: CGContext) {
        let r = element.rect.standardized
        guard !r.isEmpty else { return }
        let cgRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
        ctx.saveGState()
        ctx.setFillColor(Self.liquidBlueCG(alpha: 0.16))
        ctx.fill(cgRect)
        ctx.setStrokeColor(Self.liquidBlueCG(alpha: 0.95))
        ctx.setLineWidth(1.5 / max(0.25, zoomScale))
        ctx.setLineDash(phase: 0, lengths: [5, 3])
        ctx.stroke(cgRect)
        ctx.restoreGState()
    }

    private func drawSelectionChrome(for element: AnnotationElement, in ctx: CGContext) {
        let invZoom = 1.0 / max(0.25, zoomScale)
        let accent = Self.liquidBlueCG(alpha: 1.0)

        ctx.saveGState()
        let handles = handlePoints(for: element)

        if element.kind != .line && element.kind != .arrow && element.kind != .ruler {
            let box = element.boundingBox
            let cgBox = CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.25 * invZoom)
            ctx.setLineDash(phase: 0, lengths: [4 * invZoom, 3 * invZoom])
            ctx.stroke(cgBox)
            ctx.setLineDash(phase: 0, lengths: [])
        }

        let r = 4.5 * invZoom
        for (_, pt) in handles {
            let handleRect = CGRect(x: CGFloat(pt.x) - r, y: CGFloat(pt.y) - r, width: r * 2, height: r * 2)
            ctx.setFillColor(Self.handleHaloDarkCG)
            ctx.fillEllipse(in: handleRect.insetBy(dx: -1.1 * invZoom, dy: -1.1 * invZoom))
            ctx.setFillColor(Self.pureWhiteCG)
            ctx.fillEllipse(in: handleRect)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5 * invZoom)
            ctx.strokeEllipse(in: handleRect)
        }
        ctx.restoreGState()
    }

    // MARK: - Pointer & Scroll Events

    override func mouseMoved(with event: NSEvent) {
        guard activeTool == .ruler else {
            if liveRulerMeasurement != nil {
                liveRulerMeasurement = nil
                refreshCanvasDisplay()
            }
            return
        }
        let pt = logicalPoint(from: event)
        if pt.x >= 0 && pt.y >= 0 && pt.x <= Double(contentLogicalSize.width) && pt.y <= Double(contentLogicalSize.height) {
            liveRulerMeasurement = delegate?.canvasMeasureRuler(at: pt)
        } else {
            liveRulerMeasurement = nil
        }
        refreshCanvasDisplay()
    }

    override func mouseExited(with event: NSEvent) {
        if liveRulerMeasurement != nil {
            liveRulerMeasurement = nil
            refreshCanvasDisplay()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = clampedLogicalPoint(from: event)
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)

        let wasEditingInlineText = (inlineTextField != nil)
        if wasEditingInlineText {
            commitActiveTextIfNeeded()
            if activeTool == .text {
                return
            }
        }

        // Double-click on canvas:
        // - Re-edits an existing `.text` annotation if clicked directly in `.select` or `.text` mode.
        // - In `.select` mode on empty canvas background, copies edited image (or commits back to Pin).
        // - While ANY drawing/annotation tool is active (`activeTool != .select`), rapid clicks NEVER close the editor!
        if event.clickCount >= 2 {
            let tol = max(6.0, 8.0 / Double(max(0.25, zoomScale)))
            let hitElement = document.hitTest(point: pt, tolerance: tol).flatMap { document.element(id: $0) }
            let outcome = OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: activeTool,
                isEditingInlineText: false,
                hitElementKind: hitElement?.kind,
                allowConfirmOnNonTextHit: false
            )
            switch outcome {
            case .editExistingText:
                if let hitEl = hitElement {
                    document.selectedID = hitEl.id
                    beginInlineTextEditor(existingElement: hitEl, at: Point2D(x: hitEl.rect.minX, y: hitEl.rect.minY))
                    return
                }
            case .confirmPrimaryAction:
                delegate?.canvasDidRequestDoubleClickConfirm()
                return
            case .ignoreForToolInteraction:
                break
            }
        }

        switch activeTool {
        case .select:
            // 1. Check resize handles of currently selected element first.
            if let selected = document.selectedElement,
               let handle = hitTestHandle(for: selected, at: pt) {
                draggingSelectedID = selected.id
                draggingResizeHandle = handle
                dragOriginLogical = pt
                dragSnapshotElement = selected
                draftElement = selected
                return
            }

            // 2. Hit-test all elements from top-most to bottom-most.
            let tol = max(6.0, 8.0 / Double(max(0.25, zoomScale)))
            if let hitID = document.hitTest(point: pt, tolerance: tol),
               let hitEl = document.element(id: hitID) {
                document.selectedID = hitID
                draggingSelectedID = hitID
                draggingResizeHandle = nil
                dragOriginLogical = pt
                dragSnapshotElement = hitEl
                draftElement = hitEl
                delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)
            } else {
                document.selectedID = nil
                draggingSelectedID = nil
                delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)
            }

        case .stepCounter:
            let step = document.nextStepCounterElement(at: pt, color: activeColor, fontSize: activeFontSize)
            document.add(step)
            delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)

        case .text:
            beginInlineTextEditor(existingElement: nil, at: pt)

        case .ruler:
            if let measurement = liveRulerMeasurement ?? delegate?.canvasMeasureRuler(at: pt) {
                let h = measurement.makeHorizontalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11)
                document.add(h)
                if mods.contains(.shift) || measurement.verticalSpanPx < Int(Double(contentLogicalSize.height) * captureScale) {
                    let v = measurement.makeVerticalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11)
                    document.add(v)
                }
                delegate?.canvasDidMutateDocument(needsUnderlayRebuild: false)
            }

        case .freehand, .highlighter:
            dragOriginLogical = pt
            draftElement = AnnotationElement(
                kind: activeTool,
                points: [pt],
                color: activeColor,
                strokeWidth: activeStrokeWidth,
                intensity: activeIntensity
            )
            refreshCanvasDisplay()

        case .line, .arrow:
            dragOriginLogical = pt
            draftElement = AnnotationElement(
                kind: activeTool,
                startPoint: pt,
                endPoint: pt,
                color: activeColor,
                strokeWidth: activeStrokeWidth
            )
            refreshCanvasDisplay()

        case .rectangle, .ellipse, .mosaic, .gaussianBlur, .spotlight, .smartErase, .curtain:
            dragOriginLogical = pt
            draftElement = AnnotationElement(
                kind: activeTool,
                rect: Rect2D(x: pt.x, y: pt.y, width: 0, height: 0),
                color: activeColor,
                strokeWidth: activeStrokeWidth,
                filled: activeFilled,
                intensity: activeIntensity,
                isHorizontal: true
            )
            refreshCanvasDisplay()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampedLogicalPoint(from: event)
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        let shiftHeld = mods.contains(.shift)
        let altHeld = mods.contains(.option)

        if activeTool == .select, let origin = dragOriginLogical, let baseEl = dragSnapshotElement {
            var updated = baseEl
            if let handle = draggingResizeHandle {
                updated = applyDraftResize(element: baseEl, handle: handle, to: pt)
            } else {
                let dx = pt.x - origin.x
                let dy = pt.y - origin.y
                updated.rect = baseEl.rect.offsetBy(dx: dx, dy: dy)
                updated.startPoint = baseEl.startPoint.offset(dx: dx, dy: dy)
                updated.endPoint = baseEl.endPoint.offset(dx: dx, dy: dy)
                if !baseEl.points.isEmpty {
                    updated.points = baseEl.points.map { $0.offset(dx: dx, dy: dy) }
                }
            }
            draftElement = updated
            refreshCanvasDisplay()
            return
        }

        guard var draft = draftElement, let anchor = dragOriginLogical else { return }

        switch draft.kind {
        case .freehand, .highlighter:
            if let last = draft.points.last, last.distance(to: pt) >= 1.5 {
                draft.points.append(pt)
            }
        case .line, .arrow:
            if shiftHeld {
                draft.endPoint = snappedLineEnd(from: anchor, to: pt)
            } else {
                draft.endPoint = pt
            }
        default:
            let bounds = Rect2D(x: 0, y: 0, width: Double(contentLogicalSize.width), height: Double(contentLogicalSize.height))
            draft.rect = SelectionSnapper.dragRect(
                anchor: anchor,
                current: pt,
                lockSquare: shiftHeld,
                centerAnchored: altHeld,
                scaleFactor: captureScale,
                bounds: bounds
            )
            if draft.kind == .curtain {
                draft.isHorizontal = draft.rect.width >= draft.rect.height
            }
        }

        draftElement = draft
        refreshCanvasDisplay()
    }

    override func mouseUp(with event: NSEvent) {
        (window as? EditorHostWindow)?.lastPointerUpUptime = ProcessInfo.processInfo.systemUptime
        if activeTool == .select {
            defer {
                draggingSelectedID = nil
                draggingResizeHandle = nil
                dragOriginLogical = nil
                dragSnapshotElement = nil
                draftElement = nil
            }
            guard let updated = draftElement, let original = dragSnapshotElement, updated != original else {
                refreshCanvasDisplay()
                return
            }
            let needsUnderlay = AnnotationCanvasRenderer.isPixelMutatingKind(updated.kind) || updated.kind == .spotlight
            document.update(updated)
            delegate?.canvasDidMutateDocument(needsUnderlayRebuild: needsUnderlay)
            return
        }

        guard let draft = draftElement else { return }
        draftElement = nil
        dragOriginLogical = nil

        let isMeaningful: Bool
        switch draft.kind {
        case .line, .arrow:
            isMeaningful = draft.startPoint.distance(to: draft.endPoint) >= 3.0
        case .freehand, .highlighter:
            isMeaningful = draft.points.count >= 2
        default:
            isMeaningful = draft.rect.width >= 3.0 && draft.rect.height >= 3.0
        }

        if isMeaningful {
            document.add(draft)
            let needsUnderlay = AnnotationCanvasRenderer.isPixelMutatingKind(draft.kind) || draft.kind == .spotlight
            delegate?.canvasDidMutateDocument(needsUnderlayRebuild: needsUnderlay)
        } else {
            refreshCanvasDisplay()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        if mods.contains(.option) || mods.contains(.command) {
            dispatchAccumulatedWheel(event, modifiers: mods)
            return
        }

        if let scroll = enclosingScrollView, let docView = scroll.documentView {
            let needsVerticalScroll = docView.frame.height > scroll.contentView.bounds.height + 2
            if !needsVerticalScroll {
                dispatchAccumulatedWheel(event, modifiers: [])
                return
            }
        }
        super.scrollWheel(with: event)
    }

    private func dispatchAccumulatedWheel(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) {
        if event.hasPreciseScrollingDeltas {
            if event.phase == .began || event.phase == .ended || event.phase == .cancelled {
                preciseWheelAccumulator = 0
            }
            guard event.momentumPhase.isEmpty else { return }
            preciseWheelAccumulator += Double(event.scrollingDeltaY)
            if abs(preciseWheelAccumulator) >= 14.0 {
                let dir = preciseWheelAccumulator > 0 ? 1.0 : -1.0
                preciseWheelAccumulator = 0
                delegate?.canvasDidAdjustWheel(delta: dir, modifiers: modifiers)
            }
        } else {
            let delta = Double(event.scrollingDeltaY)
            if abs(delta) > 0.05 {
                delegate?.canvasDidAdjustWheel(delta: delta, modifiers: modifiers)
            }
        }
    }

    // MARK: - Inline IME-Safe Text Field

    private func beginInlineTextEditor(existingElement: AnnotationElement?, at point: Point2D) {
        removeInlineTextField()
        editingTextElementID = existingElement?.id
        editingTextAnchor = point
        editingTextColor = existingElement?.color ?? activeColor
        editingTextFontSize = existingElement?.fontSize ?? activeFontSize
        editingTextFilled = existingElement?.filled ?? activeFilled

        let fontSize = CGFloat(editingTextFontSize)
        let viewOrigin = CGPoint(
            x: (CGFloat(point.x) + contentOffset.x) * zoomScale,
            y: (CGFloat(point.y) + contentOffset.y) * zoomScale
        )

        let tf = NSTextField(frame: NSRect(x: viewOrigin.x, y: viewOrigin.y, width: 160, height: max(28, fontSize * zoomScale * 1.65)))
        tf.stringValue = existingElement?.text ?? ""
        tf.placeholderString = L10n.tr("tool.text_placeholder", languageOverride: languageOverride)
        tf.font = NSFont.systemFont(ofSize: max(11, fontSize * zoomScale), weight: .semibold)
        tf.textColor = AnnotationCanvasRenderer.nsColor(from: editingTextColor)
        tf.usesSingleLineMode = false
        tf.cell?.wraps = true
        tf.cell?.isScrollable = false
        tf.lineBreakMode = .byWordWrapping
        tf.isBordered = false
        tf.drawsBackground = true
        tf.backgroundColor = NSColor(srgbRed: 22.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.84)
        tf.focusRingType = .none
        tf.wantsLayer = true
        tf.layer?.cornerRadius = 7
        tf.layer?.borderWidth = 1.5
        tf.layer?.borderColor = Self.liquidBlueCG(alpha: 1.0)
        tf.delegate = self

        addSubview(tf)
        inlineTextField = tf
        resizeInlineTextFieldToFit()
        window?.makeFirstResponder(tf)
        refreshCanvasDisplay()
    }

    private func resizeInlineTextFieldToFit() {
        guard let tf = inlineTextField, let anchor = editingTextAnchor else { return }
        let maxLogicalWidth = max(120.0, contentLogicalSize.width - CGFloat(anchor.x) - 8.0)
        let currentText = tf.stringValue
        let measured = AnnotationCanvasRenderer.measureTextSize(
            text: currentText.isEmpty ? (tf.placeholderString ?? " ") : currentText,
            fontSize: editingTextFontSize,
            filled: editingTextFilled,
            maxWidth: maxLogicalWidth
        )
        let viewW = max(120, min(maxLogicalWidth * zoomScale, ceil(measured.width * zoomScale) + 16))
        let viewH = max(28, ceil(measured.height * zoomScale) + 10)
        let viewX = (CGFloat(anchor.x) + contentOffset.x) * zoomScale
        let viewY = (CGFloat(anchor.y) + contentOffset.y) * zoomScale
        tf.frame = NSRect(x: viewX, y: viewY, width: viewW, height: viewH)
    }

    private func removeInlineTextField() {
        let hadTextFocus: Bool = {
            guard let tf = inlineTextField, let fr = window?.firstResponder else { return false }
            return fr === tf || fr === tf.currentEditor()
        }()
        inlineTextField?.delegate = nil
        inlineTextField?.removeFromSuperview()
        inlineTextField = nil
        editingTextElementID = nil
        editingTextAnchor = nil
        if hadTextFocus || window?.firstResponder === window {
            window?.makeFirstResponder(self)
        }
        refreshCanvasDisplay()
    }

    func controlTextDidChange(_ obj: Notification) {
        resizeInlineTextFieldToFit()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Strict IME safety: never intercept keys while marked text composition is active.
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let mods = NSApp.currentEvent?.modifierFlags.intersection(Self.relevantModifiers) ?? []
            if mods.contains(.shift) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                resizeInlineTextFieldToFit()
                return true
            }
            commitActiveTextIfNeeded()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            removeInlineTextField()
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    // MARK: - Geometry Helpers

    private func logicalPoint(from event: NSEvent) -> Point2D {
        let local = convert(event.locationInWindow, from: nil)
        let invZoom = 1.0 / max(0.05, zoomScale)
        return Point2D(
            x: Double(local.x * invZoom - contentOffset.x),
            y: Double(local.y * invZoom - contentOffset.y)
        )
    }

    private func clampedLogicalPoint(from event: NSEvent) -> Point2D {
        let p = logicalPoint(from: event)
        return Point2D(
            x: max(0.0, min(Double(contentLogicalSize.width), p.x)),
            y: max(0.0, min(Double(contentLogicalSize.height), p.y))
        )
    }

    private func snappedLineEnd(from start: Point2D, to end: Point2D) -> Point2D {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist > 0.5 else { return end }
        let angle = atan2(dy, dx)
        let step = Double.pi / 4.0
        let snapped = (angle / step).rounded() * step
        return Point2D(x: start.x + cos(snapped) * dist, y: start.y + sin(snapped) * dist)
    }

    private func handlePoints(for element: AnnotationElement) -> [(ResizeHandle, Point2D)] {
        switch element.kind {
        case .line, .arrow, .ruler:
            return [(.start, element.startPoint), (.end, element.endPoint)]
        case .stepCounter:
            let radius = max(12.0, element.fontSize * 0.875)
            return [(.bottomRight, Point2D(x: element.startPoint.x + radius, y: element.startPoint.y))]
        default:
            let b = element.boundingBox
            return [
                (.topLeft, Point2D(x: b.minX, y: b.minY)),
                (.topRight, Point2D(x: b.maxX, y: b.minY)),
                (.bottomLeft, Point2D(x: b.minX, y: b.maxY)),
                (.bottomRight, Point2D(x: b.maxX, y: b.maxY))
            ]
        }
    }

    private func hitTestHandle(for element: AnnotationElement, at point: Point2D) -> ResizeHandle? {
        let tol = 9.0 / Double(max(0.25, zoomScale))
        for (handle, hPt) in handlePoints(for: element) {
            if point.distance(to: hPt) <= tol {
                return handle
            }
        }
        return nil
    }

    private func applyDraftResize(element: AnnotationElement, handle: ResizeHandle, to point: Point2D) -> AnnotationElement {
        AnnotationDocument.resizedElement(element, handle: handle, to: point)
    }
}
