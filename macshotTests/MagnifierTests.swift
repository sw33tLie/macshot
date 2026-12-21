import Cocoa
import XCTest

/// The magnifier copies colors in the format the user cycled to, so the
/// conversions have to match what design tools report for the same pixel.
final class MagnifierColorFormatTests: XCTestCase {

    func testHexFormats() {
        XCTAssertEqual(MagnifierColorFormat.hexHash.format(r: 4, g: 133, b: 247), "#0485F7")
        XCTAssertEqual(MagnifierColorFormat.hex.format(r: 4, g: 133, b: 247), "0485F7")
        XCTAssertEqual(MagnifierColorFormat.hexHash.format(r: 0, g: 0, b: 0), "#000000")
        XCTAssertEqual(MagnifierColorFormat.hexHash.format(r: 255, g: 255, b: 255), "#FFFFFF")
    }

    func testRGBFormat() {
        XCTAssertEqual(MagnifierColorFormat.rgb.format(r: 4, g: 133, b: 247), "rgb(4, 133, 247)")
        XCTAssertEqual(MagnifierColorFormat.rgb.format(r: 0, g: 0, b: 0), "rgb(0, 0, 0)")
    }

    /// Reference values from the PixPin documentation: rgb(4, 133, 247) is
    /// hsv(208, 98%, 97%) and hsl(208, 97%, 49%).
    func testHSLHSVAgainstPixPinReference() {
        XCTAssertEqual(MagnifierColorFormat.hsv.format(r: 4, g: 133, b: 247), "hsv(208, 98%, 97%)")
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 4, g: 133, b: 247), "hsl(208, 97%, 49%)")
    }

    func testAchromaticColorsHaveZeroHueAndSaturation() {
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 128, g: 128, b: 128), "hsl(0, 0%, 50%)")
        XCTAssertEqual(MagnifierColorFormat.hsv.format(r: 128, g: 128, b: 128), "hsv(0, 0%, 50%)")
        XCTAssertEqual(MagnifierColorFormat.hsv.format(r: 0, g: 0, b: 0), "hsv(0, 0%, 0%)")
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 255, g: 255, b: 255), "hsl(0, 0%, 100%)")
    }

    func testPurePrimaries() {
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 255, g: 0, b: 0), "hsl(0, 100%, 50%)")
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 0, g: 255, b: 0), "hsl(120, 100%, 50%)")
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 0, g: 0, b: 255), "hsl(240, 100%, 50%)")
        XCTAssertEqual(MagnifierColorFormat.hsv.format(r: 255, g: 0, b: 0), "hsv(0, 100%, 100%)")
    }

    func testHueWrapsAroundForNegativeSectors() {
        // Colors just below red wrap from negative hue back into 300–360.
        XCTAssertEqual(MagnifierColorFormat.hsl.format(r: 255, g: 0, b: 64).hasPrefix("hsl(34"), true)
        let (h, _, _) = MagnifierColorFormat.hsl(r: 255, g: 0, b: 1)
        XCTAssertEqual(h, 360)
    }

    func testCyclingVisitsEveryFormatOnce() {
        var seen = Set<MagnifierColorFormat>()
        var format = MagnifierColorFormat.hexHash
        for _ in 0..<MagnifierColorFormat.allCases.count {
            seen.insert(format)
            format = format.next
        }
        XCTAssertEqual(seen.count, MagnifierColorFormat.allCases.count)
        XCTAssertEqual(format, .hexHash, "cycling must return to the start")
    }
}

final class MagnifierColorTargetTests: XCTestCase {
    func testOnlySolidCensorUsesPickedColor() {
        XCTAssertTrue(OverlayView.magnifierAppliesPickedColor(to: .pixelate, censorMode: .solid))
        XCTAssertFalse(OverlayView.magnifierAppliesPickedColor(to: .pixelate, censorMode: .pixelate))
        XCTAssertFalse(OverlayView.magnifierAppliesPickedColor(to: .pixelate, censorMode: .blur))
    }

    func testColorDrawingToolsStillUsePickedColor() {
        XCTAssertTrue(OverlayView.magnifierAppliesPickedColor(to: .pencil, censorMode: .pixelate))
        XCTAssertTrue(OverlayView.magnifierAppliesPickedColor(to: .filledRectangle, censorMode: .blur))
        XCTAssertFalse(OverlayView.magnifierAppliesPickedColor(to: .select, censorMode: .solid))
    }
}

/// The magnifier panel has to stay fully on screen wherever the cursor goes —
/// edge flipping and clamping are pure geometry, so pin them down.
final class MagnifierPlacementTests: XCTestCase {

    private let bounds = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private var panel: NSSize { MagnifierRenderer.panelSize }

    func testCenteredCursorPrefersBottomRight() {
        let cursor = NSPoint(x: 720, y: 450)
        let rect = MagnifierRenderer.panelRect(cursor: cursor, viewBounds: bounds)
        XCTAssertGreaterThanOrEqual(rect.minX, cursor.x, "default placement is right of the cursor")
        XCTAssertLessThanOrEqual(rect.maxY, cursor.y, "default placement is below the cursor")
    }

    func testNearRightEdgeFlipsLeft() {
        let cursor = NSPoint(x: 1430, y: 450)
        let rect = MagnifierRenderer.panelRect(cursor: cursor, viewBounds: bounds)
        XCTAssertLessThanOrEqual(rect.maxX, cursor.x, "flipped placement is left of the cursor")
        XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX)
    }

    func testNearBottomEdgeFlipsUp() {
        let cursor = NSPoint(x: 720, y: 10)
        let rect = MagnifierRenderer.panelRect(cursor: cursor, viewBounds: bounds)
        XCTAssertGreaterThanOrEqual(rect.minY, cursor.y, "flipped placement is above the cursor")
        XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY)
    }

    func testCornerCursorStaysInsideBounds() {
        for cursor in [NSPoint(x: 1439, y: 1), NSPoint(x: 1, y: 1), NSPoint(x: 1439, y: 899), NSPoint(x: 1, y: 899)] {
            let rect = MagnifierRenderer.panelRect(cursor: cursor, viewBounds: bounds)
            XCTAssertGreaterThanOrEqual(rect.minX, bounds.minX, "cursor \(cursor)")
            XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY, "cursor \(cursor)")
            XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX, "cursor \(cursor)")
            XCTAssertLessThanOrEqual(rect.maxY, bounds.maxY, "cursor \(cursor)")
        }
    }

    func testPanelIsIntegerAligned() {
        // Fractional origins would blur the nearest-neighbor pixel cells on retina.
        let rect = MagnifierRenderer.panelRect(cursor: NSPoint(x: 733.7, y: 451.3), viewBounds: bounds)
        XCTAssertEqual(rect.minX, floor(rect.minX))
        XCTAssertEqual(rect.minY, floor(rect.minY))
    }

    func testCenterCellIsCentered() {
        let grid = NSRect(x: 100, y: 200, width: MagnifierRenderer.gridSize.width, height: MagnifierRenderer.gridSize.height)
        let cell = MagnifierRenderer.centerCellRect(gridRect: grid)
        XCTAssertEqual(cell.width, MagnifierRenderer.cellSize)
        // Odd cell counts: the center cell straddles the grid midpoint exactly.
        XCTAssertEqual(cell.midX, grid.midX, accuracy: MagnifierRenderer.cellSize / 2)
        XCTAssertEqual(cell.midY, grid.midY, accuracy: MagnifierRenderer.cellSize / 2)
    }

    func testCropRectIsCenteredOnPickedPixel() {
        let crop = MagnifierRenderer.cropRect(centerPixelX: 100, y: 50)
        XCTAssertEqual(crop.width, CGFloat(MagnifierRenderer.cellsWide))
        XCTAssertEqual(crop.height, CGFloat(MagnifierRenderer.cellsHigh))
        XCTAssertEqual(crop.minX + crop.width / 2, 100, accuracy: 0.5)
        XCTAssertEqual(crop.minY + crop.height / 2, 50, accuracy: 0.5)
    }
}
