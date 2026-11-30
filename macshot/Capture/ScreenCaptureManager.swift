import Cocoa
import ScreenCaptureKit

struct ScreenCapture {
    let screen: NSScreen
    let image: CGImage
}

class ScreenCaptureManager {

    struct ImmediateCaptureContext {
        let screens: [NSScreen]
        let mainHeight: CGFloat
        let mouseLocation: NSPoint
        let cursor: CursorCapture?
    }

    struct CursorCapture {
        let image: CGImage
        let size: NSSize
        let hotSpot: NSPoint
    }

    // MARK: - SCShareableContent cache

    /// Cached shareable content to avoid repeated (slow) enumeration.
    private static var cachedContent: SCShareableContent?
    private static var cachedContentTime: Date = .distantPast
    /// Cache is valid for 2 seconds — long enough to survive the hotkey→capture gap,
    /// short enough that display changes are picked up.
    private static let cacheTTL: TimeInterval = 2.0

    /// Fetch shareable content, using a short-lived cache to avoid redundant enumeration.
    private static func shareableContent() async throws -> SCShareableContent {
        if let cached = cachedContent, Date().timeIntervalSince(cachedContentTime) < cacheTTL {
            return cached
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true)
        cachedContent = content
        cachedContentTime = Date()
        return content
    }

    /// Pre-warm the shareable content cache so the next capture is instant.
    /// Call this when the menu bar opens or a hotkey is pressed — before the actual capture starts.
    static func prewarm() {
        Task {
            _ = try? await shareableContent()
        }
    }

    /// Synchronous WindowServer snapshot used by global hotkeys before macshot
    /// activates. This preserves transient UI such as menu extras, app menus,
    /// Raycast/Spotlight-style panels, and other windows that disappear as soon
    /// as focus changes.
    static func makeImmediateCaptureContext(timing: (@Sendable (String) -> Void)? = nil) -> ImmediateCaptureContext {
        timing?("makeImmediateCaptureContext NSScreen.screens begin")
        let screens = NSScreen.screens
        timing?("makeImmediateCaptureContext NSScreen.screens end count=\(screens.count)")
        let mainHeight = screens.first?.frame.height ?? 0
        let mouseLocation = NSEvent.mouseLocation
        let includeCursor = UserDefaults.standard.bool(forKey: "captureCursor")
        let cursor: CursorCapture?
        if includeCursor {
            timing?("makeImmediateCaptureContext cursor capture begin")
            let current = NSCursor.current
            let image = current.image
            if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                cursor = CursorCapture(image: cgImage, size: image.size, hotSpot: current.hotSpot)
            } else {
                cursor = nil
            }
            timing?("makeImmediateCaptureContext cursor capture end captured=\(cursor != nil)")
        } else {
            cursor = nil
        }

        return ImmediateCaptureContext(
            screens: screens,
            mainHeight: mainHeight,
            mouseLocation: mouseLocation,
            cursor: cursor)
    }

    static func captureAllScreensImmediately(
        context: ImmediateCaptureContext,
        timing: (@Sendable (String) -> Void)? = nil
    ) -> [ScreenCapture] {
        timing?("captureAllScreensImmediately screens=\(context.screens.count)")
        return context.screens.enumerated().compactMap { index, screen in
            let cgRect = CGRect(
                x: screen.frame.origin.x,
                y: context.mainHeight - screen.frame.origin.y - screen.frame.height,
                width: screen.frame.width,
                height: screen.frame.height)
            timing?("CGWindowListCreateImage begin screen=\(index)")
            guard
                let image = CGWindowListCreateImage(
                    cgRect, .optionAll, kCGNullWindowID, .bestResolution
                )
            else {
                timing?("CGWindowListCreateImage failed screen=\(index)")
                return nil
            }
            timing?("CGWindowListCreateImage end screen=\(index) pixels=\(image.width)x\(image.height)")
            let finalImage: CGImage
            if let cursor = context.cursor {
                timing?("draw cursor begin screen=\(index)")
                finalImage = imageByDrawingCursor(
                    cursor, onto: image, screen: screen, mouseLocation: context.mouseLocation)
                timing?("draw cursor end screen=\(index)")
            } else {
                finalImage = image
            }
            return ScreenCapture(screen: screen, image: finalImage)
        }
    }

    /// SCScreenshotManager-based immediate capture (macOS 14+). Unlike
    /// `captureAllScreensImmediately` (which uses CGWindowListCreateImage and
    /// cannot exclude the WindowServer-composited cursor — notably the enlarged
    /// shake-to-find / accessibility pointer), SCK never paints the cursor when
    /// `showsCursor` is false, so the "Capture mouse cursor" toggle is honored
    /// for the enlarged cursor too.
    ///
    /// On macOS 26+, first uses the rect-based screenshot API. That avoids
    /// enumerating SCShareableContent in the hot path, while still freezing
    /// trigger-time pixels before the overlay is ordered front. If that fails,
    /// falls back to the older content-filter path, which fetches fresh
    /// shareable content so transient UI present at hotkey time — open menus,
    /// Spotlight/Raycast panels — is in the window list and gets captured.
    /// Returns nil on any failure so the caller can fall back to the synchronous
    /// CGWindowListCreateImage path.
    @available(macOS 14.0, *)
    static func captureAllScreensImmediatelySCK(
        priorityScreen: NSScreen? = nil,
        timing: (@Sendable (String) -> Void)? = nil,
        onCapture: ((ScreenCapture) -> Void)? = nil
    ) async -> [ScreenCapture]? {
        let showsCursor = UserDefaults.standard.bool(forKey: "captureCursor")
        if #available(macOS 26.0, *) {
            if let captures = await captureAllScreensImmediatelySCKRect(
                showsCursor: showsCursor,
                priorityScreen: priorityScreen,
                timing: timing,
                onCapture: onCapture
            ) {
                return captures
            }
        }

        timing?("SCK immediate: shareable content begin")
        guard
            let content = try? await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true)
        else {
            timing?("SCK immediate: shareable content failed — fallback")
            return nil
        }
        timing?("SCK immediate: shareable content end displays=\(content.displays.count) windows=\(content.windows.count)")

        let screens = NSScreen.screens
        var pairs: [(SCDisplay, NSScreen)] = []
        for display in content.displays {
            if let screen = screens.first(where: { nsScreen in
                let screenNumber =
                    nsScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? CGDirectDisplayID
                return screenNumber == display.displayID
            }) {
                pairs.append((display, screen))
            }
        }
        guard !pairs.isEmpty else {
            timing?("SCK immediate: no display-screen pairs — fallback")
            return nil
        }

        let captures = await withTaskGroup(
            of: ScreenCapture?.self, returning: [ScreenCapture].self
        ) { group in
            for (index, pair) in pairs.enumerated() {
                let (display, screen) = pair
                group.addTask {
                    // Capture the whole display, excluding nothing: transient UI
                    // must be preserved. The cursor is controlled by showsCursor,
                    // not by the window list.
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let config = SCStreamConfiguration()
                    let scale = Int(screen.backingScaleFactor)
                    config.width = display.width * scale
                    config.height = display.height * scale
                    config.showsCursor = showsCursor
                    config.captureResolution = .best
                    timing?("SCK immediate capture begin display=\(index)")
                    guard
                        let image = try? await SCScreenshotManager.captureImage(
                            contentFilter: filter, configuration: config)
                    else {
                        timing?("SCK immediate capture failed display=\(index)")
                        return nil
                    }
                    timing?("SCK immediate capture end display=\(index) pixels=\(image.width)x\(image.height)")
                    return ScreenCapture(screen: screen, image: image)
                }
            }
            var results: [ScreenCapture] = []
            for await capture in group { if let capture = capture { results.append(capture) } }
            return results
        }

        // If SCK couldn't produce an image for every display, fall back rather
        // than show a partial capture.
        guard captures.count == pairs.count else {
            timing?("SCK immediate: partial captures \(captures.count)/\(pairs.count) — fallback")
            return nil
        }
        return captures
    }

    @available(macOS 26.0, *)
    private static func captureAllScreensImmediatelySCKRect(
        showsCursor: Bool,
        priorityScreen: NSScreen? = nil,
        timing: (@Sendable (String) -> Void)? = nil,
        onCapture: ((ScreenCapture) -> Void)? = nil
    ) async -> [ScreenCapture]? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            timing?("SCK rect immediate: no screens — fallback")
            return nil
        }

        timing?("SCK rect immediate: begin screens=\(screens.count)")
        // SCScreenshotManager.captureScreenshot(rect:) takes CoreGraphics display
        // space: origin at the TOP-left of the primary display, y down. NSScreen
        // frames are AppKit space: origin at the BOTTOM-left of the primary, y up.
        // The two only coincide for the primary display — non-primary screens
        // captured with the raw AppKit frame come back vertically shifted with a
        // black stripe where the rect fell off the display (#291, #294).
        guard let primaryScreen = screens.first else { return [] }
        let primaryHeight = primaryScreen.frame.maxY
        // NOTE: capture displays SEQUENTIALLY, not concurrently.
        // On macOS 26 replayd serialises concurrent SCScreenshotManager requests
        // anyway, and charges ~1.3s per queued request instead of ~380ms. On a
        // 4-display Mac that is 3.9s concurrent vs 1.5s sequential (2.5x).
        // Capture the cursor's display first and hand each capture back through
        // onCapture the moment it lands, so the overlay on the display the user
        // is looking at goes interactive after ONE capture, not after all of them.
        var order = Array(screens.enumerated())
        if let priority = priorityScreen,
           let hit = order.firstIndex(where: { $0.element === priority }), hit != 0 {
            let entry = order.remove(at: hit)
            order.insert(entry, at: 0)
            timing?("SCK rect: prioritised cursor display index=\(entry.offset)")
        }
        var captures: [ScreenCapture] = []
        for (index, screen) in order {
            let appKitFrame = screen.frame
            let rect = CGRect(
                x: appKitFrame.origin.x,
                y: primaryHeight - appKitFrame.maxY,
                width: appKitFrame.width,
                height: appKitFrame.height)
            let config = SCScreenshotConfiguration()
            config.width = Int(rect.width * screen.backingScaleFactor)
            config.height = Int(rect.height * screen.backingScaleFactor)
            config.showsCursor = showsCursor
            // Rectangle screenshots omit window framing by default on
            // macOS 26. Preserve the shadows visible on the desktop.
            config.ignoreShadows = false
            config.displayIntent = .local
            config.dynamicRange = .sdr
            timing?("SCK rect capture begin screen=\(index) rect=\(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))x\(Int(rect.height))")
            let result = await captureScreenshotOutput(rect: rect, configuration: config)
            guard
                result.error == nil,
                let output = result.output,
                let image = output.sdrImage ?? output.hdrImage
            else {
                let reason = result.error?.localizedDescription ?? "no image returned"
                timing?("SCK rect capture failed screen=\(index) error=\(reason)")
                continue
            }
            timing?("SCK rect capture end screen=\(index) pixels=\(image.width)x\(image.height)")
            // On some setups (macOS 27, closed-lid MacBook, two 5K displays at
            // 2x) the main display comes back as a full-size buffer with only
            // the 1x content painted top-left. The content-filter path
            // captures it correctly.
            if isUnderPaintedCapture(image) {
                timing?("SCK rect capture under-painted screen=\(index) pixels=\(image.width)x\(image.height), fallback")
                return nil
            }
            let capture = ScreenCapture(screen: screen, image: image)
            captures.append(capture)
            onCapture?(capture)
        }

        guard captures.count == screens.count else {
            timing?("SCK rect immediate: partial captures \(captures.count)/\(screens.count) — fallback")
            return nil
        }

        timing?("SCK rect immediate: end")
        return captures
    }

    /// True when a display capture has transparent pixels in its top-right,
    /// bottom-left and bottom-right corners and inside its bottom-right
    /// quadrant. A display is opaque everywhere, so this means the buffer is
    /// larger than what was painted into it. The quadrant probe keeps a
    /// display whose corners alone come back clear (rounded corners) from
    /// being sent down the slower fallback on every capture.
    /// Reads four pixels, not the whole buffer.
    static func isUnderPaintedCapture(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return true }
        let probes = [(width - 1, 0), (0, height - 1), (width - 1, height - 1),
                      (width * 3 / 4, height * 3 / 4)]
        return probes.allSatisfy { alpha(of: image, x: $0.0, y: $0.1) == 0 }
    }

    /// Alpha of one pixel, `y` counted from the top. Nil if it can't be read.
    private static func alpha(of image: CGImage, x: Int, y: Int) -> UInt8? {
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return drawn ? rgba[3] : nil
    }

    @available(macOS 26.0, *)
    private static func captureScreenshotOutput(
        rect: CGRect,
        configuration: SCScreenshotConfiguration
    ) async -> (output: SCScreenshotOutput?, error: Error?) {
        await withCheckedContinuation { continuation in
            SCScreenshotManager.captureScreenshot(rect: rect, configuration: configuration) {
                output,
                error in
                continuation.resume(returning: (output, error))
            }
        }
    }

    static func makeDisplayPreviewImage(from image: CGImage, maxPixelDimension: Int = 1400) -> CGImage {
        let maxDimension = max(image.width, image.height)
        guard maxDimension > maxPixelDimension else { return image }

        let scale = CGFloat(maxPixelDimension) / CGFloat(maxDimension)
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    private static func imageByDrawingCursor(
        _ cursor: CursorCapture, onto image: CGImage, screen: NSScreen, mouseLocation: NSPoint
    ) -> CGImage {
        guard screen.frame.contains(mouseLocation) else { return image }

        guard
            let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }

        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: imageRect)

        let scaleX = CGFloat(image.width) / screen.frame.width
        let scaleY = CGFloat(image.height) / screen.frame.height

        let localMouse = NSPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY)
        let cursorRect = CGRect(
            x: (localMouse.x - cursor.hotSpot.x) * scaleX,
            y: (localMouse.y - cursor.hotSpot.y) * scaleY,
            width: cursor.size.width * scaleX,
            height: cursor.size.height * scaleY)
        context.draw(cursor.image, in: cursorRect)

        return context.makeImage() ?? image
    }

    static func captureAllScreens(
        excludingWindowNumbers: [CGWindowID] = [],
        timing: (@Sendable (String) -> Void)? = nil,
        completion: @escaping ([ScreenCapture]) -> Void
    ) {
        Task {
            do {
                timing?("captureAllScreens Task entered")
                // When excluding windows, fetch fresh content so newly-created
                // windows (e.g. thumbnails spawned after the cache was built) are
                // present in the window list and can actually be excluded.
                let content: SCShareableContent
                if !excludingWindowNumbers.isEmpty {
                    timing?("SCShareableContent fresh begin")
                    content = try await SCShareableContent.excludingDesktopWindows(
                        true, onScreenWindowsOnly: true)
                    timing?("SCShareableContent fresh end displays=\(content.displays.count) windows=\(content.windows.count)")
                } else {
                    timing?("SCShareableContent cached begin")
                    content = try await shareableContent()
                    timing?("SCShareableContent cached end displays=\(content.displays.count) windows=\(content.windows.count)")
                }
                let displays = content.displays
                timing?("captureAllScreens NSScreen.screens begin")
                let screens = NSScreen.screens
                timing?("captureAllScreens NSScreen.screens end count=\(screens.count)")

                // Resolve window numbers to SCWindow objects for exclusion
                timing?("resolve excluded windows begin count=\(excludingWindowNumbers.count)")
                let excludedSCWindows: [SCWindow] = excludingWindowNumbers.compactMap { wid in
                    content.windows.first(where: { CGWindowID($0.windowID) == wid })
                }
                timing?("resolve excluded windows end matched=\(excludedSCWindows.count)")

                // Build display-screen pairs
                timing?("build display-screen pairs begin displays=\(displays.count)")
                var pairs: [(SCDisplay, NSScreen)] = []
                for display in displays {
                    if let screen = screens.first(where: { nsScreen in
                        let screenNumber =
                            nsScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                            as? CGDirectDisplayID
                        return screenNumber == display.displayID
                    }) {
                        pairs.append((display, screen))
                    }
                }
                timing?("build display-screen pairs end pairs=\(pairs.count)")

                // Capture all displays concurrently
                timing?("SCScreenshot capture group begin pairs=\(pairs.count)")
                let captures = await withTaskGroup(
                    of: ScreenCapture?.self, returning: [ScreenCapture].self
                ) { group in
                    for (index, pair) in pairs.enumerated() {
                        let (display, screen) = pair
                        group.addTask {
                            if #available(macOS 14.0, *) {
                                // SCScreenshotManager: single-shot API, no stream overhead
                                timing?("SCScreenshotManager capture begin display=\(index)")
                                let filter = SCContentFilter(
                                    display: display, excludingWindows: excludedSCWindows)
                                let config = SCStreamConfiguration()
                                let scale = Int(screen.backingScaleFactor)
                                config.width = display.width * scale
                                config.height = display.height * scale
                                config.showsCursor = UserDefaults.standard.bool(
                                    forKey: "captureCursor")
                                config.captureResolution = .best

                                guard
                                    let image = try? await SCScreenshotManager.captureImage(
                                        contentFilter: filter, configuration: config
                                    )
                                else {
                                    timing?("SCScreenshotManager capture failed display=\(index)")
                                    return nil
                                }
                                timing?("SCScreenshotManager capture end display=\(index) pixels=\(image.width)x\(image.height)")
                                return ScreenCapture(screen: screen, image: image)
                            } else {
                                // macOS 12.3–13.x: use CGWindowListCreateImage which returns
                                // a CGImage directly — no pixel buffer format ambiguity.
                                // Convert the AppKit screen frame (bottom-left origin) to the
                                // CGDisplay coordinate space (top-left origin) for the capture rect.
                                let mainHeight =
                                    NSScreen.screens.first?.frame.height ?? screen.frame.height
                                let cgRect = CGRect(
                                    x: screen.frame.origin.x,
                                    y: mainHeight - screen.frame.origin.y - screen.frame.height,
                                    width: screen.frame.width,
                                    height: screen.frame.height)
                                timing?("fallback CGWindowListCreateImage begin display=\(index)")
                                guard
                                    let image = CGWindowListCreateImage(
                                        cgRect, .optionAll, kCGNullWindowID, .bestResolution
                                    )
                                else {
                                    timing?("fallback CGWindowListCreateImage failed display=\(index)")
                                    return nil
                                }
                                timing?("fallback CGWindowListCreateImage end display=\(index) pixels=\(image.width)x\(image.height)")
                                return ScreenCapture(screen: screen, image: image)
                            }
                        }
                    }
                    var results: [ScreenCapture] = []
                    for await capture in group {
                        if let capture = capture {
                            results.append(capture)
                        }
                    }
                    return results
                }
                timing?("SCScreenshot capture group end captures=\(captures.count)")

                await MainActor.run { completion(captures) }
            } catch {
                timing?("captureAllScreens error \(error.localizedDescription)")
                #if DEBUG
                    NSLog("macshot: screen capture error: \(error.localizedDescription)")
                #endif
                await MainActor.run { completion([]) }
            }
        }
    }

    // MARK: - Single window capture (with transparency)

    /// A window captured on its own: transparent outside its rounded corners
    /// and, when asked for, carrying its system shadow.
    struct WindowCapture {
        let image: CGImage
        /// The window frame in CG global coordinates (top-left origin, points).
        let frame: CGRect
        /// How far the shadow in `image` reaches past `frame`, in points.
        let shadowInsets: WindowShadowInsets
    }

    /// UserDefaults key for Settings > "Include shadow in window captures".
    static let windowCaptureIncludesShadowKey = "windowCaptureIncludesShadow"

    static var windowCaptureIncludesShadow: Bool {
        UserDefaults.standard.object(forKey: windowCaptureIncludesShadowKey) as? Bool ?? true
    }

    /// Transparent room on every side of a shadowed window's canvas. The
    /// filter's content rect excludes the shadow (up to 74 pt below the key
    /// window, see `WindowShadowGeometry`), and a canvas the shadow doesn't
    /// fit makes ScreenCaptureKit shrink the window. The unused room is trimmed.
    static let windowShadowCanvasPadding: CGFloat = 128

    /// Captures one window by its CGWindowID. A shadowed capture whose window
    /// can't be located in the pixels falls back to the window alone.
    static func captureWindow(
        windowID: CGWindowID, scale: CGFloat, includeShadow: Bool
    ) async -> WindowCapture? {
        if #available(macOS 14.2, *),
           let content = try? await SCShareableContent.excludingDesktopWindows(
               false, onScreenWindowsOnly: true),
           let window = content.windows.first(where: { CGWindowID($0.windowID) == windowID }) {
            let filter = SCContentFilter(desktopIndependentWindow: window)
            if includeShadow,
               let capture = await captureIndependentWindow(
                   filter: filter, frame: window.frame, scale: scale, includeShadow: true) {
                return capture
            }
            if let capture = await captureIndependentWindow(
                filter: filter, frame: window.frame, scale: scale, includeShadow: false) {
                return capture
            }
        }
        return captureWindowViaWindowList(windowID: windowID, scale: scale, includeShadow: includeShadow)
    }

    @available(macOS 14.2, *)
    private static func captureIndependentWindow(
        filter: SCContentFilter, frame: CGRect, scale: CGFloat, includeShadow: Bool
    ) async -> WindowCapture? {
        let padding = includeShadow ? windowShadowCanvasPadding : 0
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = !includeShadow
        config.width = Int(((frame.width + padding * 2) * scale).rounded())
        config.height = Int(((frame.height + padding * 2) * scale).rounded())
        config.scalesToFit = false
        config.showsCursor = false
        config.captureResolution = .best
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: config)
        else { return nil }
        guard includeShadow else {
            return WindowCapture(image: image, frame: frame, shadowInsets: .zero)
        }
        return isolatedWindowCapture(image, frame: frame, scale: scale)
    }

    /// macOS 12.3–14.1, or ScreenCaptureKit failed. Without framing the image is
    /// exactly the window; with it, the window's shadow bounds.
    private static func captureWindowViaWindowList(
        windowID: CGWindowID, scale: CGFloat, includeShadow: Bool
    ) -> WindowCapture? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID)
                as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds)
        else { return nil }
        if includeShadow,
           let image = CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, [.bestResolution]),
           let capture = isolatedWindowCapture(image, frame: frame, scale: scale) {
            return capture
        }
        guard let image = CGWindowListCreateImage(
            .null, .optionIncludingWindow, windowID, [.boundsIgnoreFraming, .bestResolution])
        else { return nil }
        return WindowCapture(image: image, frame: frame, shadowInsets: .zero)
    }

    private static func isolatedWindowCapture(
        _ image: CGImage, frame: CGRect, scale: CGFloat
    ) -> WindowCapture? {
        let windowPixelSize = CGSize(
            width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        guard let isolated = WindowShadowGeometry.isolateWindow(
            in: image, windowPixelSize: windowPixelSize)
        else { return nil }
        return WindowCapture(
            image: isolated.image, frame: frame, shadowInsets: isolated.insets.scaled(by: 1 / scale))
    }
}
