import AppKit
import SwiftUI
import VelaShotCore

extension Notification.Name {
    static let velaShotShowOperationGuide = Notification.Name("app.velacloud.velashot.showOperationGuide")
}

// MARK: - CoreGraphics <-> Foundation Geometry Bridges

private extension Rect2D {
    init(_ cgRect: CGRect) {
        self.init(
            x: Double(cgRect.origin.x),
            y: Double(cgRect.origin.y),
            width: Double(cgRect.size.width),
            height: Double(cgRect.size.height)
        )
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private extension Size2D {
    init(_ cgSize: CGSize) {
        self.init(width: Double(cgSize.width), height: Double(cgSize.height))
    }
}

// MARK: - Weak NSView Anchor Measurement Store

@MainActor
final class OperationGuideAnchorStore: ObservableObject {
    private final class WeakViewBox {
        let token: ObjectIdentifier
        weak var view: NSView?

        init(_ view: NSView) {
            self.token = ObjectIdentifier(view)
            self.view = view
        }
    }

    @Published private(set) var frames: [String: CGRect] = [:]
    weak var overlayView: NSView? {
        didSet {
            if isActive, overlayView != nil {
                scheduleRefresh()
            }
        }
    }

    private(set) var isActive = false
    private var entries: [String: [WeakViewBox]] = [:]
    private var resizeObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?

    deinit {
        refreshTask?.cancel()
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
        }
    }

    func setActive(_ active: Bool) {
        guard isActive != active else {
            if active { scheduleSettleRefreshes() }
            return
        }
        isActive = active
        refreshTask?.cancel()
        refreshTask = nil

        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }

        if active {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFrames()
                }
            }
            scheduleSettleRefreshes()
        } else {
            if !frames.isEmpty {
                frames = [:]
            }
        }
    }

    func register(id: String, view: NSView) {
        let token = ObjectIdentifier(view)
        var list = (entries[id] ?? []).filter { $0.view != nil }
        if !list.contains(where: { $0.token == token }) {
            list.append(WeakViewBox(view))
        }
        entries[id] = list
        if isActive {
            scheduleRefresh()
        }
    }

    func unregister(id: String, view: NSView) {
        let token = ObjectIdentifier(view)
        guard var list = entries[id] else { return }
        list.removeAll { $0.view == nil || $0.token == token }
        if list.isEmpty {
            entries.removeValue(forKey: id)
        } else {
            entries[id] = list
        }
        if isActive {
            scheduleRefresh()
        }
    }

    func notifyTargetLayoutChanged() {
        guard isActive else { return }
        scheduleRefresh()
    }

    func scheduleSettleRefreshes() {
        guard isActive else { return }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            self?.refreshFrames()
            try? await Task.sleep(nanoseconds: 45_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshFrames()
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshFrames()
        }
    }

    private func scheduleRefresh() {
        guard isActive else { return }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.refreshFrames()
        }
    }

    func refreshFrames() {
        guard isActive,
              let overlay = overlayView,
              let window = overlay.window else {
            return
        }
        var next: [String: CGRect] = [:]
        var emptyKeys: [String] = []
        for (id, list) in entries {
            let live = list.compactMap(\.view)
            if live.isEmpty {
                emptyKeys.append(id)
                continue
            }
            guard let target = live.last(where: { view in
                view.window === window
                    && !view.isHiddenOrHasHiddenAncestor
                    && view.alphaValue > 0.01
                    && view.bounds.width > 1
                    && view.bounds.height > 1
            }) else {
                continue
            }
            let inWindow = target.convert(target.bounds, to: nil)
            let inOverlay = overlay.convert(inWindow, from: nil)
            let rounded = CGRect(
                x: (inOverlay.origin.x * 2).rounded() / 2,
                y: (inOverlay.origin.y * 2).rounded() / 2,
                width: (inOverlay.size.width * 2).rounded() / 2,
                height: (inOverlay.size.height * 2).rounded() / 2
            )
            if rounded.width > 1 && rounded.height > 1 {
                next[id] = rounded
            }
        }
        for key in emptyKeys {
            entries.removeValue(forKey: key)
        }
        if frames != next {
            frames = next
        }
    }
}

private struct OperationGuideAnchorStoreKey: EnvironmentKey {
    static let defaultValue: OperationGuideAnchorStore? = nil
}

extension EnvironmentValues {
    var velaShotGuideAnchorStore: OperationGuideAnchorStore? {
        get { self[OperationGuideAnchorStoreKey.self] }
        set { self[OperationGuideAnchorStoreKey.self] = newValue }
    }
}

extension View {
    func velaShotGuideTarget(_ id: String) -> some View {
        modifier(OperationGuideTargetModifier(id: id))
    }
}

private struct OperationGuideTargetModifier: ViewModifier {
    @Environment(\.velaShotGuideAnchorStore) private var store
    let id: String

    func body(content: Content) -> some View {
        if let store {
            content.background(OperationGuideTargetProbe(id: id, store: store).allowsHitTesting(false))
        } else {
            content
        }
    }
}

private final class OperationGuideTargetNSView: NSView {
    var onLayout: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onLayout?()
    }
}

private struct OperationGuideTargetProbe: NSViewRepresentable {
    let id: String
    let store: OperationGuideAnchorStore

    final class Coordinator {
        var registeredID: String?
        weak var store: OperationGuideAnchorStore?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> OperationGuideTargetNSView {
        let view = OperationGuideTargetNSView()
        view.onLayout = { [weak store] in
            Task { @MainActor in
                store?.notifyTargetLayoutChanged()
            }
        }
        context.coordinator.registeredID = id
        context.coordinator.store = store
        store.register(id: id, view: view)
        return view
    }

    func updateNSView(_ view: OperationGuideTargetNSView, context: Context) {
        if context.coordinator.registeredID != id {
            if let oldID = context.coordinator.registeredID {
                context.coordinator.store?.unregister(id: oldID, view: view)
            }
            context.coordinator.registeredID = id
            context.coordinator.store = store
            store.register(id: id, view: view)
        } else {
            store.register(id: id, view: view)
        }
    }

    static func dismantleNSView(_ view: OperationGuideTargetNSView, coordinator: Coordinator) {
        view.onLayout = nil
        if let id = coordinator.registeredID {
            coordinator.store?.unregister(id: id, view: view)
        }
    }
}

private final class OperationGuideOverlayNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var onAttach: ((NSView) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onAttach?(self)
        }
    }

    override func layout() {
        super.layout()
        if window != nil {
            onAttach?(self)
        }
    }
}

private struct OperationGuideOverlayAnchor: NSViewRepresentable {
    let store: OperationGuideAnchorStore

    func makeNSView(context: Context) -> OperationGuideOverlayNSView {
        let view = OperationGuideOverlayNSView()
        store.overlayView = view
        view.onAttach = { [weak store] attached in
            Task { @MainActor in
                guard let store else { return }
                if store.overlayView !== attached {
                    store.overlayView = attached
                } else if store.isActive {
                    store.notifyTargetLayoutChanged()
                }
            }
        }
        return view
    }

    func updateNSView(_ view: OperationGuideOverlayNSView, context: Context) {
        if store.overlayView !== view {
            store.overlayView = view
        }
    }

    static func dismantleNSView(_ view: OperationGuideOverlayNSView, coordinator: ()) {
        view.onAttach = nil
    }
}

// MARK: - Contextual "?" Trigger Button

struct OperationGuideHelpButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    let stepID: String?
    let theme: VelaShotTheme
    let languageOverride: String?
    var tooltipKey: String = "guide.help_page_tooltip"

    var body: some View {
        let tooltip = L10n.tr(tooltipKey, languageOverride: languageOverride)
        Button {
            NotificationCenter.default.post(name: .velaShotShowOperationGuide, object: stepID)
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isHovered ? theme.teal : theme.subtle)
                .frame(width: 24, height: 24)
                .background(
                    isHovered ? theme.teal.opacity(theme.isDark ? 0.16 : 0.10) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: isHovered)
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }
}

// MARK: - Pure Vector Even-Odd Scrim & Unified Bubble Shapes

private struct OperationGuideCardHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 240
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 40 { value = next }
    }
}

/// Pure vector even-odd scrim cutout shape (strictly avoids `.blendMode(.destinationOut)`).
private struct OperationGuideScrimShape: Shape {
    let cutouts: [GuideSpotlightRect]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        for item in cutouts {
            let cg = item.rect.cgRect
            let radius = min(CGFloat(item.cornerRadius), min(cg.width, cg.height) / 2)
            path.addRoundedRect(
                in: cg,
                cornerSize: CGSize(width: radius, height: radius),
                style: .continuous
            )
        }
        return path
    }
}

/// Unified floating coach-mark card + directional triangular beak shape.
struct OperationGuideBubbleShape: Shape {
    var cornerRadius: CGFloat = 16
    var arrowEdge: GuideCardEdge?
    var arrowOffset: CGFloat = 0
    var arrowWidth: CGFloat = 18
    var arrowHeight: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, min(rect.width, rect.height) / 2)
        let hw = arrowWidth / 2
        let ah = arrowHeight
        let tipRound: CGFloat = 1.6

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))

        // Top edge
        if arrowEdge == .top {
            let ax = min(max(rect.minX + arrowOffset, rect.minX + r + hw + 2), rect.maxX - r - hw - 2)
            path.addLine(to: CGPoint(x: ax - hw, y: rect.minY))
            path.addLine(to: CGPoint(x: ax - tipRound, y: rect.minY - ah + tipRound))
            path.addQuadCurve(
                to: CGPoint(x: ax + tipRound, y: rect.minY - ah + tipRound),
                control: CGPoint(x: ax, y: rect.minY - ah)
            )
            path.addLine(to: CGPoint(x: ax + hw, y: rect.minY))
        }
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )

        // Trailing (right) edge
        if arrowEdge == .trailing {
            let ay = min(max(rect.minY + arrowOffset, rect.minY + r + hw + 2), rect.maxY - r - hw - 2)
            path.addLine(to: CGPoint(x: rect.maxX, y: ay - hw))
            path.addLine(to: CGPoint(x: rect.maxX + ah - tipRound, y: ay - tipRound))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX + ah - tipRound, y: ay + tipRound),
                control: CGPoint(x: rect.maxX + ah, y: ay)
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: ay + hw))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.maxY - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )

        // Bottom edge
        if arrowEdge == .bottom {
            let ax = min(max(rect.minX + arrowOffset, rect.minX + r + hw + 2), rect.maxX - r - hw - 2)
            path.addLine(to: CGPoint(x: ax + hw, y: rect.maxY))
            path.addLine(to: CGPoint(x: ax + tipRound, y: rect.maxY + ah - tipRound))
            path.addQuadCurve(
                to: CGPoint(x: ax - tipRound, y: rect.maxY + ah - tipRound),
                control: CGPoint(x: ax, y: rect.maxY + ah)
            )
            path.addLine(to: CGPoint(x: ax - hw, y: rect.maxY))
        }
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.maxY - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )

        // Leading (left) edge
        if arrowEdge == .leading {
            let ay = min(max(rect.minY + arrowOffset, rect.minY + r + hw + 2), rect.maxY - r - hw - 2)
            path.addLine(to: CGPoint(x: rect.minX, y: ay + hw))
            path.addLine(to: CGPoint(x: rect.minX - ah + tipRound, y: ay + tipRound))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX - ah + tipRound, y: ay - tipRound),
                control: CGPoint(x: rect.minX - ah, y: ay)
            )
            path.addLine(to: CGPoint(x: rect.minX, y: ay - hw))
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )

        path.closeSubpath()
        return path
    }
}

// MARK: - Interactive Spotlight Walkthrough Overlay

struct OperationGuideOverlay: View {
    @Environment(\.layoutDirection) private var appLayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: OperationGuideAnchorStore
    @Binding var currentIndex: Int

    let theme: VelaShotTheme
    let languageOverride: String?
    var steps: [OperationGuideStep] = VelaShotOperationGuide.steps
    var overrideFrames: [String: CGRect]? = nil
    let onSelectStep: (Int) -> Void
    let onDismiss: () -> Void

    @State private var measuredCardHeight: CGFloat = 246

    private var clampedIndex: Int {
        VelaShotOperationGuide.clampedIndex(currentIndex, in: steps)
    }

    private var step: OperationGuideStep {
        steps[clampedIndex]
    }

    private var activeRects: [String: Rect2D] {
        let source = overrideFrames ?? store.frames
        var converted: [String: Rect2D] = [:]
        converted.reserveCapacity(source.count)
        for (key, rect) in source {
            converted[key] = Rect2D(rect)
        }
        return converted
    }

    var body: some View {
        GeometryReader { proxy in
            let canvasSize = proxy.size
            let spotlights = OperationGuideGeometry.resolveSpotlights(
                for: step,
                frames: activeRects,
                canvasSize: Size2D(canvasSize)
            )
            let cardWidth = min(392, max(280, canvasSize.width - 36))
            let layout = OperationGuideGeometry.solveCardLayout(
                canvasSize: Size2D(canvasSize),
                safeInsets: GuideEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18),
                spotlights: spotlights,
                preferredEdge: step.preferredEdge,
                preferredAlignment: step.preferredAlignment,
                cardSize: Size2D(width: Double(cardWidth), height: Double(measuredCardHeight))
            )
            let cardFrame = layout.cardFrame.cgRect
            let animation: Animation? = reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86)

            ZStack(alignment: .topLeading) {
                OperationGuideOverlayAnchor(store: store)
                    .frame(width: canvasSize.width, height: canvasSize.height)
                    .allowsHitTesting(false)

                // Dimmed backdrop with pure vector even-odd rounded cutouts
                OperationGuideScrimShape(cutouts: spotlights)
                    .fill(Color.black.opacity(theme.isDark ? 0.58 : 0.42), style: FillStyle(eoFill: true))
                    .frame(width: canvasSize.width, height: canvasSize.height)
                    .contentShape(Rectangle())
                    .animation(animation, value: spotlights)

                // Accent borders framing each highlighted cutout
                ForEach(spotlights) { item in
                    let cg = item.rect.cgRect
                    RoundedRectangle(cornerRadius: CGFloat(item.cornerRadius), style: .continuous)
                        .stroke(theme.teal, lineWidth: 2.2)
                        .shadow(color: theme.teal.opacity(theme.isDark ? 0.48 : 0.32), radius: 6, y: 1)
                        .frame(width: cg.width, height: cg.height)
                        .position(x: cg.midX, y: cg.midY)
                        .allowsHitTesting(false)
                }
                .animation(animation, value: spotlights)

                // Floating coach-mark card with directional beak
                OperationGuidePopoverCard(
                    step: step,
                    currentIndex: clampedIndex,
                    totalSteps: steps.count,
                    arrowEdge: layout.arrowEdge,
                    arrowOffset: CGFloat(layout.arrowOffset),
                    theme: theme,
                    languageOverride: languageOverride,
                    onSelectStep: onSelectStep,
                    onPrevious: goPrevious,
                    onNextOrFinish: goNextOrFinish,
                    onDismiss: onDismiss
                )
                .environment(\.layoutDirection, appLayoutDirection)
                .frame(width: cardFrame.width)
                .background {
                    GeometryReader { cardProxy in
                        Color.clear.preference(key: OperationGuideCardHeightKey.self, value: cardProxy.size.height)
                    }
                }
                .offset(x: cardFrame.minX, y: cardFrame.minY)
                .animation(animation, value: layout)

                // Keyboard navigation bindings while tour overlay is active
                Group {
                    Button("") { onDismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("") { goPrevious() }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button("") { goNextOrFinish() }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
                .labelsHidden()
                .frame(width: 0, height: 0)
                .opacity(0.001)
                .accessibilityHidden(true)
            }
            .environment(\.layoutDirection, .leftToRight)
            .onPreferenceChange(OperationGuideCardHeightKey.self) { height in
                if abs(measuredCardHeight - height) > 1 {
                    measuredCardHeight = height
                }
            }
            .onChange(of: canvasSize) { _, _ in
                store.refreshFrames()
            }
        }
        .onAppear {
            store.setActive(true)
        }
        .onDisappear {
            store.setActive(false)
        }
        .onChange(of: currentIndex) { _, _ in
            store.scheduleSettleRefreshes()
        }
    }

    private func goPrevious() {
        if let prev = VelaShotOperationGuide.previousIndex(from: clampedIndex, in: steps) {
            onSelectStep(prev)
        }
    }

    private func goNextOrFinish() {
        if let next = VelaShotOperationGuide.nextIndex(from: clampedIndex, in: steps) {
            onSelectStep(next)
        } else {
            onDismiss()
        }
    }
}

// MARK: - Floating Coach-Mark Card

private struct OperationGuidePopoverCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var skipHovered = false

    let step: OperationGuideStep
    let currentIndex: Int
    let totalSteps: Int
    let arrowEdge: GuideCardEdge?
    let arrowOffset: CGFloat
    let theme: VelaShotTheme
    let languageOverride: String?
    let onSelectStep: (Int) -> Void
    let onPrevious: () -> Void
    let onNextOrFinish: () -> Void
    let onDismiss: () -> Void

    private var hasPrevious: Bool { currentIndex > 0 }
    private var isLastStep: Bool { currentIndex + 1 >= totalSteps }

    private var cardSurface: Color {
        theme.isDark
            ? Color(.sRGB, red: 30.0 / 255.0, green: 34.0 / 255.0, blue: 44.0 / 255.0, opacity: 1.0)
            : Color.white
    }

    private var cardBorder: Color {
        theme.isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
    }

    var body: some View {
        let bubbleShape = OperationGuideBubbleShape(
            cornerRadius: 16,
            arrowEdge: arrowEdge,
            arrowOffset: arrowOffset,
            arrowWidth: 18,
            arrowHeight: 9
        )

        VStack(alignment: .leading, spacing: 14) {
            // Header: icon badge + title + counter + skip
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: step.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.teal)
                    .frame(width: 32, height: 32)
                    .background(
                        theme.teal.opacity(theme.isDark ? 0.22 : 0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .accessibilityHidden(true)

                Text(L10n.tr(step.titleKey, languageOverride: languageOverride))
                    .font(.system(size: 15.5, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.inkStrong)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Text("\(currentIndex + 1) / \(totalSteps)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.muted)

                Button(action: onDismiss) {
                    Text(L10n.tr("guide.action.skip", languageOverride: languageOverride))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(skipHovered ? theme.inkStrong : theme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            skipHovered ? theme.inkStrong.opacity(theme.isDark ? 0.08 : 0.05) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .onHover { skipHovered = $0 }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: skipHovered)
                .accessibilityLabel(L10n.tr("guide.action.skip_a11y", languageOverride: languageOverride))
            }

            // Main description
            Text(L10n.tr(step.bodyKey, languageOverride: languageOverride))
                .font(.system(size: 13))
                .lineSpacing(4.5)
                .foregroundStyle(theme.ink.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            // Secondary hint / tip callout box
            if let tipKey = step.tipKey {
                let tipText = L10n.tr(tipKey, languageOverride: languageOverride)
                if !tipText.isEmpty {
                    Text(tipText)
                        .font(.system(size: 12))
                        .lineSpacing(4)
                        .foregroundStyle(theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            theme.inkStrong.opacity(theme.isDark ? 0.06 : 0.035),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(theme.line, lineWidth: 1)
                        }
                }
            }

            // Footer: clickable capsule/dot progress indicator + Previous / Next buttons
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    ForEach(0..<totalSteps, id: \.self) { index in
                        let isCurrent = index == currentIndex
                        Button {
                            onSelectStep(index)
                        } label: {
                            Capsule()
                                .fill(isCurrent ? theme.teal : theme.inkStrong.opacity(theme.isDark ? 0.24 : 0.18))
                                .frame(width: isCurrent ? 18 : 6, height: 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            L10n.format("guide.progress.step_a11y", languageOverride: languageOverride, index + 1)
                        )
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: currentIndex)

                Spacer(minLength: 10)

                if hasPrevious {
                    Button(L10n.tr("guide.action.previous", languageOverride: languageOverride), action: onPrevious)
                        .buttonStyle(OperationGuideBorderedButtonStyle(theme: theme))
                }

                Button(
                    L10n.tr(isLastStep ? "guide.action.finish" : "guide.action.next", languageOverride: languageOverride),
                    action: onNextOrFinish
                )
                .buttonStyle(OperationGuideFilledButtonStyle(theme: theme))
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background {
            bubbleShape
                .fill(cardSurface)
                .shadow(color: Color.black.opacity(theme.isDark ? 0.50 : 0.20), radius: 24, y: 10)
                .shadow(color: Color.black.opacity(theme.isDark ? 0.26 : 0.08), radius: 4, y: 2)
        }
        .overlay {
            bubbleShape
                .stroke(cardBorder, lineWidth: 1)
        }
    }
}

// MARK: - Guide Action Button Styles (Matching Vela Coach-Mark Craft)

private struct OperationGuideBorderedButtonStyle: ButtonStyle {
    let theme: VelaShotTheme

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, theme: theme)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let theme: VelaShotTheme
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.inkStrong)
                .padding(.horizontal, 13)
                .frame(height: 29)
                .background(
                    (isHovered
                        ? theme.inkStrong.opacity(theme.isDark ? 0.11 : 0.06)
                        : theme.inkStrong.opacity(theme.isDark ? 0.06 : 0.03))
                        .opacity(configuration.isPressed ? 0.72 : 1.0),
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(theme.panelBorder, lineWidth: 1)
                )
                .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
                .onHover { isHovered = $0 }
        }
    }
}

private struct OperationGuideFilledButtonStyle: ButtonStyle {
    let theme: VelaShotTheme

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, theme: theme)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let theme: VelaShotTheme
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(theme.onAccent)
                .padding(.horizontal, 14)
                .frame(height: 29)
                .background(
                    shape
                        .fill(theme.teal)
                        .opacity(configuration.isPressed ? 0.84 : (isHovered ? 0.93 : 1.0))
                )
                .shadow(
                    color: theme.accentGlowShadow.opacity(isHovered ? 0.85 : 0.55),
                    radius: isHovered ? 6 : 4,
                    y: 1.5
                )
                .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
                .onHover { isHovered = $0 }
        }
    }
}
