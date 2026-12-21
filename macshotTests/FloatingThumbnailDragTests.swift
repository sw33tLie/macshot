import Cocoa
import XCTest

/// Regression tests for dragging and dismissing a floating thumbnail when the
/// pointer starts on one of its overlaid action buttons (Copy, Save, Edit, etc.).
@MainActor
final class FloatingThumbnailDragTests: XCTestCase {

    private func makeMouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    private func makeHoveredThumbnail(dismissesTowardLeft: Bool = true) throws -> ThumbnailView {
        let size = NSSize(width: 240, height: 160)
        let img = ImageProbe.quadrantImage(width: Int(size.width), height: Int(size.height))
        let view = ThumbnailView(image: img, thumbSize: size)
        view.frame = NSRect(origin: .zero, size: size)
        view.dismissesTowardLeft = dismissesTowardLeft

        // Enter hover and render once into an offscreen bitmap context so button hit rects are computed.
        let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: NSPoint(x: 120, y: 80),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil
        ))
        view.mouseEntered(with: enterEvent)

        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()

        XCTAssertFalse(view.copyBtnRect.isEmpty)
        XCTAssertFalse(view.saveBtnRect.isEmpty)
        XCTAssertFalse(view.editBtnRect.isEmpty)
        return view
    }

    func testDragOutFromCopySaveAndEditButtonsStartsFileDragWithoutTriggeringButton() throws {
        let view = try makeHoveredThumbnail(dismissesTowardLeft: true)
        var dragStarts = 0
        var copyClicks = 0
        var saveClicks = 0
        var editClicks = 0

        view.onDragStarted = { _ in dragStarts += 1 }
        view.onCopy = { copyClicks += 1 }
        view.onSave = { saveClicks += 1 }
        view.onEdit = { editClicks += 1 }

        for rect in [view.copyBtnRect, view.saveBtnRect, view.editBtnRect] {
            let start = NSPoint(x: rect.midX, y: rect.midY)
            // Drag inward (to the right for a bottom-left thumbnail) beyond threshold -> file drag
            let moved = NSPoint(x: start.x + 14, y: start.y + 4)
            view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: start))
            view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: moved))
            view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: moved))
        }

        XCTAssertEqual(dragStarts, 3, "dragging from Copy, Save, and Edit should each start a file drag")
        XCTAssertEqual(copyClicks, 0)
        XCTAssertEqual(saveClicks, 0)
        XCTAssertEqual(editClicks, 0)
    }

    func testEdgewardDragFromButtonStartsDismissWithoutTriggeringButton() throws {
        let view = try makeHoveredThumbnail(dismissesTowardLeft: true)
        var dismissStarted = 0
        var dismissEnded = 0
        var lastOffset: CGFloat = 0
        var copyClicks = 0

        view.onDismissDragStarted = { _ in dismissStarted += 1 }
        view.onDismissDragChanged = { lastOffset = $0 }
        view.onDismissDragEnded = { _ in dismissEnded += 1 }
        view.onCopy = { copyClicks += 1 }

        let start = NSPoint(x: view.copyBtnRect.midX, y: view.copyBtnRect.midY)
        // Drag toward the left edge for a bottom-left thumbnail -> dismiss swipe
        let moved = NSPoint(x: start.x - 16, y: start.y)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: start))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: moved))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: moved))

        XCTAssertEqual(dismissStarted, 1)
        XCTAssertEqual(dismissEnded, 1)
        XCTAssertGreaterThan(lastOffset, 10)
        XCTAssertEqual(copyClicks, 0)
    }

    func testNormalClickWithSlightJitterStillTriggersButton() throws {
        let view = try makeHoveredThumbnail(dismissesTowardLeft: true)
        var dragStarts = 0
        var dismissStarts = 0
        var copyClicks = 0
        var saveClicks = 0
        var editClicks = 0

        view.onDragStarted = { _ in dragStarts += 1 }
        view.onDismissDragStarted = { _ in dismissStarts += 1 }
        view.onCopy = { copyClicks += 1 }
        view.onSave = { saveClicks += 1 }
        view.onEdit = { editClicks += 1 }

        for rect in [view.copyBtnRect, view.saveBtnRect, view.editBtnRect] {
            let start = NSPoint(x: rect.midX, y: rect.midY)
            // Small jitter (5 pt <= 8 pt button threshold) should still count as a click
            let jitter = NSPoint(x: start.x + 4, y: start.y - 3)
            view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: start))
            view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: jitter))
            view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: jitter))
        }

        XCTAssertEqual(dragStarts, 0)
        XCTAssertEqual(dismissStarts, 0)
        XCTAssertEqual(copyClicks, 1)
        XCTAssertEqual(saveClicks, 1)
        XCTAssertEqual(editClicks, 1)
    }

    func testReleasingOutsidePressedButtonCancelsClickInsteadOfFiringBodyClick() throws {
        let view = try makeHoveredThumbnail(dismissesTowardLeft: true)
        var copyClicks = 0
        var bodyClicks = 0

        view.onCopy = { copyClicks += 1 }
        view.onBodyClick = { bodyClicks += 1 }

        // Press near the top edge of Copy, slide 5 pt above it (still under drag threshold), release
        let start = NSPoint(x: view.copyBtnRect.midX, y: view.copyBtnRect.maxY - 1)
        let outside = NSPoint(x: start.x, y: start.y + 5)
        XCTAssertFalse(view.copyBtnRect.contains(outside))

        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: start))
        view.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: outside))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: outside))

        XCTAssertEqual(copyClicks, 0)
        XCTAssertEqual(bodyClicks, 0)
    }

    func testBodyClickOutsideButtonsStillFiresOnBodyClick() throws {
        let view = try makeHoveredThumbnail(dismissesTowardLeft: true)
        var bodyClicks = 0
        view.onBodyClick = { bodyClicks += 1 }

        // Mid-left area clear of corner and center buttons
        let bodyPoint = NSPoint(x: 24, y: view.bounds.midY)
        view.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: bodyPoint))
        view.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: bodyPoint))

        XCTAssertEqual(bodyClicks, 1)
    }

    func testReverseTrackpadSwipeCanCancelDismissalOnEitherEdge() throws {
        for left in [false, true] {
            let view = try makeHoveredThumbnail(dismissesTowardLeft: left)
            var offsets: [CGFloat] = []
            var cancelled = false
            view.onDismissDragChanged = { offsets.append($0) }
            view.onDismissDragCancelled = { cancelled = true }
            view.onDismissDragEnded = { _ in XCTFail("Dismissal should have been cancelled") }
            for dx in [60, -25, -45] {
                view.handleScrollDismiss(sample: .init(rawDX: CGFloat(left ? -dx : dx), rawDY: 0,
                    didBegin: dx == 60, didEnd: dx == -45, hasGesturePhase: true, isTrackpadLike: true),
                    isOverButton: false)
            }
            view.finishScrollDismiss()
            XCTAssertEqual(offsets, [60, 35, 0])
            XCTAssertTrue(cancelled)
        }
    }

    func testPartialReversalAndSecondPushPreserveNetSwipeDistance() throws {
        for left in [false, true] {
            let view = try makeHoveredThumbnail(dismissesTowardLeft: left)
            var ends: [CGFloat] = []
            view.onDismissDragEnded = { ends.append($0) }
            view.onDismissDragCancelled = { XCTFail("an outward offset remains") }
            // Overshooting the start clamps to zero. The second push starts there.
            for (index, dx) in [50, -15, -55, 30, -5].enumerated() {
                view.handleScrollDismiss(sample: .init(rawDX: CGFloat(left ? -dx : dx), rawDY: 1,
                    didBegin: index == 0, didEnd: index == 4, hasGesturePhase: true, isTrackpadLike: true),
                    isOverButton: false)
            }
            view.finishScrollDismiss()
            XCTAssertEqual(ends, [25])
        }
    }
}
