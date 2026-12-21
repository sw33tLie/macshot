import Cocoa
import XCTest

@MainActor
final class ScrollSettlementTests: XCTestCase {
    private func controller() throws -> ScrollCaptureController {
        ScrollCaptureController(captureRect: .zero, screen: try XCTUnwrap(NSScreen.main))
    }

    func testAnimationReturnsLastFrameInsteadOfDiscardingMovement() async throws {
        let controller = try controller()
        let frames = try [0, 1].map { value in
            try XCTUnwrap(ImageProbe.makeImage(width: 64, height: 64) { ctx in
                ctx.setFillColor(CGColor(gray: CGFloat(value), alpha: 1))
                ctx.fill(CGRect(x: 8, y: 8, width: 12, height: 12))
            }.cgImage(forProposedRect: nil, context: nil, hints: nil))
        }
        var polls = 0
        let last = await controller.settledFrame(timeout: 0.45) {
            polls += 1
            return frames[polls % 2]
        }
        XCTAssertGreaterThan(polls, 2)
        XCTAssertTrue(last === frames[polls % 2])
    }

    func testStillFrameSettlesEarlyAndCancelledPollDoesNotReturnStaleImage() async throws {
        let controller = try controller()
        let frame = try XCTUnwrap(ImageProbe.quadrantImage().cgImage(forProposedRect: nil, context: nil, hints: nil))
        var polls = 0
        let settled = await controller.settledFrame(timeout: 2) {
            polls += 1
            return frame
        }
        XCTAssertTrue(settled === frame)
        XCTAssertEqual(polls, 2)
        let cancelled = await controller.settledFrame(timeout: 2) {
            controller.cancelSession()
            return frame
        }
        XCTAssertNil(cancelled)
    }
}
