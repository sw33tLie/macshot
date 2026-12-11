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

    func testAutoTrimShortcutChangesTheSelectionOnMouseRelease() async throws {
        try autoreleasepool {
            let (view, delegate) = try makeTrimOverlay()
            let action = ToolShortcutManager.Action.toggleAutoTrim
            let previousKey = ToolShortcutManager.key(for: action)
            ToolShortcutManager.setKey(action.defaultKey, for: action)
            defer {
                ToolShortcutManager.setKey(previousKey, for: action)
                view.reset()
                withExtendedLifetime(delegate) {}
            }

            withDefaults(autoTrimDefaults) {
                let defaults = UserDefaults.standard
                let toggleKey = TestKeyEvent.keyDown(characters: "x", keyCode: TestKeyEvent.Code.x)
                view.keyDown(with: toggleKey)
                view.keyDown(with: TestKeyEvent.keyDown(
                    characters: "x", keyCode: TestKeyEvent.Code.x, isARepeat: true))
                XCTAssertFalse(defaults.bool(forKey: SelectionAutoTrim.enabledKey))

                ToolShortcutManager.setKey("j", for: action)
                view.keyDown(with: toggleKey)
                XCTAssertFalse(defaults.bool(forKey: SelectionAutoTrim.enabledKey))
                let reboundKey = TestKeyEvent.keyDown(characters: "j", keyCode: TestKeyEvent.Code.j)
                view.keyDown(with: reboundKey)
                XCTAssertTrue(defaults.bool(forKey: SelectionAutoTrim.enabledKey))
                let start = NSPoint(x: trimBox.minX, y: trimBox.minY)
                let end = NSPoint(x: trimBox.maxX, y: trimBox.maxY)
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                view.keyDown(with: reboundKey)
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
                XCTAssertEqual(view.state, .selected)
                XCTAssertEqual(view.selectionRect, trimBox)
            }
        }
    }

    func testAutoTrimBindingsCoexistWithDefaultPinAndRectangleShortcuts() async {
        autoreleasepool {
            withDefaults(snapOn.merging([SelectionAutoTrim.enabledKey: false]) { _, new in new }) {
                let keys: [(ToolShortcutManager.Action, String)] = [
                    (.pin, ToolShortcutManager.Action.pin.defaultKey),
                    (.rectangle, ToolShortcutManager.Action.rectangle.defaultKey),
                    (.toggleAutoTrim, "f"), (.autoTrimPadding, "r"),
                ]
                let previous = keys.map { ($0.0, ToolShortcutManager.key(for: $0.0)) }
                for (action, key) in keys { ToolShortcutManager.setKey(key, for: action) }
                defer {
                    for (action, key) in previous { ToolShortcutManager.setKey(key, for: action) }
                }

                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                let fullScreen = TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f)
                let restore = TestKeyEvent.keyDown(characters: "r", keyCode: TestKeyEvent.Code.r)
                XCTAssertFalse(view.canSelectFullScreenWithF)
                view.autoQuickSaveMode = true
                XCTAssertTrue(view.canSelectFullScreenWithF)
                view.autoQuickSaveMode = false
                XCTAssertNil(ToolShortcutManager.tooltipShortcut(for: .toggleAutoTrim))
                XCTAssertEqual(ToolShortcutManager.tooltipShortcut(for: .pin), "f")
                view.keyDown(with: fullScreen)
                XCTAssertTrue(UserDefaults.standard.bool(forKey: SelectionAutoTrim.enabledKey))
                XCTAssertEqual(view.state, .idle)
                view.keyDown(with: restore)
                XCTAssertEqual(delegate.restoreRequests, 0)

                view.applySelection(trimBox)
                view.currentTool = .arrow
                view.keyDown(with: restore)
                XCTAssertEqual(view.currentTool, .rectangle)
                view.keyDown(with: fullScreen)
                XCTAssertTrue(UserDefaults.standard.bool(forKey: SelectionAutoTrim.enabledKey))
                view.clearSelection()

                ToolShortcutManager.setKey("", for: .toggleAutoTrim)
                ToolShortcutManager.setKey("", for: .autoTrimPadding)
                XCTAssertTrue(view.canSelectFullScreenWithF)
                view.keyDown(with: restore)
                XCTAssertEqual(delegate.restoreRequests, 1)
                view.keyDown(with: fullScreen)
                XCTAssertEqual(view.selectionRect, view.bounds)
            }
        }
    }

    func testHeldTrimShortcutCannotPinAfterMouseUp() async {
        autoreleasepool {
            withDefaults(autoTrimDefaults) {
                let previous = ToolShortcutManager.key(for: .toggleAutoTrim)
                ToolShortcutManager.setKey("f", for: .toggleAutoTrim)
                defer { ToolShortcutManager.setKey(previous, for: .toggleAutoTrim) }
                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                let end = NSPoint(x: trimBox.maxX, y: trimBox.maxY)
                let f = TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f)
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: trimBox.origin))
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                view.keyDown(with: f)
                XCTAssertFalse(UserDefaults.standard.bool(forKey: SelectionAutoTrim.enabledKey))
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
                XCTAssertEqual(view.state, .selected)
                view.keyDown(with: TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f, isARepeat: true))
                XCTAssertEqual(delegate.pinRequests, 0)
                view.keyUp(with: f)
                view.keyDown(with: f)
                XCTAssertEqual(delegate.pinRequests, 1)
            }
        }
    }

    func testRecordingSetupShowsItsMoveKeyWhenItConflictsWithPin() async {
        autoreleasepool {
            defer { ToolShortcutManager.reloadBindings() }
            withDefaults(["overlayToolShortcuts": ["moveSelection": "f"]]) {
                ToolShortcutManager.reloadBindings()
                let (view, _) = makeOverlay()
                defer { view.reset() }
                view.applySelection(trimBox)
                XCTAssertNil(view.toolbarShortcut(for: .moveSelection))
                view.isRecording = true
                XCTAssertEqual(view.toolbarShortcut(for: .moveSelection), "F")
                XCTAssertNil(view.toolbarShortcut(for: .pin))
            }
        }
    }

    func testClearingExitKeyStillCancelsOneShotCaptureWithoutOutput() async {
        autoreleasepool {
            withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": ""]]) {
                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                let esc = TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape)
                view.keyDown(with: esc)
                XCTAssertEqual(delegate.cancels, 0)
                view.autoQuickSaveMode = true
                view.keyDown(with: esc)
                XCTAssertEqual(delegate.cancels, 1)
                XCTAssertEqual(delegate.quickSaveRequests, 0)
                XCTAssertEqual(delegate.confirms, 0)
            }
        }
    }

    func testExitingSecondOverlayCancelsTheScrollSessionWithoutOutput() async throws {
        final class TestAppDelegate: AppDelegate {
            override func returnFocusIfNeeded() {}
        }
        try autoreleasepool {
            try withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": "q"]]) {
                let app = TestAppDelegate()
                let owner = try pooledController()
                let other = try pooledController()
                defer { owner.tearDown(); other.tearDown() }
                owner.overlayDelegate = app
                other.overlayDelegate = app
                let session = app.prepareScrollCapture(for: owner, rect: trimBox, screen: owner.screen)
                session.onSessionDone = { _ in XCTFail("Cancel must not deliver a screenshot") }

                let view = try overlayView(of: other)
                XCTAssertFalse(view.isScrollCapturing)
                view.keyDown(with: TestKeyEvent.keyDown(characters: "q", keyCode: TestKeyEvent.Code.a))
                XCTAssertNil(session.onSessionDone, "The other overlay must use scroll capture teardown")
                session.stopSession()
            }
        }
    }

    func testSpaceExitYieldsToDraggingSelectionAndShape() async throws {
        try autoreleasepool {
            try withDefaults(autoTrimDefaults.merging([
                "overlayToolShortcuts": ["exitUnannotatedCapture": " "], SelectionAutoTrim.enabledKey: false
            ]) { _, value in value }) {
                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                let space = TestKeyEvent.keyDown(characters: " ", keyCode: 49)
                view.keyDown(with: space)
                XCTAssertEqual(delegate.cancels, 1)
                let start = NSPoint(x: 30, y: 40)
                let end = NSPoint(x: 110, y: 100)
                let moved = NSPoint(x: 130, y: 110)
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                view.keyDown(with: space)
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: moved))
                XCTAssertNotEqual(view.selectionRect.origin, start)
                XCTAssertEqual(delegate.cancels, 1)
                view.keyUp(with: space)
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: moved))

                view.applySelection(view.bounds)
                view.currentTool = .rectangle
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                view.keyDown(with: space)
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: moved))
                view.keyUp(with: space)
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: moved))
                let shape = try XCTUnwrap(view.annotations.last)
                XCTAssertEqual(shape.startPoint, NSPoint(x: 50, y: 50))
                XCTAssertEqual(shape.endPoint, moved)
                XCTAssertEqual(delegate.cancels, 1)
            }
        }
    }

    func testPaddingShortcutEndsKeyboardMoveBeforeOpeningPopover() async throws {
        try XCTSkipIf(NSScreen.main == nil, "no main screen in this environment")
        try autoreleasepool {
            let (view, _) = makeOverlay()
            let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            let previous = ToolShortcutManager.key(for: .autoTrimPadding)
            ToolShortcutManager.setKey("j", for: .autoTrimPadding)
            defer {
                ToolShortcutManager.setKey(previous, for: .autoTrimPadding)
                view.reset()
                window.close()
            }

            view.applySelection(trimBox)
            let strip = try XCTUnwrap(view.subviews.compactMap { $0 as? ToolbarStripView }
                .first { $0.orientation == .vertical })
            let moveButton = try XCTUnwrap(strip.buttonViews.first {
                if case .moveSelection = $0.action { return true }
                return false
            })
            XCTAssertTrue(view.startKeyboardMoveSelection())
            XCTAssertTrue(moveButton.isPressed)
            view.keyDown(with: TestKeyEvent.keyDown(characters: "j", keyCode: TestKeyEvent.Code.j))
            XCTAssertFalse(moveButton.isPressed, "Moving must end even before the move key is released")
        }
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

    func testEscapeKeepsAnnotationsAndExplicitCancelStillWorks() async {
        autoreleasepool {
            let (view, delegate) = makeOverlay()
            defer { view.reset() }
            view.applySelection(trimBox)
            let escape = TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape)
            view.keyDown(with: escape)
            XCTAssertEqual(delegate.cancels, 1, "Escape can cancel an empty capture")

            let annotation = Annotation(tool: .rectangle, startPoint: NSPoint(x: 30, y: 40),
                                        endPoint: NSPoint(x: 80, y: 90), color: .red, strokeWidth: 2)
            view.annotations = [annotation]
            view.selectAnnotations([annotation])
            view.keyDown(with: escape)
            view.keyDown(with: escape)
            XCTAssertEqual(delegate.cancels, 1, "Deselecting an annotation must not make the next Escape close the capture")
            XCTAssertTrue(view.annotations.first === annotation)

            view.handleToolbarAction(.cancel)
            XCTAssertEqual(delegate.cancels, 2, "The toolbar can still explicitly cancel the capture")
        }
    }

    func testReboundExitKeyOnlyClosesUnannotatedCaptures() async {
        autoreleasepool {
            // F also defaults to Pin. Neither Pin nor Exit may close annotated work.
            withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": "f"]]) {
                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                let escape = TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape)
                let exit = TestKeyEvent.keyDown(characters: "f", keyCode: TestKeyEvent.Code.f)
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 0)
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 1)

                view.applySelection(trimBox)
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 1)
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 2)
                view.sessionHasAnnotationWork = { true }
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 2, "Protect annotations on a different display")
                view.sessionHasAnnotationWork = nil

                let annotation = Annotation(tool: .rectangle, startPoint: trimBox.origin,
                                            endPoint: NSPoint(x: 60, y: 70), color: .red, strokeWidth: 2)
                view.annotations = [annotation]
                view.selectAnnotations([annotation])
                view.keyDown(with: escape)
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 2)
                XCTAssertEqual(delegate.pinRequests, 0)
                XCTAssertTrue(view.annotations.first === annotation)

                view.annotations = []
                let action = ToolShortcutManager.Action.exitUnannotatedCapture
                ToolShortcutManager.setKey("", for: action)
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 2)
                ToolShortcutManager.setKey(action.defaultKey, for: action)
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 3, "Resetting the binding takes effect in the current capture")
            }
        }
    }

    func testReboundExitKeyDuringAutoTrimAndOCR() async throws {
        try autoreleasepool {
            try withDefaults(autoTrimDefaults.merging(["overlayToolShortcuts": ["exitUnannotatedCapture": "q"]]) { _, new in new }) {
                let (view, delegate) = try makeTrimOverlay()
                defer { view.reset() }
                let escape = TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape)
                let exit = TestKeyEvent.keyDown(characters: "q", keyCode: TestKeyEvent.Code.a)
                dragTrimBox(view)
                XCTAssertEqual(view.state, .selecting)
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 0)
                XCTAssertFalse(view.performKeyEquivalent(with: exit))
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 1)

                view.reset()
                view.applySelection(trimBox)
                view.isRecognizingText = true
                XCTAssertFalse(view.performKeyEquivalent(with: escape))
                view.keyDown(with: escape)
                XCTAssertEqual(delegate.cancels, 1)
                XCTAssertEqual(delegate.cancelOCRRequests, 1)
                XCTAssertFalse(view.performKeyEquivalent(with: exit))
                view.keyDown(with: exit)
                XCTAssertEqual(delegate.cancels, 2)
            }
        }
    }

    func testExitKeyCanBeTypedInFirstTextAnnotation() async throws {
        try autoreleasepool {
            try withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": "q"]]) {
                let (view, delegate) = makeOverlay()
                defer { view.reset() }
                view.applySelection(trimBox)
                view.currentTool = .text
                let point = NSPoint(x: trimBox.midX, y: trimBox.midY)
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: point))
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: point))
                let editor = try XCTUnwrap(view.textEditView)
                let letter = TestKeyEvent.keyDown(characters: "q", keyCode: TestKeyEvent.Code.a)
                XCTAssertFalse(view.performKeyEquivalent(with: letter))
                editor.interpretKeyEvents([letter])
                XCTAssertEqual(editor.string, "q")
                XCTAssertTrue(view.textView(editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
                XCTAssertEqual(view.annotations.compactMap(\.text), ["q"])
                XCTAssertEqual(delegate.cancels, 0)
            }
        }
    }

    func testEscapeCommitsNewTextAndRestoresExistingTextThroughBothResponderPaths() async throws {
        try autoreleasepool {
            let (view, delegate) = makeOverlay()
            defer { view.reset() }
            view.applySelection(NSRect(x: 20, y: 20, width: 360, height: 260))
            view.currentTool = .text

            let firstPoint = NSPoint(x: 100, y: 200)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: firstPoint))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: firstPoint))
            let firstEditor = try XCTUnwrap(view.textEditView)
            firstEditor.string = "保留这段文字"
            XCTAssertTrue(view.textView(firstEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            XCTAssertNil(view.textEditView)
            XCTAssertEqual(view.annotations.compactMap(\.text), ["保留这段文字"])

            let secondPoint = NSPoint(x: 100, y: 100)
            view.mouseDown(with: mouseEvent(.leftMouseDown, at: secondPoint))
            view.mouseUp(with: mouseEvent(.leftMouseUp, at: secondPoint))
            let secondEditor = try XCTUnwrap(view.textEditView)
            secondEditor.string = "Keep the other draft"
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertNil(view.textEditView)
            XCTAssertEqual(view.annotations.compactMap(\.text), ["保留这段文字", "Keep the other draft"])
            XCTAssertEqual(view.state, .selected)
            XCTAssertEqual(delegate.cancels, 0)

            let original = try XCTUnwrap(view.annotations.first)
            let undoIdentity = view.undoStateIdentity
            view.editTextAnnotation(original)
            let reEditor = try XCTUnwrap(view.textEditView)
            reEditor.string = ""
            XCTAssertTrue(view.textView(reEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            XCTAssertTrue(view.annotations.first === original)

            view.editTextAnnotation(original)
            try XCTUnwrap(view.textEditView).string = ""
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertNil(view.textEditView)
            XCTAssertTrue(view.annotations.first === original)
            XCTAssertEqual(view.annotations.compactMap(\.text), ["保留这段文字", "Keep the other draft"])
            XCTAssertEqual(view.undoStateIdentity, undoIdentity)
        }
    }

    func testEscapeInAnnotatedStandaloneEditorRequestsNormalClose() async {
        autoreleasepool {
            let view = EditorView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
            let delegate = RecordingOverlayDelegate()
            defer { view.reset() }
            view.overlayDelegate = delegate
            view.applySelection(view.bounds)
            view.annotations = [Annotation(tool: .rectangle, startPoint: NSPoint(x: 30, y: 40),
                                           endPoint: NSPoint(x: 80, y: 90), color: .red, strokeWidth: 2)]
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertEqual(delegate.cancels, 1)
        }
    }

    func testCaptureToolbarShowsBothAutoTrimActionsAndUpdatesToggle() async throws {
        try autoreleasepool {
            try withDefaults([SelectionAutoTrim.enabledKey: false]) {
                let (view, _) = makeOverlay()
                defer { view.reset() }
                view.applySelection(trimBox)
                let strip = try XCTUnwrap(view.subviews.compactMap { $0 as? ToolbarStripView }
                    .first { $0.orientation == .vertical })
                XCTAssertFalse(strip.isHidden)
                let toggle = try XCTUnwrap(strip.buttonViews.first {
                    if case .toggleAutoTrim = $0.action { return true }
                    return false
                })
                let padding = try XCTUnwrap(strip.buttonViews.first {
                    if case .autoTrimPadding = $0.action { return true }
                    return false
                })
                XCTAssertEqual(padding.sfSymbol, "rectangle.inset.filled")
                for button in [toggle, padding] {
                    let symbol = try XCTUnwrap(button.sfSymbol)
                    XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil))
                }
                XCTAssertFalse(toggle.isOn)
                XCTAssertFalse(padding.isOn)
                strip.onClick?(.toggleAutoTrim)
                XCTAssertTrue(UserDefaults.standard.bool(forKey: SelectionAutoTrim.enabledKey))
                XCTAssertTrue(toggle.isOn)
            }
        }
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

    func testEscapeAbandonsRecognition() async {
        autoreleasepool {
            let (view, delegate) = recognizingOverlay()
            defer { view.reset() }
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertEqual(delegate.cancels, 1)
        }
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
        guard let screen = NSScreen.main else { throw XCTSkip("Overlay windows require a main screen") }
        let controller = OverlayWindowController(screen: screen)
        let image = ImageProbe.quadrantImage(width: 64, height: 48)
        controller.setScreenshot(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        return controller
    }

    private func overlayView(of controller: OverlayWindowController) throws -> OverlayView {
        let window = try XCTUnwrap(NSApplication.shared.window(withWindowNumber: Int(controller.windowNumber)))
        return try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? OverlayView }.first)
    }

    func testEscapeCancelsPendingTranslationWithClearedExitKey() async throws {
        try autoreleasepool {
            let controller = try pooledController()
            defer { controller.tearDown() }
            let view = try overlayView(of: controller)
            controller.setAutoTranslateOverlayMode(targetLang: "fr")
            let escape = TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape)
            withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": "q"]]) {
                view.keyDown(with: escape)
                XCTAssertTrue(view.autoTranslateOverlayMode)
            }
            withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": ""]]) {
                view.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 5, y: 5)))
                let end = NSPoint(x: 35, y: 30)
                view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
                XCTAssertEqual(view.state, .selecting)
                view.keyDown(with: escape)
                XCTAssertFalse(view.autoTranslateOverlayMode)
                XCTAssertNil(view.autoTranslateOverlayLang)
                guard view.screenshotImage == nil else { return XCTFail("Esc should dismiss the selection before translation") }
                view.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
                XCTAssertFalse(view.translateEnabled)
                XCTAssertFalse(view.isTranslating)
            }
        }
    }

    func testCancellingOneShotOCRLeavesOtherOverlayInCaptureMode() async throws {
        try autoreleasepool {
            try withDefaults(["overlayToolShortcuts": ["exitUnannotatedCapture": "q"]]) {
                let app = AppDelegate()
                let first = try pooledController()
                let second = try pooledController()
                defer { first.tearDown(); second.tearDown() }
                app.registerCaptureOverlay(first, autoOCR: true)
                app.registerCaptureOverlay(second, autoOCR: true)
                let firstView = try overlayView(of: first)
                let secondView = try overlayView(of: second)
                let region = NSRect(x: 5, y: 5, width: 35, height: 30)
                var requests = 0
                first.recognizeTextAndQRCodes = { _, _ in requests += 1 }
                second.recognizeTextAndQRCodes = { _, _ in XCTFail("A second selection must not start OCR") }

                XCTAssertTrue(secondView.autoOCRMode)
                first.applySelection(region)
                XCTAssertTrue(firstView.isRecognizingText)
                XCTAssertFalse(secondView.autoOCRMode)
                firstView.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
                XCTAssertFalse(firstView.isRecognizingText)
                XCTAssertTrue(firstView.showToolbars)
                XCTAssertEqual(first.selectionRect, region)
                second.applySelection(region)
                XCTAssertFalse(secondView.isRecognizingText)
                XCTAssertTrue(secondView.showToolbars)
                XCTAssertEqual(requests, 1)
                firstView.handleToolbarAction(.ocr)
                XCTAssertEqual(requests, 2)
            }
        }
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        // One main-queue hop; generous so a heavily loaded runner can't time it out.
        wait(for: [drained], timeout: 10)
    }

    func testOCRResultEndsItsOwnSession() throws {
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

    func testEscapeCancelsAnnotatedOCRAndIgnoresItsLateResultAfterRetry() async throws {
        let controller = try autoreleasepool { try pooledController() }
        defer { autoreleasepool { controller.tearDown() } }
        let view = try overlayView(of: controller)
        let selection = NSRect(x: 10, y: 10, width: 40, height: 30)
        let annotation = Annotation(tool: .rectangle, startPoint: NSPoint(x: 12, y: 12),
                                    endPoint: NSPoint(x: 25, y: 25), color: .red, strokeWidth: 2)
        var completions: [(OCRScanResult) -> Void] = []
        controller.recognizeTextAndQRCodes = { _, completion in completions.append(completion) }

        autoreleasepool {
            controller.applySelection(selection)
            view.annotations = [annotation]
            view.handleToolbarAction(.ocr)
            XCTAssertTrue(view.isRecognizingText)
            XCTAssertFalse(view.showToolbars)
            view.keyDown(with: TestKeyEvent.keyDown(characters: "\u{1b}", keyCode: TestKeyEvent.Code.escape))
            XCTAssertFalse(view.isRecognizingText)
            XCTAssertTrue(view.showToolbars)
            XCTAssertTrue(view.annotations.first === annotation)
            view.handleToolbarAction(.ocr)
        }
        XCTAssertEqual(completions.count, 2)
        let first = try XCTUnwrap(completions.first)
        first(OCRScanResult(text: "stale", qrCodes: []))
        let drained = expectation(description: "stale OCR callback had a chance to run")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 10)
        XCTAssertEqual(controller.selectionRect, selection)
        XCTAssertTrue(view.isRecognizingText)
        XCTAssertTrue(view.annotations.first === annotation)
    }
}

/// Counts the delegate calls the auto-selection tests care about.
@MainActor
final class RecordingOverlayDelegate: OverlayViewDelegate {
    var ocrRequests = 0
    var cancelOCRRequests = 0
    var pinRequests = 0
    var quickSaveRequests = 0
    var confirms = 0
    var cancels = 0
    var restoreRequests = 0
    var enterRecordingRequests = 0
    var scrollCaptureRects: [NSRect] = []
    var onFinishSelection: ((NSRect) -> Void)?
    var onDetach: (() -> Void)?

    func overlayViewDidRequestOCR() { ocrRequests += 1 }
    func overlayViewDidRequestCancelOCR() { cancelOCRRequests += 1 }
    func overlayViewDidRequestQuickSave() { quickSaveRequests += 1 }
    func overlayViewDidConfirm() { confirms += 1 }
    func overlayViewDidCancel() { cancels += 1 }
    func overlayViewDidRequestRestoreLastSelection() { restoreRequests += 1 }
    func overlayViewDidRequestEnterRecordingMode() { enterRecordingRequests += 1 }
    func overlayViewDidRequestScrollCapture(rect: NSRect) { scrollCaptureRects.append(rect) }

    func overlayViewDidFinishSelection(_ rect: NSRect) { onFinishSelection?(rect) }
    func overlayViewSelectionDidChange(_ rect: NSRect) {}
    func overlayViewDidRequestSave() {}
    func overlayViewDidRequestSaveAs() {}
    func overlayViewDidRequestPin() { pinRequests += 1 }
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
