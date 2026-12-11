import Cocoa
import XCTest

final class SelectionAutoTrimTests: XCTestCase {
    private let drawRect = CGRect(x: -50, y: 170, width: 96, height: 80)
    private let selection = CGRect(x: -34, y: 180, width: 56, height: 46)

    private func fixture(scale: Int, background: CGColor, foreground: CGColor,
                         content: CGRect) throws -> CGImage {
        let image = ImageProbe.makeImage(width: 96 * scale, height: 80 * scale) { context in
            context.setFillColor(background)
            context.fill(CGRect(x: 0, y: 0, width: 96 * scale, height: 80 * scale))
            context.setFillColor(foreground)
            context.fill(content)
            // A second object outside the rough selection must not affect the result.
            context.fill(CGRect(x: 2 * scale, y: 4 * scale, width: 8 * scale, height: 9 * scale))
        }
        return try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    func testPaddingSettingAcceptsOnlyNonnegativeIntegers() {
        withDefaults([SelectionAutoTrim.paddingKey: 4]) {
            XCTAssertTrue(SelectionAutoTrim.setPadding(from: " 12 "))
            XCTAssertFalse(SelectionAutoTrim.setPadding(from: "-3"))
            XCTAssertFalse(SelectionAutoTrim.setPadding(from: "1.5"))
            XCTAssertEqual(SelectionAutoTrim.paddingPixels, 12)
            XCTAssertTrue(SelectionAutoTrim.setPadding(from: "0"))
            XCTAssertEqual(SelectionAutoTrim.paddingPixels, 0)
        }
    }

    func testMapsOneXCoordinatesWithinOffCenterSelection() throws {
        let image = try fixture(scale: 1, background: NSColor.white.cgColor,
                                foreground: NSColor.black.cgColor,
                                content: CGRect(x: 29, y: 20, width: 24, height: 13))
        let result = SelectionAutoTrim.adjustedSelection(in: image, drawRect: drawRect, selection: selection)
        XCTAssertEqual(result, CGRect(x: -21, y: 190, width: 24, height: 13))
    }

    func testAppliesNativePixelPaddingAtTwoXOnDarkBackground() throws {
        let image = try fixture(scale: 2, background: NSColor.black.cgColor,
                                foreground: NSColor.white.cgColor,
                                content: CGRect(x: 59, y: 41, width: 49, height: 27))
        let result = SelectionAutoTrim.adjustedSelection(
            in: image, drawRect: drawRect, selection: selection, paddingPixels: 8)
        XCTAssertEqual(result, CGRect(x: -24.5, y: 186.5, width: 32.5, height: 21.5))
    }

    func testFindsSharpContentOnGradualBackground() throws {
        let gradientImage = ImageProbe.makeImage(width: 120, height: 120) { context in
            for row in 0..<120 {
                let shade = CGFloat(246 - row / 4) / 255
                context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
                context.fill(CGRect(x: 0, y: 119 - row, width: 120, height: 1))
            }
            context.setFillColor(CGColor(srgbRed: 52.0 / 255, green: 120.0 / 255, blue: 246.0 / 255, alpha: 1))
            context.fill(CGRect(x: 40, y: 50, width: 40, height: 40))
        }
        let image = try XCTUnwrap(gradientImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 120)
        let rough = CGRect(x: 5, y: 9, width: 106, height: 106)
        let result = SelectionAutoTrim.adjustedSelection(in: image, drawRect: bounds, selection: rough)
        XCTAssertEqual(result, CGRect(x: 40, y: 50, width: 40, height: 40))
    }

    func testKeepsContentThatAlreadyTouchesOneSide() throws {
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 80)
        let sample = ImageProbe.makeImage(width: 96, height: 80) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(bounds)
            context.setFillColor(CGColor(gray: 0.2, alpha: 1))
            context.fill(CGRect(x: 0, y: 25, width: 22, height: 21))
            context.fill(CGRect(x: 50, y: 50, width: 16, height: 17))
        }
        let image = try XCTUnwrap(sample.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let result = SelectionAutoTrim.adjustedSelection(
            in: image, drawRect: bounds, selection: bounds, paddingPixels: 8)
        XCTAssertEqual(result, CGRect(x: 0, y: 17, width: 74, height: 58))
    }

    func testKeepsFullHeightContentIdentifiableOnlyByItsExitEdge() throws {
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 80)
        let sample = ImageProbe.makeImage(width: 96, height: 80) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(bounds)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 80))
            context.fill(CGRect(x: 40, y: 20, width: 20, height: 20))
        }
        let image = try XCTUnwrap(sample.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertNil(SelectionAutoTrim.adjustedSelection(in: image, drawRect: bounds, selection: bounds))
    }

    func testPaddingThatFillsTheSelectionNeedsNoAdjustment() throws {
        let image = try fixture(scale: 1, background: NSColor.white.cgColor,
                                foreground: NSColor.black.cgColor,
                                content: CGRect(x: 29, y: 20, width: 24, height: 13))
        let result = SelectionAutoTrim.adjustedSelection(
            in: image, drawRect: drawRect, selection: selection, paddingPixels: .max)
        XCTAssertNil(result)
    }

    func testNegativePaddingDoesNotShrinkTheContentBox() throws {
        let image = try fixture(scale: 1, background: NSColor.white.cgColor,
                                foreground: NSColor.black.cgColor,
                                content: CGRect(x: 29, y: 20, width: 24, height: 13))
        let result = SelectionAutoTrim.adjustedSelection(
            in: image, drawRect: drawRect, selection: selection, paddingPixels: .min)
        XCTAssertEqual(result, CGRect(x: -21, y: 190, width: 24, height: 13))
    }

    func testKeepsOriginalForBlankOrInvalidSelection() throws {
        let blank = ImageProbe.solidImage(width: 96, height: 80, color: NSColor.white.cgColor)
        let image = try XCTUnwrap(blank.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertNil(SelectionAutoTrim.adjustedSelection(in: image, drawRect: drawRect,
                                                         selection: selection, paddingPixels: 8))
        XCTAssertNil(SelectionAutoTrim.adjustedSelection(in: image, drawRect: drawRect, selection: .zero))
        XCTAssertNil(SelectionAutoTrim.adjustedSelection(in: image, drawRect: drawRect,
                                                        selection: selection.offsetBy(dx: -36, dy: 0)))
    }

    func testCancellationDoesNotProduceAnAdjustment() throws {
        let image = try fixture(scale: 1, background: NSColor.white.cgColor,
                                foreground: NSColor.black.cgColor,
                                content: CGRect(x: 29, y: 20, width: 24, height: 13))
        XCTAssertNil(SelectionAutoTrim.adjustedSelection(in: image, drawRect: drawRect, selection: selection,
                                                        isCancelled: { true }))
    }
}
