import Cocoa

/// Which displays get a capture overlay when a capture starts.
///
/// By default every display gets one, so a selection can start on any of them.
/// With "pointer display only" on, only the display under the pointer dims and
/// the others stay usable (for example a presentation or a video call on the
/// second monitor).
enum OverlayDisplayScope {
    static let userDefaultsKey = "overlayOnPointerDisplayOnly"

    /// Off unless the user turned it on in Settings.
    static var pointerDisplayOnly: Bool {
        UserDefaults.standard.bool(forKey: userDefaultsKey)
    }

    /// The positions in `frames` that get an overlay.
    ///
    /// - Parameters:
    ///   - frames: Display frames in `NSScreen.screens` order (global coordinates).
    ///   - pointer: The pointer position (`NSEvent.mouseLocation`).
    ///   - preferredFrame: A display that must get the overlay when it is still
    ///     connected, such as the display of the area "Capture last area" restores.
    ///   - pointerDisplayOnly: The user's setting.
    static func displayIndices(
        frames: [NSRect],
        pointer: NSPoint,
        preferredFrame: NSRect?,
        pointerDisplayOnly: Bool
    ) -> [Int] {
        let all = Array(frames.indices)
        guard pointerDisplayOnly, frames.count > 1 else { return all }

        if let preferredFrame, let index = frames.firstIndex(of: preferredFrame) {
            return [index]
        }
        if let index = frames.firstIndex(where: { $0.contains(pointer) }) {
            return [index]
        }
        // The pointer can sit exactly on a display's top or right edge, which
        // `NSRect.contains` excludes. Use the nearest display instead.
        guard let nearest = all.min(by: {
            distance(from: pointer, to: frames[$0]) < distance(from: pointer, to: frames[$1])
        }) else { return all }
        return [nearest]
    }

    /// The screens that get an overlay for this capture.
    static func screens(
        from screens: [NSScreen],
        pointer: NSPoint,
        preferredFrame: NSRect?
    ) -> [NSScreen] {
        displayIndices(
            frames: screens.map(\.frame),
            pointer: pointer,
            preferredFrame: preferredFrame,
            pointerDisplayOnly: pointerDisplayOnly
        ).map { screens[$0] }
    }

    private static func distance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
