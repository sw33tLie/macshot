import Cocoa
import XCTest

/// Capture entry points such as "Capture OCR & QR" arm a one-shot action that
/// runs as soon as the user picks a region. Every way of picking one has to
/// fire it — before #302 was fixed, a right-click anchored selection, F and R
/// left the OCR entry point looking like an ordinary screenshot (or like a
/// frozen selection with no toolbar at all).
@MainActor
final class OverlayAutoSelectionTests: XCTestCase {

    private func makeOverlay(width: CGFloat = 400, height: CGFloat = 300) -> (OverlayView, RecordingOverlayDelegate) {
        let view = OverlayView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.screenshotImage = ImageProbe.quadrantImage(width: Int(width), height: Int(height))
        let delegate = RecordingOverlayDelegate()
        view.overlayDelegate = delegate
        return (view, delegate)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1,
                            modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ) else {
            fatalError("could not synthesize \(type) event")
        }
        return event
    }

    private func drag(_ view: OverlayView, from start: NSPoint, to end: NSPoint,
                      modifiers: NSEvent.ModifierFlags = []) {
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end, modifiers: modifiers))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: end, modifiers: modifiers))
    }

    private func anchorSelect(_ view: OverlayView, from start: NSPoint, to end: NSPoint) {
        view.rightMouseDown(with: mouseEvent(.rightMouseDown, at: start))
        view.rightMouseDown(with: mouseEvent(.rightMouseDown, at: end))
    }

    private let snapOff: [String: Any?] = ["captureSnapMode": OverlayView.SnapMode.off.rawValue]
    private let snapOn: [String: Any?] = ["captureSnapMode": OverlayView.SnapMode.window.rawValue]

    // MARK: - Capture OCR & QR

    func testDragSelectionRunsOCR() {
        withDefaults(snapOff) {
            let (view, delegate) = makeOverlay()
            view.autoOCRMode = true
            drag(view, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(delegate.ocrRequests, 1)
            XCTAssertFalse(view.autoOCRMode, "the action is one-shot")
        }
    }

    func testRightClickAnchoredSelectionRunsOCR() {
        withDefaults(snapOff) {
            let (view, delegate) = makeOverlay()
            view.autoOCRMode = true
            anchorSelect(view, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(view.state, .selected)
            XCTAssertEqual(delegate.ocrRequests, 1,
                           "a right-click anchored selection must run OCR, not leave a bare selection")
            XCTAssertFalse(view.autoOCRMode)
        }
    }

    func testFullScreenKeyRunsOCR() {
        withDefaults(snapOn) {
            let (view, delegate) = makeOverlay()
            view.autoOCRMode = true
            view.keyDown(with: TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f))
            XCTAssertEqual(view.state, .selected)
            XCTAssertEqual(view.selectionRect, view.bounds)
            XCTAssertEqual(delegate.ocrRequests, 1, "F must run OCR instead of showing the screenshot toolbar")
        }
    }

    func testRestoredSelectionRunsOCR() {
        let (view, delegate) = makeOverlay()
        view.autoOCRMode = true
        // R (restore last area) and Capture Last Area land here.
        view.applySelection(NSRect(x: 30, y: 40, width: 120, height: 80))
        XCTAssertEqual(delegate.ocrRequests, 1)
        XCTAssertFalse(view.autoOCRMode)
    }

    // MARK: - Other one-shot entry points share the same paths

    func testRightClickAnchoredSelectionRunsEveryEntryPointAction() {
        withDefaults(snapOff) {
            let (quick, quickDelegate) = makeOverlay()
            quick.autoQuickSaveMode = true
            anchorSelect(quick, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(quickDelegate.quickSaveRequests, 1)

            let (scroll, scrollDelegate) = makeOverlay()
            scroll.autoScrollCaptureMode = true
            anchorSelect(scroll, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(scrollDelegate.scrollCaptureRects, [scroll.selectionRect])

            let (add, addDelegate) = makeOverlay()
            add.autoConfirmMode = true
            anchorSelect(add, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(addDelegate.confirms, 1)

            let (record, recordDelegate) = makeOverlay()
            record.autoEnterRecordingMode = true
            anchorSelect(record, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            XCTAssertEqual(recordDelegate.enterRecordingRequests, 1)
        }
    }

    func testFullScreenKeyStillQuickSaves() {
        withDefaults(snapOn) {
            let (view, delegate) = makeOverlay()
            view.autoQuickSaveMode = true
            view.keyDown(with: TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f))
            XCTAssertEqual(delegate.quickSaveRequests, 1)
        }
    }

    func testPlainSelectionTriggersNoAction() {
        withDefaults(snapOff) {
            let (view, delegate) = makeOverlay()
            anchorSelect(view, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 200, y: 150))
            view.applySelection(NSRect(x: 30, y: 40, width: 120, height: 80))
            XCTAssertEqual(delegate.ocrRequests, 0)
            XCTAssertEqual(delegate.quickSaveRequests, 0)
            XCTAssertEqual(delegate.confirms, 0)
        }
    }

    // MARK: - Auto-trim ordinary area captures

    private let trimBox = NSRect(x: 20, y: 25, width: 140, height: 90)
    private let trimContent = NSRect(x: 48, y: 43, width: 84, height: 39)

    private var autoTrimDefaults: [String: Any?] {
        snapOff.merging([
            SelectionAutoTrim.enabledKey: true,
            SelectionAutoTrim.paddingKey: 0,
            "boundarySnapEnabled": false,
            "openEditorAfterSelection": false,
            "preSelectionResolutionPresetKind": 1,
        ]) { _, feature in feature }
    }

    private func makeTrimOverlay(scale: Int = 1) throws -> (OverlayView, RecordingOverlayDelegate) {
        let (view, delegate) = makeOverlay(width: 200, height: 150)
        let fixture = ImageProbe.makeImage(width: 200 * scale, height: 150 * scale) { context in
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(view.bounds)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(trimContent)
        }
        let image = try XCTUnwrap(fixture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        view.screenshotImage = NSImage(cgImage: image, size: view.bounds.size)
        return (view, delegate)
    }

    private func dragTrimBox(_ view: OverlayView, modifiers: NSEvent.ModifierFlags = []) {
        drag(view, from: NSPoint(x: trimBox.minX, y: trimBox.minY),
             to: NSPoint(x: trimBox.maxX, y: trimBox.maxY), modifiers: modifiers)
    }

    func testCaptureAlignmentGuidesFollowThePointerAndHideOnRelease() async throws {
        try autoreleasepool {
            let (view, delegate) = try makeTrimOverlay()
            defer {
                view.reset()
                withExtendedLifetime(delegate) {}
            }
            var guide: NSPoint?
            view.updateCaptureAlignmentGuides = { guide = $0 }
            let start = NSPoint(x: trimBox.minX, y: trimBox.minY)
            let end = NSPoint(x: trimBox.maxX, y: trimBox.maxY)
            withDefaults(autoTrimDefaults.merging([SelectionAutoTrim.enabledKey: false]) { _, setting in setting }) {
                view.mouseMoved(with: mouseEvent(.mouseMoved, at: start))
                XCTAssertEqual(guide, start)
                view.remoteSelectionRect = trimBox
                XCTAssertNil(guide)
                view.mouseMoved(with: mouseEvent(.mouseMoved, at: start))
                XCTAssertNil(guide)
                view.remoteSelectionRect = .zero
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                XCTAssertEqual(guide, end)
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
                XCTAssertNil(guide)
                XCTAssertEqual(view.selectionRect, trimBox)

                view.clearSelection()
                view.mouseMoved(with: mouseEvent(.mouseMoved, at: start))
                view.mouseExited(with: mouseEvent(.mouseMoved, at: start))
                XCTAssertNil(guide)
                view.autoOCRMode = true
                view.mouseMoved(with: mouseEvent(.mouseMoved, at: start))
                XCTAssertNil(guide)
            }
        }
    }

    func testAutoTrimFinishesBeforeTheEditorOpensAndUsesNativePixels() async throws {
        let (view, delegate) = try autoreleasepool { try makeTrimOverlay(scale: 2) }
        let opened = expectation(description: "opens editor after trimming")
        delegate.onDetach = {
            XCTAssertEqual(view.selectionRect, self.trimContent)
            opened.fulfill()
        }
        withDefaults(autoTrimDefaults.merging(["openEditorAfterSelection": true]) { _, setting in setting }) {
            dragTrimBox(view)
            XCTAssertEqual(view.state, .selecting)
            XCTAssertEqual(view.selectionRect, trimBox)
            let copy = TestKeyEvent.keyDown(characters: "c", keyCode: TestKeyEvent.Code.c, modifiers: .command)
            XCTAssertTrue(view.performKeyEquivalent(with: copy))
            XCTAssertEqual(delegate.confirms, 0)
        }
        await fulfillment(of: [opened], timeout: 5)
        try autoreleasepool {
            defer {
                delegate.onDetach = nil
                view.reset()
            }
            let captured = try XCTUnwrap(view.captureSelectedRegion())
            let bitmap = try XCTUnwrap(captured.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(bitmap.width, Int(trimContent.width) * 2)
            XCTAssertEqual(bitmap.height, Int(trimContent.height) * 2)
            let copyKey = ToolShortcutManager.key(for: .copy)
            ToolShortcutManager.setKey("c", for: .copy)
            defer { ToolShortcutManager.setKey(copyKey, for: .copy) }
            view.keyDown(with: TestKeyEvent.keyDown(characters: "c", keyCode: TestKeyEvent.Code.c))
            XCTAssertEqual(delegate.confirms, 1)
        }
    }

    func testAutoTrimBypassesOptionShiftPresetsAndQuickCapture() async throws {
        try autoreleasepool { try checkAutoTrimBypasses() }
    }

    func testPaddedSelectionCommitsBeforeAnimationAndCopyUsesFinalPixels() async throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let (view, delegate) = try autoreleasepool { try makeTrimOverlay(scale: 2) }
        let finalRect = trimContent.insetBy(dx: -4, dy: -4)
        let animated = expectation(description: "final selection committed before presentation")
        var stops = 0
        view.usesExternalScreenshotPreview = true
        view.startAutoTrimPresentation = { from, to, _, _ in
            XCTAssertEqual(from, self.trimBox)
            XCTAssertEqual(to, finalRect)
            XCTAssertEqual(view.selectionRect, finalRect)
            XCTAssertEqual(view.state, .selected)
            animated.fulfill()
        }
        view.stopAutoTrimPresentation = { stops += 1 }
        withDefaults(autoTrimDefaults.merging([SelectionAutoTrim.paddingKey: 8]) { _, padding in padding }) {
            dragTrimBox(view)
        }
        await fulfillment(of: [animated], timeout: 5)

        try autoreleasepool {
            defer {
                view.startAutoTrimPresentation = nil
                view.stopAutoTrimPresentation = nil
                view.reset()
            }
            XCTAssertTrue(view.isPresentingAutoTrim)
            let copyKey = ToolShortcutManager.key(for: .copy)
            ToolShortcutManager.setKey("c", for: .copy)
            defer { ToolShortcutManager.setKey(copyKey, for: .copy) }
            view.keyDown(with: TestKeyEvent.keyDown(characters: "c", keyCode: TestKeyEvent.Code.c))
            XCTAssertEqual(delegate.confirms, 1)
            XCTAssertEqual(stops, 1)
            XCTAssertFalse(view.isPresentingAutoTrim)
            let captured = try XCTUnwrap(view.captureSelectedRegion())
            let bitmap = try XCTUnwrap(captured.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(bitmap.width, 184)
            XCTAssertEqual(bitmap.height, 94)
        }
    }

    private func checkAutoTrimBypasses() throws {
        try withDefaults(autoTrimDefaults) {
            let (view, _) = try makeTrimOverlay()
            dragTrimBox(view, modifiers: .option)
            XCTAssertEqual(view.state, .selected)
            XCTAssertEqual(view.selectionRect, trimBox)

            view.clearSelection()
            dragTrimBox(view, modifiers: .shift)
            XCTAssertEqual(view.state, .selected)
            XCTAssertEqual(view.selectionRect.width, view.selectionRect.height)

            view.clearSelection()
            withDefaults(["preSelectionResolutionPresetKind": 2, "preSelectionResolutionPresetAspect": 2.0]) {
                dragTrimBox(view)
                XCTAssertEqual(view.state, .selected)
                XCTAssertEqual(view.selectionRect.width, 2 * view.selectionRect.height)
            }

            let (quick, delegate) = try makeTrimOverlay()
            quick.autoQuickSaveMode = true
            dragTrimBox(quick)
            XCTAssertEqual(delegate.quickSaveRequests, 1)
            XCTAssertEqual(quick.selectionRect, trimBox)
            view.reset()
            quick.reset()
        }
    }

    func testEscapeCancelsAutoTrimAndTheNextSelectionIsIndependent() async throws {
        let (view, delegate) = try makeTrimOverlay()
        let nextFinished = expectation(description: "the next selection finishes")
        withDefaults(autoTrimDefaults) {
            dragTrimBox(view)
            XCTAssertEqual(view.state, .selecting)
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertEqual(delegate.cancels, 1)
            view.reset()
            delegate.onFinishSelection = { rect in
                XCTAssertEqual(rect, self.trimContent)
                nextFinished.fulfill()
            }
            dragTrimBox(view)
        }
        await fulfillment(of: [nextFinished], timeout: 5)
        XCTAssertEqual(view.selectionRect, trimContent)
    }

    // MARK: - While OCR runs

    private func recognizingOverlay() -> (OverlayView, RecordingOverlayDelegate) {
        let (view, delegate) = makeOverlay()
        view.applySelection(NSRect(x: 30, y: 40, width: 200, height: 150))
        view.isRecognizingText = true
        return (view, delegate)
    }

    func testRecognitionHidesTheToolbarAndShowsASpinner() {
        let (view, _) = recognizingOverlay()
        XCTAssertFalse(view.showToolbars)
        XCTAssertTrue(view.subviews.contains { $0.subviews.contains { $0 is NSProgressIndicator } })

        view.isRecognizingText = false
        XCTAssertFalse(view.subviews.contains { $0.subviews.contains { $0 is NSProgressIndicator } })
    }

    func testConfirmingIsHeldWhileRecognizing() {
        let (view, delegate) = recognizingOverlay()
        let inside = NSPoint(x: 100, y: 100)
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: inside))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: inside))
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: inside, clickCount: 2))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: inside, clickCount: 2))
        view.keyDown(with: TestKeyEvent.keyDown(characters: "\r", keyCode: TestKeyEvent.Code.returnKey))
        XCTAssertTrue(view.performKeyEquivalent(
            with: TestKeyEvent.keyDown(characters: "c", keyCode: TestKeyEvent.Code.c, modifiers: .command)))
        XCTAssertEqual(delegate.confirms, 0, "a confirm would turn the OCR capture into a screenshot")
        XCTAssertEqual(view.selectionRect, NSRect(x: 30, y: 40, width: 200, height: 150))
    }

    func testEscapeAbandonsRecognition() {
        let (view, delegate) = recognizingOverlay()
        view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
        XCTAssertEqual(delegate.cancels, 1)
    }

    func testResetClearsRecognition() {
        let (view, _) = recognizingOverlay()
        view.reset()
        XCTAssertFalse(view.isRecognizingText, "a pooled overlay must not start the next session locked")
    }

    // MARK: - Late OCR results

    /// Overlay controllers are pooled across capture sessions, so an OCR result
    /// that arrives after Escape (or after the next capture began) belongs to a
    /// session that no longer exists.
    private func pooledController() throws -> OverlayWindowController {
        let screen = try XCTUnwrap(NSScreen.main, "no main screen in this environment")
        let controller = OverlayWindowController(screen: screen)
        let image = ImageProbe.quadrantImage(width: 64, height: 48)
        controller.setScreenshot(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        return controller
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        // One main-queue hop; generous so a heavily loaded runner can't time it out.
        wait(for: [drained], timeout: 10)
    }

    func testOCRResultEndsItsOwnSession() throws {
        try XCTSkipIf(NSScreen.main == nil, "no main screen in this environment")
        let controller = try pooledController()
        defer { controller.tearDown() }
        var finish: ((OCRScanResult) -> Void)?
        controller.recognizeTextAndQRCodes = { _, completion in finish = completion }

        controller.applySelection(NSRect(x: 10, y: 10, width: 40, height: 30))
        controller.overlayViewDidRequestOCR()
        XCTAssertNotNil(finish)

        finish?(OCRScanResult(text: "hello", qrCodes: []))
        drainMainQueue()
        XCTAssertFalse(controller.hasSelection, "the result closes the overlay it was started from")
    }

    func testLateOCRResultLeavesTheNextSessionAlone() throws {
        try XCTSkipIf(NSScreen.main == nil, "no main screen in this environment")
        let controller = try pooledController()
        defer { controller.tearDown() }
        var finish: ((OCRScanResult) -> Void)?
        controller.recognizeTextAndQRCodes = { _, completion in finish = completion }

        controller.applySelection(NSRect(x: 10, y: 10, width: 40, height: 30))
        controller.overlayViewDidRequestOCR()
        controller.dismiss()  // Escape while Vision is still working

        let next = NSRect(x: 5, y: 5, width: 20, height: 20)
        let image = ImageProbe.quadrantImage(width: 64, height: 48)
        controller.setScreenshot(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        controller.applySelection(next)

        finish?(OCRScanResult(text: "late", qrCodes: []))
        drainMainQueue()
        XCTAssertEqual(controller.selectionRect, next, "a stale result must not dismiss the next capture")
    }
}

/// Counts the delegate calls the auto-selection tests care about.
@MainActor
final class RecordingOverlayDelegate: OverlayViewDelegate {
    var ocrRequests = 0
    var quickSaveRequests = 0
    var confirms = 0
    var cancels = 0
    var enterRecordingRequests = 0
    var scrollCaptureRects: [NSRect] = []
    var onFinishSelection: ((NSRect) -> Void)?
    var onDetach: (() -> Void)?

    func overlayViewDidRequestOCR() { ocrRequests += 1 }
    func overlayViewDidRequestQuickSave() { quickSaveRequests += 1 }
    func overlayViewDidConfirm() { confirms += 1 }
    func overlayViewDidCancel() { cancels += 1 }
    func overlayViewDidRequestEnterRecordingMode() { enterRecordingRequests += 1 }
    func overlayViewDidRequestScrollCapture(rect: NSRect) { scrollCaptureRects.append(rect) }

    func overlayViewDidFinishSelection(_ rect: NSRect) { onFinishSelection?(rect) }
    func overlayViewSelectionDidChange(_ rect: NSRect) {}
    func overlayViewDidRequestSave() {}
    func overlayViewDidRequestSaveAs() {}
    func overlayViewDidRequestPin() {}
    func overlayViewDidRequestFileSave() {}
    func overlayViewDidRequestUpload() {}
    func overlayViewDidRequestShare(anchorView: NSView?) {}
    @available(macOS 14.0, *)
    func overlayViewDidRequestRemoveBackground() {}
    func overlayViewDidRequestStartRecording(rect: NSRect) {}
    func overlayViewDidRequestStopRecording() {}
    func overlayViewDidRequestDetach() { onDetach?() }
    func overlayViewDidRequestStopScrollCapture() {}
    func overlayViewDidRequestCancelScrollCapture() {}
    func overlayViewDidRequestToggleAutoScroll() {}
    func overlayViewDidRequestAccessibilityPermission() {}
    func overlayViewDidRequestInputMonitoringPermission() {}
    func overlayViewDidBeginSelection() {}
    func overlayViewRemoteSelectionDidChange(_ rect: NSRect) {}
    func overlayViewDidChangeSnapMode() {}
    func overlayViewRemoteSelectionDidFinish(_ rect: NSRect) {}
    func overlayViewDidRequestAddCapture() {}
}
