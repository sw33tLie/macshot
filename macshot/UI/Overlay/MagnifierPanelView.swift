import Cocoa

/// Click-through overlay for the color picker magnifier. The magnifier must sit
/// above the toolbar strips, which are real subviews of OverlayView — anything
/// drawn in OverlayView.draw() composites underneath them no matter what. This
/// view is added as a sibling ABOVE the overlay view instead, so z-order stops
/// being a concern; hit-testing is disabled so every click falls through to the
/// canvas and toolbars below.
final class MagnifierPanelView: NSView {

    struct Content {
        let cgImage: CGImage
        let centerPixelX: Int
        let centerPixelY: Int
        let cursorView: NSPoint  // overlay-view coordinates (this view shares them)
        let colorText: String
        let coordText: String
        let copyHint: String
        let formatHint: String
        let closeHint: String?
    }

    /// nil hides the panel. Assigning re-renders — the caller derives the content
    /// fresh every time, so no invalidation bookkeeping lives here.
    var content: Content? {
        didSet {
            let wasHidden = isHidden
            isHidden = content == nil
            if content != nil || wasHidden != isHidden { needsDisplay = true }
        }
    }

    override var isOpaque: Bool { false }

    /// Purely visual: clicks, drags and scrolls must reach the canvas and the
    /// toolbar strips underneath as if this view did not exist.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let content, let context = NSGraphicsContext.current else { return }
        MagnifierRenderer.draw(
            in: context,
            cgImage: content.cgImage,
            centerPixelX: content.centerPixelX,
            centerPixelY: content.centerPixelY,
            cursorView: content.cursorView,
            viewBounds: bounds,
            colorText: content.colorText,
            coordText: content.coordText,
            copyHint: content.copyHint,
            formatHint: content.formatHint,
            closeHint: content.closeHint)
    }
}
