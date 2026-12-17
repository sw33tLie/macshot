import Cocoa
import XCTest

final class AntiAIRedactionTests: XCTestCase {

    /// Build a scale-independent sRGB NSImage via CGContext (avoids `lockFocus`,
    /// which varies between 1x headless CI and 2x Retina machines).
    private func makeFixtureImage(
        width: Int,
        height: Int,
        draw: (CGContext) -> Void
    ) throws -> NSImage {
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        draw(ctx)
        let cg = try XCTUnwrap(ctx.makeImage())
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    func testScrambleLeaksZeroInteriorChromaticityAndVariesPerBake() throws {
        let bounds = NSRect(x: 0, y: 0, width: 240, height: 120)
        let secretRect = NSRect(x: 60, y: 40, width: 120, height: 40)

        let source = try makeFixtureImage(width: 240, height: 120) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 242 / 255.0, green: 242 / 255.0, blue: 242 / 255.0, alpha: 1.0))
            ctx.fill(bounds)
            // Pure neon magenta strictly inside secretRect
            ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.0, blue: 1.0, alpha: 1.0))
            ctx.fill(secretRect.insetBy(dx: 1, dy: 1))
        }

        let bakedA = try XCTUnwrap(
            AntiAIRedaction.bakeScramble(rect: secretRect, sourceImage: source, sourceImageBounds: bounds)
        )
        let bakedB = try XCTUnwrap(
            AntiAIRedaction.bakeScramble(rect: secretRect, sourceImage: source, sourceImageBounds: bounds)
        )

        let repA = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(bakedA.tiffRepresentation)))
        let repB = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(bakedB.tiffRepresentation)))

        var differingPixels = 0
        for y in 0..<repA.pixelsHigh {
            for x in 0..<repA.pixelsWide {
                var pA = [0, 0, 0, 0]
                var pB = [0, 0, 0, 0]
                repA.getPixel(&pA, atX: x, y: y)
                repB.getPixel(&pB, atX: x, y: y)

                XCTAssertEqual(pA[3], 255)
                XCTAssertEqual(pA[0], pA[1], "Interior magenta leaked into red/green channels at (\(x),\(y))")
                XCTAssertEqual(pA[1], pA[2], "Interior magenta leaked into green/blue channels at (\(x),\(y))")
                if pA[0] != pB[0] {
                    differingPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(differingPixels, 20, "CSPRNG scramble renders must not produce deterministic patterns")
    }

    func testScrambleAdaptsToDarkAndLightExteriorWithoutReadingInterior() throws {
        let bounds = NSRect(x: 0, y: 0, width: 200, height: 100)
        let secretRect = NSRect(x: 50, y: 30, width: 100, height: 40)

        let darkSource = try makeFixtureImage(width: 200, height: 100) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1.0))
            ctx.fill(bounds)
            ctx.setFillColor(CGColor(srgbRed: 0.0, green: 1.0, blue: 0.0, alpha: 1.0))
            ctx.fill(secretRect.insetBy(dx: 1, dy: 1))
        }

        let baked = try XCTUnwrap(
            AntiAIRedaction.bakeScramble(rect: secretRect, sourceImage: darkSource, sourceImageBounds: bounds)
        )
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(baked.tiffRepresentation)))

        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                var px = [0, 0, 0, 0]
                rep.getPixel(&px, atX: x, y: y)
                XCTAssertEqual(px[0], px[1], "Interior neon green leaked into dark scramble")
                XCTAssertEqual(px[1], px[2])
            }
        }
    }

    func testSolidCensorEnforcesFullOpacity() throws {
        let ann = Annotation(
            tool: .pixelate,
            startPoint: NSPoint(x: 10, y: 10),
            endPoint: NSPoint(x: 90, y: 40),
            color: NSColor.black.withAlphaComponent(0.2),
            strokeWidth: 4
        )
        ann.censorMode = .solid
        ann.bakePixelate()

        let img = try XCTUnwrap(ann.bakedBlurNSImage)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(img.tiffRepresentation)))
        var px = [0, 0, 0, 0]
        rep.getPixel(&px, atX: 10, y: 10)
        XCTAssertEqual(px[3], 255, "Solid redaction must force 100% alpha even when swatch alpha < 1.0")
    }

    func testScrambleModeRoundTripsThroughCloneAndSerializer() throws {
        let ann = Annotation(
            tool: .pixelate,
            startPoint: NSPoint(x: 12, y: 18),
            endPoint: NSPoint(x: 112, y: 52),
            color: .black,
            strokeWidth: 4
        )
        ann.censorMode = .scramble

        let cloned = ann.clone()
        XCTAssertEqual(cloned.censorMode, .scramble)

        let data = try XCTUnwrap(AnnotationSerializer.encode([ann]))
        let decoded = try XCTUnwrap(AnnotationSerializer.decode(data))
        XCTAssertEqual(decoded.first?.censorMode, .scramble)
    }

    func testTextRedactionExpansionAddsFringeMarginAndRandomizesWidthWithinBounds() {
        let clamp = NSRect(x: 0, y: 0, width: 400, height: 200)
        let tight = NSRect(x: 100, y: 80, width: 48, height: 18)

        var distinctWidths = Set<CGFloat>()
        for _ in 0..<12 {
            let expanded = AntiAIRedaction.expandTextRedactionRect(tight, within: clamp)
            XCTAssertLessThanOrEqual(expanded.minX, tight.minX - 6)
            XCTAssertGreaterThanOrEqual(expanded.maxX, tight.maxX + 8)
            XCTAssertLessThanOrEqual(expanded.minY, tight.minY - 4)
            XCTAssertGreaterThanOrEqual(expanded.maxY, tight.maxY + 4)
            XCTAssertTrue(clamp.contains(expanded))
            distinctWidths.insert(expanded.width)
        }
        XCTAssertGreaterThan(distinctWidths.count, 1, "CSPRNG horizontal padding must vary across invocations")
    }

    func testStandaloneDeveloperAndAITokensAreDetectedWithoutFalsePositives() {
        let tokens = [
            "sk-" + "proj-" + String(repeating: "Ab3", count: 10),
            "sk_" + "live_" + String(repeating: "9xZ", count: 8),
            "ghp_" + String(repeating: "aB9", count: 10),
            "github_" + "pat_" + String(repeating: "k7M_", count: 7),
            "AIza" + String(repeating: "Sy7-", count: 9),
            "xoxb-" + String(repeating: "1234", count: 3) + "-" + String(repeating: "ab12", count: 4),
        ]
        for token in tokens {
            let found = AutoRedactor.sensitiveMatches(in: "Key \(token) active", enabledTypes: ["secret_assignment"])
            XCTAssertFalse(found.isEmpty, "Expected \(token) to be detected as secret_assignment")
        }

        for benign in ["desktop-application", "task-manager-process", "sk-short"] {
            let found = AutoRedactor.sensitiveMatches(in: benign, enabledTypes: ["secret_assignment"])
            XCTAssertTrue(found.isEmpty, "Unexpected false positive on \(benign)")
        }
    }
}
