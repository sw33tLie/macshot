import Cocoa
import XCTest

final class OverlayDisplayScopeTests: XCTestCase {

    // Built-in display at the origin, an external display to its left.
    private let builtIn = NSRect(x: 0, y: 0, width: 1512, height: 982)
    private let external = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
    private var frames: [NSRect] { [builtIn, external] }

    private func indices(
        pointer: NSPoint,
        preferredFrame: NSRect? = nil,
        pointerDisplayOnly: Bool = true,
        frames: [NSRect]? = nil
    ) -> [Int] {
        OverlayDisplayScope.displayIndices(
            frames: frames ?? self.frames,
            pointer: pointer,
            preferredFrame: preferredFrame,
            pointerDisplayOnly: pointerDisplayOnly)
    }

    // MARK: - Stored preference

    func testSettingIsOffByDefault() {
        withDefaults([OverlayDisplayScope.userDefaultsKey: nil]) {
            XCTAssertFalse(OverlayDisplayScope.pointerDisplayOnly)
        }
    }

    func testSettingReadsStoredValue() {
        withDefaults([OverlayDisplayScope.userDefaultsKey: true]) {
            XCTAssertTrue(OverlayDisplayScope.pointerDisplayOnly)
        }
    }

    // MARK: - Default behaviour

    func testEveryDisplayGetsAnOverlayWhenTheSettingIsOff() {
        XCTAssertEqual(indices(pointer: NSPoint(x: 100, y: 100), pointerDisplayOnly: false), [0, 1])
    }

    func testASingleDisplayAlwaysGetsTheOverlay() {
        XCTAssertEqual(indices(pointer: NSPoint(x: -5000, y: -5000), frames: [builtIn]), [0])
    }

    func testNoDisplaysGivesNoOverlays() {
        XCTAssertEqual(indices(pointer: .zero, frames: []), [])
    }

    // MARK: - Pointer display only

    func testOnlyThePointerDisplayGetsAnOverlay() {
        XCTAssertEqual(indices(pointer: NSPoint(x: 100, y: 100)), [0])
        XCTAssertEqual(indices(pointer: NSPoint(x: -100, y: 500)), [1])
    }

    func testPointerOnATopOrRightEdgeUsesTheNearestDisplay() {
        // NSRect.contains excludes maxX and maxY.
        XCTAssertEqual(indices(pointer: NSPoint(x: 100, y: builtIn.maxY)), [0])
        XCTAssertEqual(indices(pointer: NSPoint(x: builtIn.maxX, y: 100)), [0])
        XCTAssertEqual(indices(pointer: NSPoint(x: -100, y: external.maxY)), [1])
    }

    func testPointerOutsideEveryDisplayUsesTheNearestDisplay() {
        XCTAssertEqual(indices(pointer: NSPoint(x: -2500, y: 500)), [1])
        XCTAssertEqual(indices(pointer: NSPoint(x: 3000, y: 500)), [0])
    }

    func testRestoredAreaKeepsItsOwnDisplay() {
        // Capture last area: the pointer is on the built-in display, the saved
        // area is on the external one.
        XCTAssertEqual(indices(pointer: NSPoint(x: 100, y: 100), preferredFrame: external), [1])
    }

    func testDisconnectedRestoreDisplayFallsBackToThePointer() {
        let gone = NSRect(x: 1512, y: 0, width: 2560, height: 1440)
        XCTAssertEqual(indices(pointer: NSPoint(x: -100, y: 500), preferredFrame: gone), [1])
    }

    func testPreferredDisplayIsIgnoredWhenTheSettingIsOff() {
        XCTAssertEqual(
            indices(pointer: NSPoint(x: 100, y: 100), preferredFrame: external, pointerDisplayOnly: false),
            [0, 1])
    }
}
