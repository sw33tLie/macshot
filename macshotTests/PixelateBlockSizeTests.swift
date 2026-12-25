import Cocoa
import XCTest

/// Pixelate blocks are 8 pt on every display. They used to be a fixed number
/// of pixels, so on a 1x screen each block was 16 pt: about one per letter.
final class PixelateBlockSizeTests: XCTestCase {

    private let width = 400
    private let height = 100

    /// Horizontal gradient: every column has its own color, so the number of
    /// color changes along a row counts the pixelate blocks.
    private func gradientSource() -> NSImage {
        ImageProbe.makeImage(width: width, height: height) { context in
            for x in 0..<width {
                let v = CGFloat(x) / CGFloat(width - 1)
                context.setFillColor(CGColor(srgbRed: v, green: 1 - v, blue: 0.5, alpha: 1))
                context.fill(CGRect(x: x, y: 0, width: 1, height: height))
            }
        }
    }

    private func colorChanges(in image: NSImage) throws -> Int {
        let bitmap = try XCTUnwrap(ImageProbe.bitmap(from: image))
        let y = bitmap.pixelsHigh / 2
        var changes = 0
        var previous = bitmap.colorAt(x: 0, y: y)
        for x in 1..<bitmap.pixelsWide {
            let color = bitmap.colorAt(x: x, y: y)
            if color != previous { changes += 1 }
            previous = color
        }
        return changes
    }

    func testPixelBlocksAreEightPointsWide() throws {
        let ann = Annotation(tool: .pixelate, startPoint: .zero,
                             endPoint: NSPoint(x: width, y: height), color: .black, strokeWidth: 2)
        ann.censorMode = .pixelate
        ann.sourceImage = gradientSource()
        ann.sourceImageBounds = NSRect(x: 0, y: 0, width: width, height: height)
        ann.bakePixelate()
        let baked = try XCTUnwrap(ann.bakedBlurNSImage)
        // 400 pt / 8 pt = 50 blocks, so 49 color changes, at any screen scale.
        XCTAssertEqual(try colorChanges(in: baked), 49, accuracy: 2)
    }
}
