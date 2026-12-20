import Cocoa
import XCTest

final class ScrambleCensorTests: XCTestCase {

    // MARK: - 1. Zero Interior Information (I(X_interior; Y_output) == 0)

    func testScrambleOutputIsBitIdenticalRegardlessOfInteriorPixels() throws {
        let bounds = NSRect(x: 0, y: 0, width: 120, height: 80)
        // Include fractional coordinates so boundary-straddling pixels are exercised too.
        let secretRect = NSRect(x: 24.25, y: 18.25, width: 64.5, height: 32.5)

        func makeScene(interiorA: CGColor, interiorB: CGColor) -> NSImage {
            let pxW = 240, pxH = 160
            let img = ImageProbe.makeImage(width: pxW, height: pxH) { ctx in
                // Identical neutral light-gray exterior (238, 238, 238)
                let bg = CGFloat(238.0 / 255.0)
                ctx.setFillColor(CGColor(srgbRed: bg, green: bg, blue: bg, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))

                ctx.scaleBy(x: 2, y: 2)
                ctx.setFillColor(interiorA)
                ctx.fill(secretRect)
                ctx.setFillColor(interiorB)
                ctx.fill(NSRect(x: secretRect.minX + 4, y: secretRect.minY + 4,
                                width: secretRect.width * 0.5, height: secretRect.height - 8))
            }
            img.size = bounds.size
            return img
        }

        let sceneMagentaGreen = makeScene(
            interiorA: CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1),
            interiorB: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        )
        let sceneBlackCyan = makeScene(
            interiorA: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1),
            interiorB: CGColor(srgbRed: 0, green: 1, blue: 1, alpha: 1)
        )

        let annA = Annotation(tool: .pixelate,
                              startPoint: secretRect.origin,
                              endPoint: NSPoint(x: secretRect.maxX, y: secretRect.maxY),
                              color: .black, strokeWidth: 2)
        annA.censorMode = .scramble
        annA.randomSeed = 0x4A3B_2C1D
        annA.sourceImage = sceneMagentaGreen
        annA.sourceImageBounds = bounds
        annA.bakePixelate()

        let annB = Annotation(tool: .pixelate,
                              startPoint: secretRect.origin,
                              endPoint: NSPoint(x: secretRect.maxX, y: secretRect.maxY),
                              color: .black, strokeWidth: 2)
        annB.censorMode = .scramble
        annB.randomSeed = 0x4A3B_2C1D
        annB.sourceImage = sceneBlackCyan
        annB.sourceImageBounds = bounds
        annB.bakePixelate()

        let bmpA = try XCTUnwrap(ImageProbe.bitmap(from: try XCTUnwrap(annA.bakedBlurNSImage)))
        let bmpB = try XCTUnwrap(ImageProbe.bitmap(from: try XCTUnwrap(annB.bakedBlurNSImage)))
        let pngA = try XCTUnwrap(bmpA.representation(using: .png, properties: [:]))
        let pngB = try XCTUnwrap(bmpB.representation(using: .png, properties: [:]))

        XCTAssertEqual(pngA, pngB, "interior pixels changed the Scramble output")

        for y in 0..<bmpA.pixelsHigh {
            for x in 0..<bmpA.pixelsWide {
                var px = [0, 0, 0, 0]
                bmpA.getPixel(&px, atX: x, y: y)
                XCTAssertEqual(px[0], px[1], "chromatic leakage in R/G at (\(x), \(y))")
                XCTAssertEqual(px[1], px[2], "chromatic leakage in G/B at (\(x), \(y))")
                XCTAssertEqual(px[3], 255, "Scramble pixel must be opaque at (\(x), \(y))")
            }
        }
    }

    // MARK: - 2. Repeat Rendering Stability & Per-Annotation CSPRNG Entropy

    func testRepeatRenderingAndRebakingAreDeterministicWhileDistinctAnnotationsVary() throws {
        let bounds = NSRect(x: 0, y: 0, width: 120, height: 80)
        let source = ImageProbe.makeImage(width: 120, height: 80) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.97, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        let p0 = NSPoint(x: 16, y: 16)
        let p1 = NSPoint(x: 96, y: 56)

        let first = Annotation(tool: .pixelate, startPoint: p0, endPoint: p1, color: .black, strokeWidth: 2)
        first.censorMode = .scramble
        first.sourceImage = source
        first.sourceImageBounds = bounds
        first.bakePixelate()
        let firstPNG = try pngBytes(of: try XCTUnwrap(first.bakedBlurNSImage))

        // Re-baking the same annotation after clearing its cached image (as happens
        // on mode switches or click-end in OverlayView) must produce the exact same tiles.
        first.bakedBlurNSImage = nil
        first.bakePixelate()
        let rebakedPNG = try pngBytes(of: try XCTUnwrap(first.bakedBlurNSImage))
        XCTAssertEqual(firstPNG, rebakedPNG, "re-baking the same Scramble annotation changed its tiles")

        // Cloning and copyProperties must preserve `randomSeed` and deterministic re-bakes.
        let cloned = first.clone()
        cloned.bakedBlurNSImage = nil
        cloned.sourceImage = source
        cloned.sourceImageBounds = bounds
        cloned.bakePixelate()
        XCTAssertEqual(firstPNG, try pngBytes(of: try XCTUnwrap(cloned.bakedBlurNSImage)))

        let target = Annotation(tool: .pixelate, startPoint: .zero, endPoint: NSPoint(x: 10, y: 10),
                                color: .red, strokeWidth: 1)
        target.copyProperties(from: first)
        target.bakedBlurNSImage = nil
        target.sourceImage = source
        target.sourceImageBounds = bounds
        target.bakePixelate()
        XCTAssertEqual(firstPNG, try pngBytes(of: try XCTUnwrap(target.bakedBlurNSImage)))

        // Two separately created annotations draw independent CSPRNG seeds.
        var sawDifferentPattern = false
        for _ in 0..<4 {
            let other = Annotation(tool: .pixelate, startPoint: p0, endPoint: p1, color: .black, strokeWidth: 2)
            other.censorMode = .scramble
            other.sourceImage = source
            other.sourceImageBounds = bounds
            other.bakePixelate()
            if try pngBytes(of: try XCTUnwrap(other.bakedBlurNSImage)) != firstPNG {
                sawDifferentPattern = true
                break
            }
        }
        XCTAssertTrue(sawDifferentPattern, "distinct Scramble annotations reused the same tile pattern")
    }

    // MARK: - 3. Display-Scale-Invariant 8 pt Mosaic Grid

    func testScrambleBlocksScaleByPointSizeAcrossDisplays() throws {
        let pointW = 400
        let pointH = 40
        for scale in [1, 2] {
            let source = ImageProbe.makeImage(width: pointW * scale, height: pointH * scale) { ctx in
                ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: pointW * scale, height: pointH * scale))
            }
            source.size = NSSize(width: pointW, height: pointH)

            let ann = Annotation(tool: .pixelate, startPoint: .zero,
                                 endPoint: NSPoint(x: pointW, y: pointH), color: .black, strokeWidth: 2)
            ann.censorMode = .scramble
            ann.randomSeed = 77_777
            ann.sourceImage = source
            ann.sourceImageBounds = NSRect(x: 0, y: 0, width: pointW, height: pointH)
            ann.bakePixelate()

            let bitmap = try XCTUnwrap(ImageProbe.bitmap(from: try XCTUnwrap(ann.bakedBlurNSImage)))
            let midY = bitmap.pixelsHigh / 2
            var transitions = 0
            var prev = bitmap.colorAt(x: 0, y: midY)
            for x in 1..<bitmap.pixelsWide {
                let c = bitmap.colorAt(x: x, y: yClamp(midY, bitmap.pixelsHigh))
                if c != prev { transitions += 1 }
                prev = c
            }
            // 400 pt / 8 pt = 50 tiles (up to 49 transitions; a few adjacent random tiles
            // can quantize to the same 8-bit shade, so allow small tolerance).
            XCTAssertGreaterThanOrEqual(transitions, 42, "too few 8 pt tiles at \(scale)×")
            XCTAssertLessThanOrEqual(transitions, 49, "more transitions than 8 pt tiles at \(scale)×")
        }
    }

    // MARK: - 4. Edge Coverage Across Save, Clipboard & Project Re-Export

    @MainActor
    func testScrambleCoversEveryInteriorPixelAcrossExportsAndProjectReopen() throws {
        try withDefaults(["imageFormat": "png", "downscaleRetina": false]) {
            for (scale, margin) in [(1, CGFloat.zero), (2, 0), (1, 0.25), (2, 0.25)] {
                let raw = ImageProbe.makeImage(width: 80 * scale, height: 60 * scale) { ctx in
                    // Neutral gray background (236, 236, 236)
                    let g = CGFloat(236.0 / 255.0)
                    ctx.setFillColor(CGColor(srgbRed: g, green: g, blue: g, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: 80 * scale, height: 60 * scale))
                    // Saturated neon-green secret filling the interior region
                    ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
                    ctx.fill(CGRect(x: 10 * scale, y: 12 * scale, width: 40 * scale, height: 20 * scale))
                }
                raw.size = NSSize(width: 80, height: 60)

                let censor = Annotation(
                    tool: .pixelate,
                    startPoint: NSPoint(x: 10 - margin, y: 12 - margin),
                    endPoint: NSPoint(x: 50 + margin, y: 32 + margin),
                    color: NSColor.black.withAlphaComponent(0.2),
                    strokeWidth: 2
                )
                censor.censorMode = .scramble
                censor.randomSeed = 2026_0583

                func render(_ image: NSImage, _ annotations: [Annotation]) throws -> NSImage {
                    let editor = EditorView(frame: NSRect(origin: .zero, size: image.size))
                    editor.screenshotImage = image
                    editor.applySelection(editor.bounds)
                    editor.setAnnotations(annotations)
                    return try XCTUnwrap(editor.captureSelectedRegion())
                }

                let flat = try render(raw, [censor])
                let snapshot = try MacshotProjectFile.Snapshot(
                    rawImage: raw, flattenedImage: flat, annotations: [censor], editState: nil
                )
                let archive = try MacshotProjectFile.decode(snapshot.encoded())
                guard case .editable(let image, let marks, _) = try MacshotProjectFile.contents(of: archive) else {
                    return XCTFail("expected an editable project")
                }
                XCTAssertEqual(marks.first?.censorMode, .scramble)
                XCTAssertEqual(marks.first?.randomSeed, censor.randomSeed)

                let reopened = try render(image, marks)

                // Also force a fresh re-bake on the reopened annotation (simulating an unbaked
                // reload or in-editor refresh) and verify identical repeat rendering.
                marks.first?.bakedBlurNSImage = nil
                let rebakedAfterReopen = try render(image, marks)

                let savedData = try XCTUnwrap(try ImageEncoder.PreparedImage(flat).encode())
                let reopenedData = try XCTUnwrap(ImageEncoder.encode(reopened))
                let rebakedData = try XCTUnwrap(ImageEncoder.encode(rebakedAfterReopen))

                let prepared = try ImageEncoder.PreparedImage(flat)
                let clipboard = ImageEncoder.clipboardRepresentations(for: prepared, includeConfiguredFormat: false)
                var outputs = clipboard.map { ($0.type.rawValue, $0.data) }
                outputs.append(("saved PNG", savedData))
                outputs.append(("reopened project", reopenedData))
                outputs.append(("re-baked reopened project", rebakedData))

                let refBitmap = try XCTUnwrap(NSBitmapImageRep(data: savedData))

                for (name, data) in outputs {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
                    XCTAssertEqual(bitmap.pixelsWide, 80 * scale)
                    XCTAssertEqual(bitmap.pixelsHigh, 60 * scale)

                    // Uncovered exterior pixel stays neutral light gray
                    let outside = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(outside.redComponent, 0.88)

                    // Every fully covered interior pixel must be 100% opaque, have zero neon-green
                    // bleed-through (R == G == B), and match the initial saved PNG pixel-for-pixel.
                    for y in (60 - 32) * scale..<(60 - 12) * scale {
                        for x in 10 * scale..<50 * scale {
                            var px = [0, 0, 0, 0]
                            var refPx = [0, 0, 0, 0]
                            bitmap.getPixel(&px, atX: x, y: y)
                            refBitmap.getPixel(&refPx, atX: x, y: y)

                            guard px[3] == 255, px[0] == px[1], px[1] == px[2] else {
                                return XCTFail("\(name) at \(scale)× margin=\(margin) leaked pixel \(px) at (\(x), \(y))")
                            }
                            XCTAssertEqual(px, refPx, "\(name) at \(scale)× drifted on repeat render at (\(x), \(y))")
                        }
                    }
                }
            }
        }
    }

    // MARK: - 5. Narrow Horizontal & Vertical Strips (<= 4 pt)

    @MainActor
    func testNarrowHorizontalAndVerticalStripsCoverEverySelectedPixelInExport() throws {
        try withDefaults(["imageFormat": "png", "downscaleRetina": false, "censorMode": CensorMode.scramble.rawValue]) {
            let stripSizes: [NSSize] = [
                NSSize(width: 1, height: 150),
                NSSize(width: 3, height: 150),
                NSSize(width: 4, height: 150),
                NSSize(width: 150, height: 1),
                NSSize(width: 150, height: 3),
                NSSize(width: 150, height: 4),
            ]

            for scale in [1, 2] {
                for size in stripSizes {
                    let canvasW = 200
                    let canvasH = 200
                    let stripRect = NSRect(x: 20, y: 20, width: size.width, height: size.height)

                    let raw = ImageProbe.makeImage(width: canvasW * scale, height: canvasH * scale) { ctx in
                        // Pure white exterior (255, 255, 255)
                        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                        ctx.fill(CGRect(x: 0, y: 0, width: canvasW * scale, height: canvasH * scale))
                        // Neon green secret filling the exact strip
                        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
                        ctx.fill(stripRect)
                    }
                    raw.size = NSSize(width: canvasW, height: canvasH)

                    let editor = EditorView(frame: NSRect(origin: .zero, size: raw.size))
                    editor.screenshotImage = raw
                    editor.applySelection(editor.bounds)

                    // Exercise the real PixelateToolHandler drag-commit flow (`dx > 2 || dy > 2`)
                    let handler = PixelateToolHandler()
                    editor.activeAnnotation = handler.start(at: stripRect.origin, canvas: editor)
                    handler.update(
                        to: NSPoint(x: stripRect.maxX, y: stripRect.maxY),
                        shiftHeld: false,
                        canvas: editor
                    )
                    handler.finish(canvas: editor)

                    XCTAssertEqual(editor.annotations.count, 1, "strip \(size) should commit")
                    XCTAssertNotNil(editor.annotations.first?.bakedBlurNSImage, "strip \(size) should produce a bake")

                    let exported = try XCTUnwrap(editor.captureSelectedRegion())
                    let png = try XCTUnwrap(ImageEncoder.encode(exported))
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))

                    let pxMinX = Int(stripRect.minX) * scale
                    let pxMaxX = Int(stripRect.maxX) * scale
                    let pxMinY = (canvasH - Int(stripRect.maxY)) * scale
                    let pxMaxY = (canvasH - Int(stripRect.minY)) * scale

                    for y in pxMinY..<pxMaxY {
                        for x in pxMinX..<pxMaxX {
                            var px = [0, 0, 0, 0]
                            bitmap.getPixel(&px, atX: x, y: y)
                            // Must be 100% opaque neutral gray (R == G == B) and offset from pure 255 white,
                            // proving zero neon-green [0, 255, 0] secret pixels remained exposed.
                            guard px[3] == 255, px[0] == px[1], px[1] == px[2], px[0] < 255 else {
                                return XCTFail("strip \(size) at \(scale)× exposed pixel \(px) at (\(x), \(y))")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 6. Missing & Unusable Bake Opaque Fallback

    @MainActor
    func testMissingAndUnusableBakeExportsCoverEntireSelectionOpaquely() throws {
        // 1. Direct draw onto transparent canvas (mirrors SolidCensorTests):
        //    nil bake, zero-size bake, fully transparent bake, and partially translucent bake.
        let partialAlphaBake = ImageProbe.makeImage(width: 40, height: 40) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 0.5))
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let unusableBakes: [NSImage?] = [
            nil,
            NSImage(size: .zero),
            NSImage(size: NSSize(width: 40, height: 40)),
            ImageProbe.transparentImage(width: 40, height: 40),
            partialAlphaBake,
        ]

        for badBake in unusableBakes {
            let censor = Annotation(
                tool: .pixelate,
                startPoint: .zero,
                endPoint: NSPoint(x: 40, y: 40),
                color: NSColor.black.withAlphaComponent(0.2),
                strokeWidth: 2
            )
            censor.censorMode = .scramble
            censor.bakedBlurNSImage = badBake

            let rendered = ImageProbe.makeImage(width: 40, height: 40) { ctx in
                let graphics = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = graphics
                censor.draw(in: graphics)
                NSGraphicsContext.restoreGraphicsState()
            }
            let pixel = try XCTUnwrap(ImageProbe.pixelColor(rendered, x: 20, y: 20))
            XCTAssertEqual(pixel.alphaComponent, 1.0, accuracy: 0.001, "unusable bake drew translucently")
        }

        // 2. Full flattened export pipeline (PNG + clipboard + thin strip) when bake is missing (`nil`)
        //    or replaced by a transparent/unusable image right before export.
        try withDefaults(["imageFormat": "png", "downscaleRetina": false]) {
            let cases: [(NSRect, NSImage?)] = [
                (NSRect(x: 10, y: 12, width: 40, height: 20), nil),
                (NSRect(x: 10, y: 12, width: 40, height: 20), ImageProbe.transparentImage(width: 40, height: 20)),
                (NSRect(x: 10, y: 12, width: 40, height: 20), partialAlphaBake),
                (NSRect(x: 18, y: 6, width: 3, height: 48), nil),
                (NSRect(x: 8, y: 24, width: 64, height: 4), nil),
            ]

            for scale in [1, 2] {
                let raw = ImageProbe.solidImage(
                    width: 80 * scale,
                    height: 60 * scale,
                    color: CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
                )
                raw.size = NSSize(width: 80, height: 60)

                for (rect, forcedBake) in cases {
                    let editor = EditorView(frame: NSRect(origin: .zero, size: raw.size))
                    editor.screenshotImage = raw
                    editor.applySelection(editor.bounds)

                    let censor = Annotation(
                        tool: .pixelate,
                        startPoint: rect.origin,
                        endPoint: NSPoint(x: rect.maxX, y: rect.maxY),
                        color: NSColor.white.withAlphaComponent(0.15),
                        strokeWidth: 2
                    )
                    censor.censorMode = .scramble
                    // Assign directly to `editor.annotations` (bypassing `setAnnotations` auto-baking)
                    // and clear `sourceImage` so export runs genuinely without a usable bake.
                    censor.sourceImage = nil
                    censor.bakedBlurNSImage = forcedBake
                    editor.annotations = [censor]
                    editor.cachedCompositedImage = nil

                    let flat = try XCTUnwrap(editor.captureSelectedRegion())
                    let prepared = try ImageEncoder.PreparedImage(flat)
                    var outputs = ImageEncoder.clipboardRepresentations(for: prepared, includeConfiguredFormat: false)
                        .map { ($0.type.rawValue, $0.data) }
                    outputs.append(("saved PNG", try XCTUnwrap(prepared.encode())))

                    for (name, data) in outputs {
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
                        // Uncovered pixel stays neon green
                        let outside = try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)?.usingColorSpace(.sRGB))
                        XCTAssertGreaterThan(outside.greenComponent, 0.9)

                        let pxMinX = Int(rect.minX) * scale
                        let pxMaxX = Int(rect.maxX) * scale
                        let pxMinY = (60 - Int(rect.maxY)) * scale
                        let pxMaxY = (60 - Int(rect.minY)) * scale

                        for y in pxMinY..<pxMaxY {
                            for x in pxMinX..<pxMaxX {
                                let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                                guard c.alphaComponent == 1, c.greenComponent < 0.25 else {
                                    return XCTFail("\(name) missing/unusable bake for \(rect) at \(scale)× exposed (\(x), \(y)): \(c)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 7. Screenshot-Edge & Full-Canvas Censors

    func testScreenshotEdgeAndFullCanvasCensorsDoNotBleedOutOfBoundsBlack() throws {
        let bounds = NSRect(x: 0, y: 0, width: 80, height: 60)
        let whiteWithRedSecrets = ImageProbe.makeImage(width: 160, height: 120) { ctx in
            let w = CGFloat(248.0 / 255.0)
            ctx.setFillColor(CGColor(srgbRed: w, green: w, blue: w, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 80, width: 72, height: 40))
        }
        whiteWithRedSecrets.size = bounds.size

        let corner = Annotation(tool: .pixelate, startPoint: NSPoint(x: 0, y: 40),
                                endPoint: NSPoint(x: 36, y: 60), color: .black, strokeWidth: 2)
        corner.censorMode = .scramble
        corner.randomSeed = 12_345
        corner.sourceImage = whiteWithRedSecrets
        corner.sourceImageBounds = bounds
        corner.bakePixelate()

        let cornerBmp = try XCTUnwrap(ImageProbe.bitmap(from: try XCTUnwrap(corner.bakedBlurNSImage)))
        for y in 0..<cornerBmp.pixelsHigh {
            for x in 0..<cornerBmp.pixelsWide {
                var px = [0, 0, 0, 0]
                cornerBmp.getPixel(&px, atX: x, y: y)
                XCTAssertEqual(px[3], 255)
                XCTAssertEqual(px[0], px[1], "red secret leaked at (\(x), \(y))")
                XCTAssertEqual(px[1], px[2], "red secret leaked at (\(x), \(y))")
                XCTAssertGreaterThan(px[0], 130, "out-of-bounds black bled into corner censor at (\(x), \(y))")
            }
        }

        let full = Annotation(tool: .pixelate, startPoint: .zero,
                              endPoint: NSPoint(x: 80, y: 60), color: .black, strokeWidth: 2)
        full.censorMode = .scramble
        full.randomSeed = 67_890
        full.sourceImage = whiteWithRedSecrets
        full.sourceImageBounds = bounds
        full.bakePixelate()
        let fullBmp = try XCTUnwrap(ImageProbe.bitmap(from: try XCTUnwrap(full.bakedBlurNSImage)))
        var sample = [0, 0, 0, 0]
        fullBmp.getPixel(&sample, atX: 10, y: 10)
        XCTAssertEqual(sample[3], 255)
        XCTAssertEqual(sample[0], sample[1])
        XCTAssertGreaterThan(sample[0], 60)
    }

    // MARK: - 8. Compatibility With Older & Newer Projects

    @MainActor
    func testCompatibilityWithOlderAndNewerProjects() throws {
        let legacyJSON = Data("""
        [{"tool":\(AnnotationTool.pixelate.rawValue),"startX":10,"startY":12,"endX":50,"endY":32,"colorRGBA":[0,0,0,1],"strokeWidth":2}]
        """.utf8)
        let legacyDecoded = try XCTUnwrap(AnnotationSerializer.decode(legacyJSON)?.first)
        XCTAssertEqual(legacyDecoded.censorMode, .pixelate)
        XCTAssertNotEqual(legacyDecoded.randomSeed, 0)

        XCTAssertEqual(CensorMode(rawValue: 0), .pixelate)
        XCTAssertEqual(CensorMode(rawValue: 1), .blur)
        XCTAssertEqual(CensorMode(rawValue: 2), .solid)
        XCTAssertEqual(CensorMode(rawValue: 3), .erase)
        XCTAssertEqual(CensorMode(rawValue: 4), .scramble)

        let raw = ImageProbe.makeImage(width: 160, height: 120) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 20, y: 24, width: 80, height: 40))
        }
        raw.size = NSSize(width: 80, height: 60)

        let oldProject = try MacshotProjectFile.Snapshot(
            rawImage: raw, flattenedImage: nil, annotations: [legacyDecoded], editState: nil
        )
        guard case .editable(let loadedImg, let loadedMarks, _) =
                try MacshotProjectFile.contents(of: try MacshotProjectFile.decode(oldProject.encoded())) else {
            return XCTFail("expected editable legacy project")
        }
        let editor = EditorView(frame: NSRect(origin: .zero, size: loadedImg.size))
        editor.screenshotImage = loadedImg
        editor.applySelection(editor.bounds)
        editor.setAnnotations(loadedMarks)

        let upgraded = try XCTUnwrap(loadedMarks.first)
        upgraded.censorMode = .scramble
        upgraded.bakedBlurNSImage = nil
        upgraded.bakePixelate()
        let exported = try XCTUnwrap(editor.captureSelectedRegion())
        let exportedBmp = try XCTUnwrap(ImageProbe.bitmap(from: exported))
        var midPx = [0, 0, 0, 0]
        exportedBmp.getPixel(&midPx, atX: 60, y: 76)
        XCTAssertEqual(midPx[0], midPx[1], "upgraded Scramble censor leaked magenta interior")
        XCTAssertEqual(midPx[3], 255)

        let encodedScramble = try XCTUnwrap(AnnotationSerializer.encode([upgraded]))
        let roundTripped = try XCTUnwrap(AnnotationSerializer.decode(encodedScramble)?.first)
        XCTAssertNotNil(roundTripped.bakedBlurNSImage, "Scramble must persist bakedBlurPNG for older builds")
        roundTripped.censorMode = .pixelate
        let fallbackEditor = EditorView(frame: NSRect(origin: .zero, size: raw.size))
        fallbackEditor.screenshotImage = raw
        fallbackEditor.applySelection(fallbackEditor.bounds)
        fallbackEditor.setAnnotations([roundTripped])
        let fallbackExport = try XCTUnwrap(fallbackEditor.captureSelectedRegion())
        let fallbackBmp = try XCTUnwrap(ImageProbe.bitmap(from: fallbackExport))
        var fallbackPx = [0, 0, 0, 0]
        fallbackBmp.getPixel(&fallbackPx, atX: 60, y: 76)
        XCTAssertEqual(fallbackPx[0], fallbackPx[1], "older build fallback lost baked Scramble cover")
    }

    // MARK: - 9. Fractional Origins at 1x & 2x (With and Without Bake)

    @MainActor
    func testFractionalOriginsCoverPartiallyTouchedPixelsIdenticallyAt1xAnd2x() throws {
        try withDefaults(["imageFormat": "png", "downscaleRetina": false, "censorMode": CensorMode.scramble.rawValue]) {
            // 1. Exact reproduction of the 900x650 probe: 4x150 strip at (300, 250) varied
            //    between black and white, drag from (300.25, 250) to (304.25, 400) with seed 1324,
            //    verified at both 1x and 2x, with a bake and without a bake.
            for scale in [1, 2] {
                let canvasW = 900
                let canvasH = 650
                let stripRect = NSRect(x: 300, y: 250, width: 4, height: 150)
                let dragStart = NSPoint(x: 300.25, y: 250)
                let dragEnd = NSPoint(x: 304.25, y: 400)

                func makeCanvas(stripWhite: CGFloat) -> NSImage {
                    let img = ImageProbe.makeImage(width: canvasW * scale, height: canvasH * scale) { ctx in
                        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                        ctx.fill(CGRect(x: 0, y: 0, width: canvasW * scale, height: canvasH * scale))
                        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                        ctx.setFillColor(CGColor(srgbRed: stripWhite, green: stripWhite, blue: stripWhite, alpha: 1))
                        ctx.fill(stripRect)
                    }
                    img.size = NSSize(width: canvasW, height: canvasH)
                    return img
                }

                let blackStripCanvas = makeCanvas(stripWhite: 0)
                let whiteStripCanvas = makeCanvas(stripWhite: 1)

                @MainActor
                func exportDrag(on canvas: NSImage, keepBake: Bool) throws -> NSBitmapImageRep {
                    let editor = EditorView(frame: NSRect(origin: .zero, size: canvas.size))
                    editor.screenshotImage = canvas
                    editor.applySelection(editor.bounds)

                    let handler = PixelateToolHandler()
                    let active = handler.start(at: dragStart, canvas: editor)
                    active?.randomSeed = 1324
                    editor.activeAnnotation = active
                    handler.update(to: dragEnd, shiftHeld: false, canvas: editor)
                    handler.finish(canvas: editor)

                    let committed = try XCTUnwrap(editor.annotations.first)
                    committed.randomSeed = 1324
                    if keepBake {
                        committed.bakedBlurNSImage = nil
                        committed.sourceImage = canvas
                        committed.sourceImageBounds = editor.bounds
                        committed.bakePixelate()
                        committed.sourceImage = nil
                    } else {
                        committed.sourceImage = nil
                        committed.bakedBlurNSImage = nil
                    }
                    editor.cachedCompositedImage = nil

                    let flat = try XCTUnwrap(editor.captureSelectedRegion())
                    let png = try XCTUnwrap(ImageEncoder.encode(flat))
                    return try XCTUnwrap(NSBitmapImageRep(data: png))
                }

                for keepBake in [true, false] {
                    let bmpBlack = try exportDrag(on: blackStripCanvas, keepBake: keepBake)
                    let bmpWhite = try exportDrag(on: whiteStripCanvas, keepBake: keepBake)

                    // Every touched pixel across x in [300.0, 304.25] (including pixel (300, 325))
                    // must be 100% opaque and identical between the black-strip and white-strip sources.
                    let touchedMinX = Int(floor(dragStart.x * CGFloat(scale)))
                    let touchedMaxX = Int(ceil(dragEnd.x * CGFloat(scale)))
                    let touchedMinYTop = (canvasH - Int(dragEnd.y)) * scale
                    let touchedMaxYTop = (canvasH - Int(dragStart.y)) * scale

                    for y in touchedMinYTop..<touchedMaxYTop {
                        for x in touchedMinX..<touchedMaxX {
                            var pxB = [0, 0, 0, 0]
                            var pxW = [0, 0, 0, 0]
                            bmpBlack.getPixel(&pxB, atX: x, y: y)
                            bmpWhite.getPixel(&pxW, atX: x, y: y)
                            guard pxB == pxW, pxB[3] == 255, pxB[0] < 255 else {
                                return XCTFail("scale=\(scale)x keepBake=\(keepBake) pixel (\(x),\(y)) differed: black=\(pxB) vs white=\(pxW)")
                            }
                        }
                    }
                }
            }

            // 2. Sweep fractional X/Y origins (.125, .25, .5, .75, .85) on both vertical and
            //    horizontal strips at 1x and 2x when the secret fills every touched destination pixel.
            let fractionalDrags: [NSRect] = [
                NSRect(x: 40.25, y: 30.25, width: 4.0, height: 60.5),
                NSRect(x: 40.85, y: 30.75, width: 3.4, height: 60.25),
                NSRect(x: 40.125, y: 30.625, width: 60.5, height: 3.5),
            ]
            for scale in [1, 2] {
                let s = CGFloat(scale)
                let canvasSize = NSSize(width: 140, height: 120)
                for dragRect in fractionalDrags {
                    let touchedSecretRect = NSRect(
                        x: floor(dragRect.minX * s) / s,
                        y: floor(dragRect.minY * s) / s,
                        width: (ceil(dragRect.maxX * s) - floor(dragRect.minX * s)) / s,
                        height: (ceil(dragRect.maxY * s) - floor(dragRect.minY * s)) / s
                    )

                    func buildSource(secretColor: CGColor) -> NSImage {
                        let img = ImageProbe.makeImage(width: Int(canvasSize.width) * scale,
                                                       height: Int(canvasSize.height) * scale) { ctx in
                            ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 0,
                                            width: Int(canvasSize.width) * scale,
                                            height: Int(canvasSize.height) * scale))
                            ctx.scaleBy(x: s, y: s)
                            ctx.setFillColor(secretColor)
                            ctx.fill(touchedSecretRect)
                        }
                        img.size = canvasSize
                        return img
                    }

                    let srcDark = buildSource(secretColor: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                    let srcNeon = buildSource(secretColor: CGColor(srgbRed: 1, green: 0, blue: 0.8, alpha: 1))

                    for keepBake in [true, false] {
                        @MainActor
                        func renderExport(_ src: NSImage) throws -> Data {
                            let editor = EditorView(frame: NSRect(origin: .zero, size: canvasSize))
                            editor.screenshotImage = src
                            editor.applySelection(editor.bounds)

                            let ann = Annotation(
                                tool: .pixelate,
                                startPoint: dragRect.origin,
                                endPoint: NSPoint(x: dragRect.maxX, y: dragRect.maxY),
                                color: .black,
                                strokeWidth: 2
                            )
                            ann.censorMode = .scramble
                            ann.randomSeed = 98_765
                            if keepBake {
                                ann.sourceImage = src
                                ann.sourceImageBounds = editor.bounds
                                ann.bakePixelate()
                                ann.sourceImage = nil
                            } else {
                                ann.bakedBlurNSImage = nil
                            }
                            editor.annotations = [ann]
                            editor.cachedCompositedImage = nil
                            let flat = try XCTUnwrap(editor.captureSelectedRegion())
                            return try XCTUnwrap(ImageEncoder.encode(flat))
                        }

                        let pngDark = try renderExport(srcDark)
                        let pngNeon = try renderExport(srcNeon)
                        XCTAssertEqual(
                            pngDark,
                            pngNeon,
                            "fractional drag \(dragRect) at \(scale)x (keepBake=\(keepBake)) leaked edge pixels"
                        )
                    }
                }
            }
        }
    }

    // MARK: - 10. Per-Bake Validation Cache & Invalidation

    func testBakeOpacityValidationRunsOncePerBakeAndInvalidatesWhenImageChanges() throws {
        let bounds = NSRect(x: 0, y: 0, width: 80, height: 60)
        let source = ImageProbe.makeImage(width: 160, height: 120) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        source.size = bounds.size

        let censor = Annotation(
            tool: .pixelate,
            startPoint: NSPoint(x: 10, y: 10),
            endPoint: NSPoint(x: 70, y: 50),
            color: .black,
            strokeWidth: 2
        )
        censor.censorMode = .scramble
        censor.randomSeed = 42_424
        censor.sourceImage = source
        censor.sourceImageBounds = bounds
        censor.bakePixelate()

        XCTAssertEqual(censor.scrambleBakeValidationCount, 1, "bakePixelate should validate once")

        func drawOnce() -> NSImage {
            ImageProbe.makeImage(width: 80, height: 60) { ctx in
                ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                censor.draw(in: nsCtx)
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        // 20 consecutive redraws must reuse the cached validation without re-scanning the bitmap.
        var lastDraw = drawOnce()
        for _ in 0..<19 {
            lastDraw = drawOnce()
        }
        XCTAssertEqual(censor.scrambleBakeValidationCount, 1, "redraws must not re-validate unchanged bake")
        let validSample = try XCTUnwrap(ImageProbe.pixelColor(lastDraw, x: 40, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(validSample.redComponent, 0.5, "expected light-gray Scramble tile")

        // Replacing `bakedBlurNSImage` with a translucent image must invalidate the cache,
        // reject the bad bake once, and draw the opaque dark fallback across repeat redraws.
        let translucent = ImageProbe.makeImage(width: 60, height: 40) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.4))
            ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
        }
        censor.bakedBlurNSImage = translucent
        let fallbackDraw = drawOnce()
        _ = drawOnce()
        _ = drawOnce()
        XCTAssertEqual(censor.scrambleBakeValidationCount, 2, "invalidated cache should validate new image once")
        let fallbackSample = try XCTUnwrap(ImageProbe.pixelColor(fallbackDraw, x: 40, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertEqual(fallbackSample.alphaComponent, 1.0, accuracy: 0.001)
        XCTAssertLessThan(fallbackSample.redComponent, 0.25, "translucent bake must fall back to dark opaque fill")
        XCTAssertLessThan(fallbackSample.greenComponent, 0.25, "underlying green must not bleed through")

        // Replacing with a fresh opaque image must invalidate the negative cache and draw the new opaque image.
        let customOpaque = ImageProbe.solidImage(
            width: 60,
            height: 40,
            color: CGColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1)
        )
        censor.bakedBlurNSImage = customOpaque
        let recoveredDraw = drawOnce()
        _ = drawOnce()
        XCTAssertEqual(censor.scrambleBakeValidationCount, 3)
        let recoveredSample = try XCTUnwrap(ImageProbe.pixelColor(recoveredDraw, x: 40, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(recoveredSample.redComponent, 0.7)

        // Clearing to nil must immediately invalidate and draw opaque fallback without extra bitmap scans.
        censor.bakedBlurNSImage = nil
        let nilDraw = drawOnce()
        XCTAssertEqual(censor.scrambleBakeValidationCount, 3)
        let nilSample = try XCTUnwrap(ImageProbe.pixelColor(nilDraw, x: 40, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(nilSample.greenComponent, 0.25)
    }

    // MARK: - Helpers

    private func pngBytes(of image: NSImage) throws -> Data {
        let bmp = try XCTUnwrap(ImageProbe.bitmap(from: image))
        return try XCTUnwrap(bmp.representation(using: .png, properties: [:]))
    }

    private func yClamp(_ y: Int, _ h: Int) -> Int {
        max(0, min(h - 1, y))
    }
}
