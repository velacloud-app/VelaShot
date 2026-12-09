import Dispatch
import Foundation
import XCTest
import VelaShotCore

final class CoreModulesTests: XCTestCase {

    // MARK: - Helpers

    private func makeMultiDisplayLayout() -> DisplayLayoutSnapshot {
        // Primary: 1512x982 @ 2x at (0, 0)
        let primary = DisplayDescriptor(
            id: 1,
            isPrimary: true,
            appKitFrame: AppKitRect(x: 0, y: 0, width: 1512, height: 982),
            primaryHeight: 982,
            scaleFactor: 2.0
        )
        // Left secondary: 1920x1080 @ 1x aligned at top edge (globalY = 0 -> appKitY = 982 - 1080 = -98)
        let leftSecondary = DisplayDescriptor(
            id: 2,
            isPrimary: false,
            appKitFrame: AppKitRect(x: -1920, y: -98, width: 1920, height: 1080),
            primaryHeight: 982,
            scaleFactor: 1.0
        )
        // Above secondary: 2560x1440 @ 2x resting on top of primary (appKitY = 982 -> globalY = -1440)
        let aboveSecondary = DisplayDescriptor(
            id: 3,
            isPrimary: false,
            appKitFrame: AppKitRect(x: 0, y: 982, width: 2560, height: 1440),
            primaryHeight: 982,
            scaleFactor: 2.0
        )
        return DisplayLayoutSnapshot(displays: [primary, leftSecondary, aboveSecondary])
    }

    private func makePinItem(
        id: UUID = UUID(),
        groupId: UUID,
        isHidden: Bool = false,
        isMouseThrough: Bool = false
    ) -> PinItemMetadata {
        PinItemMetadata(
            id: id,
            groupId: groupId,
            logicalSize: Size2D(width: 240, height: 160),
            isMouseThrough: isMouseThrough,
            isHidden: isHidden
        )
    }

    private func setPixel(in bytes: inout [UInt8], width: Int, x: Int, y: Int, color: RGBA8Color) {
        let offset = (y * width + x) * 4
        bytes[offset] = color.r
        bytes[offset + 1] = color.g
        bytes[offset + 2] = color.b
        bytes[offset + 3] = color.a
    }

    // MARK: - 1. CoordinateSpace & SelectionSnapper Tests

    func testCoordinateSpacePrimaryRoundTrip() {
        let layout = makeMultiDisplayLayout()
        let appKit = AppKitRect(x: 100, y: 200, width: 300, height: 150)

        let global = layout.toGlobal(appKit)
        // globalY = 982 - (200 + 150) = 632
        XCTAssertEqual(global, DisplayGlobalRect(x: 100, y: 632, width: 300, height: 150))
        XCTAssertEqual(layout.toAppKit(global), appKit)

        let pixel = layout.toDisplayPixelRect(global, displayID: 1)
        XCTAssertEqual(pixel, PixelRect(x: 200, y: 1264, width: 600, height: 300, displayID: 1, scaleFactor: 2.0))
    }

    func testCoordinateSpaceLeftSecondaryNegativeXMixedDPI() {
        let layout = makeMultiDisplayLayout()
        guard let left = layout.display(id: 2) else {
            return XCTFail("Missing left secondary display")
        }
        XCTAssertEqual(left.globalFrame, DisplayGlobalRect(x: -1920, y: 0, width: 1920, height: 1080))

        let selectionGlobal = DisplayGlobalRect(x: -1820, y: 120, width: 400, height: 250)
        let selectionAppKit = layout.toAppKit(selectionGlobal)
        // appKitY = 982 - (120 + 250) = 612
        XCTAssertEqual(selectionAppKit, AppKitRect(x: -1820, y: 612, width: 400, height: 250))
        XCTAssertEqual(layout.toGlobal(selectionAppKit), selectionGlobal)

        // 1x display: localX = -1820 - (-1920) = 100, localY = 120
        let pixel = layout.toDisplayPixelRect(selectionGlobal, displayID: 2)
        XCTAssertEqual(pixel, PixelRect(x: 100, y: 120, width: 400, height: 250, displayID: 2, scaleFactor: 1.0))
    }

    func testCoordinateSpaceAboveAndBelowSecondaryNegativeY() {
        let layout = makeMultiDisplayLayout()
        guard let above = layout.display(id: 3) else {
            return XCTFail("Missing above secondary display")
        }
        XCTAssertEqual(above.globalFrame, DisplayGlobalRect(x: 0, y: -1440, width: 2560, height: 1440))

        // Selection inside the upper display (negative globalY)
        let upperRect = DisplayGlobalRect(x: 100, y: -500, width: 200, height: 100)
        let appKit = layout.toAppKit(upperRect)
        // appKitY = 982 - (-500 + 100) = 1382
        XCTAssertEqual(appKit, AppKitRect(x: 100, y: 1382, width: 200, height: 100))
        XCTAssertEqual(layout.toGlobal(appKit), upperRect)

        // Local Y inside above display: -500 - (-1440) = 940; scaled by 2x -> 1880
        let pixel = layout.toDisplayPixelRect(upperRect, displayID: 3)
        XCTAssertEqual(pixel, PixelRect(x: 200, y: 1880, width: 400, height: 200, displayID: 3, scaleFactor: 2.0))
    }

    func testCoordinateSpacePixelRectClampingAtDisplayEdges() {
        let layout = makeMultiDisplayLayout()
        // Spans across seam from left secondary (-100) into primary (+150)
        let spanning = DisplayGlobalRect(x: -100, y: -20, width: 250, height: 120)

        let leftPixel = layout.toDisplayPixelRect(spanning, displayID: 2)
        // On left display (-1920..<0, 0..<1080 @ 1x): x clamped to [-100, 0] -> local [1820, 1920], y clamped to [0, 100]
        XCTAssertEqual(leftPixel, PixelRect(x: 1820, y: 0, width: 100, height: 100, displayID: 2, scaleFactor: 1.0))

        let primaryPixel = layout.toDisplayPixelRect(spanning, displayID: 1)
        // On primary display (0..<1512, 0..<982 @ 2x): x [0, 150] -> [0, 300], y [0, 100] -> [0, 200]
        XCTAssertEqual(primaryPixel, PixelRect(x: 0, y: 0, width: 300, height: 200, displayID: 1, scaleFactor: 2.0))
    }

    func testCoordinateSpacePixelRectNoOverlapReturnsNil() {
        let layout = makeMultiDisplayLayout()
        let onLeftOnly = DisplayGlobalRect(x: -500, y: 100, width: 200, height: 200)
        XCTAssertNil(layout.toDisplayPixelRect(onLeftOnly, displayID: 1))
        XCTAssertNil(layout.toDisplayPixelRect(onLeftOnly, displayID: 999))
    }

    func testCoordinateSpacePixelRectRoundTripToGlobal() {
        let layout = makeMultiDisplayLayout()
        let orig = DisplayGlobalRect(x: 125.5, y: 240.5, width: 300.0, height: 180.0)
        guard let px = layout.toDisplayPixelRect(orig, displayID: 1) else {
            return XCTFail("Expected pixel rect")
        }
        XCTAssertEqual(px, PixelRect(x: 251, y: 481, width: 600, height: 360, displayID: 1, scaleFactor: 2.0))
        XCTAssertEqual(layout.toGlobalRect(px), orig)
    }

    func testCoordinateSpaceDisplayContainingPointAndSeam() {
        let layout = makeMultiDisplayLayout()
        // Seam at x = 0 belongs to primary (half-open [0, 1512))
        XCTAssertEqual(layout.display(containing: Point2D(x: 0, y: 100))?.id, 1)
        XCTAssertEqual(layout.display(containing: Point2D(x: -0.5, y: 100))?.id, 2)
        XCTAssertEqual(layout.display(containing: Point2D(x: 100, y: -1))?.id, 3)
        // Outer far-right edge falls back to closed containment
        XCTAssertEqual(layout.display(containing: Point2D(x: 1512, y: 982))?.id, 1)
        // Point completely outside all displays
        XCTAssertNil(layout.display(containing: Point2D(x: 9000, y: 9000)))
    }

    func testSelectionSnapperPixelGridAlignment() {
        let rect = Rect2D(x: 10.2, y: 20.3, width: 50.1, height: 30.4)
        let snapped2x = SelectionSnapper.snapToPixelGrid(rect, scaleFactor: 2.0)
        // minX=10.0, minY=20.5, maxX=60.5 (60.3*2=120.6->121/2=60.5), maxY=50.5 (50.7*2=101.4->101/2=50.5)
        XCTAssertEqual(snapped2x.x, 10.0, accuracy: 1e-9)
        XCTAssertEqual(snapped2x.y, 20.5, accuracy: 1e-9)
        XCTAssertEqual(snapped2x.width, 50.5, accuracy: 1e-9)
        XCTAssertEqual(snapped2x.height, 30.0, accuracy: 1e-9)

        let snapped1x = SelectionSnapper.snapToPixelGrid(rect, scaleFactor: 1.0)
        XCTAssertEqual(snapped1x, Rect2D(x: 10, y: 20, width: 50, height: 31))
    }

    func testSelectionSnapperDragSquareAndAspectLock() {
        let anchor = Point2D(x: 100, y: 100)
        let square = SelectionSnapper.dragRect(
            anchor: anchor,
            current: Point2D(x: 160, y: 120),
            lockSquare: true,
            scaleFactor: 1.0
        )
        XCTAssertEqual(square, Rect2D(x: 100, y: 100, width: 60, height: 60))

        // Dragging up-left with square lock
        let upLeftSquare = SelectionSnapper.dragRect(
            anchor: anchor,
            current: Point2D(x: 70, y: 40),
            lockSquare: true,
            scaleFactor: 1.0
        )
        XCTAssertEqual(upLeftSquare, Rect2D(x: 40, y: 40, width: 60, height: 60))

        // 16:9 aspect ratio lock
        let wide = SelectionSnapper.dragRect(
            anchor: anchor,
            current: Point2D(x: 260, y: 110),
            lockAspectRatio: 16.0 / 9.0,
            scaleFactor: 1.0
        )
        XCTAssertEqual(wide, Rect2D(x: 100, y: 100, width: 160, height: 90))
    }

    func testSelectionSnapperDragCenterAnchoredAlt() {
        let center = Point2D(x: 200, y: 150)
        let rect = SelectionSnapper.dragRect(
            anchor: center,
            current: Point2D(x: 240, y: 180),
            centerAnchored: true,
            scaleFactor: 2.0
        )
        XCTAssertEqual(rect, Rect2D(x: 160, y: 120, width: 80, height: 60))
        XCTAssertEqual(rect.midX, center.x, accuracy: 1e-9)
        XCTAssertEqual(rect.midY, center.y, accuracy: 1e-9)

        // Combined Shift (square) + Alt (center) clamped to canvas bounds
        let clamped = SelectionSnapper.dragRect(
            anchor: Point2D(x: 20, y: 20),
            current: Point2D(x: 60, y: 30),
            lockSquare: true,
            centerAnchored: true,
            scaleFactor: 1.0,
            bounds: Rect2D(x: 0, y: 0, width: 100, height: 100)
        )
        // Unclamped: (-20, -20, 80, 80) -> clamped to (0, 0, 60, 60)
        XCTAssertEqual(clamped, Rect2D(x: 0, y: 0, width: 60, height: 60))
    }

    func testSelectionSnapperNudgeAndEdgeResizeClampedToBounds() {
        let bounds = Rect2D(x: 0, y: 0, width: 100, height: 100)
        let rect = Rect2D(x: 10, y: 20, width: 30, height: 40)

        // 1px nudge at 2x Retina = 0.5pt step
        let nudgedRight = SelectionSnapper.nudge(rect, direction: .right, pixels: 1, scaleFactor: 2.0, bounds: bounds)
        XCTAssertEqual(nudgedRight, Rect2D(x: 10.5, y: 20.0, width: 30.0, height: 40.0))

        // Nudge clamped at left boundary without shrinking width
        let clampedLeft = SelectionSnapper.nudge(rect, direction: .left, pixels: 100, scaleFactor: 1.0, bounds: bounds)
        XCTAssertEqual(clampedLeft, Rect2D(x: 0, y: 20, width: 30, height: 40))

        // Nudge clamped at bottom boundary
        let clampedBottom = SelectionSnapper.nudge(rect, direction: .down, pixels: 200, scaleFactor: 1.0, bounds: bounds)
        XCTAssertEqual(clampedBottom, Rect2D(x: 10, y: 60, width: 30, height: 40))

        // Single-edge 1px outward expand and inward shrink respecting minSizePixels
        let expanded = SelectionSnapper.resizeEdge(rect, edge: .right, outwardPixels: 1, scaleFactor: 2.0, bounds: bounds)
        XCTAssertEqual(expanded, Rect2D(x: 10, y: 20, width: 30.5, height: 40))

        let shrunkMin = SelectionSnapper.resizeEdge(rect, edge: .right, outwardPixels: -100, scaleFactor: 1.0, minSizePixels: 4, bounds: bounds)
        XCTAssertEqual(shrunkMin, Rect2D(x: 10, y: 20, width: 4, height: 40))

        // Center-anchored pixel resize
        let centerGrown = SelectionSnapper.resizeByPixels(rect, dwPixels: 4, dhPixels: 2, centerAnchored: true, scaleFactor: 2.0, bounds: bounds)
        XCTAssertEqual(centerGrown, Rect2D(x: 9, y: 19.5, width: 32, height: 41))
    }

    // MARK: - 2. PixelRulerEngine Tests

    func testPixelRulerMeasuresInteriorBoxAccurately() {
        // 100x80 dark canvas with a white 40x24 box at x=20..<60, y=30..<54
        var bytes = PixelBuffer.solidRGBA(width: 100, height: 80, r: 18, g: 55, b: 71).bytes
        let white = RGBA8Color.white
        for y in 30..<54 {
            for x in 20..<60 {
                setPixel(in: &bytes, width: 100, x: x, y: y, color: white)
            }
        }
        let buffer = PixelBuffer(width: 100, height: 80, format: .rgba8, bytes: bytes)

        guard let m = PixelRulerEngine.measure(in: buffer, atX: 35, y: 40, scaleFactor: 2.0) else {
            return XCTFail("Expected measurement")
        }
        XCTAssertEqual(m.leftDistancePx, 15)  // 35 - 20
        XCTAssertEqual(m.rightDistancePx, 24) // 59 - 35
        XCTAssertEqual(m.upDistancePx, 10)    // 40 - 30
        XCTAssertEqual(m.downDistancePx, 13)  // 53 - 40
        XCTAssertEqual(m.horizontalSpanPx, 40)
        XCTAssertEqual(m.verticalSpanPx, 24)
        XCTAssertEqual(m.horizontalSpanPt, 20.0, accuracy: 1e-9)
        XCTAssertEqual(m.verticalSpanPt, 12.0, accuracy: 1e-9)

        XCTAssertEqual(m.horizontalSegment.0, Point2D(x: 10.0, y: 20.0))
        XCTAssertEqual(m.horizontalSegment.1, Point2D(x: 30.0, y: 20.0))
        XCTAssertEqual(m.verticalSegment.0, Point2D(x: 17.5, y: 15.0))
        XCTAssertEqual(m.verticalSegment.1, Point2D(x: 17.5, y: 27.0))
    }

    func testPixelRulerDetectsBorderedButtonAndScaleFactor() {
        // Light canvas with a 1px crisp border button enclosing interior x=11..<51 (width 40), y=11..<31 (height 20)
        var bytes = PixelBuffer.solidRGBA(width: 80, height: 60, r: 245, g: 245, b: 245).bytes
        let border = RGBA8Color(r: 180, g: 180, b: 180)
        for x in 10...51 {
            setPixel(in: &bytes, width: 80, x: x, y: 10, color: border)
            setPixel(in: &bytes, width: 80, x: x, y: 31, color: border)
        }
        for y in 10...31 {
            setPixel(in: &bytes, width: 80, x: 10, y: y, color: border)
            setPixel(in: &bytes, width: 80, x: 51, y: y, color: border)
        }
        let buffer = PixelBuffer(width: 80, height: 60, format: .rgba8, bytes: bytes)

        guard let m = PixelRulerEngine.measure(in: buffer, atX: 25, y: 20, scaleFactor: 1.0, colorThreshold: 18.0) else {
            return XCTFail("Expected measurement")
        }
        XCTAssertEqual(m.horizontalSpanPx, 40)
        XCTAssertEqual(m.verticalSpanPx, 20)
        XCTAssertEqual(m.horizontalSpanPt, 40.0, accuracy: 1e-9)
        XCTAssertEqual(m.horizontalLabel, "40px")
    }

    func testPixelRulerStopsAtAntiAliasedGradientEdge() {
        // Row of white (255), subtle ramp at x=30 (248 -> dist 12 <= 18), then x=31 (230 -> dist 43 > 18)
        var bytes = PixelBuffer.solidRGBA(width: 60, height: 20, r: 255, g: 255, b: 255).bytes
        for y in 0..<20 {
            setPixel(in: &bytes, width: 60, x: 30, y: y, color: RGBA8Color(r: 248, g: 248, b: 248))
            for x in 31..<60 {
                setPixel(in: &bytes, width: 60, x: x, y: y, color: RGBA8Color(r: 230, g: 230, b: 230))
            }
        }
        let buffer = PixelBuffer(width: 60, height: 20, format: .rgba8, bytes: bytes)
        guard let m = PixelRulerEngine.measure(in: buffer, atX: 10, y: 10, scaleFactor: 1.0, colorThreshold: 18.0) else {
            return XCTFail("Expected measurement")
        }
        // Left hits x=0 (dist=10), right includes x=30 and stops at x=31 (dist=20)
        XCTAssertEqual(m.leftDistancePx, 10)
        XCTAssertEqual(m.rightDistancePx, 20)
        XCTAssertEqual(m.horizontalSpanPx, 31)
    }

    func testPixelRulerStopsAtBufferBoundariesOnSolidCanvas() {
        let buffer = PixelBuffer.solidRGBA(width: 50, height: 30, r: 38, g: 184, b: 171)
        guard let m = PixelRulerEngine.measure(in: buffer, atX: 0, y: 0, scaleFactor: 2.0) else {
            return XCTFail("Expected measurement")
        }
        XCTAssertEqual(m.leftDistancePx, 0)
        XCTAssertEqual(m.rightDistancePx, 49)
        XCTAssertEqual(m.upDistancePx, 0)
        XCTAssertEqual(m.downDistancePx, 29)
        XCTAssertEqual(m.horizontalSpanPx, 50)
        XCTAssertEqual(m.verticalSpanPx, 30)
    }

    func testPixelRulerImprintsRulerAnnotationElements() {
        let buffer = PixelBuffer.solidRGBA(width: 40, height: 20, r: 255, g: 255, b: 255)
        guard let m = PixelRulerEngine.measure(in: buffer, atX: 10, y: 10, scaleFactor: 2.0) else {
            return XCTFail("Expected measurement")
        }
        let hEl = m.makeHorizontalRulerAnnotation(color: .velaTeal)
        let vEl = m.makeVerticalRulerAnnotation(color: .velaNavy)

        XCTAssertEqual(hEl.kind, .ruler)
        XCTAssertTrue(hEl.isHorizontal)
        XCTAssertEqual(hEl.startPoint, Point2D(x: 0, y: 5))
        XCTAssertEqual(hEl.endPoint, Point2D(x: 20, y: 5))
        XCTAssertEqual(hEl.text, "20pt (40px)")

        XCTAssertEqual(vEl.kind, .ruler)
        XCTAssertFalse(vEl.isHorizontal)
        XCTAssertEqual(vEl.startPoint, Point2D(x: 5, y: 0))
        XCTAssertEqual(vEl.endPoint, Point2D(x: 5, y: 10))
        XCTAssertEqual(vEl.text, "10pt (20px)")
    }

    func testPixelRulerReturnsNilForOutOfBoundsOrEmptyBuffer() {
        let empty = PixelBuffer(width: 0, height: 0, format: .rgba8, bytes: [])
        XCTAssertNil(PixelRulerEngine.measure(in: empty, atX: 0, y: 0))

        let small = PixelBuffer.solidRGBA(width: 10, height: 10, r: 0, g: 0, b: 0)
        XCTAssertNil(PixelRulerEngine.measure(in: small, atX: -1, y: 5))
        XCTAssertNil(PixelRulerEngine.measure(in: small, atX: 10, y: 5))
        XCTAssertNil(PixelRulerEngine.measure(in: small, atX: 5, y: -1))
        XCTAssertNil(PixelRulerEngine.measure(in: small, atX: 5, y: 10))
    }

    // MARK: - 3. AnnotationDocument Tests

    func testAnnotationDocumentAddUpdateRemoveAndSelection() {
        let doc = AnnotationDocument()
        let rectEl = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 10, y: 20, width: 100, height: 50))
        doc.add(rectEl)

        XCTAssertEqual(doc.elements.count, 1)
        XCTAssertEqual(doc.selectedID, rectEl.id)
        XCTAssertEqual(doc.undoCount, 1)

        var updated = rectEl
        updated.filled = true
        XCTAssertTrue(doc.update(updated))
        XCTAssertEqual(doc.element(id: rectEl.id)?.filled, true)
        XCTAssertFalse(doc.update(updated)) // no-op should not push duplicate snapshot
        XCTAssertEqual(doc.undoCount, 2)

        XCTAssertTrue(doc.remove(id: rectEl.id))
        XCTAssertTrue(doc.elements.isEmpty)
        XCTAssertNil(doc.selectedID)
        XCTAssertFalse(doc.remove(id: UUID()))
    }

    func testAnnotationDocumentMoveAllGeometryKinds() {
        let doc = AnnotationDocument()
        let arrow = AnnotationElement(
            kind: .arrow,
            startPoint: Point2D(x: 10, y: 10),
            endPoint: Point2D(x: 60, y: 40)
        )
        let stroke = AnnotationElement(
            kind: .freehand,
            points: [Point2D(x: 0, y: 0), Point2D(x: 20, y: 10), Point2D(x: 40, y: 0)]
        )
        let box = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 5, y: 5, width: 40, height: 30))

        doc.add(arrow)
        doc.add(stroke)
        doc.add(box)

        XCTAssertTrue(doc.move(id: arrow.id, dx: 15, dy: -5))
        XCTAssertEqual(doc.element(id: arrow.id)?.startPoint, Point2D(x: 25, y: 5))
        XCTAssertEqual(doc.element(id: arrow.id)?.endPoint, Point2D(x: 75, y: 35))

        XCTAssertTrue(doc.move(id: stroke.id, dx: 10, dy: 20))
        XCTAssertEqual(doc.element(id: stroke.id)?.points, [Point2D(x: 10, y: 20), Point2D(x: 30, y: 30), Point2D(x: 50, y: 20)])

        XCTAssertTrue(doc.move(id: box.id, dx: -5, dy: 10))
        XCTAssertEqual(doc.element(id: box.id)?.rect, Rect2D(x: 0, y: 15, width: 40, height: 30))

        XCTAssertFalse(doc.move(id: box.id, dx: 0, dy: 0))
    }

    func testAnnotationDocumentResizeBoxLineAndFreehand() {
        let doc = AnnotationDocument()
        let box = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 10, y: 20, width: 100, height: 80))
        let line = AnnotationElement(kind: .line, startPoint: Point2D(x: 0, y: 0), endPoint: Point2D(x: 50, y: 50))
        let poly = AnnotationElement(kind: .freehand, points: [Point2D(x: 0, y: 0), Point2D(x: 100, y: 50)])

        doc.add(box)
        doc.add(line)
        doc.add(poly)

        XCTAssertTrue(doc.resize(id: box.id, handle: .bottomRight, to: Point2D(x: 210, y: 140)))
        XCTAssertEqual(doc.element(id: box.id)?.rect, Rect2D(x: 10, y: 20, width: 200, height: 120))

        XCTAssertTrue(doc.resize(id: box.id, handle: .topLeft, to: Point2D(x: 60, y: 40)))
        XCTAssertEqual(doc.element(id: box.id)?.rect, Rect2D(x: 60, y: 40, width: 150, height: 100))

        XCTAssertTrue(doc.resize(id: line.id, handle: .end, to: Point2D(x: 120, y: 80)))
        XCTAssertEqual(doc.element(id: line.id)?.endPoint, Point2D(x: 120, y: 80))

        XCTAssertTrue(doc.resize(id: poly.id, handle: .bottomRight, to: Point2D(x: 200, y: 100)))
        XCTAssertEqual(doc.element(id: poly.id)?.points.last, Point2D(x: 200, y: 100))
    }

    func testAnnotationDocumentPropertySettersAndClamping() {
        let doc = AnnotationDocument()
        let text = AnnotationElement(kind: .text, rect: Rect2D(x: 10, y: 10, width: 120, height: 30), text: "Initial")
        doc.add(text)

        XCTAssertTrue(doc.setColor(id: text.id, color: .velaTeal))
        XCTAssertTrue(doc.setStrokeWidth(id: text.id, width: 200.0)) // clamped to 64.0
        XCTAssertTrue(doc.setFontSize(id: text.id, size: 4.0))       // clamped to 8.0
        XCTAssertTrue(doc.setText(id: text.id, text: "Updated"))
        XCTAssertTrue(doc.setIntensity(id: text.id, intensity: 2.0)) // clamped to 0.95

        guard let updated = doc.element(id: text.id) else {
            return XCTFail("Missing element")
        }
        XCTAssertEqual(updated.color, .velaTeal)
        XCTAssertEqual(updated.strokeWidth, 64.0)
        XCTAssertEqual(updated.fontSize, 8.0)
        XCTAssertEqual(updated.text, "Updated")
        XCTAssertEqual(updated.intensity, 0.95)
    }

    func testAnnotationDocumentBringToFrontAndHitTestZOrder() {
        let doc = AnnotationDocument()
        let bottom = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 0, y: 0, width: 100, height: 100))
        let top = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 20, y: 20, width: 100, height: 100))
        doc.add(bottom)
        doc.add(top)

        // Overlap point (50, 50) hits top-most element first
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 50, y: 50)), top.id)

        XCTAssertTrue(doc.bringToFront(id: bottom.id))
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 50, y: 50)), bottom.id)
        XCTAssertFalse(doc.bringToFront(id: bottom.id)) // already front
    }

    func testAnnotationDocumentHitTestLineArrowAndPolyline() {
        let doc = AnnotationDocument()
        let arrow = AnnotationElement(
            kind: .arrow,
            startPoint: Point2D(x: 0, y: 0),
            endPoint: Point2D(x: 100, y: 0),
            strokeWidth: 4.0
        )
        let poly = AnnotationElement(
            kind: .highlighter,
            points: [Point2D(x: 0, y: 100), Point2D(x: 50, y: 100), Point2D(x: 50, y: 150)],
            strokeWidth: 4.0
        )
        doc.add(arrow)
        doc.add(poly)

        // Within tolerance of arrow segment
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 50, y: 6), tolerance: 8.0), arrow.id)
        // Far from arrow segment
        XCTAssertNil(doc.hitTest(point: Point2D(x: 50, y: 30), tolerance: 8.0))
        // Past segment endpoint beyond tolerance
        XCTAssertNil(doc.hitTest(point: Point2D(x: 120, y: 0), tolerance: 8.0))

        // Near second segment of polyline
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 54, y: 130), tolerance: 8.0), poly.id)
        // In empty interior corner of L-shape polyline
        XCTAssertNil(doc.hitTest(point: Point2D(x: 15, y: 135), tolerance: 8.0))
    }

    func testAnnotationDocumentHitTestHollowVsFilledEllipse() {
        let doc = AnnotationDocument()
        let hollow = AnnotationElement(
            kind: .ellipse,
            rect: Rect2D(x: 0, y: 0, width: 100, height: 100),
            strokeWidth: 2.0,
            filled: false
        )
        doc.add(hollow)

        // Center of hollow ellipse misses; ring hits; bounding-box corner misses
        XCTAssertNil(doc.hitTest(point: Point2D(x: 50, y: 50), tolerance: 6.0))
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 100, y: 50), tolerance: 6.0), hollow.id)
        XCTAssertNil(doc.hitTest(point: Point2D(x: 2, y: 2), tolerance: 6.0))

        let filled = AnnotationElement(
            kind: .ellipse,
            rect: Rect2D(x: 200, y: 0, width: 100, height: 100),
            strokeWidth: 2.0,
            filled: true
        )
        doc.add(filled)

        // Center of filled ellipse hits; bounding-box corner still misses
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 250, y: 50), tolerance: 6.0), filled.id)
        XCTAssertNil(doc.hitTest(point: Point2D(x: 202, y: 2), tolerance: 6.0))
    }

    func testAnnotationDocumentHitTestRectTextMosaicSpotlightStepCounter() {
        let doc = AnnotationDocument()
        let text = AnnotationElement(kind: .text, rect: Rect2D(x: 10, y: 10, width: 80, height: 24), text: "Hi")
        let mosaic = AnnotationElement(kind: .mosaic, rect: Rect2D(x: 120, y: 10, width: 60, height: 40))
        let spotlight = AnnotationElement(kind: .spotlight, rect: Rect2D(x: 220, y: 10, width: 60, height: 40))
        let step = doc.nextStepCounterElement(at: Point2D(x: 340, y: 30), color: .crimson, fontSize: 16)

        doc.add(text)
        doc.add(mosaic)
        doc.add(spotlight)
        doc.add(step)

        XCTAssertEqual(doc.hitTest(point: Point2D(x: 40, y: 20)), text.id)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 150, y: 30)), mosaic.id)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 250, y: 30)), spotlight.id)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 340, y: 30)), step.id)
    }

    func testAnnotationDocumentUndoRedoClearAndBranchReset() {
        let doc = AnnotationDocument()
        let a = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 0, y: 0, width: 20, height: 20))
        let b = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 30, y: 0, width: 20, height: 20))

        doc.add(a)
        doc.add(b)
        XCTAssertEqual(doc.elements.count, 2)
        XCTAssertTrue(doc.canUndo)
        XCTAssertFalse(doc.canRedo)

        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.elements.count, 1)
        XCTAssertTrue(doc.canRedo)
        XCTAssertEqual(doc.redoCount, 1)

        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.elements.count, 2)
        XCTAssertFalse(doc.canRedo)

        // Undo then branch with new edit -> redo stack cleared
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.redoCount, 1)
        doc.setColor(id: a.id, color: .amber)
        XCTAssertEqual(doc.redoCount, 0)

        // Clear is undoable
        doc.clear()
        XCTAssertTrue(doc.elements.isEmpty)
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.elements.count, 1)
    }

    func testAnnotationDocumentUndoDepthCapAndStepCounterIncrement() {
        let doc = AnnotationDocument(maxUndoDepth: 100)
        for i in 0..<125 {
            let step = doc.nextStepCounterElement(at: Point2D(x: Double(i * 10), y: 20), color: .crimson, fontSize: 16)
            XCTAssertEqual(step.stepNumber, i + 1)
            doc.add(step)
        }
        XCTAssertEqual(doc.nextStepNumber, 126)
        XCTAssertEqual(doc.undoCount, 100)

        // Undoing last step rolls back nextStepNumber cleanly
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.nextStepNumber, 125)
        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.nextStepNumber, 126)
    }

    // MARK: - 4. SmartEraseSampler Tests

    func testSmartEraseReconstructsSolidBackgroundExact() {
        let bg = RGBA8Color(r: 231, g: 241, b: 239, a: 255)
        var bytes = PixelBuffer.solidRGBA(width: 40, height: 40, r: bg.r, g: bg.g, b: bg.b, a: bg.a).bytes
        // Paint bright crimson noise inside target rect (12..<28, 12..<28)
        for y in 12..<28 {
            for x in 12..<28 {
                setPixel(in: &bytes, width: 40, x: x, y: y, color: .crimson)
            }
        }
        let dirty = PixelBuffer(width: 40, height: 40, format: .rgba8, bytes: bytes)
        let cleaned = SmartEraseSampler.erase(
            in: dirty,
            rect: PixelRect(x: 12, y: 12, width: 16, height: 16),
            borderSampleThickness: 3
        )

        for y in 12..<28 {
            for x in 12..<28 {
                XCTAssertEqual(cleaned.rgba(atX: x, y: y), bg)
            }
        }
    }

    func testSmartEraseReconstructsHorizontalLinearGradient() {
        let w = 60, h = 40
        var original = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let r = UInt8(20 + x * 3)
                let g = UInt8(220 - x * 2)
                setPixel(in: &original, width: w, x: x, y: y, color: RGBA8Color(r: r, g: g, b: 140))
            }
        }
        var dirtyBytes = original
        for y in 10..<30 {
            for x in 15..<45 {
                setPixel(in: &dirtyBytes, width: w, x: x, y: y, color: .black)
            }
        }
        let dirty = PixelBuffer(width: w, height: h, format: .rgba8, bytes: dirtyBytes)
        let clean = SmartEraseSampler.erase(in: dirty, rect: PixelRect(x: 15, y: 10, width: 30, height: 20), borderSampleThickness: 3)

        var maxErr = 0
        for y in 10..<30 {
            for x in 15..<45 {
                let got = clean.rgba(atX: x, y: y)
                let expR = 20 + x * 3
                let expG = 220 - x * 2
                maxErr = max(maxErr, abs(Int(got.r) - expR), abs(Int(got.g) - expG), abs(Int(got.b) - 140))
            }
        }
        XCTAssertLessThanOrEqual(maxErr, 1)
    }

    func testSmartEraseReconstructsVerticalLinearGradient() {
        let w = 40, h = 60
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let b = UInt8(30 + y * 3)
                setPixel(in: &bytes, width: w, x: x, y: y, color: RGBA8Color(r: 100, g: 150, b: b))
            }
        }
        for y in 15..<45 {
            for x in 10..<30 {
                setPixel(in: &bytes, width: w, x: x, y: y, color: .white)
            }
        }
        let dirty = PixelBuffer(width: w, height: h, format: .rgba8, bytes: bytes)
        let clean = SmartEraseSampler.erase(in: dirty, rect: PixelRect(x: 10, y: 15, width: 20, height: 30), borderSampleThickness: 3)

        var maxErr = 0
        for y in 15..<45 {
            for x in 10..<30 {
                let got = clean.rgba(atX: x, y: y)
                let expB = 30 + y * 3
                maxErr = max(maxErr, abs(Int(got.r) - 100), abs(Int(got.g) - 150), abs(Int(got.b) - expB))
            }
        }
        XCTAssertLessThanOrEqual(maxErr, 1)
    }

    func testSmartEraseReconstructsDiagonalLinearGradient() {
        let w = 50, h = 50
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let v = UInt8(20 + x * 2 + y * 2)
                setPixel(in: &bytes, width: w, x: x, y: y, color: RGBA8Color(r: v, g: v, b: v))
            }
        }
        for y in 15..<35 {
            for x in 15..<35 {
                setPixel(in: &bytes, width: w, x: x, y: y, color: .crimson)
            }
        }
        let dirty = PixelBuffer(width: w, height: h, format: .rgba8, bytes: bytes)
        let clean = SmartEraseSampler.erase(in: dirty, rect: PixelRect(x: 15, y: 15, width: 20, height: 20), borderSampleThickness: 3)

        var maxErr = 0
        for y in 15..<35 {
            for x in 15..<35 {
                let exp = 20 + x * 2 + y * 2
                let got = clean.rgba(atX: x, y: y)
                maxErr = max(maxErr, abs(Int(got.r) - exp), abs(Int(got.g) - exp), abs(Int(got.b) - exp))
            }
        }
        XCTAssertLessThanOrEqual(maxErr, 1)
    }

    func testSmartEraseHandlesCornerEdgeAndFullImageGracefully() {
        // Top-left corner rect (only bottom and right borders exist)
        var bytes = PixelBuffer.solidRGBA(width: 24, height: 24, r: 40, g: 120, b: 200).bytes
        for y in 0..<8 {
            for x in 0..<8 {
                setPixel(in: &bytes, width: 24, x: x, y: y, color: .crimson)
            }
        }
        let cornerBuf = PixelBuffer(width: 24, height: 24, format: .rgba8, bytes: bytes)
        let cornerErased = SmartEraseSampler.erase(in: cornerBuf, rect: PixelRect(x: 0, y: 0, width: 8, height: 8))
        XCTAssertEqual(cornerErased.rgba(atX: 0, y: 0), RGBA8Color(r: 40, g: 120, b: 200))
        XCTAssertEqual(cornerErased.rgba(atX: 7, y: 7), RGBA8Color(r: 40, g: 120, b: 200))

        // Full-image rect has no outside pixels -> returns unchanged without crash
        let unchanged = SmartEraseSampler.erase(in: cornerBuf, rect: PixelRect(x: 0, y: 0, width: 24, height: 24))
        XCTAssertEqual(unchanged, cornerBuf)
    }

    func testSmartEraseLeavesOutsidePixelsUntouchedAndSupportsLuma8() {
        var lumaBytes = [UInt8](repeating: 200, count: 20 * 20)
        // Mark a unique pixel outside the erase rect
        lumaBytes[0] = 42
        // Mark dirty interior
        for y in 6..<14 {
            for x in 6..<14 {
                lumaBytes[y * 20 + x] = 10
            }
        }
        let buf = PixelBuffer(width: 20, height: 20, format: .luma8, bytes: lumaBytes)
        let erased = SmartEraseSampler.erase(in: buf, rect: PixelRect(x: 6, y: 6, width: 8, height: 8), borderSampleThickness: 2)

        XCTAssertEqual(erased.luma(atX: 0, y: 0), 42)
        XCTAssertEqual(erased.luma(atX: 10, y: 10), 200)
    }

    // MARK: - 5. PinGroupStore Tests

    func testPinGroupStoreAlwaysHasDefaultGroupAndNeverDeletesLast() {
        let store = PinGroupStore()
        XCTAssertEqual(store.groups.count, 1)
        XCTAssertEqual(store.groups[0].name, "Default")
        XCTAssertEqual(store.activeGroupId, store.groups[0].id)

        // Cannot delete last remaining group
        XCTAssertFalse(store.deleteGroup(id: store.groups[0].id))
        XCTAssertEqual(store.groups.count, 1)
    }

    func testPinGroupStoreCreateRenameDeleteMovesPinsToDefault() {
        let store = PinGroupStore()
        let defaultId = store.defaultGroupId
        let work = store.createGroup(name: "Work")

        XCTAssertTrue(store.renameGroup(id: work.id, name: "Design"))
        XCTAssertEqual(store.group(id: work.id)?.name, "Design")
        XCTAssertFalse(store.renameGroup(id: work.id, name: "   "))

        let pin = makePinItem(groupId: work.id)
        store.addPin(pin)
        XCTAssertTrue(store.switchActiveGroup(id: work.id))
        XCTAssertEqual(store.activeGroupId, work.id)

        // Deleting "Design" moves its pin to Default and resets activeGroupId
        XCTAssertTrue(store.deleteGroup(id: work.id))
        XCTAssertEqual(store.groups.count, 1)
        XCTAssertEqual(store.activeGroupId, defaultId)
        XCTAssertEqual(store.pin(id: pin.id)?.groupId, defaultId)
    }

    func testPinGroupStoreSwitchActiveGroupAndPinsInActiveGroup() {
        let store = PinGroupStore()
        let defaultId = store.defaultGroupId
        let refs = store.createGroup(name: "References")

        let p1 = makePinItem(groupId: defaultId)
        let p2 = makePinItem(groupId: refs.id)
        let p3 = makePinItem(groupId: refs.id)
        store.addPin(p1)
        store.addPin(p2)
        store.addPin(p3)

        XCTAssertEqual(store.pinsInActiveGroup().map(\.id), [p1.id])
        XCTAssertTrue(store.switchActiveGroup(id: refs.id))
        XCTAssertEqual(Set(store.pinsInActiveGroup().map(\.id)), Set([p2.id, p3.id]))
        XCTAssertFalse(store.switchActiveGroup(id: UUID()))
    }

    func testPinGroupStoreGroupVisibilityAndIndividualHiddenFlags() {
        let store = PinGroupStore()
        let g1 = store.defaultGroupId
        let g2 = store.createGroup(name: "HiddenGroup").id

        let p1 = makePinItem(groupId: g1, isHidden: false)
        let p2 = makePinItem(groupId: g1, isHidden: true)
        let p3 = makePinItem(groupId: g2, isHidden: false)
        store.addPin(p1)
        store.addPin(p2)
        store.addPin(p3)

        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id, p3.id]))

        XCTAssertTrue(store.toggleGroupVisibility(id: g2))
        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id]))

        XCTAssertTrue(store.toggleGroupVisibility(id: g2))
        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id, p3.id]))
    }

    func testPinGroupStoreSoloModeToggleAndPinRemoval() {
        let store = PinGroupStore()
        let g1 = store.defaultGroupId
        let p1 = makePinItem(groupId: g1)
        let p2 = makePinItem(groupId: g1)
        store.addPin(p1)
        store.addPin(p2)

        XCTAssertTrue(store.toggleSolo(itemId: p1.id))
        XCTAssertEqual(store.soloItemId, p1.id)
        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id]))

        // Toggling same pin exits Solo
        XCTAssertTrue(store.toggleSolo(itemId: p1.id))
        XCTAssertNil(store.soloItemId)
        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id, p2.id]))

        // Removing soloed pin clears soloItemId cleanly
        XCTAssertTrue(store.toggleSolo(itemId: p2.id))
        XCTAssertTrue(store.removePin(id: p2.id))
        XCTAssertNil(store.soloItemId)
        XCTAssertEqual(store.visiblePinIDs(), Set([p1.id]))
    }

    func testPinGroupStoreMouseThroughSetListAndDisableAllEscape() {
        let store = PinGroupStore()
        let g1 = store.defaultGroupId
        let p1 = makePinItem(groupId: g1)
        let p2 = makePinItem(groupId: g1)
        let p3 = makePinItem(groupId: g1)
        store.addPin(p1)
        store.addPin(p2)
        store.addPin(p3)

        XCTAssertTrue(store.setMouseThrough(itemId: p1.id, enabled: true))
        XCTAssertTrue(store.setMouseThrough(itemId: p3.id, enabled: true))
        XCTAssertEqual(Set(store.allMouseThroughPinIDs()), Set([p1.id, p3.id]))

        let escaped = store.disableAllMouseThrough()
        XCTAssertEqual(Set(escaped), Set([p1.id, p3.id]))
        XCTAssertTrue(store.allMouseThroughPinIDs().isEmpty)
        XCTAssertTrue(store.disableAllMouseThrough().isEmpty)
    }

    // MARK: - 6. ColorFormatter Tests

    func testColorFormatterFormatsOpaqueVelaTealAllFormats() {
        let teal = RGBA8Color(hex: 0x26B8AB)
        XCTAssertEqual(ColorFormatter.format(teal, as: .hex), "#26B8AB")
        XCTAssertEqual(ColorFormatter.format(teal, as: .rgb), "rgb(38, 184, 171)")
        XCTAssertEqual(ColorFormatter.format(teal, as: .hsl), "hsl(175, 66%, 44%)")
        XCTAssertEqual(ColorFormatter.format(teal, as: .swiftUI), "Color(red: 0.149, green: 0.722, blue: 0.671)")
    }

    func testColorFormatterFormatsTranslucentAlphaAllFormats() {
        let semi = RGBA8Color(r: 38, g: 184, b: 171, a: 128)
        XCTAssertEqual(ColorFormatter.format(semi, as: .hex), "#26B8AB80")
        XCTAssertEqual(ColorFormatter.format(semi, as: .rgb), "rgba(38, 184, 171, 0.50)")
        XCTAssertEqual(ColorFormatter.format(semi, as: .hsl), "hsla(175, 66%, 44%, 0.50)")
        XCTAssertEqual(ColorFormatter.format(semi, as: .swiftUI), "Color(red: 0.149, green: 0.722, blue: 0.671, opacity: 0.502)")
    }

    func testColorFormatterHSLPrimaryAndGrayscaleColors() {
        XCTAssertEqual(ColorFormatter.format(RGBA8Color(r: 255, g: 0, b: 0), as: .hsl), "hsl(0, 100%, 50%)")
        XCTAssertEqual(ColorFormatter.format(RGBA8Color(r: 0, g: 255, b: 0), as: .hsl), "hsl(120, 100%, 50%)")
        XCTAssertEqual(ColorFormatter.format(RGBA8Color(r: 0, g: 0, b: 255), as: .hsl), "hsl(240, 100%, 50%)")
        XCTAssertEqual(ColorFormatter.format(RGBA8Color(r: 255, g: 0, b: 255), as: .hsl), "hsl(300, 100%, 50%)")
        XCTAssertEqual(ColorFormatter.format(.black, as: .hsl), "hsl(0, 0%, 0%)")
        XCTAssertEqual(ColorFormatter.format(.white, as: .hsl), "hsl(0, 0%, 100%)")
    }

    func testColorFormatterParsesHexVariants() {
        XCTAssertEqual(ColorFormatter.parseColorString("#F0A"), RGBA8Color(r: 255, g: 0, b: 170, a: 255))
        XCTAssertEqual(ColorFormatter.parseColorString("#f0a8"), RGBA8Color(r: 255, g: 0, b: 170, a: 136))
        XCTAssertEqual(ColorFormatter.parseColorString("  #26b8ab \n"), RGBA8Color(r: 38, g: 184, b: 171, a: 255))
        XCTAssertEqual(ColorFormatter.parseColorString("#12374780"), RGBA8Color(r: 18, g: 55, b: 71, a: 128))
    }

    func testColorFormatterParsesRGBAndRGBARejectsInvalid() {
        XCTAssertEqual(ColorFormatter.parseColorString("rgb(38, 184, 171)"), RGBA8Color(r: 38, g: 184, b: 171, a: 255))
        XCTAssertEqual(ColorFormatter.parseColorString("RGB( 0 , 128 , 255 )"), RGBA8Color(r: 0, g: 128, b: 255, a: 255))
        XCTAssertEqual(ColorFormatter.parseColorString("rgba(38, 184, 171, 0.5)"), RGBA8Color(r: 38, g: 184, b: 171, a: 128))
        XCTAssertEqual(ColorFormatter.parseColorString("rgba(10, 20, 30, 50%)"), RGBA8Color(r: 10, g: 20, b: 30, a: 128))

        // Invalid color strings
        XCTAssertNil(ColorFormatter.parseColorString(""))
        XCTAssertNil(ColorFormatter.parseColorString("not-a-color"))
        XCTAssertNil(ColorFormatter.parseColorString("#12"))
        XCTAssertNil(ColorFormatter.parseColorString("#GGGGGG"))
        XCTAssertNil(ColorFormatter.parseColorString("#+12345"))
        XCTAssertNil(ColorFormatter.parseColorString("rgb(256, 0, 0)"))
        XCTAssertNil(ColorFormatter.parseColorString("rgb(-1, 0, 0)"))
        XCTAssertNil(ColorFormatter.parseColorString("rgba(10, 20, 30, 1.5)"))
        XCTAssertNil(ColorFormatter.parseColorString("rgb(10, 20)"))
    }

    // MARK: - 7. FileNameTemplate Tests

    func testFileNameTemplateResolvesAllTokensDeterministically() {
        // 2026-07-15 09:08:07 UTC = 1784106487
        let utc = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = utc
        comps.year = 2026
        comps.month = 7
        comps.day = 15
        comps.hour = 9
        comps.minute = 8
        comps.second = 7
        let fixedDate = comps.date!
        let epoch = Int(fixedDate.timeIntervalSince1970)

        let resolved = FileNameTemplate.resolve(
            template: "VelaShot_{date}_{time}_{timestamp}_{app}_{w}x{h}",
            date: fixedDate,
            timeZone: utc,
            width: 1920,
            height: 1080,
            appName: "Safari",
            format: .png
        )
        XCTAssertEqual(resolved, "VelaShot_2026-07-15_09-08-07_\(epoch)_Safari_1920x1080.png")

        let jpegName = FileNameTemplate.resolve(
            template: "Shot_{w}x{h}",
            date: fixedDate,
            timeZone: utc,
            width: 800,
            height: 600,
            format: .jpeg
        )
        XCTAssertEqual(jpegName, "Shot_800x600.jpg")
    }

    func testFileNameTemplateSanitizesPathSeparatorsTraversalAndControlChars() {
        let resolved = FileNameTemplate.resolve(
            template: "../../{app}/shot:name",
            width: 100,
            height: 200,
            appName: "App/Name:v1..2\u{0000}\n\t",
            format: .tiff
        )
        XCTAssertFalse(resolved.contains("/"))
        XCTAssertFalse(resolved.contains("\\"))
        XCTAssertFalse(resolved.contains(":"))
        XCTAssertFalse(resolved.contains(".."))
        XCTAssertFalse(resolved.contains("\n"))
        XCTAssertFalse(resolved.contains("\u{0000}"))
        XCTAssertTrue(resolved.hasSuffix(".tiff"))
    }

    func testFileNameTemplatePreventsDoubleExtensionAndEmptyFallback() {
        let noDup = FileNameTemplate.resolve(template: "capture.png", width: 10, height: 10, format: .png)
        XCTAssertEqual(noDup, "capture.png")

        let fallback = FileNameTemplate.resolve(template: "   ...   ", width: 10, height: 10, format: .png)
        XCTAssertFalse(fallback.hasPrefix("."))
        XCTAssertTrue(fallback.hasSuffix(".png"))
    }

    func testFileNameTemplateAppNameDoesNotExpandEmbeddedTokens() {
        let resolved = FileNameTemplate.resolve(
            template: "{app}_{w}",
            width: 640,
            height: 480,
            appName: "MyApp{w}",
            format: .png
        )
        XCTAssertEqual(resolved, "MyApp{w}_640.png")
    }

    // MARK: - 8. DownscalePlanner Tests

    func testDownscalePlannerRetina2xAnd3xTo1x() {
        let plan2x = DownscalePlanner.plan(
            sourceWidthPx: 1600,
            sourceHeightPx: 900,
            captureScale: 2.0,
            downscaleRetinaTo1x: true
        )
        XCTAssertEqual(plan2x.sourcePixelSize, PixelSize(width: 1600, height: 900))
        XCTAssertEqual(plan2x.targetPixelSize, PixelSize(width: 800, height: 450))
        XCTAssertEqual(plan2x.outputScaleFactor, 1.0)
        XCTAssertTrue(plan2x.didDownscale)

        let plan3x = DownscalePlanner.plan(
            sourceWidthPx: 1500,
            sourceHeightPx: 900,
            captureScale: 3.0,
            downscaleRetinaTo1x: true
        )
        XCTAssertEqual(plan3x.targetPixelSize, PixelSize(width: 500, height: 300))
        XCTAssertTrue(plan3x.didDownscale)
    }

    func testDownscalePlannerDisabledOr1xKeepsNativePixels() {
        let native2x = DownscalePlanner.plan(
            sourceWidthPx: 1600,
            sourceHeightPx: 900,
            captureScale: 2.0,
            downscaleRetinaTo1x: false
        )
        XCTAssertEqual(native2x.targetPixelSize, PixelSize(width: 1600, height: 900))
        XCTAssertEqual(native2x.outputScaleFactor, 2.0)
        XCTAssertFalse(native2x.didDownscale)

        let native1x = DownscalePlanner.plan(
            sourceWidthPx: 1280,
            sourceHeightPx: 720,
            captureScale: 1.0,
            downscaleRetinaTo1x: true
        )
        XCTAssertEqual(native1x.targetPixelSize, PixelSize(width: 1280, height: 720))
        XCTAssertFalse(native1x.didDownscale)
    }

    func testDownscalePlannerBackdropExpansionScalesWithOutputDPI() {
        let backdrop = BackdropStyle(enabled: true, padding: 48)

        // At 2x Retina (no downscale): 48pt padding -> 96px each side (+192px total)
        let plan2x = DownscalePlanner.planWithBackdrop(
            sourceWidthPx: 1000,
            sourceHeightPx: 600,
            captureScale: 2.0,
            downscaleRetinaTo1x: false,
            backdrop: backdrop
        )
        XCTAssertEqual(plan2x.contentPixelSize, PixelSize(width: 1000, height: 600))
        XCTAssertEqual(plan2x.paddingPx, 96)
        XCTAssertEqual(plan2x.contentOriginX, 96)
        XCTAssertEqual(plan2x.contentOriginY, 96)
        XCTAssertEqual(plan2x.targetPixelSize, PixelSize(width: 1192, height: 792))
        XCTAssertEqual(plan2x.logicalOutputSize, Size2D(width: 596, height: 396))

        // At 1x downscaled: 48pt padding -> 48px each side (+96px total), identical logical size!
        let plan1x = DownscalePlanner.planWithBackdrop(
            sourceWidthPx: 1000,
            sourceHeightPx: 600,
            captureScale: 2.0,
            downscaleRetinaTo1x: true,
            backdrop: backdrop
        )
        XCTAssertEqual(plan1x.contentPixelSize, PixelSize(width: 500, height: 300))
        XCTAssertEqual(plan1x.paddingPx, 48)
        XCTAssertEqual(plan1x.targetPixelSize, PixelSize(width: 596, height: 396))
        XCTAssertEqual(plan1x.logicalOutputSize, Size2D(width: 596, height: 396))
    }

    func testDownscalePlannerEmptySourceReturnsZeroPlan() {
        let plan = DownscalePlanner.planWithBackdrop(
            sourceWidthPx: 0,
            sourceHeightPx: 100,
            captureScale: 2.0,
            downscaleRetinaTo1x: true,
            backdrop: BackdropStyle(enabled: true, padding: 48)
        )
        XCTAssertTrue(plan.targetPixelSize.isEmpty)
        XCTAssertEqual(plan.paddingPx, 0)
        XCTAssertFalse(plan.didDownscale)
    }

    // MARK: - 9. URLRouteParser Tests

    func testURLRouteParserParsesAllValidRoutes() {
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area"), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/scroll"), .captureScroll)
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/ocr"), .captureOCR)
        XCTAssertEqual(URLRouteParser.parse("velashot://pin/clipboard"), .pinClipboard)
        XCTAssertEqual(URLRouteParser.parse("velashot://settings"), .openSettings)
        XCTAssertEqual(URLRouteParser.parse("velashot://pin/unthrough"), .disableMouseThrough)
    }

    func testURLRouteParserHandlesDelayQueryAndClamping() {
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=3"), .captureArea(delaySeconds: 3))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?DELAY=0"), .captureArea(delaySeconds: 0))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=99"), .captureArea(delaySeconds: 15))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=-2"), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=abc"), .captureArea(delaySeconds: nil))
    }

    func testURLRouteParserCaseInsensitiveAndTrailingSlash() {
        XCTAssertEqual(URLRouteParser.parse("VELASHOT://CAPTURE/AREA/?delay=5"), .captureArea(delaySeconds: 5))
        XCTAssertEqual(URLRouteParser.parse("VelaShot://Capture/OCR/"), .captureOCR)
        XCTAssertEqual(URLRouteParser.parse("velashot://SETTINGS/"), .openSettings)
        XCTAssertEqual(URLRouteParser.parse("velashot://PIN/UnThrough"), .disableMouseThrough)
    }

    func testURLRouteParserRejectsForeignSchemesAndUnknownPaths() {
        XCTAssertNil(URLRouteParser.parse("https://velacloud.app/capture/area"))
        XCTAssertNil(URLRouteParser.parse("velaspot://capture/area"))
        XCTAssertNil(URLRouteParser.parse("velashot://capture/unknown"))
        XCTAssertNil(URLRouteParser.parse("velashot://capture"))
        XCTAssertNil(URLRouteParser.parse("velashot://settings/extra"))
        XCTAssertNil(URLRouteParser.parse(""))
    }

    // MARK: - 10. ConfigStore Tests

    func testConfigStoreMissingFileReturnsDefault() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VelaShotTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(directoryURL: tmpDir)
        let result = store.loadWithStatus()
        XCTAssertEqual(result.config, .default)
        XCTAssertFalse(result.didFallbackFromCorruptFile)
        XCTAssertNil(result.backupCorruptURL)
    }

    func testConfigStoreAtomicSaveAndReloadRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VelaShotTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(directoryURL: tmpDir)
        var cfg = ShotConfig.default
        cfg.exportFormat = .jpeg
        cfg.jpegQuality = 0.85
        cfg.downscaleRetinaTo1x = true
        cfg.delaySeconds = 3
        cfg.applyHotkeyPreset(.snipasteClassic)

        try store.save(cfg)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.configURL.path))
        XCTAssertEqual(store.load(), cfg)

        // Overwrite atomically and confirm no stale .tmp files remain
        cfg.exportFormat = .tiff
        cfg.appearanceMode = .dark
        try store.save(cfg)
        XCTAssertEqual(store.load(), cfg)

        let dirContents = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path)
        XCTAssertEqual(dirContents, ["config.json"])
    }

    func testConfigStoreCorruptJSONFallsBackToDefaultAndPreservesBackup() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VelaShotTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(directoryURL: tmpDir)
        let corruptPayload = Data("{ truncated json !!!".utf8)
        try corruptPayload.write(to: store.configURL)

        let result = store.loadWithStatus()
        XCTAssertEqual(result.config, .default)
        XCTAssertTrue(result.didFallbackFromCorruptFile)
        guard let backupURL = result.backupCorruptURL else {
            return XCTFail("Expected corrupt backup file")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptPayload)
    }

    // MARK: - 11. MemoryLogRing Tests

    func testMemoryLogRingCapsAt300AndMaintainsChronologicalOrder() {
        let ring = MemoryLogRing()
        XCTAssertEqual(ring.capacity, 300)

        for i in 1...350 {
            ring.info("event-\(i)", category: "capture")
        }
        XCTAssertEqual(ring.count, 300)

        let list = ring.entries()
        XCTAssertEqual(list.count, 300)
        XCTAssertEqual(list.first?.message, "event-51")
        XCTAssertEqual(list.last?.message, "event-350")
    }

    func testMemoryLogRingRedactsHomeDirectoryPathsInMessageAndCategory() {
        let ring = MemoryLogRing()
        ring.info(
            "Saved '/Users/alice/Pictures/VelaShot/shot.png' and /Users/bob.smith/Desktop/ref.jpg (home /Users/charlie)",
            category: "io:/Users/alice/config"
        )

        guard let entry = ring.entries().first else {
            return XCTFail("Expected log entry")
        }
        XCTAssertEqual(
            entry.message,
            "Saved '~/Pictures/VelaShot/shot.png' and ~/Desktop/ref.jpg (home ~)"
        )
        XCTAssertEqual(entry.category, "io:~/config")
        XCTAssertFalse(entry.message.contains("/Users/"))
        XCTAssertFalse(entry.category.contains("/Users/"))

        // Non-home system paths remain intact
        XCTAssertEqual(MemoryLogRing.redact("/Applications/VelaShot.app"), "/Applications/VelaShot.app")
    }

    func testMemoryLogRingFiltersByMinimumLevelAndFormatsDump() {
        let ring = MemoryLogRing(capacity: 10)
        ring.debug("d1")
        ring.info("i1")
        ring.warning("w1")
        ring.error("e1")

        XCTAssertEqual(ring.entries(minLevel: .warning).map(\.message), ["w1", "e1"])
        XCTAssertEqual(ring.entries(minLevel: .error).map(\.message), ["e1"])

        let dump = ring.formattedDump(minLevel: .warning)
        XCTAssertTrue(dump.contains("[WARNING]"))
        XCTAssertTrue(dump.contains("[ERROR]"))
        XCTAssertFalse(dump.contains("[DEBUG]"))
    }

    func testMemoryLogRingClearResetsBuffer() {
        let ring = MemoryLogRing(capacity: 5)
        ring.info("a")
        ring.info("b")
        XCTAssertEqual(ring.count, 2)

        ring.clear()
        XCTAssertEqual(ring.count, 0)
        XCTAssertTrue(ring.entries().isEmpty)

        ring.warning("after-clear")
        XCTAssertEqual(ring.entries().map(\.message), ["after-clear"])
    }

    func testMemoryLogRingThreadSafetyUnderConcurrentWrites() {
        let ring = MemoryLogRing(capacity: 300)
        DispatchQueue.concurrentPerform(iterations: 400) { idx in
            ring.info("worker-\(idx) at /Users/tester/file\(idx).png", category: "stress")
        }
        XCTAssertEqual(ring.count, 300)
        let snapshot = ring.entries()
        XCTAssertEqual(snapshot.count, 300)
        XCTAssertTrue(snapshot.allSatisfy { !$0.message.contains("/Users/") && $0.message.contains("~/file") })
    }

    // MARK: - 12. P0/P1 Remediation Coverage (PixelBuffer, FileNameTemplate, ShotConfig, Geometry, Pin, Route)

    func testPixelBufferNegativeOriginCropPaddedStrideOOBLumaAndDownsample() {
        // 1. Unique 20x20 RGBA8 buffer where each pixel encodes (x*10, y*10, x+y, 255)
        let w = 20, h = 20
        var srcBytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                setPixel(
                    in: &srcBytes,
                    width: w,
                    x: x,
                    y: y,
                    color: RGBA8Color(r: UInt8(x * 10), g: UInt8(y * 10), b: UInt8(x + y), a: 255)
                )
            }
        }
        let buf = PixelBuffer(width: w, height: h, format: .rgba8, bytes: srcBytes)

        // Negative origin crop must compute true intersection [0..<5, 0..<5], NOT shift to [0..<10, 0..<8]!
        let negCrop = buf.cropped(x: -5, y: -3, width: 10, height: 8)
        XCTAssertEqual(negCrop.width, 5)
        XCTAssertEqual(negCrop.height, 5)
        XCTAssertEqual(negCrop.bytesPerRow, 5 * 4)
        for y in 0..<5 {
            for x in 0..<5 {
                XCTAssertEqual(negCrop.rgba(atX: x, y: y), buf.rgba(atX: x, y: y))
            }
        }

        // Entirely negative/outside & non-positive dimensions return empty buffer
        XCTAssertTrue(buf.cropped(x: -20, y: -10, width: 10, height: 8).isEmpty)
        XCTAssertTrue(buf.cropped(x: 25, y: 0, width: 5, height: 5).isEmpty)
        XCTAssertTrue(buf.cropped(x: 0, y: 0, width: 0, height: 5).isEmpty)
        XCTAssertTrue(buf.cropped(x: 0, y: 0, width: -4, height: 5).isEmpty)

        // Right/bottom overhang intersects cleanly
        let tailCrop = buf.cropped(x: 15, y: 12, width: 10, height: 15)
        XCTAssertEqual(tailCrop.width, 5)
        XCTAssertEqual(tailCrop.height, 8)
        for y in 0..<8 {
            for x in 0..<5 {
                XCTAssertEqual(tailCrop.rgba(atX: x, y: y), buf.rgba(atX: 15 + x, y: 12 + y))
            }
        }

        // 2. Padded stride .rgba8 (width 6 -> 24 bytes data + 8 bytes 0xEE padding = stride 32)
        let pw = 6, ph = 4, rgbaStride = 32
        var paddedRGBA = [UInt8](repeating: 0xEE, count: rgbaStride * ph)
        for y in 0..<ph {
            for x in 0..<pw {
                let off = y * rgbaStride + x * 4
                paddedRGBA[off] = UInt8(x * 40)
                paddedRGBA[off + 1] = UInt8(y * 60)
                paddedRGBA[off + 2] = 100
                paddedRGBA[off + 3] = 255
            }
        }
        let paddedRGBABuf = PixelBuffer(width: pw, height: ph, format: .rgba8, bytesPerRow: rgbaStride, bytes: paddedRGBA)
        XCTAssertEqual(paddedRGBABuf.rgba(atX: 5, y: 3), RGBA8Color(r: 200, g: 180, b: 100, a: 255))
        let tightCropped = paddedRGBABuf.cropped(x: 1, y: 1, width: 4, height: 2)
        XCTAssertEqual(tightCropped.bytesPerRow, 16)
        XCTAssertEqual(tightCropped.rgba(atX: 3, y: 1), paddedRGBABuf.rgba(atX: 4, y: 2))

        // 3. Padded stride .luma8 (width 6, stride 16, padding 0xDD)
        let lumaStride = 16
        var paddedLuma = [UInt8](repeating: 0xDD, count: lumaStride * ph)
        for y in 0..<ph {
            for x in 0..<pw {
                paddedLuma[y * lumaStride + x] = UInt8(y * 30 + x * 5)
            }
        }
        let paddedLumaBuf = PixelBuffer(width: pw, height: ph, format: .luma8, bytesPerRow: lumaStride, bytes: paddedLuma)
        XCTAssertEqual(paddedLumaBuf.luma(atX: 4, y: 2), 80)
        XCTAssertEqual(paddedLumaBuf.rgba(atX: 4, y: 2), RGBA8Color(r: 80, g: 80, b: 80, a: 255))
        let tightLuma = paddedLumaBuf.toLuma8()
        XCTAssertEqual(tightLuma.format, .luma8)
        XCTAssertEqual(tightLuma.bytesPerRow, pw)
        XCTAssertEqual(tightLuma.byteCount, pw * ph)
        XCTAssertEqual(tightLuma.luma(atX: 4, y: 2), 80)

        // 4. Out-of-bounds reads return transparent black / 0
        XCTAssertEqual(paddedRGBABuf.rgba(atX: -1, y: 0), RGBA8Color(r: 0, g: 0, b: 0, a: 0))
        XCTAssertEqual(paddedRGBABuf.rgba(atX: pw, y: 0), RGBA8Color(r: 0, g: 0, b: 0, a: 0))
        XCTAssertEqual(paddedRGBABuf.luma(atX: 0, y: -1), 0)
        XCTAssertEqual(paddedRGBABuf.luma(atX: 0, y: ph), 0)

        // 5. BT.601 luma accuracy: (77*r + 150*g + 29*b) >> 8
        var btBytes = [UInt8](repeating: 0, count: 5 * 4)
        let primaries: [(RGBA8Color, UInt8)] = [
            (RGBA8Color(r: 255, g: 0, b: 0), 76),
            (RGBA8Color(r: 0, g: 255, b: 0), 149),
            (RGBA8Color(r: 0, g: 0, b: 255), 28),
            (RGBA8Color(r: 255, g: 255, b: 255), 255),
            (RGBA8Color(r: 0, g: 0, b: 0), 0)
        ]
        for (idx, item) in primaries.enumerated() {
            setPixel(in: &btBytes, width: 5, x: idx, y: 0, color: item.0)
        }
        let btBuf = PixelBuffer(width: 5, height: 1, format: .rgba8, bytes: btBytes)
        let btLuma = btBuf.toLuma8()
        for (idx, item) in primaries.enumerated() {
            XCTAssertEqual(btBuf.luma(atX: idx, y: 0), item.1)
            XCTAssertEqual(btLuma.luma(atX: idx, y: 0), item.1)
        }

        // 6. Downsample preserves aspect ratio, tight stride, and guards invalid maxWidth
        let wide = PixelBuffer.solidRGBA(width: 100, height: 50, r: 38, g: 184, b: 171)
        let ds = wide.downsampled(maxWidth: 25)
        XCTAssertEqual(ds.width, 25)
        XCTAssertEqual(ds.height, 13)
        XCTAssertEqual(ds.bytesPerRow, 25 * 4)
        XCTAssertEqual(ds.rgba(atX: 12, y: 6), RGBA8Color(r: 38, g: 184, b: 171))
        XCTAssertEqual(wide.downsampled(maxWidth: 200), wide)
        XCTAssertTrue(wide.downsampled(maxWidth: 0).isEmpty)
    }

    func testFileNameTemplateLeadingDotBypassUTF8CapAndEmptyAppName() {
        // Leading-dot bypass via whitespace-separated dots must NEVER emit dotfiles
        XCTAssertEqual(FileNameTemplate.sanitizeComponent(". .secret"), "secret")
        XCTAssertEqual(FileNameTemplate.sanitizeComponent("  . . .hidden. . "), "hidden")
        let dotResolved = FileNameTemplate.resolve(template: ". .secret", width: 100, height: 100, format: .png)
        XCTAssertEqual(dotResolved, "secret.png")
        XCTAssertFalse(dotResolved.hasPrefix("."))

        // 220 CJK characters (660 UTF-8 bytes) + ".tiff" must stay strictly <= 255 UTF-8 bytes
        let longCJK = String(repeating: "截", count: 220)
        let cjkResolved = FileNameTemplate.resolve(template: longCJK, width: 1920, height: 1080, format: .tiff)
        XCTAssertTrue(cjkResolved.hasSuffix(".tiff"))
        XCTAssertLessThanOrEqual(cjkResolved.utf8.count, 255, "APFS filename must never exceed 255 UTF-8 bytes")
        let cjkBase = String(cjkResolved.dropLast(".tiff".count))
        XCTAssertLessThanOrEqual(cjkBase.utf8.count, FileNameTemplate.maxBaseUTF8Bytes)
        XCTAssertEqual(cjkBase.count, 66) // 66 * 3 = 198 <= 200

        // Multi-byte emoji base name + ".tiff" also respects UTF-8 byte cap without splitting characters
        let longEmoji = String(repeating: "🚀", count: 80)
        let emojiResolved = FileNameTemplate.resolve(template: longEmoji, width: 100, height: 100, format: .tiff)
        XCTAssertTrue(emojiResolved.hasSuffix(".tiff"))
        XCTAssertLessThanOrEqual(emojiResolved.utf8.count, 255)
        XCTAssertEqual(String(emojiResolved.dropLast(".tiff".count)).count, 50) // 50 * 4 = 200 bytes

        // Nil, empty, and dot-only appName fall back cleanly to "Screen"
        XCTAssertEqual(
            FileNameTemplate.resolve(template: "{app}_{w}x{h}", width: 320, height: 240, appName: nil, format: .png),
            "Screen_320x240.png"
        )
        XCTAssertEqual(
            FileNameTemplate.resolve(template: "{app}_{w}x{h}", width: 320, height: 240, appName: "", format: .png),
            "Screen_320x240.png"
        )
        XCTAssertEqual(
            FileNameTemplate.resolve(template: "{app}_{w}x{h}", width: 320, height: 240, appName: " . . ", format: .png),
            "Screen_320x240.png"
        )
    }

    func testShotConfigPartialJSONMigrationClampingAndHotkeyPresets() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VelaShotConfigMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(directoryURL: tmpDir)

        // 1. Empty JSON object migrates cleanly to defaults without .corrupt backup
        try Data("{}".utf8).write(to: store.configURL)
        let emptyResult = store.loadWithStatus()
        XCTAssertFalse(emptyResult.didFallbackFromCorruptFile)
        XCTAssertNil(emptyResult.backupCorruptURL)
        XCTAssertEqual(emptyResult.config, .default)

        // 2. Partial JSON with nested partial scrollConfig preserves specified values & fills defaults
        let partialJSON = """
        {
          "exportFormat": "jpeg",
          "autoArchiveEnabled": true,
          "scrollConfig": {
            "maxFrames": 120,
            "excludeStickyHeadersAndFooters": false
          }
        }
        """
        try Data(partialJSON.utf8).write(to: store.configURL)
        let partialResult = store.loadWithStatus()
        XCTAssertFalse(partialResult.didFallbackFromCorruptFile)
        XCTAssertNil(partialResult.backupCorruptURL)
        XCTAssertEqual(partialResult.config.exportFormat, .jpeg)
        XCTAssertTrue(partialResult.config.autoArchiveEnabled)
        XCTAssertEqual(partialResult.config.scrollConfig.maxFrames, 120)
        XCTAssertFalse(partialResult.config.scrollConfig.excludeStickyHeadersAndFooters)
        XCTAssertEqual(partialResult.config.scrollConfig.maxHeightPixels, ScrollCaptureConfig().maxHeightPixels)
        XCTAssertEqual(partialResult.config.fileNameTemplate, ShotConfig.default.fileNameTemplate)

        // 3. Out-of-range JSON values clamp strictly on decode (below min & above max)
        let lowOutOfRangeJSON = """
        {
          "delaySeconds": -9,
          "jpegQuality": 0.05,
          "pinDefaultOpacity": 0.01,
          "historyLimit": 0,
          "historyMemoryBudgetBytes": 1024,
          "scrollConfig": {
            "maxHeightPixels": 100,
            "maxFrames": 1,
            "maxMemoryBytes": 512,
            "autoScrollStepPixels": 5,
            "autoScrollIntervalMs": 10,
            "bottomOutConsecutiveFrames": 0
          }
        }
        """
        let lowDecoded = try JSONDecoder().decode(ShotConfig.self, from: Data(lowOutOfRangeJSON.utf8))
        XCTAssertEqual(lowDecoded.delaySeconds, 0)
        XCTAssertEqual(lowDecoded.jpegQuality, 0.3, accuracy: 1e-9)
        XCTAssertEqual(lowDecoded.pinDefaultOpacity, 0.15, accuracy: 1e-9)
        XCTAssertEqual(lowDecoded.historyLimit, 1)
        XCTAssertEqual(lowDecoded.historyMemoryBudgetBytes, 16 * 1024 * 1024)
        XCTAssertEqual(lowDecoded.scrollConfig.maxHeightPixels, 2_000)
        XCTAssertEqual(lowDecoded.scrollConfig.maxFrames, 10)
        XCTAssertEqual(lowDecoded.scrollConfig.maxMemoryBytes, 32 * 1024 * 1024)
        XCTAssertEqual(lowDecoded.scrollConfig.autoScrollStepPixels, 40)
        XCTAssertEqual(lowDecoded.scrollConfig.autoScrollIntervalMs, 60)
        XCTAssertEqual(lowDecoded.scrollConfig.bottomOutConsecutiveFrames, 2)

        let highOutOfRangeJSON = """
        {
          "delaySeconds": 999,
          "jpegQuality": 5.0,
          "pinDefaultOpacity": 9.0,
          "historyLimit": 500,
          "historyMemoryBudgetBytes": 999999999,
          "scrollConfig": {
            "maxHeightPixels": 999999,
            "maxFrames": 50000,
            "maxMemoryBytes": 2000000000,
            "autoScrollStepPixels": 5000,
            "autoScrollIntervalMs": 5000,
            "bottomOutConsecutiveFrames": 99
          }
        }
        """
        let highDecoded = try JSONDecoder().decode(ShotConfig.self, from: Data(highOutOfRangeJSON.utf8))
        XCTAssertEqual(highDecoded.delaySeconds, 15)
        XCTAssertEqual(highDecoded.jpegQuality, 1.0, accuracy: 1e-9)
        XCTAssertEqual(highDecoded.pinDefaultOpacity, 1.0, accuracy: 1e-9)
        XCTAssertEqual(highDecoded.historyLimit, 30)
        XCTAssertEqual(highDecoded.historyMemoryBudgetBytes, 256 * 1024 * 1024)
        XCTAssertEqual(highDecoded.scrollConfig.maxHeightPixels, 60_000)
        XCTAssertEqual(highDecoded.scrollConfig.maxFrames, 1_000)
        XCTAssertEqual(highDecoded.scrollConfig.maxMemoryBytes, 600 * 1024 * 1024)
        XCTAssertEqual(highDecoded.scrollConfig.autoScrollStepPixels, 600)
        XCTAssertEqual(highDecoded.scrollConfig.autoScrollIntervalMs, 500)
        XCTAssertEqual(highDecoded.scrollConfig.bottomOutConsecutiveFrames, 10)

        // 4. applyHotkeyPreset switches all 5 bindings cleanly in both directions
        var cfg = ShotConfig.default
        cfg.applyHotkeyPreset(.snipasteClassic)
        XCTAssertEqual(cfg.areaCaptureHotkey, .snipasteAreaCapture)
        XCTAssertEqual(cfg.pinHotkey, .snipastePin)
        XCTAssertEqual(cfg.scrollCaptureHotkey, .snipasteScrollCapture)
        XCTAssertEqual(cfg.ocrHotkey, .snipasteOCR)
        XCTAssertEqual(cfg.toggleMouseThroughHotkey, .snipasteToggleMouseThrough)

        cfg.applyHotkeyPreset(.optionFamily)
        XCTAssertEqual(cfg.areaCaptureHotkey, .defaultAreaCapture)
        XCTAssertEqual(cfg.pinHotkey, .defaultPin)
        XCTAssertEqual(cfg.scrollCaptureHotkey, .defaultScrollCapture)
        XCTAssertEqual(cfg.ocrHotkey, .defaultOCR)
        XCTAssertEqual(cfg.toggleMouseThroughHotkey, .defaultToggleMouseThrough)
    }

    func testCoordinateSpaceThreeMonitorPrimaryOverlapAndPointConversions() {
        let layout = makeMultiDisplayLayout()

        // Spanning left (-1920..<0) and primary (0..<1512): majority on left -> display 2
        let mostlyLeft = DisplayGlobalRect(x: -300, y: 100, width: 350, height: 200)
        XCTAssertEqual(layout.primaryOverlapDisplay(for: mostlyLeft)?.id, 2)

        // Spanning above (-1440..<0) and primary (0..<982): majority on above -> display 3
        let mostlyAbove = DisplayGlobalRect(x: 100, y: -400, width: 500, height: 450)
        XCTAssertEqual(layout.primaryOverlapDisplay(for: mostlyAbove)?.id, 3)

        // Spanning all 3 seam neighborhood with majority on primary -> display 1
        let mostlyPrimary = DisplayGlobalRect(x: -20, y: -20, width: 400, height: 400)
        XCTAssertEqual(layout.primaryOverlapDisplay(for: mostlyPrimary)?.id, 1)

        // Off-screen rect has no overlap
        XCTAssertNil(layout.primaryOverlapDisplay(for: DisplayGlobalRect(x: 9000, y: 9000, width: 100, height: 100)))

        // Bidirectional toGlobalPoint / toAppKitPoint across primary, left, and above monitors
        let appKitPrimary = Point2D(x: 250, y: 200)
        let globalPrimary = layout.toGlobalPoint(appKitPrimary)
        XCTAssertEqual(globalPrimary, Point2D(x: 250, y: 782))
        XCTAssertEqual(layout.toAppKitPoint(globalPrimary), appKitPrimary)

        let appKitLeft = Point2D(x: -500, y: -50)
        let globalLeft = layout.toGlobalPoint(appKitLeft)
        XCTAssertEqual(globalLeft, Point2D(x: -500, y: 1032))
        XCTAssertEqual(layout.toAppKitPoint(globalLeft), appKitLeft)

        let appKitAbove = Point2D(x: 400, y: 1500)
        let globalAbove = layout.toGlobalPoint(appKitAbove)
        XCTAssertEqual(globalAbove, Point2D(x: 400, y: -518))
        XCTAssertEqual(layout.toAppKitPoint(globalAbove), appKitAbove)
    }

    func testPixelRulerOnePixelBorderAndAlphaEdge() {
        // 1. 1px vertical & horizontal border dividers at x = 15 and y = 10
        var bytes = PixelBuffer.solidRGBA(width: 40, height: 30, r: 240, g: 240, b: 240, a: 255).bytes
        let darkBorder = RGBA8Color(r: 60, g: 60, b: 60, a: 255)
        for y in 0..<30 {
            setPixel(in: &bytes, width: 40, x: 15, y: y, color: darkBorder)
        }
        for x in 0..<40 {
            setPixel(in: &bytes, width: 40, x: x, y: 10, color: darkBorder)
        }
        let borderBuf = PixelBuffer(width: 40, height: 30, format: .rgba8, bytes: bytes)

        // Probing directly on the 1px vertical line (away from intersection): 1px wide, 30px tall
        guard let onLine = PixelRulerEngine.measure(in: borderBuf, atX: 15, y: 20, scaleFactor: 1.0) else {
            return XCTFail("Expected measurement on 1px border")
        }
        XCTAssertEqual(onLine.horizontalSpanPx, 1)
        XCTAssertEqual(onLine.verticalSpanPx, 30)

        // Probing inside top-left quadrant stops sharply before x=15 and y=10
        guard let insideQuad = PixelRulerEngine.measure(in: borderBuf, atX: 5, y: 5, scaleFactor: 1.0) else {
            return XCTFail("Expected measurement inside quadrant")
        }
        XCTAssertEqual(insideQuad.horizontalSpanPx, 15) // x = 0..<15
        XCTAssertEqual(insideQuad.verticalSpanPx, 10)   // y = 0..<10

        // 2. Alpha-only edge: identical RGB (200,200,200) where x >= 20 has alpha 180 (delta 75 > 18)
        var alphaBytes = PixelBuffer.solidRGBA(width: 40, height: 20, r: 200, g: 200, b: 200, a: 255).bytes
        for y in 0..<20 {
            for x in 20..<40 {
                setPixel(in: &alphaBytes, width: 40, x: x, y: y, color: RGBA8Color(r: 200, g: 200, b: 200, a: 180))
            }
        }
        let alphaBuf = PixelBuffer(width: 40, height: 20, format: .rgba8, bytes: alphaBytes)
        guard let alphaM = PixelRulerEngine.measure(in: alphaBuf, atX: 10, y: 10, scaleFactor: 1.0, colorThreshold: 18.0) else {
            return XCTFail("Expected alpha-edge measurement")
        }
        XCTAssertEqual(alphaM.leftDistancePx, 10)
        XCTAssertEqual(alphaM.rightDistancePx, 9) // stops at x = 19 before alpha drop at x = 20
        XCTAssertEqual(alphaM.horizontalSpanPx, 20)
    }

    func testSmartEraseOneByOneAndThinRects() {
        let bg = RGBA8Color(r: 18, g: 55, b: 71, a: 255)
        var bytes = PixelBuffer.solidRGBA(width: 24, height: 24, r: bg.r, g: bg.g, b: bg.b, a: bg.a).bytes
        // Dirty 1x1 center pixel, 1x1 top-left corner, 1x10 vertical line, and 10x1 horizontal line
        setPixel(in: &bytes, width: 24, x: 12, y: 12, color: .crimson)
        setPixel(in: &bytes, width: 24, x: 0, y: 0, color: .crimson)
        for y in 4..<14 {
            setPixel(in: &bytes, width: 24, x: 5, y: y, color: .amber)
        }
        for x in 8..<18 {
            setPixel(in: &bytes, width: 24, x: x, y: 18, color: .amber)
        }
        let dirty = PixelBuffer(width: 24, height: 24, format: .rgba8, bytes: bytes)

        let c1 = SmartEraseSampler.erase(in: dirty, rect: PixelRect(x: 12, y: 12, width: 1, height: 1))
        XCTAssertEqual(c1.rgba(atX: 12, y: 12), bg)

        let c2 = SmartEraseSampler.erase(in: c1, rect: PixelRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(c2.rgba(atX: 0, y: 0), bg)

        let c3 = SmartEraseSampler.erase(in: c2, rect: PixelRect(x: 5, y: 4, width: 1, height: 10))
        for y in 4..<14 {
            XCTAssertEqual(c3.rgba(atX: 5, y: y), bg)
        }

        let c4 = SmartEraseSampler.erase(in: c3, rect: PixelRect(x: 8, y: 18, width: 10, height: 1))
        for x in 8..<18 {
            XCTAssertEqual(c4.rgba(atX: x, y: 18), bg)
        }

        // 1x1 full-image buffer has no border -> returns unchanged safely
        let tiny = PixelBuffer.solidRGBA(width: 1, height: 1, r: 99, g: 88, b: 77)
        XCTAssertEqual(SmartEraseSampler.erase(in: tiny, rect: PixelRect(x: 0, y: 0, width: 1, height: 1)), tiny)
    }

    func testAnnotationDocumentMultiSpotlightRulerCurtainStepClearUndoAndResizedElement() {
        let doc = AnnotationDocument()
        let spot1 = AnnotationElement(kind: .spotlight, rect: Rect2D(x: 10, y: 10, width: 80, height: 60), intensity: 0.7)
        let spot2 = AnnotationElement(kind: .spotlight, rect: Rect2D(x: 120, y: 20, width: 70, height: 50), intensity: 0.7)
        let ruler = AnnotationElement(
            kind: .ruler,
            startPoint: Point2D(x: 20, y: 100),
            endPoint: Point2D(x: 180, y: 100),
            text: "160pt"
        )
        let curtain = AnnotationElement(
            kind: .curtain,
            rect: Rect2D(x: 0, y: 140, width: 300, height: 40),
            isHorizontal: true
        )
        let step1 = doc.nextStepCounterElement(at: Point2D(x: 240, y: 40))
        doc.add(spot1)
        doc.add(spot2)
        doc.add(ruler)
        doc.add(curtain)
        doc.add(step1)
        let step2 = doc.nextStepCounterElement(at: Point2D(x: 260, y: 80))
        doc.add(step2)

        XCTAssertEqual(doc.elements.count, 6)
        XCTAssertEqual(doc.nextStepNumber, 3)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 100, y: 100)), ruler.id)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 150, y: 160)), curtain.id)
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 150, y: 40)), spot2.id)

        // Clear resets all elements & step numbering; undo restores everything including nextStepNumber
        doc.clear()
        XCTAssertTrue(doc.elements.isEmpty)
        XCTAssertEqual(doc.nextStepNumber, 1)
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.elements.count, 6)
        XCTAssertEqual(doc.nextStepNumber, 3)

        // Pure static resizedElement(_:handle:to:) matches doc.resize(id:handle:to:) with zero scratch document
        let resizedSpot = AnnotationDocument.resizedElement(spot1, handle: .bottomRight, to: Point2D(x: 110, y: 90))
        XCTAssertEqual(resizedSpot.rect, Rect2D(x: 10, y: 10, width: 100, height: 80))
        XCTAssertTrue(doc.resize(id: spot1.id, handle: .bottomRight, to: Point2D(x: 110, y: 90)))
        XCTAssertEqual(doc.element(id: spot1.id), resizedSpot)

        let resizedRuler = AnnotationDocument.resizedElement(ruler, handle: .end, to: Point2D(x: 240, y: 100))
        XCTAssertEqual(resizedRuler.endPoint, Point2D(x: 240, y: 100))

        let movedStep = AnnotationDocument.resizedElement(step1, handle: .start, to: Point2D(x: 300, y: 50))
        XCTAssertEqual(movedStep.startPoint, Point2D(x: 300, y: 50))
        let scaledStep = AnnotationDocument.resizedElement(step1, handle: .bottomRight, to: Point2D(x: 240 + 40, y: 40))
        XCTAssertEqual(scaledStep.fontSize, (40.0 * 2.0) / 1.75, accuracy: 1e-9)

        let stroke = AnnotationElement(kind: .highlighter, points: [Point2D(x: 10, y: 10), Point2D(x: 50, y: 30)])
        let resizedStroke = AnnotationDocument.resizedElement(stroke, handle: .bottomRight, to: Point2D(x: 90, y: 50))
        XCTAssertEqual(resizedStroke.points.first, Point2D(x: 10, y: 10))
        XCTAssertEqual(resizedStroke.points.last, Point2D(x: 90, y: 50))
    }

    func testPinTransformClampingNegativeRotationAndCanRefreshFromScreen() {
        var t = PinTransform(scale: 0.01, rotationDegrees: -90, opacity: 0.02)
        XCTAssertEqual(t.scale, 0.1, accuracy: 1e-9)
        XCTAssertEqual(t.rotationDegrees, 270)
        XCTAssertEqual(t.opacity, 0.15, accuracy: 1e-9)

        t.zoom(factor: 200.0)
        XCTAssertEqual(t.scale, 8.0, accuracy: 1e-9)
        t.adjustOpacity(delta: 2.0)
        XCTAssertEqual(t.opacity, 1.0, accuracy: 1e-9)
        t.rotate(byQuarterTurns: -2)
        XCTAssertEqual(t.rotationDegrees, 90)
        t.rotate(byQuarterTurns: -5)
        XCTAssertEqual(t.rotationDegrees, 0)

        let hugeNeg = PinTransform(scale: 99.0, rotationDegrees: -450, opacity: 5.0)
        XCTAssertEqual(hugeNeg.scale, 8.0, accuracy: 1e-9)
        XCTAssertEqual(hugeNeg.rotationDegrees, 270)
        XCTAssertEqual(hugeNeg.opacity, 1.0, accuracy: 1e-9)

        let gid = UUID()
        let refreshable = PinItemMetadata(
            groupId: gid,
            contentKind: .image,
            sourceGlobalRect: Rect2D(x: 10, y: 20, width: 100, height: 80),
            logicalSize: Size2D(width: 100, height: 80)
        )
        XCTAssertTrue(refreshable.canRefreshFromScreen)

        let noRect = PinItemMetadata(groupId: gid, contentKind: .image, sourceGlobalRect: nil, logicalSize: Size2D(width: 100, height: 80))
        XCTAssertFalse(noRect.canRefreshFromScreen)

        let emptyRect = PinItemMetadata(
            groupId: gid,
            contentKind: .image,
            sourceGlobalRect: Rect2D(x: 10, y: 20, width: 0, height: 80),
            logicalSize: Size2D(width: 100, height: 80)
        )
        XCTAssertFalse(emptyRect.canRefreshFromScreen)

        let textPin = PinItemMetadata(
            groupId: gid,
            contentKind: .plainText,
            sourceGlobalRect: Rect2D(x: 10, y: 20, width: 100, height: 80),
            logicalSize: Size2D(width: 100, height: 80)
        )
        XCTAssertFalse(textPin.canRefreshFromScreen)

        let colorPin = PinItemMetadata(
            groupId: gid,
            contentKind: .colorSwatch,
            sourceGlobalRect: Rect2D(x: 10, y: 20, width: 100, height: 80),
            logicalSize: Size2D(width: 100, height: 80)
        )
        XCTAssertFalse(colorPin.canRefreshFromScreen)
    }

    func testPinGroupStoreSoloOnHiddenGroupAndDeletingDefaultGroup() {
        let store = PinGroupStore()
        let originalDefaultId = store.defaultGroupId
        let hiddenGroup = store.createGroup(name: "Hidden")
        XCTAssertTrue(store.toggleGroupVisibility(id: hiddenGroup.id))

        let defaultPin = makePinItem(groupId: originalDefaultId)
        let hiddenGroupPin = makePinItem(groupId: hiddenGroup.id)
        store.addPin(defaultPin)
        store.addPin(hiddenGroupPin)

        // Before solo, hidden group's pin is suppressed
        XCTAssertEqual(store.visiblePinIDs(), Set([defaultPin.id]))

        // Solo on a pin inside a hidden group surfaces ONLY that soloed pin
        XCTAssertTrue(store.toggleSolo(itemId: hiddenGroupPin.id))
        XCTAssertEqual(store.visiblePinIDs(), Set([hiddenGroupPin.id]))

        // Exiting solo restores normal hidden-group suppression
        XCTAssertTrue(store.toggleSolo(itemId: hiddenGroupPin.id))
        XCTAssertEqual(store.visiblePinIDs(), Set([defaultPin.id]))

        // Deleting the default group when >= 2 groups exist migrates its pins & activeGroupId to the surviving group
        XCTAssertEqual(store.activeGroupId, originalDefaultId)
        XCTAssertTrue(store.deleteGroup(id: originalDefaultId))
        XCTAssertEqual(store.groups.count, 1)
        XCTAssertEqual(store.defaultGroupId, hiddenGroup.id)
        XCTAssertEqual(store.activeGroupId, hiddenGroup.id)
        XCTAssertEqual(store.pin(id: defaultPin.id)?.groupId, hiddenGroup.id)

        // Cannot delete the final remaining group
        XCTAssertFalse(store.deleteGroup(id: hiddenGroup.id))
    }

    func testURLRouteParserMalformedInputsAndNegativeDelays() {
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=-100"), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=1.5"), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay="), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?delay=+abc"), .captureArea(delaySeconds: nil))
        XCTAssertEqual(URLRouteParser.parse("velashot://capture/area?foo=bar"), .captureArea(delaySeconds: nil))

        XCTAssertNil(URLRouteParser.parse("not a valid url with spaces"))
        XCTAssertNil(URLRouteParser.parse("velashot:///"))
        XCTAssertNil(URLRouteParser.parse("velashot://pin"))
        XCTAssertNil(URLRouteParser.parse("velashot://pin/unknown"))
    }

    // MARK: - OverlayInteractionPolicy Tests

    func testOverlayDoubleClickNeverConfirmsWhileAnyDrawingToolIsActive() {
        let drawingTools = AnnotationToolKind.allCases.filter { $0 != .select }
        XCTAssertFalse(drawingTools.isEmpty)

        for tool in drawingTools {
            // Double-clicking empty canvas in any drawing tool must stay in multi-edit mode.
            XCTAssertEqual(
                OverlayInteractionPolicy.evaluateDoubleClick(
                    activeTool: tool,
                    isEditingInlineText: false,
                    hitElementKind: nil,
                    allowConfirmOnNonTextHit: true
                ),
                .ignoreForToolInteraction,
                "Drawing tool \(tool.rawValue) must never prematurely confirm/close on double-click"
            )
            // Double-clicking a non-text element must also never close.
            XCTAssertEqual(
                OverlayInteractionPolicy.evaluateDoubleClick(
                    activeTool: tool,
                    isEditingInlineText: false,
                    hitElementKind: .rectangle,
                    allowConfirmOnNonTextHit: true
                ),
                .ignoreForToolInteraction,
                "Drawing tool \(tool.rawValue) must ignore double-click on non-text elements"
            )
            // Double-clicking a `.text` element opens text editing only when `.text` tool is active.
            let expectedOnText: CanvasDoubleClickOutcome = (tool == .text) ? .editExistingText : .ignoreForToolInteraction
            XCTAssertEqual(
                OverlayInteractionPolicy.evaluateDoubleClick(
                    activeTool: tool,
                    isEditingInlineText: false,
                    hitElementKind: .text,
                    allowConfirmOnNonTextHit: true
                ),
                expectedOnText
            )
        }
    }

    func testOverlayAndEditorDoubleClickInSelectModeAndInlineText() {
        // Active inline text editing always suppresses double-click confirm/re-edit.
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: true,
                hitElementKind: nil,
                allowConfirmOnNonTextHit: true
            ),
            .ignoreForToolInteraction
        )
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .text,
                isEditingInlineText: true,
                hitElementKind: .text,
                allowConfirmOnNonTextHit: true
            ),
            .ignoreForToolInteraction
        )

        // In `.select` mode: double-clicking a `.text` annotation edits it.
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: false,
                hitElementKind: .text,
                allowConfirmOnNonTextHit: true
            ),
            .editExistingText
        )

        // In capture overlay `.select` mode: double-clicking empty space or a non-text annotation confirms.
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: false,
                hitElementKind: nil,
                allowConfirmOnNonTextHit: true
            ),
            .confirmPrimaryAction
        )
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: false,
                hitElementKind: .arrow,
                allowConfirmOnNonTextHit: true
            ),
            .confirmPrimaryAction
        )

        // In standalone editor `.select` mode (`allowConfirmOnNonTextHit: false`):
        // clicking an existing non-text annotation never accidentally closes the editor, while empty canvas confirms.
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: false,
                hitElementKind: .arrow,
                allowConfirmOnNonTextHit: false
            ),
            .ignoreForToolInteraction
        )
        XCTAssertEqual(
            OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: .select,
                isEditingInlineText: false,
                hitElementKind: nil,
                allowConfirmOnNonTextHit: false
            ),
            .confirmPrimaryAction
        )
    }

    func testReactivationOrderingPolicyDeliversClipboardBeforeActivatingTargetApp() {
        XCTAssertFalse(OverlayInteractionPolicy.shouldReactivatePreviousAppBeforeDelivery(isScrollingStart: false))
        XCTAssertTrue(OverlayInteractionPolicy.shouldReactivatePreviousAppBeforeDelivery(isScrollingStart: true))
    }

    func testSyntheticKeyboardEventPolicyAllowsHardwareAndBlocksExternalSelectionProbes() {
        let ownPID: Int64 = 1001
        let externalPID: Int64 = 8333

        // 1. Real physical hardware keyboard ⌘C immediately after mouseUp is ALWAYS allowed.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: 0,
                    sourceStateID: OverlayInteractionPolicy.hidSystemStateID,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: 0.01
                )
            )
        )

        // 2. In-process NSEvent.keyEvent (e.g. local tests) is ALWAYS allowed.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: ownPID,
                    sourceStateID: OverlayInteractionPolicy.combinedSessionStateID,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: 0.01
                )
            )
        )

        // 3. VelaTap synthetic ⌘C (privateState + VTAP userData tag) is ALWAYS blocked.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: 1_787_872_249,
                    sourceUserData: OverlayInteractionPolicy.velaTapSyntheticEventTag,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: nil
                )
            )
        )

        // 4. External `.privateState` synthetic event without userData (e.g. PopClip) is blocked.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: -1,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: nil
                )
            )
        )

        // 5. External process with custom userData tag is blocked even with hidSystemState.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: OverlayInteractionPolicy.hidSystemStateID,
                    sourceUserData: 0x1234,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: 2.0
                )
            )
        )

        // 6. Untagged external ⌘C right after mouseUp (e.g. Bob / Easydict) is blocked within guard window.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: OverlayInteractionPolicy.hidSystemStateID,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: 0.12
                )
            )
        )

        // 7. Remote-desktop external ⌘C well after mouseUp (or non-⌘C key like Enter/⌘Z) stays allowed.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: OverlayInteractionPolicy.hidSystemStateID,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: true,
                    secondsSinceLastPointerUp: 1.5
                )
            )
        )
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(
                KeyboardEventProvenance(
                    sourceProcessID: externalPID,
                    sourceStateID: OverlayInteractionPolicy.hidSystemStateID,
                    sourceUserData: 0,
                    currentProcessID: ownPID,
                    isPlainCommandCopy: false,
                    secondsSinceLastPointerUp: 0.05
                )
            )
        )
    }

    func testTransientClipboardOverwritePolicyDetectsProbeRestoreWithoutOverwritingUserCopies() {
        let transientTypes: Set<String> = [
            "public.utf8-plain-text",
            OverlayInteractionPolicy.transientPasteboardTypeID,
            OverlayInteractionPolicy.autoGeneratedPasteboardTypeID
        ]

        // Automated probe restore (+1 changeCount with TransientType + AutoGeneratedType) triggers re-assertion.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2308,
                availableTypeIdentifiers: transientTypes
            )
        )

        // Originally-empty clipboard restored via clearContents() and confirmed empty after settle triggers re-assertion.
        XCTAssertTrue(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2308,
                availableTypeIdentifiers: [],
                confirmedEmptyAfterSettle: true
            )
        )
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2308,
                availableTypeIdentifiers: [],
                confirmedEmptyAfterSettle: false
            )
        )

        // Genuine user text copy (no TransientType + AutoGeneratedType) is NEVER overwritten.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2308,
                availableTypeIdentifiers: ["public.utf8-plain-text"]
            )
        )

        // Password-manager concealed copy is NEVER overwritten even if TransientType + AutoGeneratedType exist.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2308,
                availableTypeIdentifiers: transientTypes.union([OverlayInteractionPolicy.concealedPasteboardTypeID])
            )
        )

        // Unchanged changeCount or multiple subsequent writes (> +2) do NOT re-assert.
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2307,
                availableTypeIdentifiers: transientTypes
            )
        )
        XCTAssertFalse(
            OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                writtenChangeCount: 2307,
                currentChangeCount: 2310,
                availableTypeIdentifiers: transientTypes
            )
        )
    }

    // MARK: - 14. Snipaste-Grade Hover Window Filter, Spatial Index & Smooth Glide Tests

    func testWindowCandidateFilterRejectsGhostAndSystemBackdropsWhileKeepingPopupsAndMenus() {
        let primary = DisplayDescriptor(
            id: 1,
            isPrimary: true,
            appKitFrame: AppKitRect(x: 0, y: 0, width: 1512, height: 982),
            primaryHeight: 982,
            scaleFactor: 2.0
        )
        let displays = [primary]

        // 1. Standard opaque app window -> included
        let safari = RawWindowMetadata(
            windowID: 101,
            ownerPID: 500,
            bundleID: "com.apple.Safari",
            ownerName: "Safari",
            title: "VelaCloud",
            globalRect: DisplayGlobalRect(x: 100, y: 80, width: 1100, height: 760),
            windowLayer: 0,
            alpha: 1.0,
            isOnScreen: true
        )
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(safari, ownPID: 999, excludedWindowIDs: [], displays: displays))

        // 2. Invisible alpha == 0 ghost overlay window (e.g. Electron drag shield) -> rejected!
        let ghostOverlay = RawWindowMetadata(
            windowID: 102,
            ownerPID: 501,
            bundleID: "com.example.ElectronApp",
            ownerName: "ElectronApp",
            title: "",
            globalRect: DisplayGlobalRect(x: 0, y: 0, width: 1512, height: 982),
            windowLayer: 0,
            alpha: 0.0,
            isOnScreen: true
        )
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(ghostOverlay, ownPID: 999, excludedWindowIDs: [], displays: displays))

        // 3. Context / popup menu at layer 101 and Control Center popover at layer 25 -> included!
        let contextMenu = RawWindowMetadata(
            windowID: 103,
            ownerPID: 500,
            bundleID: "com.apple.Safari",
            ownerName: "Safari",
            title: "",
            globalRect: DisplayGlobalRect(x: 420, y: 310, width: 220, height: 280),
            windowLayer: 101,
            alpha: 0.98,
            isOnScreen: true
        )
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(contextMenu, ownPID: 999, excludedWindowIDs: [], displays: displays))

        let controlCenterPopover = RawWindowMetadata(
            windowID: 104,
            ownerPID: 600,
            bundleID: "com.apple.controlcenter",
            ownerName: "Control Center",
            title: "Control Center",
            globalRect: DisplayGlobalRect(x: 1180, y: 34, width: 320, height: 390),
            windowLayer: 25,
            alpha: 1.0,
            isOnScreen: true
        )
        XCTAssertTrue(WindowCandidateFilter.shouldInclude(controlCenterPopover, ownPID: 999, excludedWindowIDs: [], displays: displays))

        // 4. Full-screen untitled Finder desktop backdrop & Control Center shield -> rejected!
        let finderDesktopBackdrop = RawWindowMetadata(
            windowID: 105,
            ownerPID: 300,
            bundleID: "com.apple.finder",
            ownerName: "Finder",
            title: "",
            globalRect: DisplayGlobalRect(x: 0, y: 0, width: 1512, height: 982),
            windowLayer: 0,
            alpha: 1.0,
            isOnScreen: true
        )
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(finderDesktopBackdrop, ownPID: 999, excludedWindowIDs: [], displays: displays))

        // 5. Own process, excluded window IDs, wallpaper (<0), and screen shield (>=1000) -> rejected!
        let ownWindow = RawWindowMetadata(
            windowID: 106, ownerPID: 999, bundleID: "app.velacloud.velashot", ownerName: "VelaShot",
            title: "Settings", globalRect: DisplayGlobalRect(x: 200, y: 200, width: 500, height: 400),
            windowLayer: 0, alpha: 1.0, isOnScreen: true
        )
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(ownWindow, ownPID: 999, excludedWindowIDs: [], displays: displays))
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(safari, ownPID: 999, excludedWindowIDs: [101], displays: displays))

        let screenShield = RawWindowMetadata(
            windowID: 107, ownerPID: 100, bundleID: "com.apple.screensaver", ownerName: "ScreenSaver",
            title: "", globalRect: DisplayGlobalRect(x: 0, y: 0, width: 1512, height: 982),
            windowLayer: 1000, alpha: 1.0, isOnScreen: true
        )
        XCTAssertFalse(WindowCandidateFilter.shouldInclude(screenShield, ownPID: 999, excludedWindowIDs: [], displays: displays))
    }

    func testHoverTargetIndexHierarchyClippingDeduplicationAndTabCycling() {
        let displayBounds = Rect2D(x: 0, y: 0, width: 1440, height: 900)
        let frontWin = HoverWindowEntry(
            windowID: 10,
            ownerPID: 1000,
            ownerName: "Safari",
            localRect: Rect2D(x: 100, y: 60, width: 1000, height: 700),
            windowLayer: 0,
            zOrder: 0,
            isUnclippedInDisplay: true
        )
        let backWin = HoverWindowEntry(
            windowID: 20,
            ownerPID: 2000,
            ownerName: "Notes",
            localRect: Rect2D(x: 50, y: 40, width: 1200, height: 800),
            windowLayer: 0,
            zOrder: 1,
            isUnclippedInDisplay: true
        )

        var index = HoverTargetIndex(displayBounds: displayBounds, windows: [backWin, frontWin])

        // Overlapping point hits frontmost window (zOrder 0)
        let overlapPt = Point2D(x: 200, y: 120)
        XCTAssertEqual(index.topmostWindow(at: overlapPt)?.windowID, 10)

        // Empty desktop falls back cleanly to full display
        let desktopRes = index.resolve(at: Point2D(x: 10, y: 10))
        XCTAssertEqual(desktopRes.activeKind, .fullDisplay)
        XCTAssertEqual(desktopRes.activeRect, displayBounds)
        XCTAssertEqual(desktopRes.visualCornerRadius, 0)

        // Insert nested AX sub-elements including:
        // - a button
        // - a near-duplicate wrapper around the button (within 2pt -> should be deduplicated!)
        // - a toolbar
        // - a scrolled web element protruding past the window right/bottom edges (-> must be clipped!)
        // - a degenerate 4x4 spacer (-> must be ignored!)
        let inserted = index.insertElements([
            Rect2D(x: 150, y: 72, width: 80, height: 32),      // Button
            Rect2D(x: 151, y: 72, width: 79, height: 32),      // Near-duplicate wrapper
            Rect2D(x: 100, y: 60, width: 1000, height: 52),    // Toolbar
            Rect2D(x: 100, y: 112, width: 1400, height: 1200), // Overflowing WebArea -> clips to (100, 112, 1000, 648)
            Rect2D(x: 160, y: 80, width: 4, height: 4)         // Too small -> ignored
        ], forWindowID: 10)
        XCTAssertEqual(inserted, 3)

        // Resolve at button point: stack should cleanly be [Button, Toolbar, Window, FullDisplay]
        let btnPt = Point2D(x: 180, y: 88)
        let r0 = index.resolve(at: btnPt, includeSubElements: true, depthOffset: 0)
        XCTAssertEqual(r0.stack.count, 4)
        XCTAssertEqual(r0.activeKind, .uiElement)
        XCTAssertEqual(r0.activeRect, Rect2D(x: 150, y: 72, width: 80, height: 32))

        // Tab -> Toolbar -> Window (6pt rounded) -> FullDisplay (0pt sharp)
        let r1 = index.resolve(at: btnPt, includeSubElements: true, depthOffset: 1)
        XCTAssertEqual(r1.activeKind, .uiElement)
        XCTAssertEqual(r1.activeRect, Rect2D(x: 100, y: 60, width: 1000, height: 52))

        let r2 = index.resolve(at: btnPt, includeSubElements: true, depthOffset: 2)
        XCTAssertEqual(r2.activeKind, .window)
        XCTAssertEqual(r2.activeRect, frontWin.localRect)
        XCTAssertEqual(r2.visualCornerRadius, 6.0)

        let r3 = index.resolve(at: btnPt, includeSubElements: true, depthOffset: 3)
        XCTAssertEqual(r3.activeKind, .fullDisplay)
        XCTAssertEqual(r3.activeRect, displayBounds)
        XCTAssertEqual(r3.visualCornerRadius, 0.0)

        // Overflowing web element is strictly clipped inside the owning window
        let webRes = index.resolve(at: Point2D(x: 500, y: 400), includeSubElements: true, depthOffset: 0)
        XCTAssertEqual(webRes.activeRect, Rect2D(x: 100, y: 112, width: 1000, height: 648))

        // Probe-cell memoization deduplicates nearby points within the same 8pt cell
        XCTAssertFalse(index.hasProbed(point: btnPt, windowID: 10))
        index.markProbed(point: btnPt, windowID: 10)
        XCTAssertTrue(index.hasProbed(point: Point2D(x: 181, y: 89), windowID: 10))
        XCTAssertFalse(index.hasProbed(point: Point2D(x: 200, y: 89), windowID: 10))
    }

    func testHoverFrameGlideSnapsOnFirstTargetAndConvergesSmoothlyWithoutOvershoot() {
        var glide = HoverFrameGlide(timeConstantSeconds: 0.022, settleEpsilon: 0.35)
        let winA = Rect2D(x: 100, y: 100, width: 400, height: 300)
        let winB = Rect2D(x: 600, y: 200, width: 500, height: 400)

        // First target snaps immediately (never flies in from zero)
        glide.setTarget(winA, cornerRadius: 6.0, immediate: false)
        XCTAssertEqual(glide.currentRect, winA)
        XCTAssertFalse(glide.isAnimating)

        // Transition to winB glides smoothly with >50% progress on first 60Hz frame and zero overshoot
        glide.setTarget(winB, cornerRadius: 3.0, immediate: false)
        XCTAssertTrue(glide.isAnimating)

        let stepped1 = glide.step(deltaSeconds: 1.0 / 60.0)
        XCTAssertTrue(stepped1)
        let mid = try! XCTUnwrap(glide.currentRect)
        XCTAssertGreaterThan(mid.minX, 350.0) // >50% of 100 -> 600 on frame 1!
        XCTAssertLessThan(mid.minX, winB.minX) // Zero overshoot!
        XCTAssertLessThan(glide.currentCornerRadius, 6.0)
        XCTAssertGreaterThan(glide.currentCornerRadius, 3.0)

        // Converges cleanly within ~12 frames at 60Hz (~200ms) and stops animating
        for _ in 0..<20 {
            glide.step(deltaSeconds: 1.0 / 60.0)
        }
        XCTAssertEqual(glide.currentRect, winB)
        XCTAssertEqual(glide.currentCornerRadius, 3.0, accuracy: 1e-6)
        XCTAssertFalse(glide.isAnimating)

        // Immediate snap works instantaneously
        glide.setTarget(winA, cornerRadius: 6.0, immediate: true)
        XCTAssertEqual(glide.currentRect, winA)
        XCTAssertFalse(glide.isAnimating)
    }

    // MARK: - 15. Performance-Hardened Geometry: Direct-Pointer Ruler, Dense Polyline HitTest, Incremental Undo & Spatial-Hash Dedup

    func testPixelRulerDirect4ChannelMatchesReferenceAcrossRGBA_BGRA_GradientsAndEdges() {
        let w = 96
        let h = 64
        var rgbaBytes = [UInt8](repeating: 0, count: w * h * 4)

        // Build a synthetic scene combining solid panels, soft anti-aliased gradients, crisp borders,
        // varying alpha, and deterministic pseudo-random textured regions.
        var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextByte() -> UInt8 {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8((rng >> 56) & 0xFF)
        }

        for y in 0..<h {
            for x in 0..<w {
                let color: RGBA8Color
                if x >= 10 && x < 42 && y >= 8 && y < 30 {
                    // Subtle smooth gradient box (steps of 2 per pixel)
                    let r = UInt8(200 - (x - 10) * 2)
                    let g = UInt8(210 - (y - 8) * 2)
                    color = RGBA8Color(r: r, g: g, b: 220, a: 255)
                } else if x >= 50 && x < 84 && y >= 12 && y < 48 {
                    // Crisp solid block with subtle alpha ramp on right edge
                    let a: UInt8 = (x >= 78) ? UInt8(255 - (x - 77) * 10) : 255
                    color = RGBA8Color(r: 36, g: 140, b: 248, a: a)
                } else if x >= 6 && x < 44 && y >= 38 && y < 58 {
                    // Deterministic textured noise region
                    color = RGBA8Color(
                        r: 100 &+ (nextByte() % 40),
                        g: 100 &+ (nextByte() % 40),
                        b: 100 &+ (nextByte() % 40),
                        a: 255
                    )
                } else {
                    color = RGBA8Color(r: 24, g: 28, b: 36, a: 255)
                }
                setPixel(in: &rgbaBytes, width: w, x: x, y: y, color: color)
            }
        }

        let referenceBuffer = PixelBuffer(width: w, height: h, format: .rgba8, bytes: rgbaBytes)

        // Also build a padded BGRA buffer (`bytesPerRow > w * 4`) to verify permutation-invariance & row stride handling.
        let paddedRowBytes = w * 4 + 24
        var paddedBGRA = [UInt8](repeating: 0xAB, count: h * paddedRowBytes)
        for y in 0..<h {
            for x in 0..<w {
                let src = (y * w + x) * 4
                let dst = y * paddedRowBytes + x * 4
                paddedBGRA[dst] = rgbaBytes[src + 2]     // B
                paddedBGRA[dst + 1] = rgbaBytes[src + 1] // G
                paddedBGRA[dst + 2] = rgbaBytes[src]     // R
                paddedBGRA[dst + 3] = rgbaBytes[src + 3] // A
            }
        }

        let probePoints: [(Int, Int)] = [
            (0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1),
            (10, 8), (24, 18), (41, 29),
            (50, 12), (65, 30), (77, 30), (80, 30),
            (20, 48), (35, 52), (48, 32), (90, 60)
        ]
        let thresholds: [Double] = [0.0, 7.5, 18.0, 18.5, 42.25, 600.0]

        rgbaBytes.withUnsafeBufferPointer { rgbaBuf in
            paddedBGRA.withUnsafeBufferPointer { bgraBuf in
                guard let rgbaPtr = rgbaBuf.baseAddress, let bgraPtr = bgraBuf.baseAddress else {
                    XCTFail("Missing buffer base address")
                    return
                }
                for threshold in thresholds {
                    for (px, py) in probePoints {
                        let expected = PixelRulerEngine.measure(
                            in: referenceBuffer,
                            atX: px,
                            y: py,
                            scaleFactor: 2.0,
                            colorThreshold: threshold
                        )
                        let gotRGBA = PixelRulerEngine.measureDirect4Channel(
                            baseAddress: rgbaPtr,
                            width: w,
                            height: h,
                            bytesPerRow: w * 4,
                            atX: px,
                            y: py,
                            scaleFactor: 2.0,
                            colorThreshold: threshold
                        )
                        let gotBGRA = PixelRulerEngine.measureDirect4Channel(
                            baseAddress: bgraPtr,
                            width: w,
                            height: h,
                            bytesPerRow: paddedRowBytes,
                            atX: px,
                            y: py,
                            scaleFactor: 2.0,
                            colorThreshold: threshold
                        )
                        XCTAssertEqual(gotRGBA, expected, "RGBA mismatch at (\(px),\(py)) threshold=\(threshold)")
                        XCTAssertEqual(gotBGRA, expected, "BGRA mismatch at (\(px),\(py)) threshold=\(threshold)")
                    }
                }

                // Invalid dimensions, stride, and out-of-bounds probes must cleanly return nil.
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: 0, height: h, bytesPerRow: 0, atX: 0, y: 0))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: 0, bytesPerRow: w * 4, atX: 0, y: 0))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: h, bytesPerRow: w * 4 - 1, atX: 0, y: 0))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: h, bytesPerRow: w * 4, atX: -1, y: 0))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: h, bytesPerRow: w * 4, atX: w, y: 0))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: h, bytesPerRow: w * 4, atX: 0, y: -1))
                XCTAssertNil(PixelRulerEngine.measureDirect4Channel(baseAddress: rgbaPtr, width: w, height: h, bytesPerRow: w * 4, atX: 0, y: h))
            }
        }
    }

    func testAnnotationDocumentDense500PointPolylineHitTestAABBAndTransforms() {
        let doc = AnnotationDocument()

        // Dense 500-point freehand sine wave spanning x=[100..600], y=[150..250]
        var freehandPts: [Point2D] = []
        freehandPts.reserveCapacity(500)
        for i in 0..<500 {
            let t = Double(i) / 499.0
            let x = 100.0 + t * 500.0
            let y = 200.0 + sin(t * Double.pi * 6.0) * 50.0
            freehandPts.append(Point2D(x: x, y: y))
        }
        let freehand = AnnotationElement(kind: .freehand, points: freehandPts, strokeWidth: 4.0)

        // Dense 500-point highlighter diagonal spanning x=[700..1100], y=[400..600]
        var highlighterPts: [Point2D] = []
        highlighterPts.reserveCapacity(500)
        for i in 0..<500 {
            let t = Double(i) / 499.0
            highlighterPts.append(Point2D(x: 700.0 + t * 400.0, y: 400.0 + t * 200.0))
        }
        let highlighter = AnnotationElement(kind: .highlighter, points: highlighterPts, strokeWidth: 12.0)

        doc.add(freehand)
        doc.add(highlighter)

        // Outside AABB fast reject
        XCTAssertNil(doc.hitTest(point: Point2D(x: 10, y: 10), tolerance: 8.0))
        XCTAssertNil(doc.hitTest(point: Point2D(x: 650, y: 200), tolerance: 8.0))
        XCTAssertNil(doc.hitTest(point: Point2D(x: 900, y: 200), tolerance: 8.0))

        // Inside AABB of highlighter, far from the diagonal segment -> must miss
        XCTAssertNil(doc.hitTest(point: Point2D(x: 720, y: 580), tolerance: 8.0))
        XCTAssertNil(doc.hitTest(point: Point2D(x: 1080, y: 420), tolerance: 8.0))

        // Hits on start, middle, and end segments of both dense polylines
        XCTAssertEqual(doc.hitTest(point: freehandPts[0].offset(dx: 0, dy: 5), tolerance: 8.0), freehand.id)
        XCTAssertEqual(doc.hitTest(point: freehandPts[250].offset(dx: 0, dy: -6), tolerance: 8.0), freehand.id)
        XCTAssertEqual(doc.hitTest(point: freehandPts[499].offset(dx: 4, dy: 0), tolerance: 8.0), freehand.id)

        XCTAssertEqual(doc.hitTest(point: highlighterPts[250].offset(dx: 0, dy: 10), tolerance: 8.0), highlighter.id)

        // Move updates cached AABB so old location misses and new location hits
        XCTAssertTrue(doc.move(id: freehand.id, dx: 0, dy: 300))
        XCTAssertNil(doc.hitTest(point: freehandPts[250], tolerance: 8.0))
        XCTAssertEqual(doc.hitTest(point: freehandPts[250].offset(dx: 0, dy: 300), tolerance: 8.0), freehand.id)

        // Undo restores cached AABB to original position
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.hitTest(point: freehandPts[250], tolerance: 8.0), freehand.id)
        XCTAssertNil(doc.hitTest(point: freehandPts[250].offset(dx: 0, dy: 300), tolerance: 8.0))

        // Resize updates cached AABB and still hits scaled endpoint
        XCTAssertTrue(doc.resize(id: highlighter.id, handle: .bottomRight, to: Point2D(x: 1300, y: 700)))
        XCTAssertEqual(doc.hitTest(point: Point2D(x: 1295, y: 698), tolerance: 8.0), highlighter.id)
        XCTAssertTrue(doc.undo())
        XCTAssertNil(doc.hitTest(point: Point2D(x: 1295, y: 698), tolerance: 8.0))
    }

    func testAnnotationDocumentIncrementalDeltaUndoRedoExhaustiveMutations() {
        struct CapturedState: Equatable {
            let elements: [AnnotationElement]
            let selectedID: UUID?
            let nextStepNumber: Int
        }

        let doc = AnnotationDocument(maxUndoDepth: 20)
        var history: [CapturedState] = [
            CapturedState(elements: doc.elements, selectedID: doc.selectedID, nextStepNumber: doc.nextStepNumber)
        ]
        func record() {
            history.append(
                CapturedState(elements: doc.elements, selectedID: doc.selectedID, nextStepNumber: doc.nextStepNumber)
            )
        }

        let rectEl = AnnotationElement(kind: .rectangle, rect: Rect2D(x: 10, y: 20, width: 100, height: 60), text: "A")
        let lineEl = AnnotationElement(kind: .arrow, startPoint: Point2D(x: 5, y: 5), endPoint: Point2D(x: 80, y: 40))
        let textEl = AnnotationElement(kind: .text, rect: Rect2D(x: 30, y: 40, width: 90, height: 24), text: "Hello")
        let mosaicEl = AnnotationElement(kind: .mosaic, rect: Rect2D(x: 200, y: 100, width: 50, height: 50), intensity: 0.5)

        // 1. Add 4 elements + stepCounter
        doc.add(rectEl); record()
        doc.add(lineEl); record()
        doc.add(textEl); record()
        doc.add(mosaicEl); record()
        let step1 = doc.nextStepCounterElement(at: Point2D(x: 50, y: 50), color: .crimson, fontSize: 16)
        doc.add(step1); record()
        XCTAssertEqual(doc.nextStepNumber, 2)

        // 2. Move, resize, and update
        XCTAssertTrue(doc.move(id: rectEl.id, dx: 15, dy: -5)); record()
        XCTAssertTrue(doc.resize(id: lineEl.id, handle: .end, to: Point2D(x: 140, y: 90))); record()
        var toggledRect = doc.element(id: rectEl.id)!
        toggledRect.filled = true
        XCTAssertTrue(doc.update(toggledRect)); record()

        // 3. Property setters
        XCTAssertTrue(doc.setColor(id: rectEl.id, color: .velaTeal)); record()
        XCTAssertTrue(doc.setStrokeWidth(id: lineEl.id, width: 7.5)); record()
        XCTAssertTrue(doc.setFontSize(id: textEl.id, size: 22.0)); record()
        XCTAssertTrue(doc.setText(id: textEl.id, text: "VelaShot")); record()
        XCTAssertTrue(doc.setIntensity(id: mosaicEl.id, intensity: 0.85)); record()

        // 4. Reorder (bringToFront)
        XCTAssertTrue(doc.bringToFront(id: rectEl.id)); record()
        XCTAssertEqual(doc.elements.last?.id, rectEl.id)

        // 5. Remove middle element
        doc.selectedID = textEl.id
        XCTAssertTrue(doc.remove(id: textEl.id)); record()
        XCTAssertNil(doc.selectedID)

        // 6. Clear all
        doc.clear(); record()
        XCTAssertTrue(doc.elements.isEmpty)
        XCTAssertEqual(doc.nextStepNumber, 1)

        // Verify undo step-by-step back to initial empty state
        let totalSteps = history.count - 1
        XCTAssertEqual(doc.undoCount, totalSteps)
        for stepIndex in stride(from: totalSteps - 1, through: 0, by: -1) {
            XCTAssertTrue(doc.undo(), "Undo failed at step \(stepIndex)")
            let expected = history[stepIndex]
            XCTAssertEqual(doc.elements, expected.elements, "Elements mismatch after undo to step \(stepIndex)")
            XCTAssertEqual(doc.nextStepNumber, expected.nextStepNumber, "Step number mismatch after undo to step \(stepIndex)")
            // Before remove(textEl.id), we manually changed selectedID externally to textEl.id
            if stepIndex == totalSteps - 2 {
                XCTAssertEqual(doc.selectedID, textEl.id)
            } else {
                XCTAssertEqual(doc.selectedID, expected.selectedID, "selectedID mismatch after undo to step \(stepIndex)")
            }
        }
        XCTAssertFalse(doc.undo())
        XCTAssertEqual(doc.redoCount, totalSteps)

        // Verify redo step-by-step all the way back to final cleared state
        for stepIndex in 1...totalSteps {
            XCTAssertTrue(doc.redo(), "Redo failed at step \(stepIndex)")
            let expected = history[stepIndex]
            XCTAssertEqual(doc.elements, expected.elements, "Elements mismatch after redo to step \(stepIndex)")
            XCTAssertEqual(doc.nextStepNumber, expected.nextStepNumber, "Step number mismatch after redo to step \(stepIndex)")
            if stepIndex == totalSteps - 2 {
                XCTAssertEqual(doc.selectedID, textEl.id)
            } else {
                XCTAssertEqual(doc.selectedID, expected.selectedID, "selectedID mismatch after redo to step \(stepIndex)")
            }
        }
        XCTAssertFalse(doc.redo())

        // Verify maxUndoDepth capping + branch reset with delta eviction
        let capped = AnnotationDocument(maxUndoDepth: 5)
        for i in 0..<12 {
            let el = AnnotationElement(kind: .rectangle, rect: Rect2D(x: Double(i * 10), y: 0, width: 10, height: 10))
            capped.add(el)
        }
        XCTAssertEqual(capped.undoCount, 5)
        XCTAssertTrue(capped.undo())
        XCTAssertTrue(capped.undo())
        XCTAssertEqual(capped.elements.count, 10)
        XCTAssertEqual(capped.redoCount, 2)
        // New edit resets redo branch
        XCTAssertTrue(capped.setColor(id: capped.elements[0].id, color: .amber))
        XCTAssertEqual(capped.redoCount, 0)
        XCTAssertEqual(capped.undoCount, 4)
    }

    func testHoverTargetIndexSpatialHashDeduplicationAt512CapAndBucketBoundaries() {
        let displayBounds = Rect2D(x: 0, y: 0, width: 2560, height: 1440)
        let win = HoverWindowEntry(
            windowID: 42,
            ownerPID: 1234,
            ownerName: "Xcode",
            localRect: Rect2D(x: 0, y: 0, width: 2400, height: 1300),
            windowLayer: 0,
            zOrder: 0,
            isUnclippedInDisplay: true
        )
        var index = HoverTargetIndex(displayBounds: displayBounds, windows: [win])

        // 1. Cross-bucket boundary near-duplicates (bucket boundary is at multiples of 8.0pt!):
        //    Rect A starts at x=7.2 (bucket 0), Rect B starts at x=8.8 (bucket 1) -> delta 1.6 <= 2.0 -> MUST deduplicate!
        //    Rect C starts at x=9.5 (bucket 1) -> delta 2.3 > 2.0 from A -> MUST be kept!
        let rectA = Rect2D(x: 7.2, y: 15.2, width: 100.0, height: 40.0)
        let rectB = Rect2D(x: 8.8, y: 16.8, width: 99.0, height: 39.0)  // maxX: 107.8 vs 107.2 (0.6), maxY: 55.8 vs 55.2 (0.6) -> near-dup!
        let rectC = Rect2D(x: 9.5, y: 15.2, width: 100.0, height: 40.0) // minX delta 2.3 > 2.0 -> distinct!
        let boundaryInserted = index.insertElements([rectA, rectB, rectC], forWindowID: 42)
        XCTAssertEqual(boundaryInserted, 2)
        XCTAssertEqual(index.cachedElementCount(forWindowID: 42), 2)

        // 2. Insert 600 distinct rects across a grid + concentric rects sharing (0, 0) + exact near-duplicates.
        var batch: [Rect2D] = []
        batch.reserveCapacity(900)
        for row in 0..<24 {
            for col in 0..<25 {
                let r = Rect2D(
                    x: 20.0 + Double(col * 80),
                    y: 40.0 + Double(row * 50),
                    width: 60.0 + Double((row + col) % 10),
                    height: 36.0 + Double(row % 7)
                )
                batch.append(r)
                // Append a near-duplicate within 2.0pt on every third element
                if (row * 25 + col) % 3 == 0 {
                    batch.append(Rect2D(x: r.x + 1.5, y: r.y - 1.5, width: r.width - 1.0, height: r.height + 1.0))
                }
            }
        }
        // Add concentric rects all anchored at (0, 0) with growing sizes
        for k in 1...40 {
            batch.append(Rect2D(x: 0, y: 0, width: Double(k * 20), height: Double(k * 12)))
        }

        _ = index.insertElements(batch, forWindowID: 42)
        XCTAssertEqual(index.cachedElementCount(forWindowID: 42), HoverTargetIndex.maxElementsPerWindow)

        // 3. Inserting a brand-new tiny element (12x12 = 144 area) at the 512 cap evicts a larger element and succeeds!
        let tinyButton = Rect2D(x: 2200, y: 1200, width: 12, height: 12)
        let tinyInserted = index.insertElements([tinyButton], forWindowID: 42)
        XCTAssertEqual(tinyInserted, 1)
        XCTAssertEqual(index.cachedElementCount(forWindowID: 42), HoverTargetIndex.maxElementsPerWindow)

        // Near-duplicate of tinyButton MUST now be rejected by the spatial hash even after cap replacement!
        let tinyDup = Rect2D(x: 2201.5, y: 1201.5, width: 11.0, height: 11.0)
        XCTAssertEqual(index.insertElements([tinyDup], forWindowID: 42), 0)

        // Resolve at tinyButton center hits tinyButton first (verifying ascending area sort order)
        let resolved = index.resolve(at: Point2D(x: 2206, y: 1206), includeSubElements: true, depthOffset: 0)
        XCTAssertEqual(resolved.activeKind, .uiElement)
        XCTAssertEqual(resolved.activeRect, tinyButton)
    }
}
