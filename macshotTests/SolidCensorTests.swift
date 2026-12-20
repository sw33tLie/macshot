import Cocoa
import XCTest

final class SolidCensorTests: XCTestCase {
    func testSolidCensorDoesNotExposePixelsThroughTranslucentSwatch() throws {
        let censor = Annotation(tool: .pixelate, startPoint: .zero, endPoint: NSPoint(x: 40, y: 40),
                                color: NSColor.black.withAlphaComponent(0.2), strokeWidth: 2)
        censor.censorMode = .solid
        let legacy = ImageProbe.makeImage(width: 40, height: 40) { _ in }
        for baked in [nil, legacy] {
            censor.bakedBlurNSImage = baked
            let rendered = ImageProbe.makeImage(width: 40, height: 40) { context in
                let graphics = NSGraphicsContext(cgContext: context, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = graphics
                censor.draw(in: graphics)
                NSGraphicsContext.restoreGraphicsState()
            }
            let pixel = try XCTUnwrap(ImageProbe.pixelColor(rendered, x: 20, y: 20))
            XCTAssertEqual(pixel.alphaComponent, 1, accuracy: 0.001)
        }
        censor.bakedBlurNSImage = nil
        censor.bakePixelate()
        let image = try XCTUnwrap(censor.bakedBlurNSImage)
        let color = try XCTUnwrap(ImageProbe.pixelColor(image, x: 20, y: 20))
        XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.001)
    }
}
