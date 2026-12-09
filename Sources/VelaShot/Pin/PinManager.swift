import AppKit
import Combine
import CoreGraphics
import Foundation
import VelaShotCore

/// Coordinates all floating Pin windows, paste groups, Solo mode, Mouse-Through escape hatch,
/// clipboard pinning (image / color swatch / text card), and Refresh Pin flows.
@MainActor
public final class PinManager: ObservableObject {
    private static let maxClipboardTextCharacters = 4_000
    private static let clipboardCascadeModulo = 6
    private static let clipboardCascadeStep: CGFloat = 24
    private static let maxClosedPinHistory = 5
    private static let maxClosedPinMemoryBytes = 64 * 1024 * 1024

    private struct ClosedPinSnapshot {
        let baseImage: CGImage
        let metadata: PinItemMetadata
        let frameOrigin: NSPoint
        let estimatedBytes: Int
    }

    // MARK: Published State (Mirrored from PinGroupStore)

    @Published public private(set) var groups: [PinGroup]
    @Published public private(set) var activeGroupId: UUID
    @Published public private(set) var pinCount: Int
    @Published public private(set) var mouseThroughCount: Int
    @Published public private(set) var soloItemId: UUID?
    @Published public private(set) var canReopenLastClosedPin: Bool = false

    // MARK: Decoupled Injected Callbacks

    public var onRefreshCapture: ((DisplayGlobalRect, Set<CGWindowID>) async throws -> (CGImage, UInt32, Double)?)?
    public var onOpenInEditor: ((CGImage, PinItemMetadata, Bool, @escaping @MainActor (CGImage, Double, [AnnotationElement], Bool) -> Void) -> Void)?
    public var onRunOCR: ((CGImage) async -> Void)?
    public var onRenderAnnotatedImage: ((CGImage, CGSize, Double, [AnnotationElement]) -> CGImage?)?
    public var onCopyImage: ((CGImage) -> Void)?
    public var onCopyText: ((String) -> Void)?
    public var onSaveImage: ((CGImage, String) -> Void)?
    public var onShowToast: ((String) -> Void)?

    // MARK: Private State

    private let store: PinGroupStore
    private let logger: MemoryLogRing?
    private var config: ShotConfig
    private var controllers: [UUID: PinWindowController] = [:]
    private var focusOrder: [UUID] = []
    private var refreshInFlight: Set<UUID> = []
    private var closedPinStack: [ClosedPinSnapshot] = []
    private var closedPinTotalBytes: Int = 0
    private var clipboardCascadeIndex: Int = 0

    // MARK: Initialization

    public init(config: ShotConfig = ShotConfig(), logger: MemoryLogRing? = nil) {
        let store = PinGroupStore()
        self.store = store
        self.config = config
        self.logger = logger

        self.groups = store.groups
        self.activeGroupId = store.activeGroupId
        self.pinCount = store.items.count
        self.mouseThroughCount = store.allMouseThroughPinIDs().count
        self.soloItemId = store.soloItemId
    }

    // MARK: Configuration

    public func applyConfig(_ config: ShotConfig) {
        self.config = config
        for controller in controllers.values {
            controller.updateConfig(config)
        }
    }

    // MARK: Pin Creation

    public func pinImage(
        _ image: CGImage,
        sourceDisplayID: UInt32? = nil,
        sourceGlobalRect: DisplayGlobalRect? = nil,
        captureScale: Double = 2.0,
        annotations: [AnnotationElement] = [],
        initialFrameOrigin: NSPoint? = nil
    ) {
        let safeScale = max(1.0, captureScale)
        let logicalSize = Size2D(
            width: max(1.0, Double(image.width) / safeScale),
            height: max(1.0, Double(image.height) / safeScale)
        )

        createPin(
            image: image,
            contentKind: .image,
            sourceDisplayID: sourceDisplayID,
            sourceGlobalRect: sourceGlobalRect,
            captureScale: safeScale,
            logicalSize: logicalSize,
            annotations: annotations,
            textContent: nil,
            colorHex: nil,
            initialFrameOrigin: initialFrameOrigin
        )

        logger?.info(
            "Pinned image (\(image.width)x\(image.height) px, annotations: \(annotations.count))",
            category: "pin"
        )
    }

    /// Reads the system pasteboard and pins an image, a rendered Color Swatch Card, or a Plain Text Reference Card.
    @discardableResult
    public func pinFromClipboard() -> Bool {
        let pasteboard = NSPasteboard.general

        // 1. Image on clipboard (PNG / TIFF / JPEG / HEIC / NSImage)
        if let (cgImage, detectedScale) = Self.extractImageFromPasteboard(pasteboard) {
            let safeScale = max(1.0, detectedScale)
            let logicalSize = Size2D(
                width: max(1.0, Double(cgImage.width) / safeScale),
                height: max(1.0, Double(cgImage.height) / safeScale)
            )
            let origin = nextClipboardCascadeOrigin(for: logicalSize)
            createPin(
                image: cgImage,
                contentKind: .image,
                sourceDisplayID: nil,
                sourceGlobalRect: nil,
                captureScale: safeScale,
                logicalSize: logicalSize,
                annotations: [],
                textContent: nil,
                colorHex: nil,
                initialFrameOrigin: origin
            )
            logger?.info(
                "Pinned clipboard image (\(cgImage.width)x\(cgImage.height) px)",
                category: "pin"
            )
            return true
        }

        // 2. String on clipboard -> Color Swatch Card or Plain Text Reference Card
        if let rawString = pasteboard.string(forType: .string) {
            let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // 2a. Valid color value -> High-DPI Color Swatch Card
                if let color = ColorFormatter.parseColorString(trimmed),
                   let (cardImage, logicalSize) = PinClipboardCardRenderer.renderColorSwatchCard(
                       color: color,
                       appearanceMode: config.appearanceMode
                   ) {
                    let origin = nextClipboardCascadeOrigin(for: logicalSize)
                    let hexLabel = ColorFormatter.format(color, as: .hex)
                    createPin(
                        image: cardImage,
                        contentKind: .colorSwatch,
                        sourceDisplayID: nil,
                        sourceGlobalRect: nil,
                        captureScale: 2.0,
                        logicalSize: logicalSize,
                        annotations: [],
                        textContent: nil,
                        colorHex: hexLabel,
                        initialFrameOrigin: origin
                    )
                    logger?.info("Pinned color swatch card from clipboard", category: "pin")
                    return true
                }

                // 2b. Plain text -> Bounded High-DPI Plain Text Reference Card
                let cappedText: String
                if rawString.count > Self.maxClipboardTextCharacters {
                    cappedText = String(rawString.prefix(Self.maxClipboardTextCharacters)) + "\n…"
                } else {
                    cappedText = rawString
                }

                if let (cardImage, logicalSize) = PinClipboardCardRenderer.renderPlainTextCard(
                    text: cappedText,
                    appearanceMode: config.appearanceMode,
                    languageOverride: config.languageOverride
                ) {
                    let origin = nextClipboardCascadeOrigin(for: logicalSize)
                    createPin(
                        image: cardImage,
                        contentKind: .plainText,
                        sourceDisplayID: nil,
                        sourceGlobalRect: nil,
                        captureScale: 2.0,
                        logicalSize: logicalSize,
                        annotations: [],
                        textContent: cappedText,
                        colorHex: nil,
                        initialFrameOrigin: origin
                    )
                    // PRIVACY: Never log clipboard text contents.
                    logger?.info("Pinned text card from clipboard (chars: \(cappedText.count))", category: "pin")
                    return true
                }
            }
        }

        onShowToast?(L10n.tr("pin.clipboard_empty", languageOverride: config.languageOverride))
        return false
    }

    // MARK: Window ID Exclusion & Mouse-Through Escape Hatch

    public func activePinWindowIDs() -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        ids.reserveCapacity(controllers.count)
        for controller in controllers.values {
            let wid = controller.windowID
            if wid != 0 {
                ids.insert(wid)
            }
        }
        return ids
    }

    @discardableResult
    public func disableAllMouseThrough() -> Int {
        let disabledIDs = store.disableAllMouseThrough()
        guard !disabledIDs.isEmpty else {
            syncPublishedStateAndVisibility()
            return 0
        }

        for id in disabledIDs {
            if let meta = store.pin(id: id), let controller = controllers[id] {
                controller.applyMetadata(meta)
                controller.showHUD(L10n.tr("pin.mouse_through_disable", languageOverride: config.languageOverride))
            }
        }

        syncPublishedStateAndVisibility()
        logger?.info("Disabled mouse-through on \(disabledIDs.count) pin(s)", category: "pin")
        return disabledIDs.count
    }

    /// Global escape hatch: if any pin is currently mouse-through, disables all mouse-through pins immediately;
    /// otherwise enables mouse-through on the frontmost visible pin.
    public func toggleMouseThroughGlobal() {
        if !store.allMouseThroughPinIDs().isEmpty {
            let restored = disableAllMouseThrough()
            if restored > 0 {
                onShowToast?(L10n.tr("menu.disable_all_mouse_through", languageOverride: config.languageOverride))
            }
            return
        }

        guard let targetId = resolveFrontmostVisiblePinID() else {
            return
        }

        setMouseThrough(id: targetId, enabled: true)
    }

    public func setMouseThrough(id: UUID, enabled: Bool) {
        guard store.setMouseThrough(itemId: id, enabled: enabled),
              let updatedMeta = store.pin(id: id) else {
            return
        }
        if let controller = controllers[id] {
            controller.applyMetadata(updatedMeta)
            if enabled {
                let hotkey = config.toggleMouseThroughHotkey.displayLabel
                let message = L10n.format("pin.badge.mouse_through", languageOverride: config.languageOverride, hotkey)
                controller.showHUD(hotkey)
                onShowToast?(message)
            } else {
                controller.showHUD(L10n.tr("pin.mouse_through_disable", languageOverride: config.languageOverride))
            }
        }
        syncPublishedStateAndVisibility()
        logger?.info("Updated mouse-through (\(enabled)) for pin", category: "pin")
    }

    // MARK: Groups, Solo & Lifecycle

    @discardableResult
    public func createGroup(name: String) -> PinGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if trimmed.isEmpty {
            var nextIndex = store.groups.count + 1
            var candidate = L10n.format("pin.group.numbered", languageOverride: config.languageOverride, nextIndex)
            let existingNames = Set(store.groups.map(\.name))
            while existingNames.contains(candidate) {
                nextIndex += 1
                candidate = L10n.format("pin.group.numbered", languageOverride: config.languageOverride, nextIndex)
            }
            resolvedName = candidate
        } else {
            resolvedName = trimmed
        }
        let group = store.createGroup(name: resolvedName)
        syncPublishedStateAndVisibility()
        return group
    }

    public func renameGroup(id: UUID, name: String) {
        guard store.renameGroup(id: id, name: name) else { return }
        syncPublishedStateAndVisibility()
    }

    public func deleteGroup(id: UUID) {
        guard store.deleteGroup(id: id) else { return }
        for item in store.items {
            if let controller = controllers[item.id], controller.metadata.groupId != item.groupId {
                controller.applyMetadata(item)
            }
        }
        syncPublishedStateAndVisibility()
    }

    public func switchActiveGroup(id: UUID) {
        guard store.switchActiveGroup(id: id) else { return }
        syncPublishedStateAndVisibility()
    }

    public func toggleGroupVisibility(id: UUID) {
        guard store.toggleGroupVisibility(id: id) else { return }
        syncPublishedStateAndVisibility()
    }

    public func movePin(id: UUID, toGroup groupId: UUID) {
        guard store.group(id: groupId) != nil,
              var meta = store.pin(id: id) else {
            return
        }
        meta.groupId = groupId
        guard store.updatePin(meta) else { return }
        controllers[id]?.applyMetadata(meta)
        syncPublishedStateAndVisibility()
    }

    public func toggleSolo(itemId: UUID) {
        guard store.toggleSolo(itemId: itemId) else { return }
        syncPublishedStateAndVisibility()
    }

    public func pins(inGroup groupId: UUID) -> [PinItemMetadata] {
        store.items.filter { $0.groupId == groupId }
    }

    public func pinCount(inGroup groupId: UUID) -> Int {
        store.items.reduce(into: 0) { count, item in
            if item.groupId == groupId {
                count += 1
            }
        }
    }

    public func setAllGroupsHidden(_ hidden: Bool) {
        if !hidden, let activeSolo = store.soloItemId {
            _ = store.toggleSolo(itemId: activeSolo)
        }
        for group in store.groups where group.isHidden != hidden {
            _ = store.toggleGroupVisibility(id: group.id)
        }
        syncPublishedStateAndVisibility()
    }

    public func closePin(id: UUID) {
        refreshInFlight.remove(id)
        focusOrder.removeAll(where: { $0 == id })
        let existingMeta = store.pin(id: id)
        _ = store.removePin(id: id)
        if let controller = controllers.removeValue(forKey: id) {
            let snapshotMeta = existingMeta ?? controller.metadata
            let (rawBytes, overflow) = controller.baseImage.bytesPerRow.multipliedReportingOverflow(
                by: controller.baseImage.height
            )
            let estimatedBytes = (!overflow && rawBytes >= 0) ? rawBytes : Int.max
            if estimatedBytes <= Self.maxClosedPinMemoryBytes {
                let snapshot = ClosedPinSnapshot(
                    baseImage: controller.baseImage,
                    metadata: snapshotMeta,
                    frameOrigin: controller.panelFrame.origin,
                    estimatedBytes: estimatedBytes
                )
                closedPinStack.append(snapshot)
                closedPinTotalBytes += estimatedBytes
                while !closedPinStack.isEmpty &&
                    (closedPinStack.count > Self.maxClosedPinHistory || closedPinTotalBytes > Self.maxClosedPinMemoryBytes) {
                    let evicted = closedPinStack.removeFirst()
                    closedPinTotalBytes = max(0, closedPinTotalBytes - evicted.estimatedBytes)
                }
            }
            controller.close()
        }
        syncPublishedStateAndVisibility()
    }

    @discardableResult
    public func reopenLastClosedPin() -> Bool {
        guard let snapshot = closedPinStack.popLast() else {
            closedPinTotalBytes = 0
            syncPublishedState()
            return false
        }
        closedPinTotalBytes = max(0, closedPinTotalBytes - snapshot.estimatedBytes)

        if let activeSolo = store.soloItemId {
            _ = store.toggleSolo(itemId: activeSolo)
        }

        var restoredMeta = snapshot.metadata
        if store.group(id: restoredMeta.groupId) == nil {
            restoredMeta.groupId = store.activeGroupId
        }
        if store.group(id: restoredMeta.groupId)?.isHidden == true {
            _ = store.toggleGroupVisibility(id: restoredMeta.groupId)
        }
        restoredMeta.isHidden = false
        restoredMeta.isMouseThrough = false

        let controller = PinWindowController(
            image: snapshot.baseImage,
            metadata: restoredMeta,
            config: config,
            initialFrameOrigin: snapshot.frameOrigin,
            onRenderAnnotatedImage: { [weak self] baseImage, logicalCGSize, scale, elements in
                self?.onRenderAnnotatedImage?(baseImage, logicalCGSize, scale, elements)
            }
        )

        wireController(controller)
        store.addPin(restoredMeta)
        controllers[restoredMeta.id] = controller
        recordFocus(id: restoredMeta.id)
        syncPublishedStateAndVisibility()

        logger?.info("Reopened last closed pin (remaining undo stack: \(closedPinStack.count))", category: "pin")
        return true
    }

    public func closeAllPins() {
        refreshInFlight.removeAll()
        focusOrder.removeAll()
        closedPinStack.removeAll()
        closedPinTotalBytes = 0

        let activeControllers = Array(controllers.values)
        controllers.removeAll()
        for controller in activeControllers {
            controller.close()
        }

        for id in store.items.map(\.id) {
            _ = store.removePin(id: id)
        }

        clipboardCascadeIndex = 0
        syncPublishedStateAndVisibility()
        logger?.info("Closed all floating pins", category: "pin")
    }

    // MARK: Refresh Pin (Preserve Annotations)

    public func refreshPin(id: UUID) {
        guard let meta = store.pin(id: id),
              meta.canRefreshFromScreen,
              let sourceRect = meta.sourceGlobalRect else {
            return
        }
        guard !refreshInFlight.contains(id) else { return }
        guard let onRefreshCapture else {
            logger?.warning("Refresh requested for pin but onRefreshCapture is not wired", category: "pin")
            return
        }

        refreshInFlight.insert(id)
        let excludedIDs = activePinWindowIDs()
        let captureRect = DisplayGlobalRect(sourceRect)

        Task { @MainActor [weak self] in
            defer {
                self?.refreshInFlight.remove(id)
            }
            do {
                guard let result = try await onRefreshCapture(captureRect, excludedIDs) else {
                    return
                }
                let (newImage, displayID, captureScale) = result
                guard let self,
                      let controller = self.controllers[id],
                      var latestMeta = self.store.pin(id: id) else {
                    return
                }

                let safeScale = max(1.0, captureScale)
                latestMeta.sourceDisplayID = displayID
                latestMeta.captureScale = safeScale

                let refreshedLogicalSize = Size2D(
                    width: max(1.0, Double(newImage.width) / safeScale),
                    height: max(1.0, Double(newImage.height) / safeScale)
                )
                if abs(refreshedLogicalSize.width - latestMeta.logicalSize.width) > 0.5 ||
                    abs(refreshedLogicalSize.height - latestMeta.logicalSize.height) > 0.5 {
                    latestMeta.logicalSize = refreshedLogicalSize
                }

                _ = self.store.updatePin(latestMeta)
                controller.updateBaseImage(newImage, metadata: latestMeta)
                controller.showHUD(L10n.tr("pin.badge.refreshed", languageOverride: self.config.languageOverride))
                self.syncPublishedState()
                self.logger?.info(
                    "Refreshed pin image (\(newImage.width)x\(newImage.height) px, preserved \(latestMeta.annotations.count) annotations)",
                    category: "pin"
                )
            } catch {
                guard let self else { return }
                let redacted = MemoryLogRing.redact(error.localizedDescription)
                self.logger?.error("Refresh pin failed: \(redacted)", category: "pin")
                self.onShowToast?(
                    L10n.format("pin.refresh_failed", languageOverride: self.config.languageOverride, error.localizedDescription)
                )
            }
        }
    }

    // MARK: Private Pin Construction & Wiring

    private func createPin(
        image: CGImage,
        contentKind: PinContentKind,
        sourceDisplayID: UInt32?,
        sourceGlobalRect: DisplayGlobalRect?,
        captureScale: Double,
        logicalSize: Size2D,
        annotations: [AnnotationElement],
        textContent: String?,
        colorHex: String?,
        initialFrameOrigin: NSPoint?
    ) {
        // Ensure a newly created pin is immediately visible even if Solo or active group hide was active.
        if let activeSolo = store.soloItemId {
            _ = store.toggleSolo(itemId: activeSolo)
        }
        if store.group(id: store.activeGroupId)?.isHidden == true {
            _ = store.toggleGroupVisibility(id: store.activeGroupId)
        }

        let metadata = PinItemMetadata(
            groupId: store.activeGroupId,
            contentKind: contentKind,
            sourceDisplayID: sourceDisplayID,
            sourceGlobalRect: sourceGlobalRect?.rawRect,
            captureScale: captureScale,
            logicalSize: logicalSize,
            transform: PinTransform(opacity: config.pinDefaultOpacity),
            annotations: annotations,
            isMouseThrough: false,
            isPinnedToAllSpaces: config.pinFollowAllSpacesByDefault,
            isFolded: false,
            isHidden: false,
            textContent: textContent,
            colorHex: colorHex
        )

        let controller = PinWindowController(
            image: image,
            metadata: metadata,
            config: config,
            initialFrameOrigin: initialFrameOrigin,
            onRenderAnnotatedImage: { [weak self] baseImage, logicalCGSize, scale, elements in
                self?.onRenderAnnotatedImage?(baseImage, logicalCGSize, scale, elements)
            }
        )

        wireController(controller)
        store.addPin(metadata)
        controllers[metadata.id] = controller
        recordFocus(id: metadata.id)
        syncPublishedStateAndVisibility()
    }

    private func wireController(_ controller: PinWindowController) {
        let pinId = controller.metadata.id

        controller.groupsProvider = { [weak self] in
            self?.store.groups ?? []
        }

        controller.isSoloProvider = { [weak self] itemId in
            self?.store.soloItemId == itemId
        }

        controller.onMetadataChanged = { [weak self] updated in
            guard let self else { return }
            _ = self.store.updatePin(updated)
            self.syncPublishedState()
        }

        controller.onDidFocus = { [weak self] id in
            self?.recordFocus(id: id)
        }

        controller.onRequestEditAnnotations = { [weak self] id in
            self?.openPinInEditor(id: id, openBackdrop: false)
        }

        controller.onRequestOpenBackdropEditor = { [weak self] in
            self?.openPinInEditor(id: pinId, openBackdrop: true)
        }

        controller.onRequestRefresh = { [weak self] id in
            self?.refreshPin(id: id)
        }

        controller.onRequestCopy = { [weak self] _, renderedImage in
            self?.handleCopy(image: renderedImage)
        }

        controller.onRequestCopyText = { [weak self] _, text in
            self?.handleCopyText(text)
        }

        controller.onRequestSave = { [weak self] _, renderedImage in
            self?.handleSave(image: renderedImage)
        }

        controller.onRequestOCR = { [weak self] _, renderedImage in
            self?.handleOCR(image: renderedImage)
        }

        controller.onRequestToggleMouseThrough = { [weak self] id in
            guard let self, let meta = self.store.pin(id: id) else { return }
            self.setMouseThrough(id: id, enabled: !meta.isMouseThrough)
        }

        controller.onRequestToggleSolo = { [weak self] id in
            self?.toggleSolo(itemId: id)
        }

        controller.onRequestMoveToGroup = { [weak self] id, groupId in
            self?.movePin(id: id, toGroup: groupId)
        }

        controller.onRequestCreateGroupAndMove = { [weak self] id in
            guard let self else { return }
            let newGroup = self.createGroup(name: "")
            self.movePin(id: id, toGroup: newGroup.id)
            self.controllers[id]?.showHUD(newGroup.name)
        }

        controller.onRequestClose = { [weak self] id in
            self?.closePin(id: id)
        }

        controller.onRequestHide = { [weak self] id in
            self?.closePin(id: id)
        }
    }

    private func openPinInEditor(id: UUID, openBackdrop: Bool = false) {
        guard let controller = controllers[id],
              let meta = store.pin(id: id),
              let onOpenInEditor else {
            return
        }

        onOpenInEditor(controller.baseImage, meta, openBackdrop) { [weak self] updatedBaseImage, outputScale, updatedAnnotations, clearsSourceRect in
            guard let self,
                  let activeController = self.controllers[id],
                  var latestMeta = self.store.pin(id: id) else {
                return
            }

            let safeScale = max(1.0, outputScale)
            latestMeta.captureScale = safeScale
            latestMeta.logicalSize = Size2D(
                width: max(1.0, Double(updatedBaseImage.width) / safeScale),
                height: max(1.0, Double(updatedBaseImage.height) / safeScale)
            )
            latestMeta.annotations = updatedAnnotations
            if clearsSourceRect {
                latestMeta.sourceGlobalRect = nil
                latestMeta.sourceDisplayID = nil
            }

            _ = self.store.updatePin(latestMeta)
            activeController.updateBaseImage(updatedBaseImage, metadata: latestMeta)
            self.syncPublishedStateAndVisibility()
        }
    }

    private func handleCopy(image: CGImage) {
        if let onCopyImage {
            onCopyImage(image)
        } else {
            Self.writeFallbackImageToPasteboard(image)
        }
        onShowToast?(L10n.tr("editor.export.copied", languageOverride: config.languageOverride))
    }

    private func handleCopyText(_ text: String) {
        if let onCopyText {
            onCopyText(text)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        onShowToast?(L10n.tr("common.copied", languageOverride: config.languageOverride))
    }

    private func handleSave(image: CGImage) {
        let suggestedName = FileNameTemplate.resolve(
            template: config.fileNameTemplate,
            width: image.width,
            height: image.height,
            appName: "Pin",
            format: config.exportFormat
        )
        onSaveImage?(image, suggestedName)
    }

    private func handleOCR(image: CGImage) {
        guard let onRunOCR else { return }
        Task { @MainActor [weak self] in
            await onRunOCR(image)
            self?.logger?.info("Completed offline OCR request from pin", category: "pin")
        }
    }

    // MARK: State Synchronization Helpers

    private func syncPublishedState() {
        let nextGroups = store.groups
        if groups != nextGroups {
            groups = nextGroups
        }

        let nextActiveGroupId = store.activeGroupId
        if activeGroupId != nextActiveGroupId {
            activeGroupId = nextActiveGroupId
        }

        let nextPinCount = store.items.count
        if pinCount != nextPinCount {
            pinCount = nextPinCount
        }

        let nextMouseThroughCount = store.allMouseThroughPinIDs().count
        if mouseThroughCount != nextMouseThroughCount {
            mouseThroughCount = nextMouseThroughCount
        }

        let nextSoloItemId = store.soloItemId
        if soloItemId != nextSoloItemId {
            soloItemId = nextSoloItemId
        }

        let nextCanReopen = !closedPinStack.isEmpty
        if canReopenLastClosedPin != nextCanReopen {
            canReopenLastClosedPin = nextCanReopen
        }
    }

    private func syncPublishedStateAndVisibility() {
        syncPublishedState()
        let visibleIDs = store.visiblePinIDs()
        for (id, controller) in controllers {
            controller.setVisible(visibleIDs.contains(id))
        }
    }

    private func recordFocus(id: UUID) {
        focusOrder.removeAll(where: { $0 == id })
        focusOrder.append(id)
    }

    private func resolveFrontmostVisiblePinID() -> UUID? {
        let visibleIDs = store.visiblePinIDs()
        guard !visibleIDs.isEmpty else { return nil }

        if let keyPin = controllers.first(where: { visibleIDs.contains($0.key) && $0.value.isKeyPanel }) {
            return keyPin.key
        }
        for id in focusOrder.reversed() where visibleIDs.contains(id) {
            return id
        }
        return store.items.last(where: { visibleIDs.contains($0.id) })?.id
    }

    private func nextClipboardCascadeOrigin(for logicalSize: Size2D) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visibleFrame = screen?.visibleFrame else {
            return NSPoint(x: 120, y: 120)
        }

        let offsetIdx = clipboardCascadeIndex % Self.clipboardCascadeModulo
        clipboardCascadeIndex += 1

        let shift = CGFloat(offsetIdx) * Self.clipboardCascadeStep
        let w = CGFloat(logicalSize.width)
        let h = CGFloat(logicalSize.height)
        let rawX = mouse.x - w * 0.5 + shift
        let rawY = mouse.y - h * 0.5 - shift

        let maxX = max(visibleFrame.minX, visibleFrame.maxX - w)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - h)
        return NSPoint(
            x: min(maxX, max(visibleFrame.minX, rawX)).rounded(),
            y: min(maxY, max(visibleFrame.minY, rawY)).rounded()
        )
    }

    // MARK: Pasteboard Helpers

    private static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "webp", "gif", "bmp"
    ]

    private static func extractImageFromPasteboard(_ pasteboard: NSPasteboard) -> (CGImage, Double)? {
        let types = Set(pasteboard.types ?? [])
        let hasFileURL = types.contains(.fileURL)

        // Check PNG directly first (screenshots / copied images).
        if let pngData = pasteboard.data(forType: .png),
           let decoded = decodeBitmap(from: pngData) {
            return decoded
        }

        // If pasteboard carries a copied file URL from Finder, decode it only if it is an image file
        // (avoids grabbing Finder's generic file-type TIFF icon for non-image files).
        if hasFileURL,
           let urlString = pasteboard.string(forType: .fileURL),
           let fileURL = URL(string: urlString),
           fileURL.isFileURL,
           supportedImageExtensions.contains(fileURL.pathExtension.lowercased()),
           let fileData = try? Data(contentsOf: fileURL),
           let decoded = decodeBitmap(from: fileData) {
            return decoded
        }

        // Standard image pasteboard types when not a Finder file icon.
        if !hasFileURL {
            let otherTypes: [NSPasteboard.PasteboardType] = [
                .tiff,
                NSPasteboard.PasteboardType("public.jpeg"),
                NSPasteboard.PasteboardType("public.heic"),
                NSPasteboard.PasteboardType("org.webmproject.webp"),
                NSPasteboard.PasteboardType("com.compuserve.gif")
            ]
            for type in otherTypes {
                if let data = pasteboard.data(forType: type),
                   let decoded = decodeBitmap(from: data) {
                    return decoded
                }
            }

            if let nsImage = NSImage(pasteboard: pasteboard) {
                var rect = NSRect(origin: .zero, size: nsImage.size)
                if let cgImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                    let scale: Double
                    if nsImage.size.width > 0 && cgImage.width > 0 {
                        scale = max(1.0, min(3.0, Double(cgImage.width) / Double(nsImage.size.width)))
                    } else {
                        scale = 1.0
                    }
                    return (cgImage, scale)
                }
            }
        }

        return nil
    }

    private static func decodeBitmap(from data: Data) -> (CGImage, Double)? {
        guard let rep = NSBitmapImageRep(data: data),
              let cgImage = rep.cgImage else {
            return nil
        }
        let scale: Double
        if rep.size.width > 0 && rep.pixelsWide > 0 {
            scale = max(1.0, min(3.0, Double(rep.pixelsWide) / Double(rep.size.width)))
        } else {
            scale = 2.0
        }
        return (cgImage, scale)
    }

    private static func writeFallbackImageToPasteboard(_ image: CGImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let rep = NSBitmapImageRep(cgImage: image)
        if let pngData = rep.representation(using: .png, properties: [:]) {
            pasteboard.setData(pngData, forType: .png)
        }
        if let tiffData = rep.tiffRepresentation {
            pasteboard.setData(tiffData, forType: .tiff)
        }
    }
}

// MARK: - High-DPI Clipboard Card Renderers (Color Swatch & Plain Text)

@MainActor
private enum PinClipboardCardRenderer {
    private static let renderScale: Double = 2.0
    private static let topAccentHeight: CGFloat = 2.5

    // Light mode iOS 27 Liquid Glass tokens
    private static let lightSurface = NSColor(srgbRed: 252.0 / 255.0, green: 253.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.985) // #FCFDFF
    private static let lightSurfaceBottom = NSColor(srgbRed: 244.0 / 255.0, green: 248.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.985) // #F4F8FF
    private static let lightHeader = NSColor(srgbRed: 242.0 / 255.0, green: 246.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // #F2F6FF
    private static let lightAccentBlue = NSColor(srgbRed: 0.0 / 255.0, green: 122.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // #007AFF
    private static let lightLabelBlue = NSColor(srgbRed: 0.0 / 255.0, green: 102.0 / 255.0, blue: 204.0 / 255.0, alpha: 1.0) // #0066CC (5.46:1 on #FCFDFF)
    private static let lightInk = NSColor(srgbRed: 29.0 / 255.0, green: 29.0 / 255.0, blue: 31.0 / 255.0, alpha: 1.0) // #1D1D1F
    private static let lightMetadata = NSColor(srgbRed: 88.0 / 255.0, green: 95.0 / 255.0, blue: 107.0 / 255.0, alpha: 1.0) // #585F6B (5.99:1 on #F2F6FF)

    // Dark mode iOS 27 Liquid Glass tokens
    private static let darkSurface = NSColor(srgbRed: 23.0 / 255.0, green: 26.0 / 255.0, blue: 34.0 / 255.0, alpha: 0.985) // #171A22
    private static let darkSurfaceBottom = NSColor(srgbRed: 18.0 / 255.0, green: 21.0 / 255.0, blue: 28.0 / 255.0, alpha: 0.985) // #12151C
    private static let darkHeader = NSColor(srgbRed: 31.0 / 255.0, green: 36.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0) // #1F2430
    private static let darkAccentBlue = NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // #0A84FF
    private static let darkLabelBlue = NSColor(srgbRed: 64.0 / 255.0, green: 156.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // #409CFF (7.25:1 on #171A22)
    private static let darkInk = NSColor(srgbRed: 242.0 / 255.0, green: 244.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0) // #F2F4F8
    private static let darkMetadata = NSColor(srgbRed: 154.0 / 255.0, green: 163.0 / 255.0, blue: 178.0 / 255.0, alpha: 1.0) // #9AA3B2 (6.04:1 on #1F2430)

    /// Renders a high-DPI (2x) iOS 27 Liquid Glass Color Swatch Card with swatch preview + HEX/RGB/HSL/SwiftUI rows.
    static func renderColorSwatchCard(
        color: RGBA8Color,
        appearanceMode: AppAppearanceMode = .system
    ) -> (CGImage, Size2D)? {
        let isDark = resolveIsDark(appearanceMode: appearanceMode)
        let cardW: CGFloat = 408
        let cardH: CGFloat = 228
        let size = CGSize(width: cardW, height: cardH)

        let surfaceTop = isDark ? darkSurface : lightSurface
        let surfaceBottom = isDark ? darkSurfaceBottom : lightSurfaceBottom
        let headerFill = isDark ? darkHeader : lightHeader
        let accentBlue = isDark ? darkAccentBlue : lightAccentBlue
        let labelColor = isDark ? darkLabelBlue : lightLabelBlue
        let valueColor = isDark ? darkInk : lightInk
        let dividerColor = isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : lightInk.withAlphaComponent(0.08)

        guard let image = renderOffscreen(logicalSize: size, scale: renderScale, draw: { bounds in
            let cardRadius: CGFloat = 14
            let cardPath = NSBezierPath(roundedRect: bounds, xRadius: cardRadius, yRadius: cardRadius)

            NSGraphicsContext.saveGraphicsState()
            cardPath.addClip()

            // Frosted alabaster / obsidian glass card surface
            if let gradient = NSGradient(starting: surfaceTop, ending: surfaceBottom) {
                gradient.draw(in: cardPath, angle: 90)
            } else {
                surfaceTop.setFill()
                cardPath.fill()
            }

            // Glacial / obsidian top swatch stage backdrop
            let stageHeight: CGFloat = 110
            let stageRect = CGRect(x: 0, y: 0, width: bounds.width, height: stageHeight)
            headerFill.setFill()
            stageRect.fill()

            // Top Liquid Blue accent hairline (2.5pt)
            let accentRect = CGRect(x: 0, y: 0, width: bounds.width, height: topAccentHeight)
            accentBlue.setFill()
            accentRect.fill()

            // Subtle hairline separating swatch header zone from value rows
            let stageDivider = NSBezierPath()
            stageDivider.move(to: NSPoint(x: 0, y: stageHeight))
            stageDivider.line(to: NSPoint(x: bounds.width, y: stageHeight))
            stageDivider.lineWidth = 0.75
            dividerColor.setStroke()
            stageDivider.stroke()

            // Swatch preview block
            let swatchRect = CGRect(x: 14, y: 14, width: bounds.width - 28, height: 84)
            let swatchPath = NSBezierPath(roundedRect: swatchRect, xRadius: 10, yRadius: 10)

            NSGraphicsContext.saveGraphicsState()
            swatchPath.addClip()

            if color.a < 255 {
                drawCheckerboard(in: swatchRect, cellSize: 8)
            }

            let nsSwatch = NSColor(
                srgbRed: CGFloat(color.r) / 255.0,
                green: CGFloat(color.g) / 255.0,
                blue: CGFloat(color.b) / 255.0,
                alpha: CGFloat(color.a) / 255.0
            )
            nsSwatch.setFill()
            swatchRect.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Crisp glass hairline around swatch block
            (isDark ? NSColor.white.withAlphaComponent(0.20) : lightInk.withAlphaComponent(0.10)).setStroke()
            swatchPath.lineWidth = 1.0
            swatchPath.stroke()

            // Contrast-aware frosted HEX capsule inside swatch block
            let luminance = (0.2126 * Double(color.r) + 0.7152 * Double(color.g) + 0.0722 * Double(color.b)) / 255.0
            let alphaRatio = Double(color.a) / 255.0
            let effectiveLum = luminance * alphaRatio + 0.85 * (1.0 - alphaRatio)
            let isLightSwatch = effectiveLum > 0.58

            let hexText = ColorFormatter.format(color, as: .hex)
            let primaryBadgeText: String
            if color.a < 255 {
                let pct = Int((alphaRatio * 100.0).rounded())
                primaryBadgeText = "\(hexText) · \(pct)%"
            } else {
                primaryBadgeText = hexText
            }

            let badgeBg = isLightSwatch
                ? NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.78)
                : NSColor(srgbRed: 20.0 / 255.0, green: 22.0 / 255.0, blue: 28.0 / 255.0, alpha: 0.64)
            let badgeStroke = isLightSwatch
                ? lightInk.withAlphaComponent(0.12)
                : NSColor.white.withAlphaComponent(0.26)
            let badgeFg = isLightSwatch ? lightInk : NSColor.white

            let hexAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 13.0, weight: .bold),
                .foregroundColor: badgeFg
            ]
            let hexAttrStr = NSAttributedString(string: primaryBadgeText, attributes: hexAttrs)
            let hexSize = hexAttrStr.size()
            let pillH = hexSize.height + 8
            let pillRect = CGRect(
                x: swatchRect.minX + 10,
                y: swatchRect.maxY - pillH - 8,
                width: hexSize.width + 18,
                height: pillH
            )
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH * 0.5, yRadius: pillH * 0.5)
            badgeBg.setFill()
            pillPath.fill()
            badgeStroke.setStroke()
            pillPath.lineWidth = 0.75
            pillPath.stroke()
            hexAttrStr.draw(at: NSPoint(x: pillRect.minX + 9, y: pillRect.minY + 4))

            // Brand micro-label top-right of swatch
            let brandAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: isLightSwatch
                    ? lightInk.withAlphaComponent(0.76)
                    : NSColor.white.withAlphaComponent(0.82)
            ]
            let brandStr = NSAttributedString(string: "VelaShot", attributes: brandAttrs)
            let brandSize = brandStr.size()
            brandStr.draw(at: NSPoint(
                x: swatchRect.maxX - brandSize.width - 10,
                y: swatchRect.minY + 8
            ))

            // Formatted color value rows
            let rows: [(label: String, value: String, fontSize: CGFloat)] = [
                ("HEX", ColorFormatter.format(color, as: .hex), 11.5),
                ("RGB", ColorFormatter.format(color, as: .rgb), 11.5),
                ("HSL", ColorFormatter.format(color, as: .hsl), 11.5),
                ("SwiftUI", ColorFormatter.format(color, as: .swiftUI), 10.0)
            ]

            let rowStartY: CGFloat = stageHeight + 6
            let rowHeight: CGFloat = 25.5
            let labelX: CGFloat = 16
            let valueX: CGFloat = 76
            let valueWidth: CGFloat = bounds.width - valueX - 14

            let valueParagraph = NSMutableParagraphStyle()
            valueParagraph.lineBreakMode = .byTruncatingTail

            for (index, row) in rows.enumerated() {
                let y = rowStartY + CGFloat(index) * rowHeight

                if index > 0 {
                    let divider = NSBezierPath()
                    divider.move(to: NSPoint(x: 16, y: y - 1))
                    divider.line(to: NSPoint(x: bounds.width - 16, y: y - 1))
                    divider.lineWidth = 0.5
                    dividerColor.setStroke()
                    divider.stroke()
                }

                let labelAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: labelColor
                ]
                let valueAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: row.fontSize, weight: .regular),
                    .foregroundColor: valueColor,
                    .paragraphStyle: valueParagraph
                ]

                let labelStr = NSAttributedString(string: row.label, attributes: labelAttrs)
                let valueStr = NSAttributedString(string: row.value, attributes: valueAttrs)
                let labelSize = labelStr.size()
                let valueSize = valueStr.size()

                labelStr.draw(at: NSPoint(x: labelX, y: y + (rowHeight - labelSize.height) * 0.44))
                valueStr.draw(
                    with: CGRect(
                        x: valueX,
                        y: y + (rowHeight - valueSize.height) * 0.44,
                        width: valueWidth,
                        height: valueSize.height + 2
                    ),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    context: nil
                )
            }

            NSGraphicsContext.restoreGraphicsState()

            // Outer Liquid Glass rim
            drawCardOuterRim(bounds: bounds, radius: cardRadius, isDark: isDark)
        }) else {
            return nil
        }

        return (image, Size2D(width: Double(cardW), height: Double(cardH)))
    }

    /// Renders a high-DPI (2x) word-wrapped Plain Text Reference Card with iOS 27 Liquid Glass styling.
    static func renderPlainTextCard(
        text: String,
        appearanceMode: AppAppearanceMode,
        languageOverride: String? = nil
    ) -> (CGImage, Size2D)? {
        let isDark = resolveIsDark(appearanceMode: appearanceMode)
        let useMonospace = looksLikeCode(text)

        let bodyFont = useMonospace
            ? NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            : NSFont.systemFont(ofSize: 13.5, weight: .regular)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4.0
        paragraph.lineBreakMode = .byWordWrapping

        let bodyColor = isDark ? darkInk : lightInk

        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: bodyColor,
            .paragraphStyle: paragraph
        ]
        let attrText = NSAttributedString(string: text, attributes: textAttrs)

        let minCardW: CGFloat = 260
        let maxCardW: CGFloat = 540
        let padX: CGFloat = 16
        let headerH: CGFloat = 32
        let padTop: CGFloat = 12
        let padBottom: CGFloat = 14
        let minBodyH: CGFloat = 42
        let maxBodyH: CGFloat = 560

        // Estimate comfortable card width from sample lines.
        let lines = text.components(separatedBy: .newlines)
        var maxLineWidth: CGFloat = 0
        for line in lines.prefix(60) {
            let lineW = (line as NSString).size(withAttributes: [.font: bodyFont]).width
            if lineW > maxLineWidth {
                maxLineWidth = lineW
            }
        }
        let cardW = min(maxCardW, max(minCardW, ceil(maxLineWidth) + padX * 2 + 8))
        let contentW = cardW - padX * 2

        let measuredBounds = attrText.boundingRect(
            with: NSSize(width: contentW, height: maxBodyH * 2),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let bodyH = min(maxBodyH, max(minBodyH, ceil(measuredBounds.height) + 4))
        let cardH = headerH + padTop + bodyH + padBottom
        let cardSize = CGSize(width: cardW, height: cardH)

        let surfaceColor = isDark ? darkSurface : lightSurface
        let headerBgColor = isDark ? darkHeader : lightHeader
        let accentBlue = isDark ? darkAccentBlue : lightAccentBlue
        let headerTitleColor = isDark ? darkInk : lightInk
        let headerMetaColor = isDark ? darkMetadata : lightMetadata
        let dividerColor = isDark
            ? NSColor.white.withAlphaComponent(0.09)
            : lightInk.withAlphaComponent(0.08)

        let lineCount = max(1, lines.count)
        let statsText = L10n.format("pin.card.stats", languageOverride: languageOverride, lineCount, text.count)

        guard let image = renderOffscreen(logicalSize: cardSize, scale: renderScale, draw: { bounds in
            let radius: CGFloat = 14
            let cardPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)

            NSGraphicsContext.saveGraphicsState()
            cardPath.addClip()

            // Crisp alabaster / obsidian glass surface
            surfaceColor.setFill()
            bounds.fill()

            // Delicate glacial / obsidian header band
            let headerRect = CGRect(x: 0, y: 0, width: bounds.width, height: headerH)
            headerBgColor.setFill()
            headerRect.fill()

            // Top Liquid Blue accent hairline (2.5pt)
            let accentRect = CGRect(x: 0, y: 0, width: bounds.width, height: topAccentHeight)
            accentBlue.setFill()
            accentRect.fill()

            let headerBandMidY = topAccentHeight + (headerH - topAccentHeight) * 0.5

            // Liquid Blue indicator dot + title
            let dotRect = CGRect(x: padX, y: headerBandMidY - 3.5, width: 7, height: 7)
            accentBlue.setFill()
            NSBezierPath(ovalIn: dotRect).fill()

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.0, weight: .semibold),
                .foregroundColor: headerTitleColor
            ]
            let titleStr = NSAttributedString(string: "VelaShot", attributes: titleAttrs)
            let titleSize = titleStr.size()
            titleStr.draw(at: NSPoint(x: dotRect.maxX + 7, y: headerBandMidY - titleSize.height * 0.5))

            let statsAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium),
                .foregroundColor: headerMetaColor
            ]
            let statsStr = NSAttributedString(string: statsText, attributes: statsAttrs)
            let statsSize = statsStr.size()
            statsStr.draw(at: NSPoint(
                x: bounds.width - padX - statsSize.width,
                y: headerBandMidY - statsSize.height * 0.5
            ))

            // Subtle header bottom separator hairline
            let headerDivider = NSBezierPath()
            headerDivider.move(to: NSPoint(x: 0, y: headerH))
            headerDivider.line(to: NSPoint(x: bounds.width, y: headerH))
            headerDivider.lineWidth = 0.75
            dividerColor.setStroke()
            headerDivider.stroke()

            // Wrapped plain text body
            let textRect = CGRect(
                x: padX,
                y: headerH + padTop,
                width: contentW,
                height: bodyH
            )
            attrText.draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                context: nil
            )

            NSGraphicsContext.restoreGraphicsState()

            // Outer Liquid Glass rim
            drawCardOuterRim(bounds: bounds, radius: radius, isDark: isDark)
        }) else {
            return nil
        }

        return (image, Size2D(width: Double(cardW), height: Double(cardH)))
    }

    // MARK: Drawing Helpers

    private static func drawCardOuterRim(bounds: CGRect, radius: CGFloat, isDark: Bool) {
        let rimRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        if isDark, let ctx = NSGraphicsContext.current?.cgContext {
            let safeR = max(0.0, min(radius, min(rimRect.width, rimRect.height) * 0.5))
            let cgPath = CGPath(roundedRect: rimRect, cornerWidth: safeR, cornerHeight: safeR, transform: nil)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

            ctx.saveGState()
            ctx.addPath(cgPath)
            ctx.setLineWidth(1.0)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            if let gradient = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    NSColor.white.withAlphaComponent(0.26).cgColor,
                    NSColor.white.withAlphaComponent(0.10).cgColor
                ] as CFArray,
                locations: nil
            ) {
                // Context is flipped (y=0 is top, y=maxY is bottom).
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rimRect.midX, y: rimRect.minY),
                    end: CGPoint(x: rimRect.midX, y: rimRect.maxY),
                    options: []
                )
            }
            ctx.restoreGState()
            return
        }

        let borderPath = NSBezierPath(
            roundedRect: rimRect,
            xRadius: radius,
            yRadius: radius
        )
        borderPath.lineWidth = 1.0
        lightInk.withAlphaComponent(0.12).setStroke()
        borderPath.stroke()
    }

    private static func renderOffscreen(
        logicalSize: CGSize,
        scale: Double,
        draw: (CGRect) -> Void
    ) -> CGImage? {
        let pixelW = max(1, Int((Double(logicalSize.width) * scale).rounded()))
        let pixelH = max(1, Int((Double(logicalSize.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.translateBy(x: 0, y: logicalSize.height)
        ctx.scaleBy(x: 1.0, y: -1.0)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        draw(CGRect(origin: .zero, size: logicalSize))
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }

    private static func drawCheckerboard(in rect: CGRect, cellSize: CGFloat) {
        let light = NSColor(srgbRed: 236.0 / 255.0, green: 238.0 / 255.0, blue: 242.0 / 255.0, alpha: 1.0)
        let mid = NSColor(srgbRed: 211.0 / 255.0, green: 215.0 / 255.0, blue: 223.0 / 255.0, alpha: 1.0)
        light.setFill()
        rect.fill()

        mid.setFill()
        let cols = Int(ceil(rect.width / cellSize))
        let rows = Int(ceil(rect.height / cellSize))
        for r in 0..<rows {
            for c in 0..<cols where (r + c) % 2 == 1 {
                let cell = CGRect(
                    x: rect.minX + CGFloat(c) * cellSize,
                    y: rect.minY + CGFloat(r) * cellSize,
                    width: cellSize,
                    height: cellSize
                )
                cell.fill()
            }
        }
    }

    private static func resolveIsDark(appearanceMode: AppAppearanceMode) -> Bool {
        switch appearanceMode {
        case .dark:
            return true
        case .light:
            return false
        case .system:
            return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    private static func looksLikeCode(_ text: String) -> Bool {
        let codeTokens = ["{", "}", ";", "->", "=>", "func ", "struct ", "class ", "import ", "const ", "def "]
        var matches = 0
        for token in codeTokens where text.contains(token) {
            matches += 1
            if matches >= 2 { return true }
        }
        return text.contains("\t") || text.contains("\n    ")
    }
}
