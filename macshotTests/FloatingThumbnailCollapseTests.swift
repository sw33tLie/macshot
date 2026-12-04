import XCTest

final class FloatingThumbnailCollapseTests: XCTestCase {

    // MARK: - Physical Scroll Direction Normalization

    func testPhysicalDownwardDeltaAccountsForNaturalScrolling() {
        // Natural scrolling ON (macOS default): pulling fingers down produces positive scrollingDeltaY.
        let naturalDown = ThumbnailScrollSample(
            deltaX: 0, deltaY: 12, isDirectionInvertedFromDevice: true
        )
        XCTAssertEqual(naturalDown.physicalDownwardDelta, 12)
        XCTAssertEqual(naturalDown.physicalUpwardDelta, -12)

        let naturalUp = ThumbnailScrollSample(
            deltaX: 0, deltaY: -12, isDirectionInvertedFromDevice: true
        )
        XCTAssertEqual(naturalUp.physicalDownwardDelta, -12)
        XCTAssertEqual(naturalUp.physicalUpwardDelta, 12)

        // Natural scrolling OFF: pulling fingers down produces negative scrollingDeltaY.
        let classicDown = ThumbnailScrollSample(
            deltaX: 0, deltaY: -12, isDirectionInvertedFromDevice: false
        )
        XCTAssertEqual(classicDown.physicalDownwardDelta, 12)
        XCTAssertEqual(classicDown.physicalUpwardDelta, -12)

        let classicUp = ThumbnailScrollSample(
            deltaX: 0, deltaY: 12, isDirectionInvertedFromDevice: false
        )
        XCTAssertEqual(classicUp.physicalDownwardDelta, -12)
        XCTAssertEqual(classicUp.physicalUpwardDelta, 12)
    }

    // MARK: - Gesture Classification: Vertical Down / Up vs Horizontal

    func testSwipeDownTriggersCollapseWithNaturalScrolling() {
        var tracker = ThumbnailScrollGestureTracker()

        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: true),
            .ignore
        )
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 1, deltaY: 10, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .verticalInProgress
        )
        XCTAssertEqual(tracker.axis, .vertical)
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: -1, deltaY: 16, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .triggerVertical(.down)
        )
        // Additional deltas in the same gesture must not double-trigger.
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 20, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .verticalInProgress
        )
        // End resets for the next gesture.
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true, didEnd: true), allowHorizontal: true),
            .verticalInProgress
        )
        XCTAssertEqual(tracker.axis, .undecided)
        XCTAssertFalse(tracker.didTriggerVertical)
    }

    func testSwipeDownTriggersCollapseWithNonNaturalScrolling() {
        var tracker = ThumbnailScrollGestureTracker()

        _ = tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: false, didBegin: true), allowHorizontal: true)
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: -12, isDirectionInvertedFromDevice: false), allowHorizontal: true),
            .verticalInProgress
        )
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 1, deltaY: -14, isDirectionInvertedFromDevice: false), allowHorizontal: true),
            .triggerVertical(.down)
        )
    }

    func testSwipeUpTriggersRestoreForBothNaturalAndClassicScrolling() {
        for inverted in [true, false] {
            var tracker = ThumbnailScrollGestureTracker()
            // Physical swipe UP: negative deltaY when inverted=true, positive deltaY when inverted=false.
            let stepY: CGFloat = inverted ? -13 : 13

            _ = tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: inverted, didBegin: true), allowHorizontal: false)
            XCTAssertEqual(
                tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: stepY, isDirectionInvertedFromDevice: inverted), allowHorizontal: false),
                .verticalInProgress,
                "inverted=\(inverted)"
            )
            XCTAssertEqual(
                tracker.process(ThumbnailScrollSample(deltaX: 1, deltaY: stepY, isDirectionInvertedFromDevice: inverted), allowHorizontal: false),
                .triggerVertical(.up),
                "inverted=\(inverted)"
            )
        }
    }

    func testHorizontalSwipeNeverTriggersVerticalCollapse() {
        var tracker = ThumbnailScrollGestureTracker()

        _ = tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: true)
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: -8, deltaY: 2, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .horizontalDismiss
        )
        XCTAssertEqual(tracker.axis, .horizontal)
        // Even if the user's fingers drift downward later in the same horizontal dismiss,
        // the gesture stays locked to horizontal dismiss and never collapses.
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: -4, deltaY: 40, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .horizontalDismiss
        )
        XCTAssertFalse(tracker.didTriggerVertical)
    }

    func testDiagonalSwipeDoesNotFalselyTriggerVerticalCollapse() {
        // 45-degree diagonal on thumbnail prefers horizontal.
        var thumbTracker = ThumbnailScrollGestureTracker()
        XCTAssertEqual(
            thumbTracker.process(ThumbnailScrollSample(deltaX: 20, deltaY: 20, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: true),
            .horizontalDismiss
        )

        // 45-degree diagonal on drawer (allowHorizontal: false) does not trigger restore.
        var drawerTracker = ThumbnailScrollGestureTracker()
        XCTAssertEqual(
            drawerTracker.process(ThumbnailScrollSample(deltaX: 20, deltaY: -20, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: false),
            .ignore
        )
    }

    func testMomentumEventsNeverTriggerVerticalCollapseOrRestore() {
        var tracker = ThumbnailScrollGestureTracker()

        XCTAssertEqual(
            tracker.process(
                ThumbnailScrollSample(deltaX: 0, deltaY: 60, isDirectionInvertedFromDevice: true, isMomentum: true),
                allowHorizontal: true
            ),
            .ignore
        )
        XCTAssertEqual(
            tracker.process(
                ThumbnailScrollSample(deltaX: 0, deltaY: -60, isDirectionInvertedFromDevice: true, isMomentum: true),
                allowHorizontal: false
            ),
            .ignore
        )
    }

    func testNonTrackpadWheelEventsAreIgnored() {
        var tracker = ThumbnailScrollGestureTracker()

        XCTAssertEqual(
            tracker.process(
                ThumbnailScrollSample(
                    deltaX: 0, deltaY: 40, isDirectionInvertedFromDevice: true,
                    hasGesturePhase: false, isTrackpadLike: false
                ),
                allowHorizontal: true
            ),
            .ignore
        )
    }

    func testVerticalReversalRequiresNetDistancePastThreshold() {
        var tracker = ThumbnailScrollGestureTracker()

        // Swipe up first (-15), then down (+25) => net is only +10 (< 24), so no trigger yet.
        _ = tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: -15, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: true)
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 25, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .verticalInProgress
        )
        // Continue downward (+15) => net is +25 (>= 24), now triggers collapse.
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: 0, deltaY: 15, isDirectionInvertedFromDevice: true), allowHorizontal: true),
            .triggerVertical(.down)
        )
    }

    func testDrawerModeIgnoresHorizontalSwipes() {
        var tracker = ThumbnailScrollGestureTracker()
        XCTAssertEqual(
            tracker.process(ThumbnailScrollSample(deltaX: -30, deltaY: 2, isDirectionInvertedFromDevice: true, didBegin: true), allowHorizontal: false),
            .ignore
        )
    }

    // MARK: - Collapse / Restore State Machine

    func testCollapseWithZeroActiveThumbnailsIsNoOp() {
        var state = FloatingThumbnailCollapseState()
        XCTAssertEqual(state.collapse(activeCount: 0), .none)
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)
    }

    func testCollapseAndRestoreTransitionsAndIdempotency() {
        var state = FloatingThumbnailCollapseState()

        XCTAssertEqual(state.collapse(activeCount: 3), .collapse(count: 3))
        XCTAssertTrue(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 3)

        // Second collapse while already collapsed is a no-op.
        XCTAssertEqual(state.collapse(activeCount: 3), .none)
        XCTAssertTrue(state.isCollapsed)

        // Restore resets state and returns the active count to bring back.
        XCTAssertEqual(state.restore(activeCount: 3), .restore(count: 3))
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)

        // Restoring again when already expanded is a no-op.
        XCTAssertEqual(state.restore(activeCount: 3), .none)
    }

    func testSyncActiveCountTracksRemovalsAndDismissesWhenEmpty() {
        var state = FloatingThumbnailCollapseState()
        _ = state.collapse(activeCount: 3)

        // Unchanged count is a no-op.
        XCTAssertEqual(state.syncActiveCount(3), .none)

        // One preview closed/suspended -> drawer updates badge count.
        XCTAssertEqual(state.syncActiveCount(2), .updateDrawer(count: 2))
        XCTAssertEqual(state.collapsedCount, 2)
        XCTAssertTrue(state.isCollapsed)

        // Last preview gone -> drawer dismisses and state exits collapsed mode.
        XCTAssertEqual(state.syncActiveCount(0), .dismissDrawer)
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)
    }

    func testNewCaptureWhileCollapsedInStackModeRestoresAllPreviews() {
        var state = FloatingThumbnailCollapseState()
        _ = state.collapse(activeCount: 2)

        XCTAssertEqual(
            state.handleNewCapture(stacking: true, updatingExisting: false),
            .restoreAndContinue
        )
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)

        // Subsequent capture while expanded behaves normally.
        XCTAssertEqual(
            state.handleNewCapture(stacking: true, updatingExisting: false),
            .normal
        )
    }

    func testNewCaptureWhileCollapsedInReplaceModeDismissesDrawerCleanly() {
        // Brand-new capture in replace mode: dismiss drawer and do not restore replaced previews.
        var state = FloatingThumbnailCollapseState()
        _ = state.collapse(activeCount: 2)

        XCTAssertEqual(
            state.handleNewCapture(stacking: false, updatingExisting: false),
            .replaceAndDismissDrawer(restoreExisting: false)
        )
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)

        // Updating an existing entry in place while collapsed in replace mode:
        // dismiss drawer and restore that updated preview.
        _ = state.collapse(activeCount: 2)
        XCTAssertEqual(
            state.handleNewCapture(stacking: false, updatingExisting: true),
            .replaceAndDismissDrawer(restoreExisting: true)
        )
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)
    }

    func testCloseAllClearsCollapsedState() {
        var state = FloatingThumbnailCollapseState()
        XCTAssertFalse(state.closeAll())

        _ = state.collapse(activeCount: 4)
        XCTAssertTrue(state.closeAll())
        XCTAssertFalse(state.isCollapsed)
        XCTAssertEqual(state.collapsedCount, 0)
    }

    // MARK: - Drawer Layout

    func testDrawerFrameMatchesThumbnailSideAtBottomEdge() {
        let visible = NSRect(x: 100, y: 40, width: 1440, height: 900)

        for leftCorner in [FloatingThumbnailCorner.bottomLeft, .topLeft] {
            let frame = FloatingThumbnailDrawerLayout.frame(in: visible, corner: leftCorner, count: 3)
            XCTAssertEqual(frame.minX, visible.minX + FloatingThumbnailDrawerLayout.horizontalPadding)
            XCTAssertEqual(frame.minY, visible.minY + FloatingThumbnailDrawerLayout.bottomInset)
            XCTAssertEqual(frame.height, FloatingThumbnailDrawerLayout.height)
        }

        for rightCorner in [FloatingThumbnailCorner.bottomRight, .topRight] {
            let frame = FloatingThumbnailDrawerLayout.frame(in: visible, corner: rightCorner, count: 3)
            XCTAssertEqual(frame.maxX, visible.maxX - FloatingThumbnailDrawerLayout.horizontalPadding)
            XCTAssertEqual(frame.minY, visible.minY + FloatingThumbnailDrawerLayout.bottomInset)
            XCTAssertEqual(frame.height, FloatingThumbnailDrawerLayout.height)
        }
    }

    func testDrawerPillExpandsForMultiDigitCounts() {
        let singleDigit = FloatingThumbnailDrawerLayout.pillSize(for: 3)
        let doubleDigit = FloatingThumbnailDrawerLayout.pillSize(for: 12)
        let tripleDigit = FloatingThumbnailDrawerLayout.pillSize(for: 120)

        XCTAssertGreaterThanOrEqual(singleDigit.width, FloatingThumbnailDrawerLayout.minWidth)
        XCTAssertGreaterThan(doubleDigit.width, singleDigit.width)
        XCTAssertGreaterThan(tripleDigit.width, doubleDigit.width)
        XCTAssertEqual(singleDigit.height, tripleDigit.height)
    }
}
