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

    func testFloatingWindowOnRearrangedDisplaysUsesDisplayLocalCoordinates() {
        let primary = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let left = NSRect(x: -1280, y: 66, width: 1280, height: 720)
        let above = NSRect(x: 100, y: 982, width: 800, height: 600)
        let below = NSRect(x: 0, y: -900, width: 1600, height: 900)
        for frames in [[primary, left, above], [primary, above, left], [primary, below]] {
            for (index, frame) in frames.enumerated() {
                let local = NSRect(x: 30, y: 40, width: 200, height: 120)
                let global = local.offsetBy(dx: frame.minX, dy: frame.minY)
                let pointer = NSPoint(x: global.midX, y: global.midY)
                XCTAssertEqual(OverlayDisplayScope.displayIndices(frames: frames, pointer: pointer,
                    preferredFrame: nil, pointerDisplayOnly: true), [index])
                let window: [String: Any] = [
                    kCGWindowNumber as String: 42, kCGWindowOwnerPID as String: 1,
                    kCGWindowLayer as String: Int(CGWindowLevelForKey(.floatingWindow)),
                    kCGWindowBounds as String: ["X": global.minX, "Y": primary.height - global.maxY,
                                                "Width": local.width, "Height": local.height]
                ]
                let snap = OverlayView.windowAtPoint(in: [window], screenPoint: pointer,
                    overlayWindowNumber: 99, windowOrigin: frame.origin,
                    viewBounds: NSRect(origin: .zero, size: frame.size), screenH: primary.height)
                XCTAssertEqual(snap?.rect, local)
            }
        }
    }
}
