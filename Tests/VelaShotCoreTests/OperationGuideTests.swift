import Foundation
import XCTest
import VelaShotCore

final class OperationGuideTests: XCTestCase {

    // MARK: - 1. Step Catalog & Navigation Bounds

    func testStepsHaveUniqueIdentifiersValidPagesAndTargets() {
        let steps = VelaShotOperationGuide.steps
        XCTAssertEqual(steps.count, 9)

        let validPages: Set<String> = [
            "general",
            "hotkeys",
            "scrolling",
            "pin",
            "output",
            "permissions",
            "updates",
            "about"
        ]

        let stepIDs = steps.map(\.id)
        XCTAssertEqual(Set(stepIDs).count, stepIDs.count, "Step IDs must be unique")

        let titleKeys = steps.map(\.titleKey)
        XCTAssertEqual(Set(titleKeys).count, titleKeys.count, "Title localization keys must be unique")

        let bodyKeys = steps.map(\.bodyKey)
        XCTAssertEqual(Set(bodyKeys).count, bodyKeys.count, "Body localization keys must be unique")

        // Every Settings tab should be covered by at least one step.
        let coveredPages = Set(steps.map(\.page))
        XCTAssertEqual(coveredPages, validPages)

        for step in steps {
            XCTAssertTrue(validPages.contains(step.page), "Unexpected page \(step.page) in step \(step.id)")
            XCTAssertFalse(step.icon.isEmpty)
            XCTAssertFalse(step.titleKey.isEmpty)
            XCTAssertFalse(step.bodyKey.isEmpty)
            XCTAssertFalse(step.targets.isEmpty)
            for target in step.targets {
                XCTAssertFalse(target.id.isEmpty)
                XCTAssertGreaterThanOrEqual(target.padding, 0)
                XCTAssertGreaterThan(target.cornerRadius, 0)
            }
            for fallback in step.fallbackTargets {
                XCTAssertFalse(fallback.id.isEmpty)
                XCTAssertGreaterThanOrEqual(fallback.padding, 0)
                XCTAssertGreaterThan(fallback.cornerRadius, 0)
            }
        }

        XCTAssertEqual(VelaShotOperationGuide.stepIndex(forID: "sidebar-nav"), 0)
        XCTAssertEqual(VelaShotOperationGuide.stepIndex(forID: "hotkeys-capture"), 2)
        XCTAssertEqual(VelaShotOperationGuide.stepIndex(forID: "about-shortcuts"), 8)
        XCTAssertNil(VelaShotOperationGuide.stepIndex(forID: "nonexistent-step"))

        XCTAssertEqual(VelaShotOperationGuide.firstStepIndex(forPage: "general"), 0)
        XCTAssertEqual(VelaShotOperationGuide.firstStepIndex(forPage: "permissions"), 6)
        XCTAssertNil(VelaShotOperationGuide.firstStepIndex(forPage: "unknown"))

        // General tab contextual "?" should jump directly to general-preferences (step 1), not sidebar-nav (step 0).
        XCTAssertEqual(VelaShotOperationGuide.preferredStepID(forPage: "general"), "general-preferences")
        XCTAssertEqual(VelaShotOperationGuide.preferredStepID(forPage: "hotkeys"), "hotkeys-capture")
        XCTAssertEqual(VelaShotOperationGuide.preferredStepID(forPage: "about"), "about-shortcuts")
        XCTAssertNil(VelaShotOperationGuide.preferredStepID(forPage: "unknown"))
    }

    func testStepNavigationBounds() {
        let lastIndex = VelaShotOperationGuide.steps.count - 1
        XCTAssertEqual(VelaShotOperationGuide.clampedIndex(-5), 0)
        XCTAssertEqual(VelaShotOperationGuide.clampedIndex(999), lastIndex)
        XCTAssertEqual(VelaShotOperationGuide.clampedIndex(4), 4)
        XCTAssertEqual(VelaShotOperationGuide.clampedIndex(2, in: []), 0)

        XCTAssertNil(VelaShotOperationGuide.previousIndex(from: 0))
        XCTAssertEqual(VelaShotOperationGuide.nextIndex(from: 0), 1)
        XCTAssertEqual(VelaShotOperationGuide.previousIndex(from: lastIndex), lastIndex - 1)
        XCTAssertNil(VelaShotOperationGuide.nextIndex(from: lastIndex))
    }

    // MARK: - 2. Dismissal Persistence

    func testDismissalPersistenceUsesIsolatedUserDefaults() {
        let suiteName = "velashot-guide-tests-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(VelaShotOperationGuide.shouldPresentOnLaunch(defaults: defaults))
        VelaShotOperationGuide.markDismissed(defaults: defaults)
        XCTAssertFalse(VelaShotOperationGuide.shouldPresentOnLaunch(defaults: defaults))

        VelaShotOperationGuide.resetDismissed(defaults: defaults)
        XCTAssertTrue(VelaShotOperationGuide.shouldPresentOnLaunch(defaults: defaults))
    }

    // MARK: - 3. Spotlight Resolution, Fallback & Overlap Deduplication

    func testResolveSpotlightsAppliesPaddingClippingAndFallback() {
        let step = VelaShotOperationGuide.steps[6] // permissions-privacy (recheck + screen_recording, fallback tab.header)
        let canvas = Size2D(width: 820, height: 620)

        let primary = OperationGuideGeometry.resolveSpotlights(
            for: step,
            frames: [
                "permissions.recheck": Rect2D(x: 680, y: 76, width: 112, height: 30),
                "permissions.screen_recording": Rect2D(x: 240, y: 124, width: 552, height: 158),
                "tab.header": Rect2D(x: 240, y: 24, width: 552, height: 34)
            ],
            canvasSize: canvas
        )
        XCTAssertEqual(primary.map(\.id), ["permissions.recheck", "permissions.screen_recording"])
        XCTAssertEqual(primary[0].rect, Rect2D(x: 675, y: 71, width: 122, height: 40))
        XCTAssertEqual(primary[1].rect, Rect2D(x: 236, y: 120, width: 560, height: 166))
        XCTAssertTrue(primary[0].rect.intersection(primary[1].rect).isEmpty)

        // When primary targets are absent, zero-sized, or non-finite, fallback target resolves & clips to edgeMargin.
        let fallback = OperationGuideGeometry.resolveSpotlights(
            for: step,
            frames: [
                "permissions.recheck": Rect2D.zero,
                "permissions.screen_recording": Rect2D(x: .nan, y: 100, width: 300, height: 100),
                "tab.header": Rect2D(x: 240, y: 2, width: 610, height: 34)
            ],
            canvasSize: canvas
        )
        XCTAssertEqual(fallback.map(\.id), ["tab.header"])
        XCTAssertGreaterThanOrEqual(fallback[0].rect.minY, 4)
        XCTAssertLessThanOrEqual(fallback[0].rect.maxX, canvas.width - 4)

        // Tiny / degenerate canvas returns empty safely.
        XCTAssertTrue(
            OperationGuideGeometry.resolveSpotlights(
                for: step,
                frames: ["tab.header": Rect2D(x: 10, y: 10, width: 100, height: 30)],
                canvasSize: Size2D(width: 6, height: 6)
            ).isEmpty
        )
    }

    func testResolveSpotlightsDeduplicatesShallowVerticalHorizontalAndDeepOverlaps() {
        let canvas = Size2D(width: 900, height: 640)
        let multiStep = OperationGuideStep(
            id: "test-multi",
            page: "general",
            icon: "sparkles",
            titleKey: "t",
            bodyKey: "b",
            targets: [
                GuideTargetSpec(id: "a", padding: 6, cornerRadius: 12),
                GuideTargetSpec(id: "b", padding: 6, cornerRadius: 12)
            ]
        )

        // 1. Shallow vertical overlap (6px gap with 6+6=12px combined padding -> 6px vertical overlap)
        let shallowVertical = OperationGuideGeometry.resolveSpotlights(
            for: multiStep,
            frames: [
                "a": Rect2D(x: 240, y: 30, width: 520, height: 42),
                "b": Rect2D(x: 240, y: 78, width: 520, height: 46)
            ],
            canvasSize: canvas
        )
        XCTAssertEqual(shallowVertical.count, 2)
        XCTAssertTrue(shallowVertical[0].rect.intersection(shallowVertical[1].rect).isEmpty)

        // 2. Shallow horizontal overlap (4px gap with 6+6=12px combined padding -> 8px horizontal overlap)
        let shallowHorizontal = OperationGuideGeometry.resolveSpotlights(
            for: multiStep,
            frames: [
                "a": Rect2D(x: 240, y: 100, width: 200, height: 120),
                "b": Rect2D(x: 444, y: 100, width: 200, height: 120)
            ],
            canvasSize: canvas
        )
        XCTAssertEqual(shallowHorizontal.count, 2)
        XCTAssertTrue(shallowHorizontal[0].rect.intersection(shallowHorizontal[1].rect).isEmpty)

        // 3. Deep overlap merges into a single clean union spotlight so even-odd fill never inverts
        let deepOverlap = OperationGuideGeometry.resolveSpotlights(
            for: multiStep,
            frames: [
                "a": Rect2D(x: 240, y: 80, width: 260, height: 90),
                "b": Rect2D(x: 280, y: 105, width: 260, height: 90)
            ],
            canvasSize: canvas
        )
        XCTAssertEqual(deepOverlap.count, 1)
        XCTAssertEqual(deepOverlap[0].rect.minX, 234, accuracy: 0.5)
        XCTAssertEqual(deepOverlap[0].rect.maxX, 546, accuracy: 0.5)
        XCTAssertEqual(deepOverlap[0].rect.minY, 74, accuracy: 0.5)
        XCTAssertEqual(deepOverlap[0].rect.maxY, 201, accuracy: 0.5)
    }

    // MARK: - 4. Coach-Mark Card Layout Solver

    func testSolveCardLayoutPlacesBelowMultiTargetRegionWithTopArrow() {
        let canvas = Size2D(width: 820, height: 620)
        let spotlights = [
            GuideSpotlightRect(id: "permissions.recheck", rect: Rect2D(x: 675, y: 71, width: 122, height: 40), cornerRadius: 15),
            GuideSpotlightRect(id: "permissions.screen_recording", rect: Rect2D(x: 236, y: 120, width: 560, height: 166), cornerRadius: 16)
        ]

        let layout = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            safeInsets: GuideEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18),
            spotlights: spotlights,
            preferredEdge: .bottom,
            preferredAlignment: .trailing,
            cardSize: Size2D(width: 392, height: 246)
        )

        XCTAssertEqual(layout.arrowEdge, .top)
        XCTAssertGreaterThanOrEqual(layout.cardFrame.minY, 120 + 166 + 16 - 0.1)
        XCTAssertEqual(layout.cardFrame.maxX, 797, accuracy: 0.5)
        XCTAssertGreaterThan(layout.arrowOffset, 20)
        XCTAssertLessThan(layout.arrowOffset, layout.cardFrame.width - 20)
        for spot in spotlights {
            XCTAssertTrue(spot.rect.intersection(layout.cardFrame).isEmpty)
        }
    }

    func testSolveCardLayoutHandlesSidebarTrailingAndSeparatedTargets() {
        let canvas = Size2D(width: 820, height: 620)

        // Sidebar navigation places card to the right with a leading beak.
        let sidebar = [
            GuideSpotlightRect(id: "sidebar.nav", rect: Rect2D(x: 10, y: 74, width: 194, height: 304), cornerRadius: 12)
        ]
        let sidebarLayout = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            spotlights: sidebar,
            preferredEdge: .trailing,
            preferredAlignment: .leading,
            cardSize: Size2D(width: 392, height: 244)
        )
        XCTAssertEqual(sidebarLayout.arrowEdge, .leading)
        XCTAssertGreaterThanOrEqual(sidebarLayout.cardFrame.minX, sidebar[0].rect.maxX + 16 - 0.1)
        XCTAssertTrue(sidebar[0].rect.intersection(sidebarLayout.cardFrame).isEmpty)

        // Spatially separated targets (about.hero top-right + sidebar.help top-left) must not collide with card.
        let separated = [
            GuideSpotlightRect(id: "about.hero", rect: Rect2D(x: 236, y: 96, width: 560, height: 204), cornerRadius: 16),
            GuideSpotlightRect(id: "sidebar.help", rect: Rect2D(x: 170, y: 18, width: 34, height: 34), cornerRadius: 12)
        ]
        let separatedLayout = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            spotlights: separated,
            preferredEdge: .bottom,
            preferredAlignment: .trailing,
            cardSize: Size2D(width: 392, height: 246)
        )
        XCTAssertEqual(separatedLayout.arrowEdge, .top)
        for spot in separated {
            XCTAssertTrue(spot.rect.intersection(separatedLayout.cardFrame).isEmpty)
        }
    }

    func testSolveCardLayoutFlipsEdgeWhenConstrainedAndCentersFallback() {
        // Near bottom of window: preferred .bottom flips to .top with a .bottom beak.
        let canvas = Size2D(width: 820, height: 620)
        let bottomTarget = [
            GuideSpotlightRect(id: "bottom", rect: Rect2D(x: 240, y: 430, width: 540, height: 150), cornerRadius: 16)
        ]
        let flippedUp = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            safeInsets: GuideEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18),
            spotlights: bottomTarget,
            preferredEdge: .bottom,
            preferredAlignment: .trailing,
            cardSize: Size2D(width: 392, height: 240)
        )
        XCTAssertEqual(flippedUp.arrowEdge, .bottom)
        XCTAssertLessThanOrEqual(flippedUp.cardFrame.maxY, bottomTarget[0].rect.minY - 16 + 0.1)

        // Near right edge with narrow height: preferred .trailing flips to .leading with a .trailing beak.
        let rightTarget = [
            GuideSpotlightRect(id: "right", rect: Rect2D(x: 610, y: 140, width: 180, height: 300), cornerRadius: 14)
        ]
        let flippedLeft = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            safeInsets: GuideEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18),
            spotlights: rightTarget,
            preferredEdge: .trailing,
            preferredAlignment: .center,
            cardSize: Size2D(width: 360, height: 240)
        )
        XCTAssertEqual(flippedLeft.arrowEdge, .trailing)
        XCTAssertLessThanOrEqual(flippedLeft.cardFrame.maxX, rightTarget[0].rect.minX - 16 + 0.1)

        // Compact window where spotlight fills almost the entire canvas: suppresses beak while staying inside safeRect.
        let compactCanvas = Size2D(width: 440, height: 340)
        let hugeTarget = [
            GuideSpotlightRect(id: "huge", rect: Rect2D(x: 30, y: 30, width: 380, height: 280), cornerRadius: 14)
        ]
        let compactFallback = OperationGuideGeometry.solveCardLayout(
            canvasSize: compactCanvas,
            safeInsets: GuideEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16),
            spotlights: hugeTarget,
            preferredEdge: .bottom,
            preferredAlignment: .center,
            cardSize: Size2D(width: 340, height: 240)
        )
        XCTAssertNil(compactFallback.arrowEdge)
        XCTAssertGreaterThanOrEqual(compactFallback.cardFrame.minX, 16)
        XCTAssertGreaterThanOrEqual(compactFallback.cardFrame.minY, 16)
        XCTAssertLessThanOrEqual(compactFallback.cardFrame.maxX, compactCanvas.width - 16)
        XCTAssertLessThanOrEqual(compactFallback.cardFrame.maxY, compactCanvas.height - 16)

        // Empty spotlights centers the card cleanly with no arrow.
        let centered = OperationGuideGeometry.solveCardLayout(
            canvasSize: canvas,
            spotlights: [],
            preferredEdge: .bottom,
            preferredAlignment: .center,
            cardSize: Size2D(width: 392, height: 240)
        )
        XCTAssertNil(centered.arrowEdge)
        XCTAssertEqual(centered.cardFrame.midX, canvas.width * 0.5, accuracy: 0.5)
        XCTAssertEqual(centered.cardFrame.midY, canvas.height * 0.5, accuracy: 0.5)
    }
}
