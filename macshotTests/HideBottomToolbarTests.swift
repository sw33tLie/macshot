import Cocoa
import XCTest

/// "Hide the bottom toolbar" (Settings → Tools) removes the tool strip and its
/// options row so nothing covers the capture; the right action strip stays so
/// Copy, Save and Close are still reachable (#490).
@MainActor
final class HideBottomToolbarTests: XCTestCase {

    private func settings(hidden: Bool) -> [String: Any?] {
        [
            "captureSnapMode": OverlayView.SnapMode.off.rawValue,
            "currentStrokeWidth": 1,
            OverlayView.hideBottomToolbarKey: hidden,
        ]
    }

    private func makeSelectedOverlay() -> OverlayView {
        let view = OverlayView()
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.screenshotImage = ImageProbe.quadrantImage(width: 800, height: 600)
        let start = NSPoint(x: 200, y: 200), end = NSPoint(x: 600, y: 450)
        view.mouseDown(with: mouse(.leftMouseDown, at: start))
        view.mouseDragged(with: mouse(.leftMouseDragged, at: end))
        view.mouseUp(with: mouse(.leftMouseUp, at: end))
        XCTAssertEqual(view.state, .selected)
        XCTAssertTrue(view.showToolbars)
        return view
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: 0, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1) else {
            fatalError("could not synthesize \(type)")
        }
        return event
    }

    private func strip(_ view: OverlayView, _ orientation: ToolbarStripView.Orientation) -> ToolbarStripView? {
        view.subviews.compactMap { $0 as? ToolbarStripView }.first { $0.orientation == orientation }
    }

    private func optionsRow(_ view: OverlayView) -> ToolOptionsRowView? {
        view.subviews.compactMap { $0 as? ToolOptionsRowView }.first
    }

    func testTheBottomToolbarShowsByDefault() {
        withDefaults(settings(hidden: false)) {
            let view = makeSelectedOverlay()
            XCTAssertEqual(strip(view, .horizontal)?.isHidden, false)
            XCTAssertEqual(strip(view, .vertical)?.isHidden, false)
        }
    }

    func testTheSettingHidesTheBottomToolbarButKeepsTheActions() {
        withDefaults(settings(hidden: true)) {
            let view = makeSelectedOverlay()
            XCTAssertEqual(strip(view, .horizontal)?.isHidden, true)
            XCTAssertEqual(strip(view, .vertical)?.isHidden, false)
        }
    }

    func testTheOptionsRowStaysHiddenWhenAToolShortcutPicksATool() {
        withDefaults(settings(hidden: true)) {
            let view = makeSelectedOverlay()
            view.keyDown(with: TestKeyEvent.keyDown(characters: "r", keyCode: 15))
            XCTAssertEqual(view.currentTool, .rectangle, "tool shortcuts still work")
            view.rebuildToolbarLayout()
            XCTAssertEqual(strip(view, .horizontal)?.isHidden, true)
            XCTAssertNotEqual(optionsRow(view)?.isHidden, false)
        }
    }

    func testNarrowDisplayKeepsBothStripsReachable() throws {
        try withDefaults(settings(hidden: false)) {
            for size in [NSSize(width: 800, height: 600), NSSize(width: 820, height: 620)] {
                let view = OverlayView(frame: NSRect(origin: .zero, size: size))
                view.screenshotImage = ImageProbe.quadrantImage(width: Int(size.width), height: Int(size.height))
                for x in [5, size.width / 2 - 12, size.width - 29] {
                    view.applySelection(NSRect(x: x, y: size.height / 2 - 12, width: 24, height: 24))
                    view.rebuildToolbarLayout()
                    let bottom = try XCTUnwrap(strip(view, .horizontal))
                    let side = try XCTUnwrap(strip(view, .vertical))
                    XCTAssertTrue(view.bounds.contains(side.frame))
                    XCTAssertTrue(view.bounds.contains(bottom.frame))
                    XCTAssertFalse(bottom.frame.intersects(side.frame))
                    if let row = optionsRow(view), !row.isHidden {
                        XCTAssertFalse(row.frame.intersects(side.frame))
                    }
                }
            }
        }
    }

    func testStrokeDisplaysPointUnitsWhenLoadedAndAdjusted() throws {
        try withDefaults(settings(hidden: false)) {
            let view = makeSelectedOverlay()
            let row = ToolOptionsRowView()
            row.overlayView = view
            let annotation = Annotation(tool: .line, startPoint: .zero,
                                        endPoint: NSPoint(x: 50, y: 50), color: .black, strokeWidth: 1)
            row.rebuild(forAnnotation: annotation)
            let label = try XCTUnwrap(row.viewWithTag(997) as? NSTextField)
            XCTAssertEqual(label.stringValue, "1pt")
            let slider = try XCTUnwrap(row.subviews.compactMap { $0 as? NSSlider }.first { $0.tag == AnnotationTool.line.rawValue })
            slider.doubleValue = 2
            slider.sendAction(slider.action, to: slider.target)
            XCTAssertEqual(label.stringValue, "2pt")
            XCTAssertEqual(annotation.strokeWidth, 2)
        }
    }
}
