import Cocoa
import XCTest

final class HistoryPanelLayoutTests: XCTestCase {

    private func makeEntry(id: String, ext: String = "png", timestamp: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> HistoryEntry {
        HistoryEntry(
            id: id,
            fileExtension: ext,
            timestamp: timestamp,
            pixelWidth: 1920,
            pixelHeight: 1080
        )
    }

    private func makeRecording(id: String, ext: String = "mp4", timestamp: Date) -> RecordingHistoryItem {
        let dir = URL(fileURLWithPath: "/tmp/recordings/\(id)", isDirectory: true)
        return RecordingHistoryItem(
            id: id,
            sessionDirectoryURL: dir,
            mediaURL: dir.appendingPathComponent("Recording.\(ext)"),
            fileExtension: ext,
            timestamp: timestamp
        )
    }

    func testPanelRectCompactHeightWidthCapAndMenuBarGap() {
        let screen = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = NSRect(x: 0, y: 0, width: 1728, height: 1079) // 38pt menu bar

        let rect = HistoryPanelLayout.panelRect(in: screen, visibleFrame: visible)

        XCTAssertEqual(rect.height, 172)
        XCTAssertEqual(rect.width, HistoryPanelLayout.maxPanelWidth)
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
        let size = NSSize(width: HistoryPanelLayout.maxPanelWidth, height: HistoryPanelLayout.panelHeight)
        let rail = HistoryPanelLayout.railRect(panelSize: size)
        let strip = HistoryPanelLayout.stripViewportRect(panelSize: size)

        XCTAssertEqual(rail.origin, .zero)
        XCTAssertEqual(rail.width, HistoryPanelLayout.railWidth)
        XCTAssertGreaterThanOrEqual(rail.width, 148, "Rail should be wide enough for 'Screenshots' + count without truncation")
        XCTAssertEqual(rail.height, size.height)

        XCTAssertEqual(strip.minX, HistoryPanelLayout.railWidth + HistoryPanelLayout.dividerWidth)
        XCTAssertEqual(strip.maxX, size.width)
        XCTAssertEqual(strip.height, size.height)
        XCTAssertFalse(rail.intersects(strip))
    }

    func testFourFilterRowsAndClearButtonFitInsideRailWithoutOverlap() {
        let rail = HistoryPanelLayout.railRect(panelSize: NSSize(width: HistoryPanelLayout.maxPanelWidth, height: HistoryPanelLayout.panelHeight))
        let rows = HistoryPanelLayout.filterRowRects()
        let clear = HistoryPanelLayout.clearButtonRect()

        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(HistoryFilter.allCases, [.all, .screenshots, .videos, .gifs])
        for row in rows {
            XCTAssertTrue(rail.contains(row), "Filter row \(row) should fit inside rail \(rail)")
            XCTAssertFalse(row.intersects(clear), "Filter row \(row) must not overlap Clear button \(clear)")
        }
        for i in 0..<(rows.count - 1) {
            XCTAssertFalse(rows[i].intersects(rows[i + 1]))
            XCTAssertLessThan(rows[i].maxY, rows[i + 1].minY)
        }
        XCTAssertTrue(rail.contains(clear))
        XCTAssertGreaterThan(clear.minY, rows.last!.maxY + 8, "Room for separator between last filter and Clear History")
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
        let actionRects = [actions.edit, actions.secondary, actions.delete]
        for rect in actionRects {
            XCTAssertTrue(imageRect.contains(rect), "Quick action \(rect) should sit inside image rect \(imageRect)")
            XCTAssertEqual(rect.width, HistoryPanelLayout.quickActionSize)
            XCTAssertEqual(rect.height, HistoryPanelLayout.quickActionSize)
        }
        XCTAssertFalse(actions.edit.intersects(actions.secondary))
        XCTAssertFalse(actions.secondary.intersects(actions.delete))
        XCTAssertLessThan(actions.edit.maxX, actions.secondary.minX)
        XCTAssertLessThan(actions.secondary.maxX, actions.delete.minX)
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

    func testMergedTimelineFilterCountsAndMatchingAcrossScreenshotsVideosAndGifs() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)
        let t4 = Date(timeIntervalSince1970: 1_700_000_400)

        let screenshots = [
            makeEntry(id: "shot-png", ext: "png", timestamp: t1),
            makeEntry(id: "shot-jpg", ext: "jpg", timestamp: t3),
            makeEntry(id: "clip-gif", ext: "gif", timestamp: t2),
        ]
        let recordings = [
            makeRecording(id: "vid-mp4", ext: "mp4", timestamp: t4),
        ]

        let merged = HistoryPanelLayout.mergedItems(screenshots: screenshots, recordings: recordings)
        XCTAssertEqual(merged.map(\.id), ["v:vid-mp4", "s:shot-jpg", "s:clip-gif", "s:shot-png"])

        let counts = HistoryPanelLayout.filterCounts(for: merged)
        XCTAssertEqual(counts[.all], 4)
        XCTAssertEqual(counts[.screenshots], 2)
        XCTAssertEqual(counts[.videos], 1)
        XCTAssertEqual(counts[.gifs], 1)

        XCTAssertTrue(HistoryFilter.videos.matches(merged[0]))
        XCTAssertFalse(HistoryFilter.screenshots.matches(merged[0]))
        XCTAssertTrue(HistoryFilter.screenshots.matches(merged[1]))
        XCTAssertTrue(HistoryFilter.gifs.matches(merged[2]))
        XCTAssertTrue(HistoryFilter.screenshots.matches(merged[3]))
    }

    func testFormatDuration() {
        XCTAssertEqual(HistoryPanelLayout.formatDuration(0), "0:00")
        XCTAssertEqual(HistoryPanelLayout.formatDuration(14.4), "0:14")
        XCTAssertEqual(HistoryPanelLayout.formatDuration(75), "1:15")
        XCTAssertEqual(HistoryPanelLayout.formatDuration(3665), "1:01:05")
        XCTAssertEqual(HistoryPanelLayout.formatDuration(-5), "0:00")
    }

    func testRecordingSessionStoreListsCompletedRecordingsAndDeletesSafely() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macshot-rec-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Active recording in progress — must be skipped.
        let active = try RecordingSessionStore(filename: "ActiveTake", root: root)
        try Data([0x01, 0x02, 0x03]).write(to: active.mediaURL)

        // 2. Completed older recording.
        let older = try RecordingSessionStore(filename: "OlderTake", root: root)
        try Data(repeating: 0xAA, count: 64).write(to: older.mediaURL)
        try older.update(status: "complete", error: nil)

        // 3. Completed newer recording (override plist createdAt to ensure deterministic order).
        let newer = try RecordingSessionStore(filename: "NewerTake", root: root)
        try Data(repeating: 0xBB, count: 128).write(to: newer.mediaURL)
        let newerDate = Date().addingTimeInterval(60)
        let newerPlist: [String: Any] = [
            "version": 1,
            "createdAt": newerDate,
            "filename": newer.mediaURL.lastPathComponent,
            "status": "complete",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: newerPlist, format: .xml, options: 0)
        try plistData.write(to: newer.directoryURL.appendingPathComponent("session.plist"))

        // 4. Empty 0-byte completed session — must be skipped.
        let empty = try RecordingSessionStore(filename: "EmptyTake", root: root)
        try Data().write(to: empty.mediaURL)
        try empty.update(status: "complete", error: nil)

        let listed = RecordingSessionStore.listCompletedRecordings(in: root)
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed[0].mediaURL.lastPathComponent, "NewerTake.mp4")
        XCTAssertEqual(listed[1].mediaURL.lastPathComponent, "OlderTake.mp4")

        // Delete one session and confirm it's removed.
        XCTAssertTrue(RecordingSessionStore.deleteRecording(sessionDirectoryURL: listed[0].sessionDirectoryURL, root: root))
        XCTAssertFalse(fm.fileExists(atPath: listed[0].sessionDirectoryURL.path))
        XCTAssertEqual(RecordingSessionStore.listCompletedRecordings(in: root).count, 1)

        // Refuses to delete outside root.
        XCTAssertFalse(RecordingSessionStore.deleteRecording(sessionDirectoryURL: fm.temporaryDirectory, root: root))
    }
}
