import Cocoa
import XCTest

final class HistoryPanelLayoutTests: XCTestCase {

    private func makeEntry(id: String, ext: String = "png") -> HistoryEntry {
        HistoryEntry(
            id: id,
            fileExtension: ext,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            pixelWidth: 1920,
            pixelHeight: 1080
        )
    }

    func testPanelRectCompactHeightWidthCapAndMenuBarGap() {
        let screen = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = NSRect(x: 0, y: 0, width: 1728, height: 1079) // 38pt menu bar

        let rect = HistoryPanelLayout.panelRect(in: screen, visibleFrame: visible)

        XCTAssertEqual(rect.height, 172)
        XCTAssertEqual(rect.width, 1080)
        XCTAssertEqual(rect.midX, screen.midX, accuracy: 1)
        // Top of panel sits 6pt below the 38pt menu bar.
        XCTAssertEqual(rect.maxY, screen.maxY - 38 - HistoryPanelLayout.menuBarGap)
    }

    func testPanelRectNarrowScreenRespectsMargins() {
        let screen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let visible = NSRect(x: 0, y: 0, width: 800, height: 576) // 24pt menu bar

        let rect = HistoryPanelLayout.panelRect(in: screen, visibleFrame: visible)

        XCTAssertEqual(rect.height, HistoryPanelLayout.panelHeight)
        XCTAssertEqual(rect.width, 800 - HistoryPanelLayout.screenMarginX * 2)
        XCTAssertEqual(rect.minX, HistoryPanelLayout.screenMarginX)
    }

    func testRailAndStripViewportPartitionPanelWithoutOverlap() {
        let size = NSSize(width: 1080, height: HistoryPanelLayout.panelHeight)
        let rail = HistoryPanelLayout.railRect(panelSize: size)
        let strip = HistoryPanelLayout.stripViewportRect(panelSize: size)

        XCTAssertEqual(rail.origin, .zero)
        XCTAssertEqual(rail.width, HistoryPanelLayout.railWidth)
        XCTAssertEqual(rail.height, size.height)

        XCTAssertEqual(strip.minX, HistoryPanelLayout.railWidth + HistoryPanelLayout.dividerWidth)
        XCTAssertEqual(strip.maxX, size.width)
        XCTAssertEqual(strip.height, size.height)
        XCTAssertFalse(rail.intersects(strip))
    }

    func testFilterRowsAndClearButtonFitInsideRailWithoutOverlap() {
        let rail = HistoryPanelLayout.railRect(panelSize: NSSize(width: 1080, height: HistoryPanelLayout.panelHeight))
        let rows = HistoryPanelLayout.filterRowRects()
        let clear = HistoryPanelLayout.clearButtonRect()

        XCTAssertEqual(rows.count, HistoryFilter.allCases.count)
        for row in rows {
            XCTAssertTrue(rail.contains(row), "Filter row \(row) should fit inside rail \(rail)")
            XCTAssertFalse(row.intersects(clear), "Filter row \(row) must not overlap Clear button \(clear)")
        }
        for i in 0..<(rows.count - 1) {
            XCTAssertFalse(rows[i].intersects(rows[i + 1]))
            XCTAssertLessThan(rows[i].maxY, rows[i + 1].minY)
        }
        XCTAssertTrue(rail.contains(clear))
        XCTAssertGreaterThan(clear.minY, rows.last!.maxY)
        XCTAssertEqual(clear.maxY, rail.height - HistoryPanelLayout.railPadding)
    }

    func testCardGeometryHasSymmetricVerticalPaddingAndValidQuickActions() {
        let card0 = HistoryPanelLayout.cardFrame(at: 0)
        let card1 = HistoryPanelLayout.cardFrame(at: 1)

        // Symmetric 12pt top and bottom padding: 12 + 148 + 12 = 172.
        XCTAssertEqual(card0.minY, HistoryPanelLayout.stripPaddingY)
        XCTAssertEqual(
            HistoryPanelLayout.panelHeight - card0.maxY,
            HistoryPanelLayout.stripPaddingY
        )
        XCTAssertEqual(card1.minX - card0.maxX, HistoryPanelLayout.cardGap)

        let imageRect = HistoryPanelLayout.cardImageRect(for: card0)
        XCTAssertTrue(card0.contains(imageRect))
        XCTAssertEqual(card0.maxY - imageRect.maxY, HistoryPanelLayout.cardFooterHeight)

        let actions = HistoryPanelLayout.quickActionRects(for: card0)
        let actionRects = [actions.edit, actions.pin, actions.delete]
        for rect in actionRects {
            XCTAssertTrue(imageRect.contains(rect), "Quick action \(rect) should sit inside image rect \(imageRect)")
            XCTAssertEqual(rect.width, HistoryPanelLayout.quickActionSize)
            XCTAssertEqual(rect.height, HistoryPanelLayout.quickActionSize)
        }
        XCTAssertFalse(actions.edit.intersects(actions.pin))
        XCTAssertFalse(actions.pin.intersects(actions.delete))
        XCTAssertLessThan(actions.edit.maxX, actions.pin.minX)
        XCTAssertLessThan(actions.pin.maxX, actions.delete.minX)
    }

    func testDocumentWidthAndVisibleCardRange() {
        let viewportW: CGFloat = 951
        XCTAssertEqual(HistoryPanelLayout.documentWidth(cardCount: 0, viewportWidth: viewportW), viewportW)
        XCTAssertEqual(HistoryPanelLayout.documentWidth(cardCount: 2, viewportWidth: viewportW), viewportW)

        let widthForTen = HistoryPanelLayout.documentWidth(cardCount: 10, viewportWidth: viewportW)
        let expectedTen = 10 * HistoryPanelLayout.cardWidth
            + 9 * HistoryPanelLayout.cardGap
            + HistoryPanelLayout.stripPaddingX * 2
        XCTAssertEqual(widthForTen, expectedTen)
        XCTAssertGreaterThan(widthForTen, viewportW)

        XCTAssertNil(HistoryPanelLayout.visibleCardIndexRange(visibleMinX: 0, visibleMaxX: viewportW, cardCount: 0))
        XCTAssertNil(HistoryPanelLayout.visibleCardIndexRange(visibleMinX: 100, visibleMaxX: 100, cardCount: 5))

        let startRange = HistoryPanelLayout.visibleCardIndexRange(visibleMinX: 0, visibleMaxX: viewportW, cardCount: 10)
        XCTAssertEqual(startRange, 0...4)

        let midRange = HistoryPanelLayout.visibleCardIndexRange(visibleMinX: 500, visibleMaxX: 500 + viewportW, cardCount: 10)
        XCTAssertEqual(midRange, 2...6)

        let endRange = HistoryPanelLayout.visibleCardIndexRange(visibleMinX: 1600, visibleMaxX: 3000, cardCount: 10)
        XCTAssertEqual(endRange, 7...9)
    }

    func testFilterCountsAndMatching() {
        let entries = [
            makeEntry(id: "1", ext: "png"),
            makeEntry(id: "2", ext: "gif"),
            makeEntry(id: "3", ext: "png"),
            makeEntry(id: "4", ext: "png"),
        ]

        let counts = HistoryPanelLayout.filterCounts(for: entries)
        XCTAssertEqual(counts[.all], 4)
        XCTAssertEqual(counts[.screenshots], 3)
        XCTAssertEqual(counts[.gifs], 1)

        XCTAssertTrue(HistoryFilter.all.matches(entries[0]))
        XCTAssertTrue(HistoryFilter.all.matches(entries[1]))
        XCTAssertTrue(HistoryFilter.screenshots.matches(entries[0]))
        XCTAssertFalse(HistoryFilter.screenshots.matches(entries[1]))
        XCTAssertTrue(HistoryFilter.gifs.matches(entries[1]))
        XCTAssertFalse(HistoryFilter.gifs.matches(entries[0]))
    }
}
