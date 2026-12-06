import Cocoa

/// PixPin-style color picker magnifier: a floating panel near the cursor that
/// shows the pixels around it zoomed with a grid, the center (picked) pixel
/// boxed, its color value in the active format, the cursor coordinates, and
/// the keyboard hints. Pure renderer — OverlayView owns activation, sampling,
/// and the copy action.
nonisolated enum MagnifierRenderer {

    // Grid geometry: odd cell counts so a center pixel exists.
    static let cellsWide = 15
    static let cellsHigh = 11
    static let cellSize: CGFloat = 14

    static var gridSize: NSSize {
        NSSize(width: CGFloat(cellsWide) * cellSize, height: CGFloat(cellsHigh) * cellSize)
    }

    /// Panel = grid flush on top + info rows below.
    static let infoHeight: CGFloat = 46
    static var panelSize: NSSize {
        NSSize(width: gridSize.width, height: gridSize.height + infoHeight)
    }

    /// Distance the panel keeps from the cursor so it never covers the pick point.
    static let cursorGap: CGFloat = 20
    static let edgeMargin: CGFloat = 6

    // MARK: - Placement

    /// Panel rect near the cursor, flipped to stay inside the view. Bottom-right
    /// is preferred; near the right/bottom edge the panel jumps to the other
    /// side, then clamps into bounds. Integer-aligned so zoomed pixels stay crisp.
    static func panelRect(cursor: NSPoint, viewBounds: NSRect) -> NSRect {
        let size = panelSize
        var x = cursor.x + cursorGap
        var y = cursor.y - cursorGap - size.height

        if x + size.width > viewBounds.maxX - edgeMargin {
            x = cursor.x - cursorGap - size.width
        }
        if y < viewBounds.minY + edgeMargin {
            y = cursor.y + cursorGap
        }
        // Clamp for small views where even the flipped side overflows.
        x = min(max(x, viewBounds.minX + edgeMargin), viewBounds.maxX - edgeMargin - size.width)
        y = min(max(y, viewBounds.minY + edgeMargin), viewBounds.maxY - edgeMargin - size.height)

        return NSRect(x: floor(x), y: floor(y), width: size.width, height: size.height)
    }

    // MARK: - Crop mapping

    /// Crop rect in CGImage pixel space (top-left origin) centered on the pick
    /// pixel. Not clamped — out-of-bounds cells stay empty so the center pixel
    /// is always at the same grid position.
    static func cropRect(centerPixelX cx: Int, y cy: Int) -> CGRect {
        CGRect(
            x: cx - cellsWide / 2,
            y: cy - cellsHigh / 2,
            width: cellsWide,
            height: cellsHigh)
    }

    /// Position of the center (picked) cell inside the grid rect, in the
    /// panel's bottom-left-origin coordinate space. Constant by construction.
    static func centerCellRect(gridRect: NSRect) -> NSRect {
        let col = cellsWide / 2
        let row = cellsHigh / 2
        // Image rows grow downward; in bottom-left coords the first crop row
        // sits at the TOP of the grid, so the center cell is `row` cells down.
        return NSRect(
            x: gridRect.minX + CGFloat(col) * cellSize,
            y: gridRect.maxY - CGFloat(row + 1) * cellSize,
            width: cellSize,
            height: cellSize)
    }

    // MARK: - Drawing

    static func draw(
        in context: NSGraphicsContext,
        cgImage: CGImage,
        centerPixelX: Int,
        centerPixelY: Int,
        cursorView: NSPoint,
        viewBounds: NSRect,
        colorText: String,
        coordText: String,
        copyHint: String,
        formatHint: String,
        closeHint: String? = nil
    ) {
        let panel = panelRect(cursor: cursorView, viewBounds: viewBounds)
        let gridRect = NSRect(
            x: panel.minX, y: panel.maxY - gridSize.height,
            width: gridSize.width, height: gridSize.height)

        context.saveGraphicsState()

        // Panel background
        let panelPath = NSBezierPath(roundedRect: panel, xRadius: 8, yRadius: 8)
        NSColor.black.withAlphaComponent(0.85).setFill()
        panelPath.fill()

        // Zoomed pixels, clipped to the rounded panel so corner cells follow the shape
        context.saveGraphicsState()
        panelPath.addClip()
        let crop = cropRect(centerPixelX: centerPixelX, y: centerPixelY)
        let imageBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let visible = crop.intersection(imageBounds)
        if !visible.isNull, !visible.isEmpty, visible.width > 0, visible.height > 0,
           let piece = cgImage.cropping(to: visible) {
            // Offset within the grid: how far the clamped crop shifted from the
            // requested crop origin, in cells. Image rows flip into bottom-left
            // view space: larger image y means LOWER on screen.
            let colOffset = visible.minX - crop.minX
            let rowsFromTop = visible.minY - crop.minY
            let dest = NSRect(
                x: gridRect.minX + colOffset * cellSize,
                y: gridRect.maxY - (rowsFromTop + visible.height) * cellSize,
                width: visible.width * cellSize,
                height: visible.height * cellSize)
            context.cgContext.interpolationQuality = .none
            context.cgContext.draw(piece, in: dest)
        }
        context.restoreGraphicsState()

        // Pixel gridlines — subtle, skipped where the image is out of bounds anyway
        NSColor.white.withAlphaComponent(0.16).setStroke()
        let gridLines = NSBezierPath()
        for i in 1..<cellsWide {
            let x = gridRect.minX + CGFloat(i) * cellSize
            gridLines.move(to: NSPoint(x: x, y: gridRect.minY))
            gridLines.line(to: NSPoint(x: x, y: gridRect.maxY))
        }
        for i in 1..<cellsHigh {
            let y = gridRect.minY + CGFloat(i) * cellSize
            gridLines.move(to: NSPoint(x: gridRect.minX, y: y))
            gridLines.line(to: NSPoint(x: gridRect.maxX, y: y))
        }
        gridLines.lineWidth = 0.5
        gridLines.stroke()

        // Center pixel box — dark outer ring + white inner ring readable on any color
        let center = centerCellRect(gridRect: gridRect)
        NSColor.black.withAlphaComponent(0.85).setStroke()
        let outer = NSBezierPath(rect: center.insetBy(dx: -0.5, dy: -0.5))
        outer.lineWidth = 3
        outer.stroke()
        NSColor.white.setStroke()
        let inner = NSBezierPath(rect: center.insetBy(dx: 0.5, dy: 0.5))
        inner.lineWidth = 1.5
        inner.stroke()

        // Panel outline
        NSColor.white.withAlphaComponent(0.25).setStroke()
        panelPath.lineWidth = 0.5
        panelPath.stroke()

        // Info row 1: color value left, coordinates right
        let valueFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        let valueAttrs: [NSAttributedString.Key: Any] = [.font: valueFont, .foregroundColor: NSColor.white]
        let coordAttrs: [NSAttributedString.Key: Any] = [
            .font: valueFont, .foregroundColor: NSColor.white.withAlphaComponent(0.55),
        ]
        let sidePad: CGFloat = 8
        let row1Y = panel.minY + infoHeight - 18
        (colorText as NSString).draw(
            at: NSPoint(x: panel.minX + sidePad, y: row1Y), withAttributes: valueAttrs)
        let coordSize = (coordText as NSString).size(withAttributes: coordAttrs)
        (coordText as NSString).draw(
            at: NSPoint(x: panel.maxX - sidePad - coordSize.width, y: row1Y), withAttributes: coordAttrs)

        // Info row 2: keyboard hints, centered
        let hintFont = NSFont.systemFont(ofSize: 9)
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: hintFont, .foregroundColor: NSColor.white.withAlphaComponent(0.45),
        ]
        var hints = [copyHint, formatHint]
        if let closeHint { hints.append(closeHint) }
        let hintText = hints.joined(separator: "   ")
        let hintSize = (hintText as NSString).size(withAttributes: hintAttrs)
        (hintText as NSString).draw(
            at: NSPoint(x: panel.midX - hintSize.width / 2, y: panel.minY + 7),
            withAttributes: hintAttrs)

        context.restoreGraphicsState()
    }
}
