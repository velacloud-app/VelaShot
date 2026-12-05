import Foundation

/// Declares a UI region to cut out and highlight during an interactive walkthrough step.
public struct GuideTargetSpec: Equatable, Identifiable, Sendable {
    public let id: String
    public let padding: Double
    public let cornerRadius: Double

    public init(id: String, padding: Double = 6, cornerRadius: Double = 12) {
        self.id = id
        self.padding = max(0, padding)
        self.cornerRadius = max(0, cornerRadius)
    }
}

/// Edge of the spotlight region (or coach-mark bubble beak) used by the layout solver.
public enum GuideCardEdge: String, Equatable, Sendable {
    case top
    case bottom
    case leading
    case trailing
}

/// Cross-axis alignment preference for the floating coach-mark card.
public enum GuideCardAlignment: String, Equatable, Sendable {
    case leading
    case center
    case trailing
}

/// Immutable descriptor for one step in VelaShot's interactive Spotlight Walkthrough Tour.
public struct OperationGuideStep: Equatable, Identifiable, Sendable {
    public let id: String
    public let page: String
    public let icon: String
    public let titleKey: String
    public let bodyKey: String
    public let tipKey: String?
    public let targets: [GuideTargetSpec]
    public let fallbackTargets: [GuideTargetSpec]
    public let preferredEdge: GuideCardEdge
    public let preferredAlignment: GuideCardAlignment

    public init(
        id: String,
        page: String,
        icon: String,
        titleKey: String,
        bodyKey: String,
        tipKey: String? = nil,
        targets: [GuideTargetSpec],
        fallbackTargets: [GuideTargetSpec] = [],
        preferredEdge: GuideCardEdge = .bottom,
        preferredAlignment: GuideCardAlignment = .trailing
    ) {
        self.id = id
        self.page = page
        self.icon = icon
        self.titleKey = titleKey
        self.bodyKey = bodyKey
        self.tipKey = tipKey
        self.targets = targets
        self.fallbackTargets = fallbackTargets
        self.preferredEdge = preferredEdge
        self.preferredAlignment = preferredAlignment
    }
}

/// Resolved, clipped, overlap-free spotlight cutout rectangle in overlay canvas coordinates.
public struct GuideSpotlightRect: Equatable, Identifiable, Sendable {
    public let id: String
    public let rect: Rect2D
    public let cornerRadius: Double

    public init(id: String, rect: Rect2D, cornerRadius: Double) {
        self.id = id
        self.rect = rect
        self.cornerRadius = cornerRadius
    }
}

/// Safe margin insets inside the overlay canvas where the coach-mark card may sit.
public struct GuideEdgeInsets: Equatable, Sendable {
    public let top: Double
    public let leading: Double
    public let bottom: Double
    public let trailing: Double

    public init(top: Double = 16, leading: Double = 16, bottom: Double = 16, trailing: Double = 16) {
        self.top = top
        self.leading = leading
        self.bottom = bottom
        self.trailing = trailing
    }
}

/// Solved placement and directional beak geometry for the floating coach-mark card.
public struct GuideCardLayout: Equatable, Sendable {
    public let cardFrame: Rect2D
    public let arrowEdge: GuideCardEdge?
    public let arrowOffset: Double

    public init(cardFrame: Rect2D, arrowEdge: GuideCardEdge?, arrowOffset: Double) {
        self.cardFrame = cardFrame
        self.arrowEdge = arrowEdge
        self.arrowOffset = arrowOffset
    }
}

/// Pure-Foundation geometry solver for even-odd spotlight cutouts and collision-free coach-mark placement.
public enum OperationGuideGeometry {
    public static func resolveSpotlights(
        for step: OperationGuideStep,
        frames: [String: Rect2D],
        canvasSize: Size2D,
        edgeMargin: Double = 4
    ) -> [GuideSpotlightRect] {
        let primary = deduplicateOverlaps(
            resolveSpecs(step.targets, frames: frames, canvasSize: canvasSize, edgeMargin: edgeMargin)
        )
        if !primary.isEmpty {
            return primary
        }
        return deduplicateOverlaps(
            resolveSpecs(step.fallbackTargets, frames: frames, canvasSize: canvasSize, edgeMargin: edgeMargin)
        )
    }

    /// Guarantees all spotlight cutouts are pairwise disjoint so an even-odd vector scrim never inverts.
    private static func deduplicateOverlaps(_ rects: [GuideSpotlightRect]) -> [GuideSpotlightRect] {
        guard rects.count > 1 else { return rects }
        var result = rects
        for i in 0..<result.count {
            for j in (i + 1)..<result.count {
                let a = result[i].rect
                let b = result[j].rect
                let inter = a.intersection(b)
                guard !inter.isEmpty, inter.width > 0.5, inter.height > 0.5 else { continue }

                // Trim shallow padding overlaps along the shorter overlap axis to keep cutouts cleanly separated.
                if inter.height <= inter.width && inter.height <= 16 {
                    let trim = (inter.height * 0.5) + 1
                    if a.midY <= b.midY {
                        let newA = Rect2D(x: a.minX, y: a.minY, width: a.width, height: max(8, a.height - trim))
                        let newB = Rect2D(x: b.minX, y: b.minY + trim, width: b.width, height: max(8, b.height - trim))
                        result[i] = GuideSpotlightRect(
                            id: result[i].id,
                            rect: newA,
                            cornerRadius: min(result[i].cornerRadius, min(newA.width, newA.height) * 0.5)
                        )
                        result[j] = GuideSpotlightRect(
                            id: result[j].id,
                            rect: newB,
                            cornerRadius: min(result[j].cornerRadius, min(newB.width, newB.height) * 0.5)
                        )
                    } else {
                        let newB = Rect2D(x: b.minX, y: b.minY, width: b.width, height: max(8, b.height - trim))
                        let newA = Rect2D(x: a.minX, y: a.minY + trim, width: a.width, height: max(8, a.height - trim))
                        result[i] = GuideSpotlightRect(
                            id: result[i].id,
                            rect: newA,
                            cornerRadius: min(result[i].cornerRadius, min(newA.width, newA.height) * 0.5)
                        )
                        result[j] = GuideSpotlightRect(
                            id: result[j].id,
                            rect: newB,
                            cornerRadius: min(result[j].cornerRadius, min(newB.width, newB.height) * 0.5)
                        )
                    }
                } else if inter.width <= 16 {
                    let trim = (inter.width * 0.5) + 1
                    if a.midX <= b.midX {
                        let newA = Rect2D(x: a.minX, y: a.minY, width: max(8, a.width - trim), height: a.height)
                        let newB = Rect2D(x: b.minX + trim, y: b.minY, width: max(8, b.width - trim), height: b.height)
                        result[i] = GuideSpotlightRect(
                            id: result[i].id,
                            rect: newA,
                            cornerRadius: min(result[i].cornerRadius, min(newA.width, newA.height) * 0.5)
                        )
                        result[j] = GuideSpotlightRect(
                            id: result[j].id,
                            rect: newB,
                            cornerRadius: min(result[j].cornerRadius, min(newB.width, newB.height) * 0.5)
                        )
                    } else {
                        let newB = Rect2D(x: b.minX, y: b.minY, width: max(8, b.width - trim), height: b.height)
                        let newA = Rect2D(x: a.minX + trim, y: a.minY, width: max(8, a.width - trim), height: a.height)
                        result[i] = GuideSpotlightRect(
                            id: result[i].id,
                            rect: newA,
                            cornerRadius: min(result[i].cornerRadius, min(newA.width, newA.height) * 0.5)
                        )
                        result[j] = GuideSpotlightRect(
                            id: result[j].id,
                            rect: newB,
                            cornerRadius: min(result[j].cornerRadius, min(newB.width, newB.height) * 0.5)
                        )
                    }
                } else {
                    // Deep overlap: merge into one clean union spotlight to guarantee zero even-odd inversion.
                    let merged = a.union(b)
                    let radius = min(
                        max(result[i].cornerRadius, result[j].cornerRadius),
                        min(merged.width, merged.height) * 0.5
                    )
                    result[i] = GuideSpotlightRect(id: result[i].id, rect: merged, cornerRadius: radius)
                    result.remove(at: j)
                    return deduplicateOverlaps(result)
                }
            }
        }
        return result
    }

    private static func resolveSpecs(
        _ specs: [GuideTargetSpec],
        frames: [String: Rect2D],
        canvasSize: Size2D,
        edgeMargin: Double
    ) -> [GuideSpotlightRect] {
        guard canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > edgeMargin * 2,
              canvasSize.height > edgeMargin * 2 else {
            return []
        }
        let clipBounds = Rect2D(
            x: edgeMargin,
            y: edgeMargin,
            width: canvasSize.width - edgeMargin * 2,
            height: canvasSize.height - edgeMargin * 2
        )
        var resolved: [GuideSpotlightRect] = []
        for spec in specs {
            guard let raw = frames[spec.id],
                  raw.x.isFinite, raw.y.isFinite,
                  raw.width.isFinite, raw.height.isFinite,
                  raw.width > 1, raw.height > 1 else {
                continue
            }
            let padded = raw.insetBy(dx: -spec.padding, dy: -spec.padding)
            let clipped = padded.intersection(clipBounds)
            guard !clipped.isEmpty, clipped.width > 8, clipped.height > 8 else { continue }
            let clampedRadius = min(spec.cornerRadius, min(clipped.width, clipped.height) * 0.5)
            resolved.append(GuideSpotlightRect(id: spec.id, rect: clipped, cornerRadius: clampedRadius))
        }
        return resolved
    }

    public static func solveCardLayout(
        canvasSize: Size2D,
        safeInsets: GuideEdgeInsets = GuideEdgeInsets(),
        spotlights: [GuideSpotlightRect],
        preferredEdge: GuideCardEdge,
        preferredAlignment: GuideCardAlignment,
        cardSize: Size2D,
        cornerRadius: Double = 16,
        gap: Double = 16,
        arrowWidth: Double = 18
    ) -> GuideCardLayout {
        let safeWidth = max(1, canvasSize.width - safeInsets.leading - safeInsets.trailing)
        let safeHeight = max(1, canvasSize.height - safeInsets.top - safeInsets.bottom)
        let safeRect = Rect2D(x: safeInsets.leading, y: safeInsets.top, width: safeWidth, height: safeHeight)

        let width = min(max(1, cardSize.width), safeRect.width)
        let height = min(max(1, cardSize.height), safeRect.height)

        guard let firstSpotlight = spotlights.first else {
            return centeredLayout(in: safeRect, width: width, height: height)
        }

        let unionRect = spotlights.dropFirst().reduce(firstSpotlight.rect) { $0.union($1.rect) }
        let orderedEdges = edgeOrder(startingWith: preferredEdge)

        // First try placing cleanly outside the union of all spotlights without overlapping any spotlight.
        if let layout = firstFittingLayout(
            anchorRect: unionRect,
            spotlights: spotlights,
            edges: orderedEdges,
            alignment: preferredAlignment,
            safeRect: safeRect,
            width: width,
            height: height,
            cornerRadius: cornerRadius,
            gap: gap,
            arrowWidth: arrowWidth
        ) {
            return layout
        }

        // If spotlights are spatially separated (e.g. sidebar + detail pane), anchor against the primary
        // spotlight while still verifying zero collision with every spotlight rect.
        if spotlights.count > 1,
           let layout = firstFittingLayout(
               anchorRect: firstSpotlight.rect,
               spotlights: spotlights,
               edges: orderedEdges,
               alignment: preferredAlignment,
               safeRect: safeRect,
               width: width,
               height: height,
               cornerRadius: cornerRadius,
               gap: gap,
               arrowWidth: arrowWidth
           ) {
            return layout
        }

        // Fallback for compact windows: pick the edge with the largest clearance against the primary spotlight.
        let anchor = spotlights.count > 1 ? firstSpotlight.rect : unionRect
        let bestEdge = orderedEdges.max {
            clearance(for: $0, around: anchor, in: safeRect, gap: gap)
                < clearance(for: $1, around: anchor, in: safeRect, gap: gap)
        } ?? preferredEdge

        let clampedFrame = clampedCandidateFrame(
            edge: bestEdge,
            anchorRect: anchor,
            alignment: preferredAlignment,
            safeRect: safeRect,
            width: width,
            height: height,
            gap: gap
        )
        let overlapsAny = spotlights.contains { !$0.rect.insetBy(dx: 2, dy: 2).intersection(clampedFrame).isEmpty }
        if overlapsAny {
            return GuideCardLayout(cardFrame: clampedFrame, arrowEdge: nil, arrowOffset: 0)
        }
        let arrowEdge = oppositeEdge(of: bestEdge)
        let arrowOffset = computeArrowOffset(
            arrowEdge: arrowEdge,
            cardFrame: clampedFrame,
            spotlights: spotlights,
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth
        )
        return GuideCardLayout(cardFrame: clampedFrame, arrowEdge: arrowEdge, arrowOffset: arrowOffset)
    }

    private static func centeredLayout(in safeRect: Rect2D, width: Double, height: Double) -> GuideCardLayout {
        let frame = Rect2D(
            x: safeRect.midX - width * 0.5,
            y: safeRect.midY - height * 0.5,
            width: width,
            height: height
        )
        return GuideCardLayout(cardFrame: frame, arrowEdge: nil, arrowOffset: 0)
    }

    private static func edgeOrder(startingWith preferred: GuideCardEdge) -> [GuideCardEdge] {
        switch preferred {
        case .bottom: return [.bottom, .top, .trailing, .leading]
        case .top: return [.top, .bottom, .trailing, .leading]
        case .trailing: return [.trailing, .bottom, .top, .leading]
        case .leading: return [.leading, .trailing, .bottom, .top]
        }
    }

    private static func oppositeEdge(of edge: GuideCardEdge) -> GuideCardEdge {
        switch edge {
        case .top: return .bottom
        case .bottom: return .top
        case .leading: return .trailing
        case .trailing: return .leading
        }
    }

    private static func clearance(for edge: GuideCardEdge, around anchor: Rect2D, in safeRect: Rect2D, gap: Double) -> Double {
        switch edge {
        case .bottom: return safeRect.maxY - (anchor.maxY + gap)
        case .top: return (anchor.minY - gap) - safeRect.minY
        case .trailing: return safeRect.maxX - (anchor.maxX + gap)
        case .leading: return (anchor.minX - gap) - safeRect.minX
        }
    }

    private static func firstFittingLayout(
        anchorRect: Rect2D,
        spotlights: [GuideSpotlightRect],
        edges: [GuideCardEdge],
        alignment: GuideCardAlignment,
        safeRect: Rect2D,
        width: Double,
        height: Double,
        cornerRadius: Double,
        gap: Double,
        arrowWidth: Double
    ) -> GuideCardLayout? {
        for edge in edges {
            let room = clearance(for: edge, around: anchorRect, in: safeRect, gap: gap)
            let required = (edge == .top || edge == .bottom) ? height : width
            guard room >= required else { continue }

            let candidate = clampedCandidateFrame(
                edge: edge,
                anchorRect: anchorRect,
                alignment: alignment,
                safeRect: safeRect,
                width: width,
                height: height,
                gap: gap
            )
            let collides = spotlights.contains { !$0.rect.insetBy(dx: -4, dy: -4).intersection(candidate).isEmpty }
            if !collides {
                let arrowEdge = oppositeEdge(of: edge)
                let arrowOffset = computeArrowOffset(
                    arrowEdge: arrowEdge,
                    cardFrame: candidate,
                    spotlights: spotlights,
                    cornerRadius: cornerRadius,
                    arrowWidth: arrowWidth
                )
                return GuideCardLayout(cardFrame: candidate, arrowEdge: arrowEdge, arrowOffset: arrowOffset)
            }
        }
        return nil
    }

    private static func clampedCandidateFrame(
        edge: GuideCardEdge,
        anchorRect: Rect2D,
        alignment: GuideCardAlignment,
        safeRect: Rect2D,
        width: Double,
        height: Double,
        gap: Double
    ) -> Rect2D {
        var originX: Double
        var originY: Double
        switch edge {
        case .bottom:
            originY = anchorRect.maxY + gap
            originX = alignedCoordinate(
                anchorMin: anchorRect.minX,
                anchorMid: anchorRect.midX,
                anchorMax: anchorRect.maxX,
                cardLength: width,
                alignment: alignment
            )
        case .top:
            originY = anchorRect.minY - gap - height
            originX = alignedCoordinate(
                anchorMin: anchorRect.minX,
                anchorMid: anchorRect.midX,
                anchorMax: anchorRect.maxX,
                cardLength: width,
                alignment: alignment
            )
        case .trailing:
            originX = anchorRect.maxX + gap
            originY = alignedCoordinate(
                anchorMin: anchorRect.minY,
                anchorMid: anchorRect.midY,
                anchorMax: anchorRect.maxY,
                cardLength: height,
                alignment: alignment
            )
        case .leading:
            originX = anchorRect.minX - gap - width
            originY = alignedCoordinate(
                anchorMin: anchorRect.minY,
                anchorMid: anchorRect.midY,
                anchorMax: anchorRect.maxY,
                cardLength: height,
                alignment: alignment
            )
        }
        originX = min(max(originX, safeRect.minX), safeRect.maxX - width)
        originY = min(max(originY, safeRect.minY), safeRect.maxY - height)
        return Rect2D(x: originX, y: originY, width: width, height: height)
    }

    private static func alignedCoordinate(
        anchorMin: Double,
        anchorMid: Double,
        anchorMax: Double,
        cardLength: Double,
        alignment: GuideCardAlignment
    ) -> Double {
        switch alignment {
        case .leading: return anchorMin
        case .center: return anchorMid - cardLength * 0.5
        case .trailing: return anchorMax - cardLength
        }
    }

    private static func computeArrowOffset(
        arrowEdge: GuideCardEdge,
        cardFrame: Rect2D,
        spotlights: [GuideSpotlightRect],
        cornerRadius: Double,
        arrowWidth: Double
    ) -> Double {
        let inset = cornerRadius + arrowWidth * 0.5 + 6
        switch arrowEdge {
        case .top, .bottom:
            let minX = cardFrame.minX + inset
            let maxX = cardFrame.maxX - inset
            guard minX <= maxX else { return cardFrame.width * 0.5 }
            let facing = selectFacingRect(arrowEdge: arrowEdge, cardFrame: cardFrame, spotlights: spotlights)
            let overlapMin = max(minX, facing.minX + 8)
            let overlapMax = min(maxX, facing.maxX - 8)
            let targetX: Double
            if overlapMin <= overlapMax {
                targetX = min(max(facing.midX, overlapMin), overlapMax)
            } else {
                targetX = min(max(facing.midX, minX), maxX)
            }
            return targetX - cardFrame.minX

        case .leading, .trailing:
            let minY = cardFrame.minY + inset
            let maxY = cardFrame.maxY - inset
            guard minY <= maxY else { return cardFrame.height * 0.5 }
            let facing = selectFacingRect(arrowEdge: arrowEdge, cardFrame: cardFrame, spotlights: spotlights)
            let overlapMin = max(minY, facing.minY + 8)
            let overlapMax = min(maxY, facing.maxY - 8)
            let targetY: Double
            if overlapMin <= overlapMax {
                targetY = min(max(facing.midY, overlapMin), overlapMax)
            } else {
                targetY = min(max(facing.midY, minY), maxY)
            }
            return targetY - cardFrame.minY
        }
    }

    private static func selectFacingRect(
        arrowEdge: GuideCardEdge,
        cardFrame: Rect2D,
        spotlights: [GuideSpotlightRect]
    ) -> Rect2D {
        let rects = spotlights.map(\.rect)
        switch arrowEdge {
        case .top:
            let above = rects.filter { $0.maxY <= cardFrame.minY + 8 }
            let overlappingX = above.filter { $0.maxX > cardFrame.minX && $0.minX < cardFrame.maxX }
            let candidates = overlappingX.isEmpty ? (above.isEmpty ? rects : above) : overlappingX
            return candidates.max(by: { $0.maxY < $1.maxY }) ?? rects[0]
        case .bottom:
            let below = rects.filter { $0.minY >= cardFrame.maxY - 8 }
            let overlappingX = below.filter { $0.maxX > cardFrame.minX && $0.minX < cardFrame.maxX }
            let candidates = overlappingX.isEmpty ? (below.isEmpty ? rects : below) : overlappingX
            return candidates.min(by: { $0.minY < $1.minY }) ?? rects[0]
        case .leading:
            let left = rects.filter { $0.maxX <= cardFrame.minX + 8 }
            let overlappingY = left.filter { $0.maxY > cardFrame.minY && $0.minY < cardFrame.maxY }
            let candidates = overlappingY.isEmpty ? (left.isEmpty ? rects : left) : overlappingY
            return candidates.max(by: { $0.maxX < $1.maxX }) ?? rects[0]
        case .trailing:
            let right = rects.filter { $0.minX >= cardFrame.maxX - 8 }
            let overlappingY = right.filter { $0.maxY > cardFrame.minY && $0.minY < cardFrame.maxY }
            let candidates = overlappingY.isEmpty ? (right.isEmpty ? rects : right) : overlappingY
            return candidates.min(by: { $0.minX < $1.minX }) ?? rects[0]
        }
    }
}

/// Interactive Spotlight Walkthrough Tour catalog, step navigation, and dismissal persistence for VelaShot.
public enum VelaShotOperationGuide {
    public static let dismissedKey = "app.velacloud.velashot.guide.dismissed"

    public static let steps: [OperationGuideStep] = [
        OperationGuideStep(
            id: "sidebar-nav",
            page: "general",
            icon: "sidebar.left",
            titleKey: "guide.step.sidebar.title",
            bodyKey: "guide.step.sidebar.body",
            tipKey: "guide.step.sidebar.tip",
            targets: [
                GuideTargetSpec(id: "sidebar.nav", padding: 4, cornerRadius: 12)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "sidebar.brand", padding: 4, cornerRadius: 12)
            ],
            preferredEdge: .trailing,
            preferredAlignment: .leading
        ),
        OperationGuideStep(
            id: "general-preferences",
            page: "general",
            icon: "gearshape.fill",
            titleKey: "guide.step.general.title",
            bodyKey: "guide.step.general.body",
            tipKey: "guide.step.general.tip",
            targets: [
                GuideTargetSpec(id: "general.app", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "hotkeys-capture",
            page: "hotkeys",
            icon: "keyboard",
            titleKey: "guide.step.hotkeys.title",
            bodyKey: "guide.step.hotkeys.body",
            tipKey: "guide.step.hotkeys.tip",
            targets: [
                GuideTargetSpec(id: "hotkeys.presets", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "scrolling-capture",
            page: "scrolling",
            icon: "arrow.up.and.down.text.horizontal",
            titleKey: "guide.step.scrolling.title",
            bodyKey: "guide.step.scrolling.body",
            tipKey: "guide.step.scrolling.tip",
            targets: [
                GuideTargetSpec(id: "scrolling.guardrails", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "pin-floating",
            page: "pin",
            icon: "pin.fill",
            titleKey: "guide.step.pin.title",
            bodyKey: "guide.step.pin.body",
            tipKey: "guide.step.pin.tip",
            targets: [
                GuideTargetSpec(id: "pin.behavior", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "output-archive",
            page: "output",
            icon: "square.and.arrow.up",
            titleKey: "guide.step.output.title",
            bodyKey: "guide.step.output.body",
            tipKey: "guide.step.output.tip",
            targets: [
                GuideTargetSpec(id: "output.export", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "permissions-privacy",
            page: "permissions",
            icon: "lock.shield.fill",
            titleKey: "guide.step.permissions.title",
            bodyKey: "guide.step.permissions.body",
            tipKey: "guide.step.permissions.tip",
            targets: [
                GuideTargetSpec(id: "permissions.recheck", padding: 5, cornerRadius: 15),
                GuideTargetSpec(id: "permissions.screen_recording", padding: 4, cornerRadius: 16)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "updates-security",
            page: "updates",
            icon: "arrow.down.circle.fill",
            titleKey: "guide.step.updates.title",
            bodyKey: "guide.step.updates.body",
            tipKey: "guide.step.updates.tip",
            targets: [
                GuideTargetSpec(id: "updates.controls", padding: 8, cornerRadius: 12)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        ),
        OperationGuideStep(
            id: "about-shortcuts",
            page: "about",
            icon: "sparkles",
            titleKey: "guide.step.about.title",
            bodyKey: "guide.step.about.body",
            tipKey: "guide.step.about.tip",
            targets: [
                GuideTargetSpec(id: "about.hero", padding: 4, cornerRadius: 16),
                GuideTargetSpec(id: "sidebar.help", padding: 5, cornerRadius: 12)
            ],
            fallbackTargets: [
                GuideTargetSpec(id: "tab.header", padding: 6, cornerRadius: 12)
            ],
            preferredEdge: .bottom,
            preferredAlignment: .trailing
        )
    ]

    public static func shouldPresentOnLaunch(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: dismissedKey)
    }

    public static func markDismissed(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }

    public static func resetDismissed(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: dismissedKey)
    }

    public static func clampedIndex(_ index: Int, in list: [OperationGuideStep] = steps) -> Int {
        guard !list.isEmpty else { return 0 }
        return min(max(0, index), list.count - 1)
    }

    public static func nextIndex(from index: Int, in list: [OperationGuideStep] = steps) -> Int? {
        let clamped = clampedIndex(index, in: list)
        return clamped + 1 < list.count ? clamped + 1 : nil
    }

    public static func previousIndex(from index: Int, in list: [OperationGuideStep] = steps) -> Int? {
        let clamped = clampedIndex(index, in: list)
        return clamped > 0 ? clamped - 1 : nil
    }

    public static func stepIndex(forID id: String, in list: [OperationGuideStep] = steps) -> Int? {
        list.firstIndex { $0.id == id }
    }

    public static func firstStepIndex(forPage page: String, in list: [OperationGuideStep] = steps) -> Int? {
        list.firstIndex { $0.page == page }
    }

    /// Returns the most relevant step ID when launching contextual help from a specific tab header.
    public static func preferredStepID(forPage page: String, in list: [OperationGuideStep] = steps) -> String? {
        if page == "general", let generalStep = list.first(where: { $0.id == "general-preferences" }) {
            return generalStep.id
        }
        return list.first(where: { $0.page == page })?.id
    }
}
