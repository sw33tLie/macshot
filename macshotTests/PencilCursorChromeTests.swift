import Cocoa
import XCTest

/// Regression tests for pencil/marker cursor handling over toolbar chrome
/// (especially `ToolOptionsRowView` with stroke/line-style/smoothing controls).
///
/// Pencil and marker replace the system cursor with a 1x1 invisible cursor while
/// `drawingCursorPoint != .zero` and draw a dot preview on the canvas. Over
/// toolbar chrome (in both overlay and detached editor modes), `isPointOnChrome`
/// must report true and `drawingCursorPoint` must be cleared so the system arrow
/// stays visible on top of the options bar instead of the dot sliding underneath.
@MainActor
final class PencilCursorChromeTests: XCTestCase {

    private func makeMouseMovedEvent(at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))
    }

    private func makeEditorHierarchy(size: NSSize = NSSize(width: 600, height: 400))
        -> (container: NSView, editor: EditorView, topBar: EditorTopBarView)
    {
        let container = NSView(frame: NSRect(origin: .zero, size: size))

        let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
        let clipView = CenteringClipView(frame: NSRect(origin: .zero, size: size))
        scrollView.contentView = clipView
        container.addSubview(scrollView)

        let editor = EditorView()
        editor.frame = NSRect(origin: .zero, size: size)
        editor.screenshotImage = ImageProbe.quadrantImage(width: Int(size.width), height: Int(size.height))
        editor.chromeParentView = container
        scrollView.documentView = editor

        let topBar = EditorTopBarView(frame: NSRect(x: 0, y: size.height - 32, width: size.width, height: 32))
        topBar.overlayView = editor
        container.addSubview(topBar)

        editor.applySelection(NSRect(origin: .zero, size: size))
        editor.currentTool = .pencil
        editor.rebuildToolbarLayout()
        return (container, editor, topBar)
    }

    func testEditorModeRecognizesToolOptionsRowAndTopBarAsChrome() throws {
        let (container, editor, topBar) = makeEditorHierarchy()

        let optionsRow = try XCTUnwrap(
            container.subviews.compactMap { $0 as? ToolOptionsRowView }.first,
            "expected ToolOptionsRowView for pencil tool in chromeParentView"
        )
        XCTAssertFalse(optionsRow.isHidden)
        XCTAssertGreaterThan(optionsRow.frame.width, 10)

        let optionsCenterInEditor = editor.convert(
            NSPoint(x: optionsRow.frame.midX, y: optionsRow.frame.midY),
            from: container
        )
        XCTAssertTrue(
            editor.isPointOnChrome(optionsCenterInEditor),
            "editor mode must treat ToolOptionsRowView as chrome so arrow cursor shows over it"
        )

        let topBarCenterInEditor = editor.convert(
            NSPoint(x: topBar.frame.midX, y: topBar.frame.midY),
            from: container
        )
        XCTAssertTrue(
            editor.isPointOnChrome(topBarCenterInEditor),
            "editor mode must treat EditorTopBarView as chrome"
        )

        // Center of canvas away from bars must NOT be chrome
        let canvasCenter = NSPoint(x: 300, y: 200)
        XCTAssertFalse(editor.isPointOnChrome(canvasCenter))
    }

    func testPencilDotPreviewClearsOverToolOptionsRowInEditorMode() throws {
        let (container, editor, _) = makeEditorHierarchy()

        let optionsRow = try XCTUnwrap(
            container.subviews.compactMap { $0 as? ToolOptionsRowView }.first
        )

        // Move over open canvas first -> drawing dot preview activates
        let canvasPt = NSPoint(x: 300, y: 200)
        editor.mouseMoved(with: try makeMouseMovedEvent(at: editor.convert(canvasPt, to: nil)))
        XCTAssertNotEqual(editor.drawingCursorPoint, .zero,
                          "pencil dot preview should be active on open canvas")

        // Move onto ToolOptionsRowView (which overlaps the image in editor mode) -> dot must clear
        let optionsPtInEditor = editor.convert(
            NSPoint(x: optionsRow.frame.midX, y: optionsRow.frame.midY),
            from: container
        )
        editor.mouseMoved(with: try makeMouseMovedEvent(at: editor.convert(optionsPtInEditor, to: nil)))
        XCTAssertEqual(editor.drawingCursorPoint, .zero,
                       "pencil dot preview must clear when pointer moves onto ToolOptionsRowView")
    }

    func testMarkerDotPreviewClearsOverToolOptionsRowInOverlayMode() throws {
        let size = NSSize(width: 600, height: 400)
        let overlay = OverlayView(frame: NSRect(origin: .zero, size: size))
        overlay.screenshotImage = ImageProbe.quadrantImage(width: Int(size.width), height: Int(size.height))

        // Full-bounds selection forces toolbars and options row inside the selection rect
        overlay.applySelection(NSRect(origin: .zero, size: size))
        overlay.currentTool = .marker
        overlay.rebuildToolbarLayout()

        let optionsRow = try XCTUnwrap(
            overlay.subviews.compactMap { $0 as? ToolOptionsRowView }.first
        )
        XCTAssertFalse(optionsRow.isHidden)

        // Move over canvas away from chrome -> dot preview activates
        let canvasPt = NSPoint(x: 300, y: 300)
        XCTAssertFalse(overlay.isPointOnChrome(canvasPt))
        overlay.mouseMoved(with: try makeMouseMovedEvent(at: canvasPt))
        XCTAssertNotEqual(overlay.drawingCursorPoint, .zero)

        // Move over ToolOptionsRowView -> chrome detected and dot preview cleared
        let optionsPt = NSPoint(x: optionsRow.frame.midX, y: optionsRow.frame.midY)
        XCTAssertTrue(overlay.isPointOnChrome(optionsPt))
        overlay.mouseMoved(with: try makeMouseMovedEvent(at: optionsPt))
        XCTAssertEqual(overlay.drawingCursorPoint, .zero)
    }

    func testToolOptionsRowInstallsCursorTrackingArea() {
        let row = ToolOptionsRowView(frame: NSRect(x: 0, y: 0, width: 240, height: 34))
        row.updateTrackingAreas()
        let hasCursorTracking = row.trackingAreas.contains { ta in
            ta.options.contains(.cursorUpdate)
                && ta.options.contains(.mouseMoved)
                && ta.options.contains(.mouseEnteredAndExited)
        }
        XCTAssertTrue(hasCursorTracking,
                      "ToolOptionsRowView should track mouseEntered/mouseMoved/cursorUpdate to force arrow cursor")
    }
}
