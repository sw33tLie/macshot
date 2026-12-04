import XCTest

final class FloatingThumbnailSwipeCancelTests: XCTestCase {

    private let defaultThumbnailWidth: CGFloat = 240

    private func sample(
        dx: CGFloat = 0,
        dy: CGFloat = 0,
        didBegin: Bool = false,
        didEnd: Bool = false,
        hasGesturePhase: Bool = true,
        isTrackpadLike: Bool = true
    ) -> ThumbnailScrollDismissSample {
        ThumbnailScrollDismissSample(
            rawDX: dx,
            rawDY: dy,
            didBegin: didBegin,
            didEnd: didEnd,
            hasGesturePhase: hasGesturePhase,
            isTrackpadLike: isTrackpadLike
        )
    }

    // MARK: - Threshold metrics

    func testDismissThresholdScalesWithWidthAndAvoidsHairTrigger() {
        XCTAssertEqual(ThumbnailDismissMetrics.completionThreshold(forWidth: 120), 24)
        XCTAssertEqual(ThumbnailDismissMetrics.completionThreshold(forWidth: 240), 36)
        XCTAssertEqual(ThumbnailDismissMetrics.completionThreshold(forWidth: 400), 48)
        XCTAssertFalse(ThumbnailDismissMetrics.shouldDismiss(offset: 12, width: defaultThumbnailWidth))
        XCTAssertFalse(ThumbnailDismissMetrics.shouldDismiss(offset: 35.9, width: defaultThumbnailWidth))
        XCTAssertTrue(ThumbnailDismissMetrics.shouldDismiss(offset: 36, width: defaultThumbnailWidth))
    }

    // MARK: - Trackpad scroll swipe: left & right corners

    func testSwipeEdgewardThenBackToZeroCancelsDismissForBothCorners() {
        for towardLeft in [true, false] {
            let sign: CGFloat = towardLeft ? -1 : 1
            var state = ThumbnailScrollDismissState(dismissesTowardLeft: towardLeft)

            // Begin gesture and swipe edgeward past threshold (50pt > 36pt).
            _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
            let startEffects = state.handle(sample(dx: 20 * sign), isOverButton: false, hasPendingEnd: false)
            XCTAssertEqual(startEffects, [.started, .changed(offset: 20), .scheduleEnd(delay: 0.8)])
            XCTAssertTrue(state.isActive)
            XCTAssertEqual(state.offset, 20)

            let pushEffects = state.handle(sample(dx: 30 * sign), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(pushEffects, [.changed(offset: 50), .scheduleEnd(delay: 0.8)])
            XCTAssertEqual(state.offset, 50)

            // Swipe back partially: offset smoothly tracks fingers back.
            let pullBack1 = state.handle(sample(dx: -20 * sign), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(pullBack1, [.changed(offset: 30), .scheduleEnd(delay: 0.8)])
            XCTAssertTrue(state.isActive)
            XCTAssertEqual(state.offset, 30)

            // Swipe back past resting position: clamps at 0 and cancels cleanly.
            let pullBackToZero = state.handle(sample(dx: -40 * sign), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(pullBackToZero, [.changed(offset: 0), .cancelled])
            XCTAssertFalse(state.isActive)
            XCTAssertEqual(state.offset, 0)

            // Further reverse movement and gesture end do not re-trigger or leave state stuck.
            let extraBack = state.handle(sample(dx: -10 * sign), isOverButton: false, hasPendingEnd: false)
            XCTAssertTrue(extraBack.isEmpty)
            let endEffects = state.handle(sample(didEnd: true), isOverButton: false, hasPendingEnd: false)
            XCTAssertTrue(endEffects.isEmpty)
            XCTAssertNil(state.finish())
            XCTAssertFalse(state.isActive)
            XCTAssertEqual(state.offset, 0)
        }
    }

    func testSwipePastThresholdThenPullBackBelowThresholdCancelsDismissForBothCorners() {
        for towardLeft in [true, false] {
            let sign: CGFloat = towardLeft ? -1 : 1
            var state = ThumbnailScrollDismissState(dismissesTowardLeft: towardLeft)

            _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
            _ = state.handle(sample(dx: 60 * sign), isOverButton: false, hasPendingEnd: false)
            XCTAssertTrue(ThumbnailDismissMetrics.shouldDismiss(offset: state.offset, width: defaultThumbnailWidth))

            // Pull back from 60pt to 20pt (below 36pt threshold) and lift fingers.
            let pullBack = state.handle(sample(dx: -40 * sign), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(pullBack, [.changed(offset: 20), .scheduleEnd(delay: 0.8)])
            XCTAssertEqual(state.offset, 20)

            let endEffects = state.handle(sample(didEnd: true), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(endEffects, [.scheduleEnd(delay: 0.04)])

            let finishEffect = state.finish()
            XCTAssertEqual(finishEffect, .ended(offset: 20))
            XCTAssertFalse(ThumbnailDismissMetrics.shouldDismiss(offset: 20, width: defaultThumbnailWidth))
            XCTAssertFalse(state.isActive)
            XCTAssertEqual(state.offset, 0)
        }
    }

    func testSwipePastThresholdAndReleaseStillDismissesForBothCorners() {
        for towardLeft in [true, false] {
            let sign: CGFloat = towardLeft ? -1 : 1
            var state = ThumbnailScrollDismissState(dismissesTowardLeft: towardLeft)

            _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
            let drag = state.handle(sample(dx: 48 * sign), isOverButton: false, hasPendingEnd: false)
            XCTAssertEqual(drag, [.started, .changed(offset: 48), .scheduleEnd(delay: 0.8)])

            let end = state.handle(sample(didEnd: true), isOverButton: false, hasPendingEnd: true)
            XCTAssertEqual(end, [.scheduleEnd(delay: 0.04)])

            let finishEffect = state.finish()
            XCTAssertEqual(finishEffect, .ended(offset: 48))
            XCTAssertTrue(ThumbnailDismissMetrics.shouldDismiss(offset: 48, width: defaultThumbnailWidth))
            XCTAssertFalse(state.isActive)
            XCTAssertEqual(state.offset, 0)
        }
    }

    func testSwipeBackToZeroThenSwipeEdgewardAgainInSameGestureWorks() {
        var state = ThumbnailScrollDismissState(dismissesTowardLeft: true)

        _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
        _ = state.handle(sample(dx: -30), isOverButton: false, hasPendingEnd: false)
        let cancelEffects = state.handle(sample(dx: 35), isOverButton: false, hasPendingEnd: true)
        XCTAssertEqual(cancelEffects, [.changed(offset: 0), .cancelled])
        XCTAssertFalse(state.isActive)

        // User changes mind again without lifting fingers and swipes out past threshold.
        let restartEffects = state.handle(sample(dx: -45), isOverButton: false, hasPendingEnd: false)
        XCTAssertEqual(restartEffects, [.started, .changed(offset: 45), .scheduleEnd(delay: 0.8)])
        XCTAssertTrue(state.isActive)

        _ = state.handle(sample(didEnd: true), isOverButton: false, hasPendingEnd: true)
        XCTAssertEqual(state.finish(), .ended(offset: 45))
        XCTAssertTrue(ThumbnailDismissMetrics.shouldDismiss(offset: 45, width: defaultThumbnailWidth))
    }

    func testReverseSwipeWithVerticalDriftStillTracksBack() {
        var state = ThumbnailScrollDismissState(dismissesTowardLeft: true)

        _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
        _ = state.handle(sample(dx: -40), isOverButton: false, hasPendingEnd: false)

        // Diagonal reverse motion where |dy| > |dx| still pulls the preview back.
        let reverse = state.handle(sample(dx: 25, dy: 80), isOverButton: false, hasPendingEnd: true)
        XCTAssertEqual(reverse, [.changed(offset: 15), .scheduleEnd(delay: 0.8)])
        XCTAssertEqual(state.offset, 15)
    }

    func testNewGestureBeginWhileActiveCancelsPreviousSession() {
        var state = ThumbnailScrollDismissState(dismissesTowardLeft: false)

        _ = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: false)
        _ = state.handle(sample(dx: 30), isOverButton: false, hasPendingEnd: false)
        XCTAssertTrue(state.isActive)

        // A fresh gesture begins before the prior gesture's finish timer fired.
        let beginEffects = state.handle(sample(didBegin: true), isOverButton: false, hasPendingEnd: true)
        XCTAssertEqual(beginEffects, [.cancelled])
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.offset, 0)
    }

    func testNonTrackpadAndButtonOriginScrollEventsAreIgnored() {
        var state = ThumbnailScrollDismissState(dismissesTowardLeft: true)

        XCTAssertTrue(
            state.handle(sample(dx: -50, isTrackpadLike: false), isOverButton: false, hasPendingEnd: false).isEmpty
        )
        XCTAssertFalse(state.isActive)

        _ = state.handle(sample(didBegin: true), isOverButton: true, hasPendingEnd: false)
        XCTAssertTrue(state.handle(sample(dx: -50), isOverButton: true, hasPendingEnd: false).isEmpty)
        XCTAssertFalse(state.isActive)

        // Ending the button gesture unlocks subsequent gestures.
        _ = state.handle(sample(didEnd: true), isOverButton: true, hasPendingEnd: false)
        let afterButton = state.handle(sample(dx: -40, didBegin: true), isOverButton: false, hasPendingEnd: false)
        XCTAssertEqual(afterButton, [.started, .changed(offset: 40), .scheduleEnd(delay: 0.8)])
    }

    // MARK: - Mouse drag dismiss & pull-back cancel

    func testMouseDragEdgewardThenPullBackCancelsDismissForBothCorners() {
        for towardLeft in [true, false] {
            let sign: CGFloat = towardLeft ? -1 : 1
            var state = ThumbnailMouseDismissState(dismissesTowardLeft: towardLeft)

            state.mouseDown(at: NSPoint(x: 200, y: 100), isOverButton: false)

            // Drag edgeward past threshold (55pt > 36pt).
            let start = state.mouseDragged(to: NSPoint(x: 200 + 55 * sign, y: 100))
            XCTAssertEqual(start, .startedDismiss(offset: 55))
            XCTAssertEqual(state.mode, .dismissing)

            // Pull back below threshold (18pt < 36pt).
            let pullBackPartial = state.mouseDragged(to: NSPoint(x: 200 + 18 * sign, y: 100))
            XCTAssertEqual(pullBackPartial, .updatedDismiss(offset: 18))

            // Pull all the way back past resting position: clamps at 0.
            let pullBackPastZero = state.mouseDragged(to: NSPoint(x: 200 - 15 * sign, y: 100))
            XCTAssertEqual(pullBackPastZero, .updatedDismiss(offset: 0))

            // Releasing ends dismiss at offset 0 (< threshold -> cancel), without firing a body click.
            let release = state.mouseUp()
            XCTAssertEqual(release, .endDismiss(offset: 0))
            XCTAssertFalse(ThumbnailDismissMetrics.shouldDismiss(offset: 0, width: defaultThumbnailWidth))
            XCTAssertEqual(state.mode, .idle)
            XCTAssertEqual(state.offset, 0)
        }
    }

    func testMouseDragEdgewardThenPullBackPartiallyBelowThresholdCancelsDismiss() {
        var state = ThumbnailMouseDismissState(dismissesTowardLeft: true)

        state.mouseDown(at: NSPoint(x: 200, y: 100), isOverButton: false)
        XCTAssertEqual(state.mouseDragged(to: NSPoint(x: 140, y: 100)), .startedDismiss(offset: 60))
        XCTAssertEqual(state.mouseDragged(to: NSPoint(x: 180, y: 100)), .updatedDismiss(offset: 20))

        let release = state.mouseUp()
        XCTAssertEqual(release, .endDismiss(offset: 20))
        XCTAssertFalse(ThumbnailDismissMetrics.shouldDismiss(offset: 20, width: defaultThumbnailWidth))
    }

    func testMouseDragEdgewardPastThresholdAndReleaseDismissesForBothCorners() {
        for towardLeft in [true, false] {
            let sign: CGFloat = towardLeft ? -1 : 1
            var state = ThumbnailMouseDismissState(dismissesTowardLeft: towardLeft)

            state.mouseDown(at: NSPoint(x: 200, y: 100), isOverButton: false)
            XCTAssertEqual(state.mouseDragged(to: NSPoint(x: 200 + 48 * sign, y: 100)), .startedDismiss(offset: 48))

            let release = state.mouseUp()
            XCTAssertEqual(release, .endDismiss(offset: 48))
            XCTAssertTrue(ThumbnailDismissMetrics.shouldDismiss(offset: 48, width: defaultThumbnailWidth))
            XCTAssertEqual(state.mode, .idle)
        }
    }

    func testMouseDragInwardStartsFileExportInsteadOfDismiss() {
        var state = ThumbnailMouseDismissState(dismissesTowardLeft: true)

        state.mouseDown(at: NSPoint(x: 200, y: 100), isOverButton: false)
        // Dragging right on a left-corner preview moves away from the edge -> file drag export.
        XCTAssertEqual(state.mouseDragged(to: NSPoint(x: 220, y: 100)), .startFileExport)
        XCTAssertEqual(state.mode, .exporting)
        XCTAssertEqual(state.mouseUp(), .ignore)
    }
}
