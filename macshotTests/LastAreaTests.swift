import Cocoa
import XCTest

@MainActor
final class LastAreaTests: XCTestCase {
    func testCancelledSelectionDoesNotReplaceConfirmedArea() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        withDefaults(["lastSelectionRect": nil, "lastSelectionScreenFrame": nil, "playCopySound": false]) {
            let controller = OverlayWindowController(screen: screen)
            defer { controller.tearDown() }
            let first = NSRect(x: 20, y: 30, width: 311, height: 222)
            let second = NSRect(x: 115, y: 110, width: 210, height: 140)
            let image = ImageProbe.quadrantImage(width: 800, height: 600)
            controller.setScreenshot(image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
            controller.applySelection(first)
            controller.overlayViewDidConfirm()
            let defaults = UserDefaults.standard
            XCTAssertEqual(defaults.string(forKey: "lastSelectionRect"), NSStringFromRect(first))
            controller.setScreenshot(image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
            controller.applySelection(second)
            controller.overlayViewDidCancel()
            XCTAssertEqual(defaults.string(forKey: "lastSelectionRect"), NSStringFromRect(first))
            XCTAssertEqual(defaults.string(forKey: "lastSelectionScreenFrame"), NSStringFromRect(screen.frame))
        }
    }
}
