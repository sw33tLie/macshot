import Cocoa
import Testing

/// A window snap exports the window's own capture: transparent outside its
/// rounded corners, with its system shadow (#365, #335, #300). ScreenCaptureKit
/// needs Screen Recording, so these drive everything after the capture with a
/// synthetic one.
@MainActor
struct WindowShadowCaptureTests {

    static let windowColor = CGColor(srgbRed: 0.1, green: 0.6, blue: 0.9, alpha: 1)
    static let windowPixelSize = CGSize(width: 38, height: 26)
    /// How far the fixture's shadow reaches: deeper below, like macOS draws it.
    static let insets = WindowShadowInsets(top: 6, left: 6, bottom: 12, right: 6)

    /// A 60 × 50 px stand-in for a padded, shadowed ScreenCaptureKit capture.
    /// Drawn bottom-left origin: a 40%-black shadow at (2, 2, 50, 44) under an
    /// opaque window with rounded corners at (8, 14, 38, 26). In image rows
    /// (top-left origin) that is a shadow at (2, 4, 50, 44) and a window at
    /// (8, 10, 38, 26).
    static func paddedCapture(windowAlpha: CGFloat = 1) -> CGImage {
        let image = ImageProbe.makeImage(width: 60, height: 50) { context in
            context.setFillColor(CGColor(gray: 0, alpha: 0.4))
            context.fill(CGRect(x: 2, y: 2, width: 50, height: 44))
            context.setFillColor(windowColor.copy(alpha: windowAlpha)!)
            context.addPath(CGPath(
                roundedRect: CGRect(x: 8, y: 14, width: 38, height: 26),
                cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }

    /// The fixture as `captureWindow` hands it over: trimmed to the shadow.
    static func isolatedCapture() throws -> CGImage {
        try #require(WindowShadowGeometry.isolateWindow(
            in: paddedCapture(), windowPixelSize: windowPixelSize)).image
    }

    /// A window captured without its shadow: transparent past rounded corners.
    static func shadowlessCapture() -> CGImage {
        ImageProbe.makeImage(width: 38, height: 26) { context in
            context.setFillColor(windowColor)
            context.addPath(CGPath(
                roundedRect: CGRect(x: 0, y: 0, width: 38, height: 26),
                cornerWidth: 6, cornerHeight: 6, transform: nil))
            context.fillPath()
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }

    static func isWindowColor(_ color: NSColor?) -> Bool {
        guard let color else { return false }
        return abs(color.redComponent - 0.1) < 0.03 && abs(color.greenComponent - 0.6) < 0.03
            && abs(color.blueComponent - 0.9) < 0.03 && color.alphaComponent > 0.98
    }

    // MARK: - Locating the window

    @Test func alphaBoundsSeparateTheShadowFromTheOpaqueWindow() throws {
        let bounds = try #require(WindowShadowGeometry.alphaBounds(of: Self.paddedCapture()))
        #expect(bounds.visible == CGRect(x: 2, y: 4, width: 50, height: 44))
        #expect(bounds.opaque == CGRect(x: 8, y: 10, width: 38, height: 26))
    }

    @Test func isolatingTrimsTheCanvasAndMeasuresTheShadow() throws {
        let isolated = try #require(WindowShadowGeometry.isolateWindow(
            in: Self.paddedCapture(), windowPixelSize: Self.windowPixelSize))
        #expect(isolated.image.width == 50)
        #expect(isolated.image.height == 44)
        #expect(isolated.insets == Self.insets)
        // The editor reads the same geometry back from the trimmed pixels.
        #expect(WindowShadowGeometry.shadowInsets(of: isolated.image) == Self.insets)
    }

    @Test func aWindowItCannotLocateIsRejected() {
        // Opaque pixels narrower than the window: ScreenCaptureKit scaled it down.
        #expect(WindowShadowGeometry.isolateWindow(
            in: Self.paddedCapture(), windowPixelSize: CGSize(width: 44, height: 26)) == nil)
        // A translucent window has no fully opaque edge to find.
        #expect(WindowShadowGeometry.isolateWindow(
            in: Self.paddedCapture(windowAlpha: 0.9), windowPixelSize: Self.windowPixelSize) == nil)
    }

    @Test func onlyAShadowCountsAsShadowInsets() {
        let opaque = ImageProbe.solidImage(width: 20, height: 10)
            .cgImage(forProposedRect: nil, context: nil, hints: nil)!
        #expect(WindowShadowGeometry.shadowInsets(of: opaque) == nil)
        #expect(WindowShadowGeometry.shadowInsets(of: Self.shadowlessCapture()) == nil)
    }

    @Test func aWindowCaptureIsShapedAndAScreenshotIsNot() throws {
        #expect(WindowShadowGeometry.shape(of: try Self.isolatedCapture())
            == WindowShadowGeometry.Shape(shadowInsets: Self.insets))
        #expect(WindowShadowGeometry.shape(of: Self.shadowlessCapture())
            == WindowShadowGeometry.Shape(shadowInsets: nil))
        let screenshot = ImageProbe.solidImage(width: 20, height: 10)
        #expect(WindowShadowGeometry.shape(of: screenshot) == nil)
        // Points, not pixels, for a 2x capture.
        let retina = NSImage(cgImage: try Self.isolatedCapture(), size: NSSize(width: 25, height: 22))
        #expect(WindowShadowGeometry.shape(of: retina)?.shadowInsets
            == WindowShadowInsets(top: 3, left: 3, bottom: 6, right: 3))
    }

    @Test func insetsFollowAppKitOrientation() {
        let frame = CGRect(x: 40, y: 30, width: 38, height: 26)
        #expect(Self.insets.outset(frame) == CGRect(x: 34, y: 18, width: 50, height: 44))
        #expect(Self.insets.inset(Self.insets.outset(frame)) == frame)
    }

    // MARK: - Beautify

    @Test func beautifyCentersTheWindowAndAddsNoShadowOfItsOwn() throws {
        let image = NSImage(cgImage: try Self.isolatedCapture(), size: NSSize(width: 50, height: 44))
        var config = BeautifyConfig()
        config.isWindowSnap = true
        config.windowShadowInsets = Self.insets
        config.padding = 10
        config.shadowRadius = 40
        config.backgroundEnabled = false

        let output = BeautifyRenderer.render(image: image, config: config)
        // Each axis: window + 2 × (padding + the deeper shadow inset).
        #expect(output.size == NSSize(width: 70, height: 70))
        #expect(BeautifyRenderer.contentRect(forImageSize: image.size, config: config)
            == NSRect(x: 10, y: 10, width: 50, height: 44))
        // The window frame sits 22 pt from the top and the bottom: centered.
        #expect(Self.isWindowColor(ImageProbe.pixelColor(output, x: 35, y: 23)))
        #expect(Self.isWindowColor(ImageProbe.pixelColor(output, x: 35, y: 47)))
        // Past the captured shadow the canvas stays clear; beautify's own
        // shadow would land here.
        #expect((ImageProbe.pixelColor(output, x: 35, y: 64)?.alphaComponent ?? 1) < 0.01)
        #expect((ImageProbe.pixelColor(output, x: 5, y: 35)?.alphaComponent ?? 1) < 0.01)
    }

    @Test func aShadowlessWindowKeepsBeautifysShadow() {
        let image = NSImage(cgImage: Self.shadowlessCapture(), size: NSSize(width: 38, height: 26))
        var config = BeautifyConfig()
        config.isWindowSnap = true
        config.padding = 10
        config.backgroundEnabled = false
        #expect(BeautifyRenderer.render(image: image, config: config).size
            == NSSize(width: 58, height: 46))
    }

    // MARK: - Overlay exports

    private func makeOverlay(frame: NSRect) -> OverlayView {
        let view = OverlayView()
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 160)
        view.screenshotImage = ImageProbe.solidImage(
            width: 200, height: 160, color: CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        view.applySelection(frame)
        view.selectionIsWindowSnap = true
        return view
    }

    @Test func aWindowSnapExportsTheWindowAndItsShadow() throws {
        let frame = NSRect(x: 40, y: 30, width: 38, height: 26)
        let overlay = makeOverlay(frame: frame)
        overlay.adoptSnappedWindowCapture(
            try Self.isolatedCapture(), frame: frame, shadowInsets: Self.insets, scale: 1)
        overlay.annotations = [Annotation(
            tool: .filledRectangle, startPoint: NSPoint(x: 50, y: 40),
            endPoint: NSPoint(x: 60, y: 46), color: .black, strokeWidth: 2)]

        #expect(overlay.exportsSnappedWindow)
        #expect(overlay.capturedRegionRect == NSRect(x: 34, y: 18, width: 50, height: 44))
        #expect(overlay.beautifyConfig.windowShadowInsets == Self.insets)

        let image = try #require(overlay.captureSelectedRegion())
        #expect(image.size == NSSize(width: 50, height: 44))
        // The shadow under the window, not the red screen behind it.
        let shadow = try #require(ImageProbe.pixelColor(image, x: 25, y: 40))
        #expect(abs(shadow.alphaComponent - 0.4) < 0.03)
        #expect(Self.isWindowColor(ImageProbe.pixelColor(image, x: 38, y: 12)))
        // Overlay (50…60, 40…46) is image (16…26, 22…28): rows 16…21 from the top.
        let annotated = try #require(ImageProbe.pixelColor(image, x: 20, y: 19))
        #expect(annotated.redComponent + annotated.greenComponent + annotated.blueComponent < 0.1)
        #expect(annotated.alphaComponent > 0.98)
    }

    @Test func theSpotlightDimLeavesTransparentCornersClear() throws {
        let frame = NSRect(x: 40, y: 30, width: 38, height: 26)
        let overlay = makeOverlay(frame: frame)
        overlay.adoptSnappedWindowCapture(Self.shadowlessCapture(), frame: frame, shadowInsets: .zero, scale: 1)
        overlay.annotations = [Annotation(
            tool: .highlight, startPoint: NSPoint(x: 55, y: 38),
            endPoint: NSPoint(x: 65, y: 48), color: .black, strokeWidth: 2)]

        let image = try #require(overlay.captureSelectedRegion())
        #expect((ImageProbe.pixelColor(image, x: 0, y: 0)?.alphaComponent ?? 1) < 0.01)
        let dimmed = try #require(ImageProbe.pixelColor(image, x: 30, y: 4))
        #expect(dimmed.alphaComponent > 0.98)
        #expect(dimmed.blueComponent < 0.6, "the window outside the spotlight is dimmed")
    }

    @Test func breakingTheSnapFallsBackToTheScreen() throws {
        let frame = NSRect(x: 40, y: 30, width: 38, height: 26)
        let overlay = makeOverlay(frame: frame)
        overlay.adoptSnappedWindowCapture(
            try Self.isolatedCapture(), frame: frame, shadowInsets: Self.insets, scale: 1)
        overlay.snappedWindowImage = nil  // what resizing or moving the selection does

        #expect(!overlay.exportsSnappedWindow)
        #expect(overlay.capturedRegionRect == frame)
        #expect(overlay.beautifyConfig.windowShadowInsets == nil)
        #expect(try #require(overlay.captureSelectedRegion()).size == frame.size)
    }

    // MARK: - Editor

    @Test func theEditorReadsTheShadowBackFromItsImage() throws {
        let editor = EditorView()
        editor.frame = NSRect(x: 0, y: 0, width: 50, height: 44)
        editor.screenshotImage = NSImage(
            cgImage: try Self.isolatedCapture(), size: NSSize(width: 50, height: 44))
        editor.applySelection(NSRect(x: 0, y: 0, width: 50, height: 44))
        editor.selectionIsWindowSnap = true
        #expect(editor.snappedWindowSystemShadow == Self.insets)
        #expect(editor.beautifyConfig.windowShadowInsets == Self.insets)

        // A flip moves the shadow to the other side; nothing stale survives it.
        editor.flipImageVertically()
        #expect(editor.snappedWindowSystemShadow
            == WindowShadowInsets(top: 12, left: 6, bottom: 6, right: 6))
    }

    /// Opening a window snap in the editor (or from history) without edit
    /// state drops the window-snap flag. Beautify must still treat the image
    /// as a window, or it frames the real window in a synthetic one.
    @Test func aWindowCaptureWithoutItsFlagStillBeautifiesAsAWindow() throws {
        func editor(with image: NSImage) -> EditorView {
            let editor = EditorView()
            editor.frame = NSRect(origin: .zero, size: image.size)
            editor.screenshotImage = image
            editor.applySelection(NSRect(origin: .zero, size: image.size))
            return editor
        }
        let shadowed = editor(with: NSImage(
            cgImage: try Self.isolatedCapture(), size: NSSize(width: 50, height: 44)))
        #expect(!shadowed.selectionIsWindowSnap)
        #expect(shadowed.beautifyConfig.isWindowSnap)
        #expect(shadowed.beautifyConfig.windowShadowInsets == Self.insets)

        let shadowless = editor(with: NSImage(
            cgImage: Self.shadowlessCapture(), size: NSSize(width: 38, height: 26)))
        #expect(shadowless.beautifyConfig.isWindowSnap)
        #expect(shadowless.beautifyConfig.windowShadowInsets == nil)

        let screenshot = editor(with: ImageProbe.quadrantImage(width: 40, height: 30))
        #expect(!screenshot.beautifyConfig.isWindowSnap)
    }
}
