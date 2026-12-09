import Foundation
import XCTest
import VelaShotCore

final class OCRTilePlannerTests: XCTestCase {

    // MARK: - 1. Band Planning

    func testNormalScreenshotProducesSingleBand() {
        let bands = OCRTilePlanner.planBands(imageWidth: 1600, imageHeight: 1000)
        XCTAssertEqual(bands.count, 1)
        XCTAssertEqual(
            bands[0],
            OCRTileBand(index: 0, yStart: 0, height: 1000, overlapTop: 0, overlapBottom: 0)
        )

        // 4K desktop screenshot also stays single-pass.
        let uhdBands = OCRTilePlanner.planBands(imageWidth: 3840, imageHeight: 2160)
        XCTAssertEqual(uhdBands.count, 1)
        XCTAssertEqual(uhdBands[0].yStart, 0)
        XCTAssertEqual(uhdBands[0].height, 2160)

        // Exact boundary (height == 4000, aspect ratio == 4.0) stays single-pass.
        let boundaryBands = OCRTilePlanner.planBands(imageWidth: 1000, imageHeight: 4000)
        XCTAssertEqual(boundaryBands.count, 1)
        XCTAssertEqual(boundaryBands[0].height, 4000)

        // Unknown width (<= 0) with normal height also returns single band.
        let unknownWidthBands = OCRTilePlanner.planBands(imageWidth: 0, imageHeight: 1200)
        XCTAssertEqual(unknownWidthBands.count, 1)
        XCTAssertEqual(unknownWidthBands[0].height, 1200)

        // Empty / invalid height returns no bands.
        XCTAssertTrue(OCRTilePlanner.planBands(imageWidth: 1600, imageHeight: 0).isEmpty)
        XCTAssertTrue(OCRTilePlanner.planBands(imageWidth: 1600, imageHeight: -50).isEmpty)
    }

    func testTallScrollingScreenshotsCoverFullHeightWithExactOverlap() {
        let cases: [(width: Int, height: Int)] = [
            (1400, 24_000),
            (1200, 60_000),
            (1600, 4_050),
            (1600, 16_385)
        ]

        for testCase in cases {
            let bands = OCRTilePlanner.planBands(
                imageWidth: testCase.width,
                imageHeight: testCase.height,
                maxBandHeight: 4000,
                overlapPixels: 120
            )

            XCTAssertGreaterThan(bands.count, 1, "Expected multiple bands for \(testCase.width)x\(testCase.height)")
            XCTAssertEqual(bands.first?.yStart, 0)
            XCTAssertEqual(bands.first?.overlapTop, 0)
            XCTAssertEqual(bands.last?.yEnd, testCase.height)
            XCTAssertEqual(bands.last?.overlapBottom, 0)

            for (idx, band) in bands.enumerated() {
                XCTAssertEqual(band.index, idx)
                XCTAssertGreaterThan(band.height, 0)
                XCTAssertLessThanOrEqual(band.height, 4000)
                XCTAssertGreaterThanOrEqual(band.yStart, 0)
                XCTAssertLessThanOrEqual(band.yEnd, testCase.height)

                if idx > 0 {
                    let prev = bands[idx - 1]
                    let actualOverlap = prev.yEnd - band.yStart
                    XCTAssertEqual(actualOverlap, 120, "Consecutive bands must overlap by exact 120 px")
                    XCTAssertEqual(prev.overlapBottom, 120)
                    XCTAssertEqual(band.overlapTop, 120)
                    XCTAssertGreaterThan(band.yEnd, prev.yEnd, "Each band must advance downward")
                }
            }
        }
    }

    func testNarrowExtremeAspectRatioSplitsForRecall() {
        // Height (3200) <= 4000, but 3200 / 400 = 8.0 > 4.0 triggers tiling.
        let bands = OCRTilePlanner.planBands(
            imageWidth: 400,
            imageHeight: 3200,
            maxBandHeight: 4000,
            overlapPixels: 120
        )

        XCTAssertGreaterThan(bands.count, 1)
        XCTAssertEqual(bands.first?.yStart, 0)
        XCTAssertEqual(bands.last?.yEnd, 3200)
        for (idx, band) in bands.enumerated() {
            XCTAssertLessThanOrEqual(band.height, 1600)
            if idx > 0 {
                XCTAssertEqual(bands[idx - 1].yEnd - band.yStart, 120)
            }
        }
    }

    func testDegenerateOverlapParametersStillTerminateSafely() {
        let bands = OCRTilePlanner.planBands(
            imageWidth: 1000,
            imageHeight: 2000,
            maxBandHeight: 400,
            overlapPixels: 5000
        )

        XCTAssertGreaterThan(bands.count, 1)
        XCTAssertEqual(bands.first?.yStart, 0)
        XCTAssertEqual(bands.last?.yEnd, 2000)
        for band in bands {
            XCTAssertLessThanOrEqual(band.height, 400)
            XCTAssertLessThanOrEqual(band.overlapTop, 200)
            XCTAssertLessThanOrEqual(band.overlapBottom, 200)
        }
    }

    // MARK: - 2. Seam Overlap Deduplication

    func testSeamDeduplicationRemovesExactAndWhitespaceEquivalentDuplicates() {
        let fragments: [OCRLineFragment] = [
            OCRLineFragment(
                text: "Header Line",
                tileIndex: 0,
                globalMinY: 120,
                globalMaxY: 146,
                globalMinX: 40,
                globalMaxX: 300
            ),
            // Exact seam duplicate detected in both Tile 0 and Tile 1.
            OCRLineFragment(
                text: "Section 3: Architecture",
                tileIndex: 0,
                globalMinY: 3920,
                globalMaxY: 3946,
                globalMinX: 40,
                globalMaxX: 420
            ),
            OCRLineFragment(
                text: "Section  3:  Architecture",
                tileIndex: 1,
                globalMinY: 3923,
                globalMaxY: 3949,
                globalMinX: 41,
                globalMaxX: 418
            ),
            OCRLineFragment(
                text: "Body Below Seam",
                tileIndex: 1,
                globalMinY: 4120,
                globalMaxY: 4146,
                globalMinX: 40,
                globalMaxX: 360
            )
        ]

        let merged = OCRTilePlanner.mergeAndDeduplicate(fragments, yOverlapTolerancePx: 18.0)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged[0], "Header Line")
        XCTAssertEqual(merged[2], "Body Below Seam")
        XCTAssertTrue(merged[1].contains("Architecture"))
    }

    func testSeamDeduplicationReplacesClippedPartialLineWithCompleteLine() {
        // Case A: Tile 0 has clipped line, Tile 1 has full line.
        let caseA: [OCRLineFragment] = [
            OCRLineFragment(
                text: "VelaShot OCR",
                tileIndex: 0,
                globalMinY: 3940,
                globalMaxY: 3964,
                globalMinX: 40,
                globalMaxX: 220
            ),
            OCRLineFragment(
                text: "VelaShot OCR Pipeline",
                tileIndex: 1,
                globalMinY: 3942,
                globalMaxY: 3966,
                globalMinX: 40,
                globalMaxX: 380
            )
        ]
        XCTAssertEqual(
            OCRTilePlanner.mergeAndDeduplicate(caseA, yOverlapTolerancePx: 18.0),
            ["VelaShot OCR Pipeline"]
        )

        // Case B: Tile 0 has full line, Tile 1 has clipped suffix.
        let caseB: [OCRLineFragment] = [
            OCRLineFragment(
                text: "VelaShot OCR Pipeline",
                tileIndex: 0,
                globalMinY: 3940,
                globalMaxY: 3964,
                globalMinX: 40,
                globalMaxX: 380
            ),
            OCRLineFragment(
                text: "OCR Pipeline",
                tileIndex: 1,
                globalMinY: 3944,
                globalMaxY: 3968,
                globalMinX: 160,
                globalMaxX: 380
            )
        ]
        XCTAssertEqual(
            OCRTilePlanner.mergeAndDeduplicate(caseB, yOverlapTolerancePx: 18.0),
            ["VelaShot OCR Pipeline"]
        )

        // Case C: Split-line seam fragments on Tile 0 superseded by unified line on Tile 1.
        let caseC: [OCRLineFragment] = [
            OCRLineFragment(
                text: "Hello",
                tileIndex: 0,
                globalMinY: 3940,
                globalMaxY: 3964,
                globalMinX: 40,
                globalMaxX: 120
            ),
            OCRLineFragment(
                text: "World",
                tileIndex: 0,
                globalMinY: 3940,
                globalMaxY: 3964,
                globalMinX: 130,
                globalMaxX: 220
            ),
            OCRLineFragment(
                text: "Hello World",
                tileIndex: 1,
                globalMinY: 3941,
                globalMaxY: 3965,
                globalMinX: 40,
                globalMaxX: 220
            )
        ]
        XCTAssertEqual(
            OCRTilePlanner.mergeAndDeduplicate(caseC, yOverlapTolerancePx: 18.0),
            ["Hello World"]
        )
    }

    func testLegitimateRepeatedLinesAndDistinctColumnsArePreserved() {
        let fragments: [OCRLineFragment] = [
            // Same text repeated 500 px apart within the document must be preserved.
            OCRLineFragment(
                text: "Subtotal: $42.00",
                tileIndex: 0,
                globalMinY: 500,
                globalMaxY: 524,
                globalMinX: 40,
                globalMaxX: 260
            ),
            OCRLineFragment(
                text: "Subtotal: $42.00",
                tileIndex: 0,
                globalMinY: 1000,
                globalMaxY: 1024,
                globalMinX: 40,
                globalMaxX: 260
            ),
            OCRLineFragment(
                text: "Subtotal: $42.00",
                tileIndex: 1,
                globalMinY: 4500,
                globalMaxY: 4524,
                globalMinX: 40,
                globalMaxX: 260
            ),
            // Two separate columns at the same seam Y whose short text is a substring of the right column.
            OCRLineFragment(
                text: "1",
                tileIndex: 0,
                globalMinY: 3930,
                globalMaxY: 3952,
                globalMinX: 20,
                globalMaxX: 45
            ),
            OCRLineFragment(
                text: "Page 1 of 10",
                tileIndex: 1,
                globalMinY: 3931,
                globalMaxY: 3953,
                globalMinX: 500,
                globalMaxX: 680
            )
        ]

        let merged = OCRTilePlanner.mergeAndDeduplicate(fragments, yOverlapTolerancePx: 18.0)
        XCTAssertEqual(
            merged,
            [
                "Subtotal: $42.00",
                "Subtotal: $42.00",
                "1",
                "Page 1 of 10",
                "Subtotal: $42.00"
            ]
        )
    }

    func testNonAdjacentTilesAreNotDeduplicated() {
        let fragments: [OCRLineFragment] = [
            OCRLineFragment(
                text: "Repeated Banner",
                tileIndex: 0,
                globalMinY: 100,
                globalMaxY: 124,
                globalMinX: 40,
                globalMaxX: 240
            ),
            OCRLineFragment(
                text: "Repeated Banner",
                tileIndex: 2,
                globalMinY: 102,
                globalMaxY: 126,
                globalMinX: 40,
                globalMaxX: 240
            )
        ]

        let merged = OCRTilePlanner.mergeAndDeduplicate(fragments, yOverlapTolerancePx: 18.0)
        XCTAssertEqual(merged, ["Repeated Banner", "Repeated Banner"])
    }

    // MARK: - 3. Multi-Column Reading Order & Edge Cases

    func testMultiColumnSameLineReadingOrderWithinTolerance() {
        let fragments: [OCRLineFragment] = [
            // Row 1: Right column has slightly smaller globalMinY than Left column (6 px jitter <= 18 px).
            OCRLineFragment(
                text: "Row1-ColB",
                tileIndex: 0,
                globalMinY: 100,
                globalMaxY: 124,
                globalMinX: 420,
                globalMaxX: 600
            ),
            OCRLineFragment(
                text: "Row1-ColA",
                tileIndex: 0,
                globalMinY: 106,
                globalMaxY: 130,
                globalMinX: 30,
                globalMaxX: 210
            ),
            // Row 2: Right column again appears earlier in Y by 4 px.
            OCRLineFragment(
                text: "Row2-ColB",
                tileIndex: 0,
                globalMinY: 150,
                globalMaxY: 174,
                globalMinX: 420,
                globalMaxX: 600
            ),
            OCRLineFragment(
                text: "Row2-ColA",
                tileIndex: 0,
                globalMinY: 154,
                globalMaxY: 178,
                globalMinX: 30,
                globalMaxX: 210
            ),
            // Blank / whitespace fragments must be ignored.
            OCRLineFragment(
                text: "   \n\t ",
                tileIndex: 0,
                globalMinY: 110,
                globalMaxY: 130,
                globalMinX: 250,
                globalMaxX: 300
            )
        ]

        let merged = OCRTilePlanner.mergeAndDeduplicate(fragments, yOverlapTolerancePx: 18.0)
        XCTAssertEqual(merged, ["Row1-ColA", "Row1-ColB", "Row2-ColA", "Row2-ColB"])
    }

    func testTransitivitySafeOrderingAcrossSteppedYOffsets() {
        // Three items spaced 15 px apart with decreasing X (would form a cycle under a naive comparator).
        let fragments: [OCRLineFragment] = [
            OCRLineFragment(text: "A", tileIndex: 0, globalMinY: 0, globalMaxY: 20, globalMinX: 300, globalMaxX: 360),
            OCRLineFragment(text: "B", tileIndex: 0, globalMinY: 15, globalMaxY: 35, globalMinX: 150, globalMaxX: 210),
            OCRLineFragment(text: "C", tileIndex: 0, globalMinY: 30, globalMaxY: 50, globalMinX: 20, globalMaxX: 80)
        ]

        let merged = OCRTilePlanner.mergeAndDeduplicate(fragments, yOverlapTolerancePx: 18.0)
        // Row 1 anchored at minY = 0 includes A (0) and B (15 <= 18) -> sorted by X: B then A; Row 2 has C (30).
        XCTAssertEqual(merged, ["B", "A", "C"])
    }
}
