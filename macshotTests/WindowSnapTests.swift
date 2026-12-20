import Cocoa
import XCTest

@MainActor
final class WindowSnapTests: XCTestCase {
    func testFrontmostFloatingWindowWinsWithoutSnappingToMenuOrOwnPanels() {
        let floating = Int(CGWindowLevelForKey(.floatingWindow))
        let pid = Int(getpid())
        func window(_ id: Int, _ layer: Int, owner: Int = 1, alpha: Double = 1, side: CGFloat = 200) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowLayer as String: layer,
             kCGWindowOwnerPID as String: owner, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: ["X": CGFloat.zero, "Y": 0, "Width": side, "Height": side]]
        }
        func snapped(_ front: [String: Any]) -> CGWindowID? {
            OverlayView.windowAtPoint(in: [front, window(2, 0)], screenPoint: NSPoint(x: 5, y: 295),
                overlayWindowNumber: 99, windowOrigin: .zero,
                viewBounds: NSRect(x: 0, y: 0, width: 400, height: 300), screenH: 300)?.windowID
        }
        XCTAssertEqual(snapped(window(1, floating)), 1)
        XCTAssertEqual(snapped(window(1, floating, owner: pid)), 2)
        XCTAssertEqual(snapped(window(1, floating, alpha: 0)), 2)
        XCTAssertEqual(snapped(window(1, floating, side: 8)), 2)
        XCTAssertEqual(snapped(window(1, floating, side: 400)), 2)
        XCTAssertEqual(snapped(window(99, floating)), 2)
        XCTAssertEqual(snapped(window(1, Int(CGWindowLevelForKey(.popUpMenuWindow)))), 2)
    }
}
