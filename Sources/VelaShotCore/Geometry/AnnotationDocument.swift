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
    private enum UndoDelta {
        case add(element: AnnotationElement)
        case remove(element: AnnotationElement, index: Int)
        case replace(old: AnnotationElement, new: AnnotationElement, index: Int)
        case reorder(fromIndex: Int, toIndex: Int)
        case replaceAll(elements: [AnnotationElement])
    }

    private struct UndoEntry {
        let delta: UndoDelta
        let prevSelectedID: UUID?
        let prevNextStepNumber: Int
        let nextSelectedID: UUID?
        let nextNextStepNumber: Int
    }

    public private(set) var elements: [AnnotationElement]
    public var selectedID: UUID?
    public private(set) var nextStepNumber: Int
    public let maxUndoDepth: Int

    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []
    private var polylineBoundingBoxes: [UUID: Rect2D] = [:]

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
        rebuildCachedBounds()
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
        let prevSelected = selectedID
        let prevStep: Int
        if element.kind == .stepCounter && nextStepNumber == element.stepNumber + 1 {
            prevStep = element.stepNumber
        } else {
            prevStep = nextStepNumber
        }
        elements.append(element)
        updateCachedBounds(for: element)
        selectedID = element.id
        if element.kind == .stepCounter {
            nextStepNumber = max(nextStepNumber, element.stepNumber + 1)
        }
        pushUndoEntry(
            delta: .add(element: element),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
    }

    /// Replaces an existing element matching `element.id`.
    @discardableResult
    public func update(_ element: AnnotationElement) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == element.id }) else { return false }
        let old = elements[idx]
        guard old != element else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        elements[idx] = element
        updateCachedBounds(for: element)
        pushUndoEntry(
            delta: .replace(old: old, new: element, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    /// Removes the element with `id`.
    @discardableResult
    public func remove(id: UUID) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        let removed = elements.remove(at: idx)
        polylineBoundingBoxes.removeValue(forKey: removed.id)
        if selectedID == id {
            selectedID = nil
        }
        pushUndoEntry(
            delta: .remove(element: removed, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    /// Translates the element with `id` by `(dx, dy)` in logical capture coordinates.
    @discardableResult
    public func move(id: UUID, dx: Double, dy: Double) -> Bool {
        guard dx != 0 || dy != 0,
              let idx = elements.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        let old = elements[idx]
        var el = old
        el.rect = el.rect.offsetBy(dx: dx, dy: dy)
        el.startPoint = el.startPoint.offset(dx: dx, dy: dy)
        el.endPoint = el.endPoint.offset(dx: dx, dy: dy)
        if !el.points.isEmpty {
            el.points = el.points.map { $0.offset(dx: dx, dy: dy) }
        }
        elements[idx] = el
        if el.kind == .freehand || el.kind == .highlighter {
            if let oldBox = polylineBoundingBoxes[el.id] {
                polylineBoundingBoxes[el.id] = oldBox.offsetBy(dx: dx, dy: dy)
            } else {
                polylineBoundingBoxes[el.id] = el.boundingBox
            }
        }
        pushUndoEntry(
            delta: .replace(old: old, new: el, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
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
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        let old = elements[idx]
        let updated = Self.resizedElement(old, handle: handle, to: point)
        elements[idx] = updated
        updateCachedBounds(for: updated)
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    @discardableResult
    public func setColor(id: UUID, color: RGBA8Color) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let old = elements[idx]
        guard old.color != color else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        var updated = old
        updated.color = color
        elements[idx] = updated
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    @discardableResult
    public func setStrokeWidth(id: UUID, width: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = max(0.5, min(64.0, width))
        let old = elements[idx]
        guard old.strokeWidth != clamped else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        var updated = old
        updated.strokeWidth = clamped
        elements[idx] = updated
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    @discardableResult
    public func setFontSize(id: UUID, size: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = max(8.0, min(144.0, size))
        let old = elements[idx]
        guard old.fontSize != clamped else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        var updated = old
        updated.fontSize = clamped
        elements[idx] = updated
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    @discardableResult
    public func setText(id: UUID, text: String) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let old = elements[idx]
        guard old.text != text else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        var updated = old
        updated.text = text
        elements[idx] = updated
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    @discardableResult
    public func setIntensity(id: UUID, intensity: Double) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }) else { return false }
        let clamped = min(0.95, max(0.1, intensity))
        let old = elements[idx]
        guard old.intensity != clamped else { return false }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        var updated = old
        updated.intensity = clamped
        elements[idx] = updated
        pushUndoEntry(
            delta: .replace(old: old, new: updated, index: idx),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    /// Moves the element with `id` to the top of the z-order.
    @discardableResult
    public func bringToFront(id: UUID) -> Bool {
        guard let idx = elements.firstIndex(where: { $0.id == id }),
              idx < elements.count - 1 else {
            return false
        }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        let toIndex = elements.count - 1
        let element = elements.remove(at: idx)
        elements.append(element)
        pushUndoEntry(
            delta: .reorder(fromIndex: idx, toIndex: toIndex),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
        return true
    }

    /// Restores the previous state from the incremental Undo stack.
    @discardableResult
    public func undo() -> Bool {
        guard let entry = undoStack.popLast() else { return false }
        let redoEntry = UndoEntry(
            delta: entry.delta,
            prevSelectedID: entry.prevSelectedID,
            prevNextStepNumber: entry.prevNextStepNumber,
            nextSelectedID: selectedID,
            nextNextStepNumber: nextStepNumber
        )
        redoStack.append(redoEntry)
        applyBackward(entry.delta)
        selectedID = entry.prevSelectedID
        nextStepNumber = entry.prevNextStepNumber
        return true
    }

    /// Re-applies the next state from the incremental Redo stack.
    @discardableResult
    public func redo() -> Bool {
        guard let entry = redoStack.popLast() else { return false }
        let undoEntry = UndoEntry(
            delta: entry.delta,
            prevSelectedID: selectedID,
            prevNextStepNumber: nextStepNumber,
            nextSelectedID: entry.nextSelectedID,
            nextNextStepNumber: entry.nextNextStepNumber
        )
        undoStack.append(undoEntry)
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        applyForward(entry.delta)
        selectedID = entry.nextSelectedID
        nextStepNumber = entry.nextNextStepNumber
        return true
    }

    /// Clears all annotations and resets `nextStepNumber` to 1 (undoable).
    public func clear() {
        guard !elements.isEmpty || selectedID != nil || nextStepNumber != 1 else { return }
        let prevSelected = selectedID
        let prevStep = nextStepNumber
        let oldElements = elements
        elements.removeAll()
        polylineBoundingBoxes.removeAll(keepingCapacity: true)
        selectedID = nil
        nextStepNumber = 1
        pushUndoEntry(
            delta: .replaceAll(elements: oldElements),
            prevSelectedID: prevSelected,
            prevNextStepNumber: prevStep
        )
    }

    /// Hit-tests annotations from top-most to bottom-most and returns the first matching element's `id`.
    public func hitTest(point: Point2D, tolerance: Double = 8.0) -> UUID? {
        let baseTol = max(0.0, tolerance)
        for element in elements.reversed() {
            let cachedBox: Rect2D? = (element.kind == .freehand || element.kind == .highlighter)
                ? polylineBoundingBoxes[element.id]
                : nil
            if Self.hits(element: element, point: point, tolerance: baseTol, cachedBounds: cachedBox) {
                return element.id
            }
        }
        return nil
    }

    // MARK: - Private Helpers

    private func pushUndoEntry(
        delta: UndoDelta,
        prevSelectedID: UUID?,
        prevNextStepNumber: Int
    ) {
        undoStack.append(
            UndoEntry(
                delta: delta,
                prevSelectedID: prevSelectedID,
                prevNextStepNumber: prevNextStepNumber,
                nextSelectedID: selectedID,
                nextNextStepNumber: nextStepNumber
            )
        )
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        redoStack.removeAll()
    }

    private func applyBackward(_ delta: UndoDelta) {
        switch delta {
        case .add(let element):
            if let last = elements.last, last.id == element.id {
                elements.removeLast()
            } else if let idx = elements.lastIndex(where: { $0.id == element.id }) {
                elements.remove(at: idx)
            }
            polylineBoundingBoxes.removeValue(forKey: element.id)

        case .remove(let element, let index):
            let safeIdx = max(0, min(index, elements.count))
            elements.insert(element, at: safeIdx)
            updateCachedBounds(for: element)

        case .replace(let old, let new, let index):
            if index >= 0 && index < elements.count {
                elements[index] = old
            }
            if old.id != new.id {
                polylineBoundingBoxes.removeValue(forKey: new.id)
            }
            updateCachedBounds(for: old)

        case .reorder(let fromIndex, let toIndex):
            guard toIndex >= 0, toIndex < elements.count else { return }
            let el = elements.remove(at: toIndex)
            let safeFrom = max(0, min(fromIndex, elements.count))
            elements.insert(el, at: safeFrom)

        case .replaceAll(let oldElements):
            elements = oldElements
            rebuildCachedBounds()
        }
    }

    private func applyForward(_ delta: UndoDelta) {
        switch delta {
        case .add(let element):
            elements.append(element)
            updateCachedBounds(for: element)

        case .remove(let element, let index):
            if index >= 0 && index < elements.count && elements[index].id == element.id {
                elements.remove(at: index)
            } else if let idx = elements.firstIndex(where: { $0.id == element.id }) {
                elements.remove(at: idx)
            }
            polylineBoundingBoxes.removeValue(forKey: element.id)

        case .replace(let old, let new, let index):
            if index >= 0 && index < elements.count {
                elements[index] = new
            }
            if old.id != new.id {
                polylineBoundingBoxes.removeValue(forKey: old.id)
            }
            updateCachedBounds(for: new)

        case .reorder(let fromIndex, let toIndex):
            guard fromIndex >= 0, fromIndex < elements.count else { return }
            let el = elements.remove(at: fromIndex)
            let safeTo = max(0, min(toIndex, elements.count))
            elements.insert(el, at: safeTo)

        case .replaceAll:
            elements.removeAll()
            polylineBoundingBoxes.removeAll(keepingCapacity: true)
        }
    }

    private func updateCachedBounds(for element: AnnotationElement) {
        if element.kind == .freehand || element.kind == .highlighter {
            polylineBoundingBoxes[element.id] = element.boundingBox
        } else {
            polylineBoundingBoxes.removeValue(forKey: element.id)
        }
    }

    private func rebuildCachedBounds() {
        polylineBoundingBoxes.removeAll(keepingCapacity: true)
        for el in elements where el.kind == .freehand || el.kind == .highlighter {
            polylineBoundingBoxes[el.id] = el.boundingBox
        }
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

    private static func hits(
        element: AnnotationElement,
        point: Point2D,
        tolerance: Double,
        cachedBounds: Rect2D? = nil
    ) -> Bool {
        let strokeTol = tolerance + element.strokeWidth * 0.5
        let strokeTolSq = strokeTol * strokeTol

        switch element.kind {
        case .line, .arrow, .ruler:
            let minX = min(element.startPoint.x, element.endPoint.x) - strokeTol
            let maxX = max(element.startPoint.x, element.endPoint.x) + strokeTol
            let minY = min(element.startPoint.y, element.endPoint.y) - strokeTol
            let maxY = max(element.startPoint.y, element.endPoint.y) + strokeTol
            guard point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY else {
                return false
            }
            return distanceSquaredFromPoint(point, toSegment: element.startPoint, element.endPoint) <= strokeTolSq

        case .freehand, .highlighter:
            let box = cachedBounds ?? element.boundingBox
            guard expandedBox(box, by: strokeTol).contains(point) else {
                return false
            }
            if element.points.isEmpty {
                return true
            }
            if element.points.count == 1 {
                let p0 = element.points[0]
                let dx = point.x - p0.x
                let dy = point.y - p0.y
                return dx * dx + dy * dy <= strokeTolSq
            }
            for i in 0..<(element.points.count - 1) {
                if distanceSquaredFromPoint(point, toSegment: element.points[i], element.points[i + 1]) <= strokeTolSq {
                    return true
                }
            }
            return false

        case .ellipse:
            let r = element.rect.standardized
            guard expandedBox(r, by: strokeTol).contains(point) else {
                return false
            }
            let rx = r.width * 0.5
            let ry = r.height * 0.5
            guard rx > 0.5 && ry > 0.5 else {
                return true
            }
            let dx = point.x - r.midX
            let dy = point.y - r.midY
            let outerRx = rx + strokeTol
            let outerRy = ry + strokeTol
            let ox = dx / outerRx
            let oy = dy / outerRy
            guard ox * ox + oy * oy <= 1.0 else { return false }
            if element.filled || rx <= strokeTol || ry <= strokeTol {
                return true
            }
            let innerRx = rx - strokeTol
            let innerRy = ry - strokeTol
            let ix = dx / innerRx
            let iy = dy / innerRy
            return ix * ix + iy * iy >= 1.0

        case .stepCounter:
            let radius = max(12.0, element.fontSize * 0.875) + tolerance
            let dx = point.x - element.startPoint.x
            let dy = point.y - element.startPoint.y
            return dx * dx + dy * dy <= radius * radius

        default:
            return expandedBox(element.boundingBox, by: tolerance).contains(point)
        }
    }

    @inline(__always)
    private static func expandedBox(_ rect: Rect2D, by margin: Double) -> Rect2D {
        let r = rect.standardized
        return Rect2D(
            x: r.minX - margin,
            y: r.minY - margin,
            width: r.width + margin * 2.0,
            height: r.height + margin * 2.0
        )
    }

    @inline(__always)
    private static func distanceSquaredFromPoint(_ p: Point2D, toSegment a: Point2D, _ b: Point2D) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq <= 1e-12 {
            let px = p.x - a.x
            let py = p.y - a.y
            return px * px + py * py
        }
        let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let px = p.x - (a.x + t * dx)
        let py = p.y - (a.y + t * dy)
        return px * px + py * py
    }
}
