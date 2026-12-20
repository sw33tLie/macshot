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

    @MainActor
    func testSolidCensorCoversEveryInteriorPixelAfterExportAndProjectReopen() throws {
        try withDefaults(["imageFormat": "png", "downscaleRetina": false]) {
            // Include fractional edges. The checked rectangle below contains only
            // fully covered pixels, excluding partially covered edge samples.
            for (scale, margin) in [(1, CGFloat.zero), (2, 0), (1, 0.25), (2, 0.25)] {
                let raw = ImageProbe.solidImage(width: 80 * scale, height: 60 * scale)
                raw.size = NSSize(width: 80, height: 60)
                let censor = Annotation(tool: .pixelate, startPoint: NSPoint(x: 10 - margin, y: 12 - margin),
                    endPoint: NSPoint(x: 50 + margin, y: 32 + margin), color: NSColor.black.withAlphaComponent(0.2), strokeWidth: 2)
                censor.censorMode = .solid
                censor.bakePixelate()

                func render(_ image: NSImage, _ annotations: [Annotation]) throws -> NSImage {
                    let editor = EditorView(frame: NSRect(origin: .zero, size: image.size))
                    editor.screenshotImage = image
                    editor.applySelection(editor.bounds)
                    editor.setAnnotations(annotations)
                    return try XCTUnwrap(editor.captureSelectedRegion())
                }

                let flat = try render(raw, [censor])
                let snapshot = try MacshotProjectFile.Snapshot(rawImage: raw, flattenedImage: flat,
                    annotations: [censor], editState: nil)
                let archive = try MacshotProjectFile.decode(snapshot.encoded())
                guard case .editable(let image, let marks, _) = try MacshotProjectFile.contents(of: archive)
                else { return XCTFail("expected an editable project") }
                let reopened = try render(image, marks)
                let prepared = try ImageEncoder.PreparedImage(flat)
                let clipboard = ImageEncoder.clipboardRepresentations(for: prepared, includeConfiguredFormat: false)
                XCTAssertEqual(clipboard.map(\.type), [.png, .tiff])
                var outputs = clipboard.map { ($0.type.rawValue, $0.data) }
                outputs.append(("saved PNG", try XCTUnwrap(prepared.encode())))
                outputs.append(("reopened project", try XCTUnwrap(ImageEncoder.encode(reopened))))
                for (name, data) in outputs {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
                    XCTAssertEqual(bitmap.pixelsWide, 80 * scale)
                    XCTAssertEqual(bitmap.pixelsHigh, 60 * scale)
                    let outside = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(outside.redComponent, 0.9, "uncovered pixels must remain visible")
                    // Bitmap rows run from the top. Annotation coordinates start at the bottom.
                    for y in (60 - 32) * scale..<(60 - 12) * scale {
                        for x in 10 * scale..<50 * scale {
                            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                            guard color.alphaComponent == 1,
                                  max(color.redComponent, color.greenComponent, color.blueComponent) < 0.01
                            else { return XCTFail("\(name) at \(scale)× exposes pixel (\(x), \(y))") }
                        }
                    }
                }
            }
        }
    }
}
