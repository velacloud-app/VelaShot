import Foundation

/// Interactive resize handles for vector annotations.
public enum ResizeHandle: String, CaseIterable, Equatable, Hashable, Sendable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case start
    case end
}

/// Non-destructive vector annotation document with hit testing, transforms, step-numbering, and bounded Undo/Redo stack.
public final class AnnotationDocument {
    private struct Snapshot: Equatable {
        var elements: [AnnotationElement]
        var selectedID: UUID?
        var nextStepNumber: Int
    }

    public private(set) var elements: [AnnotationElement]
    public var selectedID: UUID?
    public private(set) var nextStepNumber: Int
    public let maxUndoDepth: Int

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var undoCount: Int { undoStack.count }
    public var redoCount: Int { redoStack.count }

    public var selectedElement: AnnotationElement? {
        guard let selectedID else { return nil }
        return elements.first(where: { $0.id == selectedID })
    }

    public init(elements: [AnnotationElement] = [], maxUndoDepth: Int = 100) {
        self.elements = elements
        self.maxUndoDepth = max(1, maxUndoDepth)
        let highestStep = elements
            .filter { $0.kind == .stepCounter }
            .map(\.stepNumber)
            .max() ?? 0
        self.nextStepNumber = max(1, highestStep + 1)
    }

    public func element(id: UUID) -> AnnotationElement? {
        elements.first(where: { $0.id == id })
    }

    /// Creates a new step-counter element at `point` and increments `nextStepNumber`.
    public func nextStepCounterElement(
        at point: Point2D,
        color: RGBA8Color = .crimson,
        fontSize: Double = 16.0
    ) -> AnnotationElement {
        let step = nextStepNumber
        nextStepNumber += 1
        return AnnotationElement(
            kind: .stepCounter,
            startPoint: point,
            color: color,
            fontSize: fontSize,
            stepNumber: step
        )
    }

    /// Appends a new annotation element onto the document.
    public func add(_ element: AnnotationElement) {
        let snapshotStep: Int
        if element.kind == .stepCounter && nextStepNumber == element.stepNumber + 1 {
            snapshotStep = element.stepNumber
        } else {
            snapshotStep = nextStepNumber
        }
        pushUndoSnapshot(stepOverride: snapshotStep)
        elements.append(element)
        selectedID = element.id
        if element.kind == .stepCounter {
            nextStepNumber = max(nextStepNumber, element.stepNumber + 1)
        }
    }

    /// Replaces an existing element matching `element.id`.
    @discardableResult
    public func update(_ element: AnnotationElement) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == element.id }) else { return false }
        guard elements[idx] != element else { return false }
        pushUndoSnapshot()
        elements[idx] = element
        return true
    }

    /// Removes the element with `id`.
    @discardableResult
    public func remove(id: UUID) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        pushUndoSnapshot()
        elements.remove(at: idx)
        if selectedID == id {
            selectedID = nil
        }
        return true
    }

    /// Translates the element with `id` by `(dx, dy)` in logical capture coordinates.
    @discardableResult
    public func move(id: UUID, dx: Double, dy: Double) -> Bool {
        guard dx != 0 || dy != 0,
              let idx = elements.firstIndex(where: { $0.id == id }) else {
            return false
        }
        pushUndoSnapshot()
        var el = elements[idx]
        el.rect = el.rect.offsetBy(dx: dx, dy: dy)
        el.startPoint = el.startPoint.offset(dx: dx, dy: dy)
        el.endPoint = el.endPoint.offset(dx: dx, dy: dy)
        if !el.points.isEmpty {
            el.points = el.points.map { $0.offset(dx: dx, dy: dy) }
        }
        elements[idx] = el
        return true
    }

    /// Computes a resized copy of `element` when dragging `handle` to `point` without allocating a document.
    public static func resizedElement(_ element: AnnotationElement, handle: ResizeHandle, to point: Point2D) -> AnnotationElement {
        var el = element

        switch el.kind {
        case .line, .arrow, .ruler:
            switch handle {
            case .start, .topLeft, .bottomLeft:
                el.startPoint = point
            case .end, .bottomRight, .topRight:
                el.endPoint = point
            }

        case .freehand, .highlighter:
            let oldBox = el.boundingBox
            let newBox = resizedRect(from: oldBox, handle: handle, to: point)
            if !el.points.isEmpty && oldBox.width > 0 && oldBox.height > 0 {
                let targetW = max(1.0, newBox.width)
                let targetH = max(1.0, newBox.height)
                el.points = el.points.map { p in
                    let nx = newBox.minX + ((p.x - oldBox.minX) / oldBox.width) * targetW
                    let ny = newBox.minY + ((p.y - oldBox.minY) / oldBox.height) * targetH
                    return Point2D(x: nx, y: ny)
                }
            }
            el.rect = newBox

        case .stepCounter:
            switch handle {
            case .start:
                el.startPoint = point
            default:
                let radius = max(12.0, point.distance(to: el.startPoint))
                el.fontSize = max(10.0, min(96.0, (radius * 2.0) / 1.75))
            }

        default:
            el.rect = resizedRect(from: el.rect.standardized, handle: handle, to: point)
        }

        return el
    }

    /// Resizes or repositions an anchor handle of the element with `id` to `point`.
    @discardableResult
    public func resize(id: UUID, handle: ResizeHandle, to point: Point2D) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let updated = Self.resizedElement(elements[idx], handle: handle, to: point)
        pushUndoSnapshot()
        elements[idx] = updated
        return true
    }

    @discardableResult
    public func setColor(id: UUID, color: RGBA8Color) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        guard elements[idx].color != color else { return false }
        pushUndoSnapshot()
        elements[idx].color = color
        return true
    }

    @discardableResult
    public func setStrokeWidth(id: UUID, width: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = max(0.5, min(64.0, width))
        guard elements[idx].strokeWidth != clamped else { return false }
        pushUndoSnapshot()
        elements[idx].strokeWidth = clamped
        return true
    }

    @discardableResult
    public func setFontSize(id: UUID, size: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = max(8.0, min(144.0, size))
        guard elements[idx].fontSize != clamped else { return false }
        pushUndoSnapshot()
        elements[idx].fontSize = clamped
        return true
    }

    @discardableResult
    public func setText(id: UUID, text: String) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        guard elements[idx].text != text else { return false }
        pushUndoSnapshot()
        elements[idx].text = text
        return true
    }

    @discardableResult
    public func setIntensity(id: UUID, intensity: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = min(0.95, max(0.1, intensity))
        guard elements[idx].intensity != clamped else { return false }
        pushUndoSnapshot()
        elements[idx].intensity = clamped
        return true
    }

    /// Moves the element with `id` to the top of the z-order.
    @discardableResult
    public func bringToFront(id: UUID) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }),
              idx < elements.count - 1 else {
            return false
        }
        pushUndoSnapshot()
        let element = elements.remove(at: idx)
        elements.append(element)
        return true
    }

    /// Restores the previous snapshot from the Undo stack.
    @discardableResult
    public func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        redoStack.append(currentSnapshot())
        restore(previous)
        return true
    }

    /// Re-applies the next snapshot from the Redo stack.
    @discardableResult
    public func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(currentSnapshot())
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        restore(next)
        return true
    }

    /// Clears all annotations and resets `nextStepNumber` to 1 (undoable).
    public func clear() {
        guard !elements.isEmpty || selectedID != nil || nextStepNumber != 1 else { return }
        pushUndoSnapshot()
        elements.removeAll()
        selectedID = nil
        nextStepNumber = 1
    }

    /// Hit-tests annotations from top-most to bottom-most and returns the first matching element's `id`.
    public func hitTest(point: Point2D, tolerance: Double = 8.0) -> UUID? {
        let baseTol = max(0.0, tolerance)
        for element in elements.reversed() {
            if Self.hits(element: element, point: point, tolerance: baseTol) {
                return element.id
            }
        }
        return nil
    }

    // MARK: - Private Helpers

    private func currentSnapshot(stepOverride: Int? = nil) -> Snapshot {
        Snapshot(
            elements: elements,
            selectedID: selectedID,
            nextStepNumber: stepOverride ?? nextStepNumber
        )
    }

    private func pushUndoSnapshot(stepOverride: Int? = nil) {
        undoStack.append(currentSnapshot(stepOverride: stepOverride))
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        redoStack.removeAll()
    }

    private func restore(_ snapshot: Snapshot) {
        elements = snapshot.elements
        selectedID = snapshot.selectedID
        nextStepNumber = snapshot.nextStepNumber
    }

    private static func resizedRect(from rect: Rect2D, handle: ResizeHandle, to point: Point2D) -> Rect2D {
        let r = rect.standardized
        let minX = r.minX
        let maxX = r.maxX
        let minY = r.minY
        let maxY = r.maxY

        switch handle {
        case .topLeft, .start:
            return Rect2D(x: point.x, y: point.y, width: maxX - point.x, height: maxY - point.y).standardized
        case .topRight:
            return Rect2D(x: minX, y: point.y, width: point.x - minX, height: maxY - point.y).standardized
        case .bottomLeft:
            return Rect2D(x: point.x, y: minY, width: maxX - point.x, height: point.y - minY).standardized
        case .bottomRight, .end:
            return Rect2D(x: minX, y: minY, width: point.x - minX, height: point.y - minY).standardized
        }
    }

    private static func hits(element: AnnotationElement, point: Point2D, tolerance: Double) -> Bool {
        let strokeTol = tolerance + element.strokeWidth * 0.5

        switch element.kind {
        case .line, .arrow, .ruler:
            return distanceFromPoint(point, toSegment: element.startPoint, element.endPoint) <= strokeTol

        case .freehand, .highlighter:
            if element.points.isEmpty {
                return expandedBox(element.boundingBox, by: strokeTol).contains(point)
            }
            if element.points.count == 1 {
                return point.distance(to: element.points[0]) <= strokeTol
            }
            for i in 0..<(element.points.count - 1) {
                if distanceFromPoint(point, toSegment: element.points[i], element.points[i + 1]) <= strokeTol {
                    return true
                }
            }
            return false

        case .ellipse:
            let r = element.rect.standardized
            let rx = r.width * 0.5
            let ry = r.height * 0.5
            guard rx > 0.5 && ry > 0.5 else {
                return expandedBox(r, by: strokeTol).contains(point)
            }
            let dx = point.x - r.midX
            let dy = point.y - r.midY
            let outerRx = rx + strokeTol
            let outerRy = ry + strokeTol
            let outerNorm = hypot(dx / outerRx, dy / outerRy)
            guard outerNorm <= 1.0 else { return false }
            if element.filled || rx <= strokeTol || ry <= strokeTol {
                return true
            }
            let innerRx = rx - strokeTol
            let innerRy = ry - strokeTol
            let innerNorm = hypot(dx / innerRx, dy / innerRy)
            return innerNorm >= 1.0

        case .stepCounter:
            let radius = max(12.0, element.fontSize * 0.875) + tolerance
            return point.distance(to: element.startPoint) <= radius

        default:
            return expandedBox(element.boundingBox, by: tolerance).contains(point)
        }
    }

    private static func expandedBox(_ rect: Rect2D, by margin: Double) -> Rect2D {
        let r = rect.standardized
        return Rect2D(
            x: r.minX - margin,
            y: r.minY - margin,
            width: r.width + margin * 2.0,
            height: r.height + margin * 2.0
        )
    }

    private static func distanceFromPoint(_ p: Point2D, toSegment a: Point2D, _ b: Point2D) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq <= 1e-12 {
            return p.distance(to: a)
        }
        let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let proj = Point2D(x: a.x + t * dx, y: a.y + t * dy)
        return p.distance(to: proj)
    }
}
