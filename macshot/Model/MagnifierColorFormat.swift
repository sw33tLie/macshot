import Foundation

/// Color value formats the capture magnifier can display and copy.
/// Cycling order is fixed; the current format persists across sessions.
nonisolated enum MagnifierColorFormat: Int, CaseIterable, Sendable {
    case hexHash = 0  // #0485F7
    case rgb = 1      // rgb(4, 133, 247)
    case hex = 2      // 0485F7
    case hsl = 3      // hsl(208, 97%, 49%)
    case hsv = 4      // hsv(208, 98%, 97%)

    static let defaultsKey = "magnifierColorFormat"

    /// The format the magnifier currently shows. Persisted so a user who
    /// lives in hex never has to cycle past rgb again.
    static var current: MagnifierColorFormat {
        get {
            let raw = UserDefaults.standard.integer(forKey: defaultsKey)
            return MagnifierColorFormat(rawValue: raw) ?? .hexHash
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    var next: MagnifierColorFormat {
        let all = MagnifierColorFormat.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }

    /// Format a color given as 0–255 channel values.
    func format(r: Int, g: Int, b: Int) -> String {
        switch self {
        case .hexHash:
            return String(format: "#%02X%02X%02X", r, g, b)
        case .hex:
            return String(format: "%02X%02X%02X", r, g, b)
        case .rgb:
            return "rgb(\(r), \(g), \(b))"
        case .hsl:
            let (h, s, l) = MagnifierColorFormat.hsl(r: r, g: g, b: b)
            return "hsl(\(h), \(s)%, \(l)%)"
        case .hsv:
            let (h, s, v) = MagnifierColorFormat.hsv(r: r, g: g, b: b)
            return "hsv(\(h), \(s)%, \(v)%)"
        }
    }

    /// Hue in degrees (0–360), shared by HSL and HSV. 0 when achromatic.
    private static func hue(rf: Double, gf: Double, bf: Double, maxC: Double, delta: Double) -> Double {
        guard delta > 0 else { return 0 }
        let h: Double
        if maxC == rf {
            h = 60 * ((gf - bf) / delta).truncatingRemainder(dividingBy: 6)
        } else if maxC == gf {
            h = 60 * ((bf - rf) / delta + 2)
        } else {
            h = 60 * ((rf - gf) / delta + 4)
        }
        return h < 0 ? h + 360 : h
    }

    /// HSL with hue in degrees and saturation/lightness as rounded percents.
    static func hsl(r: Int, g: Int, b: Int) -> (h: Int, s: Int, l: Int) {
        let rf = Double(r) / 255, gf = Double(g) / 255, bf = Double(b) / 255
        let maxC = max(rf, gf, bf), minC = min(rf, gf, bf)
        let delta = maxC - minC
        let lightness = (maxC + minC) / 2
        let saturation = delta == 0 ? 0 : delta / (1 - abs(2 * lightness - 1))
        let h = hue(rf: rf, gf: gf, bf: bf, maxC: maxC, delta: delta)
        return (Int(h.rounded()), Int((saturation * 100).rounded()), Int((lightness * 100).rounded()))
    }

    /// HSV with hue in degrees and saturation/value as rounded percents.
    static func hsv(r: Int, g: Int, b: Int) -> (h: Int, s: Int, v: Int) {
        let rf = Double(r) / 255, gf = Double(g) / 255, bf = Double(b) / 255
        let maxC = max(rf, gf, bf), minC = min(rf, gf, bf)
        let delta = maxC - minC
        let saturation = maxC == 0 ? 0 : delta / maxC
        let h = hue(rf: rf, gf: gf, bf: bf, maxC: maxC, delta: delta)
        return (Int(h.rounded()), Int((saturation * 100).rounded()), Int((maxC * 100).rounded()))
    }
}

/// When the capture magnifier appears. Stored in UserDefaults as an Int.
nonisolated enum MagnifierMode: Int, Sendable {
    case off = 0
    case optionToggle = 1
    case always = 2

    static let defaultsKey = "magnifierMode"

    static var current: MagnifierMode {
        let raw = UserDefaults.standard.integer(forKey: defaultsKey)
        // Absent defaults read back as 0, but the feature should be
        // discoverable out of the box: only an explicit 0 means off.
        if UserDefaults.standard.object(forKey: defaultsKey) == nil { return .optionToggle }
        return MagnifierMode(rawValue: raw) ?? .optionToggle
    }

    static func set(_ mode: MagnifierMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: defaultsKey)
    }
}
