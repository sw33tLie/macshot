import AppKit

/// How far a captured window's system shadow reaches past the window frame on
/// each side. Points wherever a view or renderer holds it; pixels while an
/// image is being scanned. Zero means the image is the window alone.
struct WindowShadowInsets: Equatable {
    var top: CGFloat
    var left: CGFloat
    var bottom: CGFloat
    var right: CGFloat

    static let zero = WindowShadowInsets(top: 0, left: 0, bottom: 0, right: 0)

    var isZero: Bool { top <= 0 && left <= 0 && bottom <= 0 && right <= 0 }

    /// The rect the shadowed image covers for a window `frame`. AppKit
    /// orientation: `top` extends past `maxY`.
    func outset(_ frame: CGRect) -> CGRect {
        CGRect(
            x: frame.minX - left,
            y: frame.minY - bottom,
            width: frame.width + left + right,
            height: frame.height + top + bottom)
    }

    /// The window frame inside the rect a shadowed image covers.
    func inset(_ imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.minX + left,
            y: imageRect.minY + bottom,
            width: imageRect.width - left - right,
            height: imageRect.height - top - bottom)
    }

    func scaled(by factor: CGFloat) -> WindowShadowInsets {
        WindowShadowInsets(
            top: top * factor,
            left: left * factor,
            bottom: bottom * factor,
            right: right * factor)
    }
}

/// Finds the window inside a capture that includes its system shadow.
///
/// Measured with ScreenCaptureKit on macOS 27 (2x displays): with
/// `ignoreShadowsSingleWindow` off, the window and its shadow are drawn from
/// the canvas' top-left corner, not centered, and a canvas only as large as the
/// window frame shrinks the window to about 93% so the shadow fits. The shadow
/// is deeper below than above and larger on the key window: about 22 pt at the
/// sides, 15 above and 29 below on an inactive window; 56, 38 and 74 on the key
/// window. So a shadowed capture gets a padded canvas, the unused transparent
/// canvas is trimmed, and the window frame is the bounds of the fully opaque
/// pixels: a window's straight edges are opaque, its shadow never is.
enum WindowShadowGeometry {

    /// Pixel bounds in CGImage row order (top-left origin).
    struct AlphaBounds: Equatable {
        /// Every pixel with any coverage: the window plus its shadow.
        var visible: CGRect
        /// Fully opaque pixels. Nil when there are none.
        var opaque: CGRect?
    }

    /// Opaque bounds may miss the window size by this many pixels (an
    /// antialiased edge row) before the capture is treated as not located.
    static let windowSizeTolerance: CGFloat = 2

    static func alphaBounds(of image: CGImage) -> AlphaBounds? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let data = context.data
        else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let stride = context.bytesPerRow
        let alpha = data.bindMemory(to: UInt8.self, capacity: stride * height)
        var visible = (minX: width, minY: height, maxX: -1, maxY: -1)
        var opaque = (minX: width, minY: height, maxX: -1, maxY: -1)
        // Bitmap memory starts with the top row, the same order as the image.
        for y in 0..<height {
            let row = alpha + y * stride
            var first = -1, last = -1, firstOpaque = -1, lastOpaque = -1
            for x in 0..<width {
                let value = row[x]
                guard value != 0 else { continue }
                if first < 0 { first = x }
                last = x
                if value == 255 {
                    if firstOpaque < 0 { firstOpaque = x }
                    lastOpaque = x
                }
            }
            if first >= 0 {
                visible.minX = min(visible.minX, first)
                visible.maxX = max(visible.maxX, last)
                visible.minY = min(visible.minY, y)
                visible.maxY = y
            }
            if firstOpaque >= 0 {
                opaque.minX = min(opaque.minX, firstOpaque)
                opaque.maxX = max(opaque.maxX, lastOpaque)
                opaque.minY = min(opaque.minY, y)
                opaque.maxY = y
            }
        }
        guard visible.maxX >= 0 else { return nil }
        func rect(_ b: (minX: Int, minY: Int, maxX: Int, maxY: Int)) -> CGRect {
            CGRect(x: b.minX, y: b.minY, width: b.maxX - b.minX + 1, height: b.maxY - b.minY + 1)
        }
        return AlphaBounds(
            visible: rect(visible),
            opaque: opaque.maxX >= 0 ? rect(opaque) : nil)
    }

    /// Crops a shadowed window capture to the window plus its shadow and
    /// reports, in pixels, how far the shadow reaches past the window. Nil when
    /// the opaque pixels don't have the window's size (a translucent edge, or a
    /// capture scaled down to fit), so the caller can capture without a shadow.
    static func isolateWindow(
        in image: CGImage,
        windowPixelSize: CGSize
    ) -> (image: CGImage, insets: WindowShadowInsets)? {
        guard let bounds = alphaBounds(of: image), let opaque = bounds.opaque,
              abs(opaque.width - windowPixelSize.width) <= windowSizeTolerance,
              abs(opaque.height - windowPixelSize.height) <= windowSizeTolerance,
              let cropped = image.cropping(to: bounds.visible)
        else { return nil }
        return (cropped, insets(of: opaque, in: bounds.visible))
    }

    /// Shadow insets, in pixels, of an image `isolateWindow` produced. The
    /// editor reads them back from the pixels, so crop, flip and undo can't
    /// leave stale geometry behind. Nil when the image is only the window.
    static func shadowInsets(of image: CGImage) -> WindowShadowInsets? {
        guard let bounds = alphaBounds(of: image), let opaque = bounds.opaque else { return nil }
        let insets = insets(
            of: opaque, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return insets.isZero ? nil : insets
    }

    /// An image already shaped like a window: transparent past its rounded
    /// corners, maybe with the window's shadow around it. A window capture
    /// stays one after the window-snap flag is gone (reopened from history,
    /// opened in the editor without edit state), and so is a macOS window
    /// screenshot.
    struct Shape: Equatable {
        /// The window's own shadow. Nil when the image is the window alone.
        var shadowInsets: WindowShadowInsets?
    }

    /// Nil for a plain rectangle. Only an image whose four corners are clear
    /// is scanned, so an ordinary screenshot costs four pixel reads. Insets
    /// are in pixels.
    static func shape(of image: CGImage) -> Shape? {
        guard hasTransparentCorners(image) else { return nil }
        return Shape(shadowInsets: shadowInsets(of: image))
    }

    /// `shape(of:)` with the shadow insets in the image's points.
    static func shape(of image: NSImage) -> Shape? {
        guard image.size.width > 0,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let shape = shape(of: cgImage)
        else { return nil }
        let pointsPerPixel = image.size.width / CGFloat(cgImage.width)
        return Shape(shadowInsets: shape.shadowInsets?.scaled(by: pointsPerPixel))
    }

    /// All four corner pixels are mostly transparent. A window capture's
    /// corners are 0 or 1 (measured, with and without its shadow).
    static func hasTransparentCorners(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 1, height > 1 else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)] {
            guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                  let context = CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
                  let data = context.data
            else { return false }
            context.setBlendMode(.copy)
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            guard data.load(as: UInt8.self) < 128 else { return false }
        }
        return true
    }

    private static func insets(of opaque: CGRect, in rect: CGRect) -> WindowShadowInsets {
        WindowShadowInsets(
            top: opaque.minY - rect.minY,
            left: opaque.minX - rect.minX,
            bottom: rect.maxY - opaque.maxY,
            right: rect.maxX - opaque.maxX)
    }
}
