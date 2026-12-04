import Cocoa

// MARK: - Scroll Gesture Classification (Pure, Headless-Testable)

enum ThumbnailScrollGestureDirection: Equatable {
    case down
    case up
}

enum ThumbnailScrollAxis: Equatable {
    case undecided
    case horizontal
    case vertical
}

/// Normalized trackpad scroll sample used for both horizontal dismiss and
/// vertical collapse/restore gestures.
struct ThumbnailScrollSample: Equatable {
    let deltaX: CGFloat
    let deltaY: CGFloat
    let isDirectionInvertedFromDevice: Bool
    let didBegin: Bool
    let didEnd: Bool
    let hasGesturePhase: Bool
    let isMomentum: Bool
    let isTrackpadLike: Bool

    /// Positive when the user physically moves fingers downward on the trackpad;
    /// negative when moving fingers upward.
    ///
    /// In AppKit:
    /// - Natural scrolling ON (`isDirectionInvertedFromDevice == true`):
    ///   fingers moving down produce positive `scrollingDeltaY`.
    /// - Natural scrolling OFF (`isDirectionInvertedFromDevice == false`):
    ///   fingers moving down produce negative `scrollingDeltaY`.
    var physicalDownwardDelta: CGFloat {
        isDirectionInvertedFromDevice ? deltaY : -deltaY
    }

    var physicalUpwardDelta: CGFloat {
        -physicalDownwardDelta
    }

    init(
        deltaX: CGFloat,
        deltaY: CGFloat,
        isDirectionInvertedFromDevice: Bool,
        didBegin: Bool = false,
        didEnd: Bool = false,
        hasGesturePhase: Bool = true,
        isMomentum: Bool = false,
        isTrackpadLike: Bool = true
    ) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.isDirectionInvertedFromDevice = isDirectionInvertedFromDevice
        self.didBegin = didBegin
        self.didEnd = didEnd
        self.hasGesturePhase = hasGesturePhase
        self.isMomentum = isMomentum
        self.isTrackpadLike = isTrackpadLike
    }

    init(event: NSEvent) {
        let didEnd = event.phase.contains(.ended)
            || event.phase.contains(.cancelled)
            || event.momentumPhase.contains(.ended)
            || event.momentumPhase.contains(.cancelled)
        let hasGesturePhase = event.phase != [] || event.momentumPhase != []
        self.init(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            didBegin: event.phase.contains(.began),
            didEnd: didEnd,
            hasGesturePhase: hasGesturePhase,
            isMomentum: event.momentumPhase != [] && event.phase == [],
            isTrackpadLike: hasGesturePhase || event.hasPreciseScrollingDeltas
        )
    }
}

/// Separates two-finger horizontal dismiss swipes from vertical collapse/restore
/// swipes so neither gesture interferes with the other.
struct ThumbnailScrollGestureTracker: Equatable {
    static let axisLockDistance: CGFloat = 6
    static let verticalDominanceRatio: CGFloat = 1.25
    static let verticalTriggerThreshold: CGFloat = 24

    enum Action: Equatable {
        case ignore
        case horizontalDismiss
        case verticalInProgress
        case triggerVertical(ThumbnailScrollGestureDirection)
    }

    private(set) var axis: ThumbnailScrollAxis = .undecided
    private(set) var totalAbsX: CGFloat = 0
    private(set) var totalAbsY: CGFloat = 0
    private(set) var netDownward: CGFloat = 0
    private(set) var didTriggerVertical: Bool = false

    mutating func reset() {
        axis = .undecided
        totalAbsX = 0
        totalAbsY = 0
        netDownward = 0
        didTriggerVertical = false
    }

    mutating func process(_ sample: ThumbnailScrollSample, allowHorizontal: Bool) -> Action {
        guard sample.isTrackpadLike else { return .ignore }

        if sample.didBegin {
            reset()
        }

        // Ignore momentum inertia for vertical triggers so inertia from a
        // collapse or restore never accidentally fires the opposite action.
        if sample.isMomentum {
            let wasHorizontal = (axis == .horizontal)
            if sample.didEnd {
                reset()
            }
            return (allowHorizontal && wasHorizontal) ? .horizontalDismiss : .ignore
        }

        let absX = abs(sample.deltaX)
        let absY = abs(sample.deltaY)
        totalAbsX += absX
        totalAbsY += absY
        netDownward += sample.physicalDownwardDelta

        if axis == .undecided {
            if allowHorizontal && totalAbsX >= Self.axisLockDistance && totalAbsX >= totalAbsY {
                axis = .horizontal
            } else if totalAbsY >= Self.axisLockDistance && totalAbsY >= totalAbsX * Self.verticalDominanceRatio {
                axis = .vertical
            } else if !allowHorizontal && totalAbsY > 0 && totalAbsY >= totalAbsX * Self.verticalDominanceRatio {
                axis = .vertical
            }
        }

        let action: Action
        switch axis {
        case .horizontal:
            action = allowHorizontal ? .horizontalDismiss : .ignore
        case .vertical:
            if !didTriggerVertical, totalAbsY >= totalAbsX * Self.verticalDominanceRatio {
                if netDownward >= Self.verticalTriggerThreshold {
                    didTriggerVertical = true
                    action = .triggerVertical(.down)
                } else if -netDownward >= Self.verticalTriggerThreshold {
                    didTriggerVertical = true
                    action = .triggerVertical(.up)
                } else {
                    action = .verticalInProgress
                }
            } else {
                action = .verticalInProgress
            }
        case .undecided:
            if allowHorizontal && absX > max(0.5, absY) {
                axis = .horizontal
                action = .horizontalDismiss
            } else if absY > 0 && absY >= absX * Self.verticalDominanceRatio {
                action = .verticalInProgress
            } else {
                action = .ignore
            }
        }

        if sample.didEnd {
            reset()
        }
        return action
    }
}

// MARK: - Collapse/Restore State Machine (Pure, Headless-Testable)

/// Bookkeeping for collapsing floating thumbnails into the bottom-edge drawer
/// and restoring them. Pure (no windows) so transitions can be tested headless.
struct FloatingThumbnailCollapseState: Equatable {
    enum CollapseAction: Equatable {
        case none
        case collapse(count: Int)
    }

    enum RestoreAction: Equatable {
        case none
        case restore(count: Int)
    }

    enum NewCaptureAction: Equatable {
        /// Not collapsed; handle the new capture normally.
        case normal
        /// Collapsed in stack mode: restore tucked previews first, then show or update.
        case restoreAndContinue
        /// Collapsed in replace mode (`thumbnailStacking == false`):
        /// dismiss drawer and either restore the updated preview or show only the new one.
        case replaceAndDismissDrawer(restoreExisting: Bool)
    }

    enum ActiveCountAction: Equatable {
        case none
        case updateDrawer(count: Int)
        case dismissDrawer
    }

    private(set) var isCollapsed: Bool = false
    private(set) var collapsedCount: Int = 0

    mutating func collapse(activeCount: Int) -> CollapseAction {
        guard !isCollapsed, activeCount > 0 else { return .none }
        isCollapsed = true
        collapsedCount = activeCount
        return .collapse(count: activeCount)
    }

    mutating func restore(activeCount: Int) -> RestoreAction {
        guard isCollapsed else { return .none }
        isCollapsed = false
        collapsedCount = 0
        return activeCount > 0 ? .restore(count: activeCount) : .none
    }

    mutating func closeAll() -> Bool {
        guard isCollapsed else { return false }
        isCollapsed = false
        collapsedCount = 0
        return true
    }

    mutating func syncActiveCount(_ activeCount: Int) -> ActiveCountAction {
        guard isCollapsed else { return .none }
        if activeCount <= 0 {
            isCollapsed = false
            collapsedCount = 0
            return .dismissDrawer
        }
        guard activeCount != collapsedCount else { return .none }
        collapsedCount = activeCount
        return .updateDrawer(count: activeCount)
    }

    mutating func handleNewCapture(stacking: Bool, updatingExisting: Bool) -> NewCaptureAction {
        guard isCollapsed else { return .normal }
        isCollapsed = false
        collapsedCount = 0
        if stacking {
            return .restoreAndContinue
        } else {
            return .replaceAndDismissDrawer(restoreExisting: updatingExisting)
        }
    }
}

// MARK: - Drawer Geometry (Pure, Headless-Testable)

enum FloatingThumbnailDrawerLayout {
    static let height: CGFloat = 28
    static let minWidth: CGFloat = 68
    static let horizontalPadding: CGFloat = 16
    static let bottomInset: CGFloat = 6

    static func pillSize(for count: Int) -> NSSize {
        let digits = max(1, String(max(0, count)).count)
        let width = max(minWidth, 54 + CGFloat(digits) * 10)
        return NSSize(width: width, height: height)
    }

    /// Bottom-edge position matching the horizontal side of the thumbnail stack
    /// (bottom-left for left corners, bottom-right for right corners).
    static func frame(in visibleFrame: NSRect, corner: FloatingThumbnailCorner, count: Int) -> NSRect {
        let size = pillSize(for: count)
        let x = corner.isLeft
            ? visibleFrame.minX + horizontalPadding
            : visibleFrame.maxX - size.width - horizontalPadding
        let y = visibleFrame.minY + bottomInset
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}

// MARK: - Drawer Window Controller

@MainActor
final class FloatingThumbnailDrawerController: NSObject {
    private var window: NSPanel?
    private var drawerView: FloatingThumbnailDrawerView?
    private var currentCorner: FloatingThumbnailCorner = .bottomRight
    private var currentCount: Int = 0

    var onRestore: (() -> Void)?
    var onCloseAll: (() -> Void)?

    var windowNumber: CGWindowID? {
        guard let w = window else { return nil }
        return CGWindowID(w.windowNumber)
    }

    func show(count: Int, corner: FloatingThumbnailCorner) {
        guard count > 0 else {
            dismiss(animated: false)
            return
        }
        if window != nil {
            update(count: count, corner: corner)
            return
        }
        guard let screen = NSScreen.preferred else { return }

        currentCount = count
        currentCorner = corner

        let finalFrame = FloatingThumbnailDrawerLayout.frame(
            in: screen.visibleFrame, corner: corner, count: count
        )
        let startFrame = NSRect(
            x: finalFrame.minX,
            y: screen.visibleFrame.minY - finalFrame.height - 4,
            width: finalFrame.width,
            height: finalFrame.height
        )

        let panel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.acceptsMouseMovedEvents = true
        panel.alphaValue = 0

        let view = FloatingThumbnailDrawerView(count: count)
        view.frame = NSRect(origin: .zero, size: finalFrame.size)
        view.autoresizingMask = [.width, .height]
        view.onRestore = { [weak self] in self?.onRestore?() }
        view.onCloseAll = { [weak self] in self?.onCloseAll?() }

        panel.contentView = view
        self.window = panel
        self.drawerView = view

        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(finalFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func update(count: Int, corner: FloatingThumbnailCorner) {
        guard count > 0 else {
            dismiss(animated: true)
            return
        }
        guard let panel = window, let view = drawerView else {
            show(count: count, corner: corner)
            return
        }
        currentCount = count
        currentCorner = corner
        view.count = count

        if let screen = NSScreen.preferred {
            let newFrame = FloatingThumbnailDrawerLayout.frame(
                in: screen.visibleFrame, corner: corner, count: count
            )
            if panel.frame != newFrame {
                panel.setFrame(newFrame, display: true, animate: false)
            }
        }
    }

    func hideWindow() {
        window?.orderOut(nil)
    }

    func showWindow() {
        window?.orderFrontRegardless()
    }

    func dismiss(animated: Bool = true) {
        guard let panel = window else { return }
        window = nil
        drawerView = nil
        currentCount = 0

        guard animated else {
            panel.orderOut(nil)
            panel.close()
            return
        }

        let frame = panel.frame
        let endFrame = NSRect(
            x: frame.minX,
            y: frame.minY - frame.height - 6,
            width: frame.width,
            height: frame.height
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
                panel.close()
            }
        })
    }
}

// MARK: - Drawer Pill View

private final class FloatingThumbnailDrawerView: NSView {
    var onRestore: (() -> Void)?
    var onCloseAll: (() -> Void)?

    var count: Int {
        didSet {
            if count != oldValue {
                updateToolTip()
                needsDisplay = true
            }
        }
    }

    private var isHovering = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?
    private var scrollTracker = ThumbnailScrollGestureTracker()
    private var scrollResetTask: DispatchWorkItem?

    init(count: Int) {
        self.count = count
        super.init(frame: .zero)
        appearance = ToolbarLayout.appearance
        updateToolTip()
        updateTrackingArea()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hudColorsChanged),
            name: .toolbarColorsDidChange,
            object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func hudColorsChanged() {
        appearance = ToolbarLayout.appearance
        needsDisplay = true
    }

    private func updateToolTip() {
        let noun = count == 1 ? "preview" : "previews"
        toolTip = "Click or swipe up to show \(count) hidden \(noun)"
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    private func updateTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        isPressed = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        needsDisplay = true
        let point = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(point) {
            onRestore?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(ImageContextMenu.item(
            title: "Show Previews",
            symbolName: "chevron.up.circle",
            action: #selector(contextShowPreviews),
            target: self
        ))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(ImageContextMenu.item(
            title: L("Close All"),
            symbolName: "xmark.circle",
            action: #selector(contextCloseAll),
            target: self
        ))
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func contextShowPreviews() {
        onRestore?()
    }

    @objc private func contextCloseAll() {
        onCloseAll?()
    }

    override func scrollWheel(with event: NSEvent) {
        let sample = ThumbnailScrollSample(event: event)
        let action = scrollTracker.process(sample, allowHorizontal: false)

        if !sample.hasGesturePhase && !sample.didEnd {
            scrollResetTask?.cancel()
            let task = DispatchWorkItem { [weak self] in
                self?.scrollTracker.reset()
            }
            scrollResetTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
        } else if sample.didEnd {
            scrollResetTask?.cancel()
            scrollResetTask = nil
        }

        if case .triggerVertical(.up) = action {
            scrollResetTask?.cancel()
            scrollResetTask = nil
            onRestore?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let pill = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        let isLight = ToolbarLayout.usesLightPalette
        let bgAlpha: CGFloat = isHovering ? (isLight ? 1.0 : 0.96) : (isLight ? 0.94 : 0.88)
        ToolbarLayout.bgColor.withAlphaComponent(bgAlpha).setFill()
        pill.fill()

        let iconColor = ToolbarLayout.iconColor
        if isPressed {
            iconColor.withAlphaComponent(isLight ? 0.14 : 0.18).setFill()
            pill.fill()
        } else if isHovering {
            iconColor.withAlphaComponent(isLight ? 0.07 : 0.11).setFill()
            pill.fill()
        }

        let borderColor = isLight
            ? NSColor.black.withAlphaComponent(isHovering ? 0.24 : 0.14)
            : NSColor.white.withAlphaComponent(isHovering ? 0.36 : 0.22)
        borderColor.setStroke()
        pill.lineWidth = 1
        pill.stroke()

        // Layout: [chevron.up] [gap] [count pill]
        let chevronSize = NSSize(width: 12, height: 12)
        let countFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let countString = "\(count)" as NSString
        let countAttrs: [NSAttributedString.Key: Any] = [
            .font: countFont,
            .foregroundColor: iconColor,
        ]
        let textSize = countString.size(withAttributes: countAttrs)
        let badgeHeight: CGFloat = 18
        let badgeWidth = max(badgeHeight, ceil(textSize.width) + 10)
        let gap: CGFloat = 6
        let totalWidth = chevronSize.width + gap + badgeWidth
        let startX = round(rect.midX - totalWidth / 2)

        if let symbol = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Show Previews") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            let configured = symbol.withSymbolConfiguration(cfg) ?? symbol
            let tinted = tintedImage(configured, color: iconColor)
            let iconRect = NSRect(
                x: startX,
                y: round(rect.midY - chevronSize.height / 2),
                width: chevronSize.width,
                height: chevronSize.height
            )
            tinted.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        let badgeRect = NSRect(
            x: startX + chevronSize.width + gap,
            y: round(rect.midY - badgeHeight / 2),
            width: badgeWidth,
            height: badgeHeight
        )
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2)
        iconColor.withAlphaComponent(isLight ? 0.10 : 0.16).setFill()
        badgePath.fill()

        let textPoint = NSPoint(
            x: badgeRect.midX - textSize.width / 2,
            y: badgeRect.midY - textSize.height / 2
        )
        countString.draw(at: textPoint, withAttributes: countAttrs)
    }

    private func tintedImage(_ image: NSImage, color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            color.setFill()
            rect.fill()
            image.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
    }
}
