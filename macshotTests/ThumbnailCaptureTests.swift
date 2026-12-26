import XCTest

final class ThumbnailCaptureTests: XCTestCase {

    func testNoVisiblePreviewsRequireNoFilter() {
        XCTAssertTrue(ThumbnailCapture(windowNumbers: []).excludedWindowIDs.isEmpty)
        XCTAssertTrue(ThumbnailCapture(windowNumbers: [nil, -1, 0, Int.max]).excludedWindowIDs.isEmpty)
    }

    func testStackExcludesOnlyTheVisiblePreviewWindows() {
        let capture = ThumbnailCapture(windowNumbers: [31, nil, 45, 31])
        XCTAssertEqual(capture.excludedWindowIDs, [31, 45])
    }

    func testLatePreviewsWaitForCaptureAndReturnOnceInStackOrder() {
        // The hotkey can beat the previous capture's deferred presentation,
        // so there may be no window to exclude yet.
        let capture = ThumbnailCapture(windowNumbers: [])
        var presented: [String] = []
        capture.deferPresentation { presented.append("first") }
        capture.deferPresentation { presented.append("second") }
        XCTAssertTrue(presented.isEmpty)

        capture.presentDeferredThumbnails()
        XCTAssertEqual(presented, ["first", "second"])
        capture.presentDeferredThumbnails()
        XCTAssertEqual(presented, ["first", "second"])
    }
}
