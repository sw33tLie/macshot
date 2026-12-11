import AppKit
import XCTest

final class CaptureCrosshairStyleTests: XCTestCase {
    @MainActor
    func testCaptureTabRefreshesOpaqueThemeSwatch() async throws {
        try autoreleasepool {
            try withDefaults([CaptureCrosshairStyle.customColorEnabledKey: false, "toolbarAccentColor": nil]) {
                func findColorWell(in view: NSView) -> NSColorWell? {
                    if let well = view as? NSColorWell, well.accessibilityLabel() == L("Custom color") { return well }
                    return view.subviews.lazy.compactMap { findColorWell(in: $0) }.first
                }
                let controller = SettingsWindowController()
                defer { controller.close() }
                let window = try XCTUnwrap(controller.window)
                let toolbar = try XCTUnwrap(window.toolbar)
                func selectTab(_ id: String) throws {
                    let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier.rawValue == id })
                    let action = try XCTUnwrap(item.action)
                    XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
                }
                try selectTab("capture")
                let content = try XCTUnwrap(window.contentView)
                let well = try XCTUnwrap(findColorWell(in: content))
                if #available(macOS 14.0, *) { XCTAssertFalse(well.supportsAlpha) }
                try selectTab("general")
                ToolbarLayout.saveAccentColor(NSColor(srgbRed: 0.2, green: 0.7, blue: 0.4, alpha: 0.1))
                try selectTab("capture")
                let color = try XCTUnwrap(well.color.usingColorSpace(.sRGB))
                XCTAssertEqual(color.greenComponent, 0.7, accuracy: 0.001)
                XCTAssertEqual(color.alphaComponent, 1)
            }
        }
    }

    private let emptySettings: [String: Any?] = [
        CaptureCrosshairStyle.enabledKey: nil,
        CaptureCrosshairStyle.customColorEnabledKey: nil,
        CaptureCrosshairStyle.colorKey: nil,
        CaptureCrosshairStyle.opacityKey: nil,
        CaptureCrosshairStyle.lineWidthKey: nil,
    ]

    func testDefaultsAndInvalidSavedValues() {
        withDefaults(emptySettings) {
            let style = CaptureCrosshairStyle()
            XCTAssertTrue(style.isEnabled)
            XCTAssertFalse(style.usesCustomColor)
            XCTAssertEqual(style.opacity, 90)
            XCTAssertEqual(style.lineWidth, 1)

            UserDefaults.standard.set(150, forKey: CaptureCrosshairStyle.opacityKey)
            UserDefaults.standard.set(-1, forKey: CaptureCrosshairStyle.lineWidthKey)
            let clampedStyle = CaptureCrosshairStyle()
            XCTAssertEqual(clampedStyle.opacity, 100)
            XCTAssertEqual(clampedStyle.lineWidth, 1)
        }
    }

    func testThemeAndCustomColorsUseIndependentOpacity() throws {
        let theme = NSColor(srgbRed: 0.25, green: 0.15, blue: 0.75, alpha: 1)
        let themeData = try NSKeyedArchiver.archivedData(withRootObject: theme, requiringSecureCoding: true)
        let settings = emptySettings.merging(["toolbarAccentColor": themeData]) { _, color in color }
        try withDefaults(settings) {
            UserDefaults.standard.set(65, forKey: CaptureCrosshairStyle.opacityKey)
            CaptureCrosshairStyle.saveCustomColor(.green)

            let themeColor = try XCTUnwrap(CaptureCrosshairStyle().resolvedColor.usingColorSpace(.sRGB))
            XCTAssertEqual(themeColor.greenComponent, 0.15, accuracy: 0.001)
            XCTAssertEqual(themeColor.alphaComponent, 0.65, accuracy: 0.001)

            UserDefaults.standard.set(true, forKey: CaptureCrosshairStyle.customColorEnabledKey)
            let customColor = try XCTUnwrap(CaptureCrosshairStyle().resolvedColor.usingColorSpace(.sRGB))
            XCTAssertEqual(customColor.greenComponent, 1, accuracy: 0.001)
            XCTAssertEqual(customColor.alphaComponent, 0.65, accuracy: 0.001)
        }
    }

    func testWidthUsesBackingPixelsAndStaysWithinDisplay() throws {
        try withDefaults(emptySettings) {
            let style = CaptureCrosshairStyle()
            let bounds = NSRect(x: 0.25, y: 0.5, width: 200.5, height: 160.8)
            let center = NSPoint(x: 30.5, y: 40.5)
            let standard = try XCTUnwrap(style.frames(in: bounds, at: center, backingScale: 1))
            XCTAssertEqual(standard.horizontal.height, 1)
            XCTAssertEqual(standard.vertical.width, 1)

            let edge = NSPoint(x: 200.4, y: 161)
            let retina = try XCTUnwrap(style.frames(in: bounds, at: edge, backingScale: 2))
            XCTAssertEqual(retina.horizontal, NSRect(x: 1, y: 159, width: 199, height: 2))
            XCTAssertEqual(retina.vertical, NSRect(x: 198, y: 1, width: 2, height: 160))

            UserDefaults.standard.set(2.5, forKey: CaptureCrosshairStyle.lineWidthKey)
            let wide = try XCTUnwrap(CaptureCrosshairStyle().frames(in: bounds, at: center, backingScale: 2))
            XCTAssertEqual(wide.horizontal.height, 5)
            XCTAssertEqual(wide.vertical.width, 5)
        }
    }

    func testDisabledCrosshairHasNoFrames() {
        withDefaults([CaptureCrosshairStyle.enabledKey: false]) {
            let bounds = NSRect(x: 0, y: 0, width: 200, height: 100)
            XCTAssertNil(CaptureCrosshairStyle().frames(in: bounds, at: NSPoint(x: 20, y: 30), backingScale: 2))
        }
    }
}
