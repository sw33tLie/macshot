import Cocoa

/// Brief floating confirmation for the magnifier's copy-and-exit flow: the
/// overlay is gone by then, so the feedback has to live in its own panel.
/// Follows the upload toast's pill style and auto-dismisses in about a second.
@MainActor
final class ColorCopyToastController {

    private static var current: ColorCopyToastController?

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    static func show(color: NSColor, text: String) {
        current?.dismissImmediately()
        let toast = ColorCopyToastController()
        current = toast
        toast.present(color: color, text: text)
    }

    private func present(color: NSColor, text: String) {
        let message = String(format: L("Copied %@"), text)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let textSize = (message as NSString).size(withAttributes: [.font: font])

        let swatchSize: CGFloat = 15
        let hPad: CGFloat = 10
        let gap: CGFloat = 7
        let width = hPad + swatchSize + gap + ceil(textSize.width) + hPad + 2
        let height: CGFloat = 30

        // Near the cursor, nudged down-right so it never covers the pick point;
        // flipped and clamped like the magnifier panel itself.
        let mouse = NSEvent.mouseLocation
        var x = mouse.x + 14
        var y = mouse.y - height - 12
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            if x + width > visible.maxX - 6 { x = mouse.x - width - 14 }
            if y < visible.minY + 6 { y = mouse.y + 12 }
            x = min(max(x, visible.minX + 6), visible.maxX - 6 - width)
            y = min(max(y, visible.minY + 6), visible.maxY - 6 - height)
        }

        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Above the capture overlays (they sit at level 257): the selected-state
        // copy confirms while they are still on screen.
        panel.level = NSWindow.Level(258)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.contentView = ColorCopyToastView(
            frame: NSRect(origin: .zero, size: NSSize(width: width, height: height)),
            color: color, message: message, font: font)
        panel.orderFrontRegardless()
        self.panel = panel

        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func fadeOut() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // Completion handlers are nonisolated; hop back for the teardown.
            Task { @MainActor [weak self] in
                self?.dismissImmediately()
            }
        })
    }

    private func dismissImmediately() {
        dismissWorkItem?.cancel()
        panel?.close()
        panel = nil
        if ColorCopyToastController.current === self {
            ColorCopyToastController.current = nil
        }
    }
}

/// Pill with the picked color as a swatch next to the copied value.
private final class ColorCopyToastView: NSView {

    private let swatchColor: NSColor
    private let message: String
    private let font: NSFont

    init(frame: NSRect, color: NSColor, message: String, font: NSFont) {
        swatchColor = color
        self.message = message
        self.font = font
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        (dark ? NSColor(white: 0.16, alpha: 0.95) : NSColor(white: 0.98, alpha: 0.97)).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.3).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        border.lineWidth = 0.5
        border.stroke()

        // Swatch with a hairline ring so white and black stay readable on any backdrop
        let swatchSize: CGFloat = 15
        let swatchRect = NSRect(x: 10, y: (bounds.height - swatchSize) / 2, width: swatchSize, height: swatchSize)
        let swatchPath = NSBezierPath(roundedRect: swatchRect, xRadius: 3.5, yRadius: 3.5)
        swatchColor.setFill()
        swatchPath.fill()
        NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
        swatchPath.lineWidth = 0.5
        swatchPath.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: dark ? NSColor.white : NSColor.black,
        ]
        let textX = swatchRect.maxX + 7
        let textSize = (message as NSString).size(withAttributes: attrs)
        (message as NSString).draw(
            at: NSPoint(x: textX, y: (bounds.height - textSize.height) / 2),
            withAttributes: attrs)
    }
}
