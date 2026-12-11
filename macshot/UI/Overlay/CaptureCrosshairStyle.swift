import AppKit

struct CaptureCrosshairStyle {
    static let enabledKey = "captureCrosshairEnabled"
    static let customColorEnabledKey = "captureCrosshairCustomColorEnabled"
    static let colorKey = "captureCrosshairColor"
    static let opacityKey = "captureCrosshairOpacity"
    static let lineWidthKey = "captureCrosshairLineWidth"

    static let opacityRange = 10...100
    static let defaultOpacity = 90
    static let lineWidths = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0]
    static let defaultLineWidth = 1.0

    let isEnabled: Bool
    let usesCustomColor: Bool
    let customColor: NSColor
    let opacity: Int
    let lineWidth: Double

    init(defaults: UserDefaults = .standard) {
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        usesCustomColor = defaults.bool(forKey: Self.customColorEnabledKey)
        if let data = defaults.data(forKey: Self.colorKey),
           let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
            customColor = color
        } else {
            customColor = ToolbarLayout.defaultAccentColor
        }

        let savedOpacity = defaults.object(forKey: Self.opacityKey) as? Int ?? Self.defaultOpacity
        opacity = min(max(savedOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        let savedWidth = defaults.double(forKey: Self.lineWidthKey)
        lineWidth = Self.lineWidths.contains(savedWidth) ? savedWidth : Self.defaultLineWidth
    }

    var resolvedColor: NSColor {
        let color = usesCustomColor ? customColor : ToolbarLayout.accentColor
        return color.withAlphaComponent(CGFloat(opacity) / 100)
    }

    static func saveCustomColor(_ color: NSColor, defaults: UserDefaults = .standard) {
        guard let rgb = color.usingColorSpace(.sRGB),
              let data = try? NSKeyedArchiver.archivedData(withRootObject: rgb, requiringSecureCoding: true)
        else { return }
        defaults.set(data, forKey: colorKey)
    }

    func frames(in bounds: NSRect, at point: NSPoint, backingScale: CGFloat)
        -> (horizontal: NSRect, vertical: NSRect)? {
        guard isEnabled, bounds.contains(point) else { return nil }

        // Round to backing pixels on each display to keep both edges crisp.
        let xMin = bounds.minX.rounded(.up)
        let yMin = bounds.minY.rounded(.up)
        let width = bounds.maxX.rounded(.down) - xMin
        let height = bounds.maxY.rounded(.down) - yMin
        guard width > 0, height > 0 else { return nil }

        let pixels = max(1, (CGFloat(lineWidth) * backingScale).rounded())
        let horizontalThickness = min(pixels, height)
        let verticalThickness = min(pixels, width)
        let x = min(max((point.x - verticalThickness / 2).rounded(), xMin), xMin + width - verticalThickness)
        let y = min(max((point.y - horizontalThickness / 2).rounded(), yMin), yMin + height - horizontalThickness)
        return (
            NSRect(x: xMin, y: y, width: width, height: horizontalThickness),
            NSRect(x: x, y: yMin, width: verticalThickness, height: height)
        )
    }
}
