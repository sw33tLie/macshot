import Cocoa
import QuickLookUI

enum ImageContextTransform: Int {
    case rotateLeft
    case rotateRight
    case flipHorizontal
    case flipVertical

    var title: String {
        switch self {
        case .rotateLeft: return L("Rotate Left")
        case .rotateRight: return L("Rotate Right")
        case .flipHorizontal: return L("Flip Horizontal")
        case .flipVertical: return L("Flip Vertical")
        }
    }

    var symbolName: String {
        switch self {
        case .rotateLeft: return "rotate.left"
        case .rotateRight: return "rotate.right"
        case .flipHorizontal: return "flip.horizontal"
        case .flipVertical: return "flip.vertical"
        }
    }
}

extension NSImage {
    func macshotTransformed(_ transform: ImageContextTransform) -> NSImage? {
        guard size.width > 0, size.height > 0 else { return nil }

        let sourceSize = size
        let outputSize: NSSize
        switch transform {
        case .rotateLeft, .rotateRight:
            outputSize = NSSize(width: sourceSize.height, height: sourceSize.width)
        case .flipHorizontal, .flipVertical:
            outputSize = sourceSize
        }

        return NSImage(size: outputSize, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.interpolationQuality = .high

            switch transform {
            case .rotateLeft:
                context.translateBy(x: sourceSize.height, y: 0)
                context.rotate(by: .pi / 2)
            case .rotateRight:
                context.translateBy(x: 0, y: sourceSize.width)
                context.rotate(by: -.pi / 2)
            case .flipHorizontal:
                context.translateBy(x: sourceSize.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            case .flipVertical:
                context.translateBy(x: 0, y: sourceSize.height)
                context.scaleBy(x: 1, y: -1)
            }

            self.draw(
                in: NSRect(origin: .zero, size: sourceSize),
                from: .zero,
                operation: .copy,
                fraction: 1.0
            )
            return true
        }
    }
}

enum ImageContextMenu {
    static func item(
        title: String,
        symbolName: String?,
        action: Selector?,
        target: AnyObject?,
        keyEquivalent: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = target
        if let symbolName,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            item.image = image
        }
        return item
    }

    static func addTransformItems(
        to menu: NSMenu,
        target: AnyObject,
        action: Selector,
        representedObject: Any? = nil
    ) {
        for transform in [ImageContextTransform.rotateLeft, .rotateRight, .flipHorizontal, .flipVertical] {
            let item = item(
                title: transform.title,
                symbolName: transform.symbolName,
                action: action,
                target: target
            )
            item.tag = transform.rawValue
            item.representedObject = representedObject
            menu.addItem(item)
        }
    }

    static func openWithItem(fileURL: URL, target: AnyObject, action: Selector) -> NSMenuItem {
        let root = item(title: L("Open With"), symbolName: "arrow.up.right.square", action: nil, target: nil)
        let submenu = NSMenu()
        let appURLs = orderedApplicationURLs(for: fileURL)
        if appURLs.isEmpty {
            let empty = NSMenuItem(title: L("No Apps Available"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for appURL in appURLs {
                let appItem = NSMenuItem(title: applicationDisplayName(for: appURL), action: action, keyEquivalent: "")
                appItem.target = target
                appItem.representedObject = appURL
                appItem.image = NSWorkspace.shared.icon(forFile: appURL.path)
                appItem.image?.size = NSSize(width: 16, height: 16)
                submenu.addItem(appItem)
            }
        }
        root.submenu = submenu
        return root
    }

    static func shareItem(fileURL: URL, target: AnyObject, action: Selector) -> NSMenuItem {
        let root = item(title: L("Share"), symbolName: "square.and.arrow.up", action: nil, target: nil)
        let submenu = NSMenu()
        let services = NSSharingService.sharingServices(forItems: [fileURL])
        if services.isEmpty {
            let empty = NSMenuItem(title: L("No Share Services"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for service in services {
                let serviceItem = NSMenuItem(title: service.title, action: action, keyEquivalent: "")
                serviceItem.target = target
                serviceItem.representedObject = service
                serviceItem.image = service.image
                serviceItem.image?.size = NSSize(width: 16, height: 16)
                submenu.addItem(serviceItem)
            }
        }
        root.submenu = submenu
        return root
    }

    private static func orderedApplicationURLs(for fileURL: URL) -> [URL] {
        var result: [URL] = []
        if let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: fileURL) {
            result.append(defaultApp)
        }
        for appURL in NSWorkspace.shared.urlsForApplications(toOpen: fileURL) {
            if !result.contains(appURL) {
                result.append(appURL)
            }
        }
        return result
    }

    private static func applicationDisplayName(for appURL: URL) -> String {
        if let bundle = Bundle(url: appURL) {
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !name.isEmpty {
                return name
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
        }
        return appURL.deletingPathExtension().lastPathComponent
    }
}

/// What a plain click on the floating preview (outside its buttons) does.
enum ThumbnailClickAction: String, CaseIterable {
    case dismiss
    case openEditor
    case copy
    case nothing

    static let userDefaultsKey = "thumbnailClickAction"

    static var current: ThumbnailClickAction {
        UserDefaults.standard.string(forKey: userDefaultsKey).flatMap(Self.init(rawValue:)) ?? .dismiss
    }
}

/// What happens to the floating preview while it is open in the editor.
enum ThumbnailEditBehavior: String, CaseIterable {
    /// Close the preview as soon as the editor opens.
    case dismiss
    /// Keep the preview in the stack; it updates whenever the editor saves.
    case keep
    /// Hide the preview while editing and bring it back on top of the stack
    /// (with the edited image) when the editor closes.
    case returnAfterClose

    static let userDefaultsKey = "thumbnailEditBehavior"

    static var current: ThumbnailEditBehavior {
        UserDefaults.standard.string(forKey: userDefaultsKey).flatMap(Self.init(rawValue:)) ?? .dismiss
    }
}

/// Bookkeeping for a floating preview whose capture is open in one or more
/// editors. Pure (no windows) so it can be tested headless.
struct ThumbnailEditingState: Equatable {
    enum OpenResult: Equatable {
        /// "Close preview": the preview goes away as the editor opens.
        case dismissPreview
        /// The preview stays where it is (dimmed) while editing.
        case keepPreview
        /// The preview leaves the stack until its last editor closes.
        case suspendPreview
    }

    enum CloseResult: Equatable {
        /// No editor opened from this preview was open.
        case ignored
        /// Another editor opened from this preview is still open.
        case stillEditing
        /// The last editor closed; the preview was visible all along.
        case finishedEditing
        /// The last editor closed; the hidden preview goes back on the stack.
        case returnToStack
    }

    /// Editors opened from this preview that are still open. While non-zero
    /// the preview never auto-dismisses.
    private(set) var openEditorCount = 0
    /// Hidden from the stack until its last editor closes.
    private(set) var isSuspended = false

    var isEditing: Bool { openEditorCount > 0 }
    /// The next `editorDidClose()` brings the hidden preview back.
    var returnsOnNextEditorClose: Bool { isSuspended && openEditorCount == 1 }

    mutating func editorWillOpen(_ behavior: ThumbnailEditBehavior) -> OpenResult {
        switch behavior {
        case .dismiss:
            return .dismissPreview
        case .keep:
            openEditorCount += 1
            return .keepPreview
        case .returnAfterClose:
            openEditorCount += 1
            if isSuspended { return .keepPreview }
            isSuspended = true
            return .suspendPreview
        }
    }

    mutating func editorDidClose() -> CloseResult {
        guard openEditorCount > 0 else { return .ignored }
        openEditorCount -= 1
        guard openEditorCount == 0 else { return .stillEditing }
        guard isSuspended else { return .finishedEditing }
        isSuspended = false
        return .returnToStack
    }
}

/// Which floating previews a new preview (or editor output) affects. Pure so
/// the stacking rules can be tested without windows.
struct FloatingThumbnailStackPlan: Equatable {
    /// Index of a preview already showing this history entry; it is updated
    /// in place instead of stacking a duplicate.
    var updateIndex: Int?
    /// Previews to close first ("Replace previous" stacking mode).
    var dismissIndices: [Int]

    init(updateIndex: Int?, dismissIndices: [Int]) {
        self.updateIndex = updateIndex
        self.dismissIndices = dismissIndices
    }

    init(existingEntryIDs: [String?], newEntryID: String?, stacking: Bool) {
        let update = newEntryID.flatMap { id in existingEntryIDs.firstIndex { $0 == id } }
        updateIndex = update
        dismissIndices = stacking ? [] : existingEntryIDs.indices.filter { $0 != update }
    }
}

enum FloatingThumbnailCorner: String {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft

    var isLeft: Bool {
        self == .bottomLeft || self == .topLeft
    }

    var isTop: Bool {
        self == .topLeft || self == .topRight
    }
}

private enum ThumbnailDismissGesture {
    case mouseDrag
    case scroll
}

/// Threshold and progress geometry for interactive swipe/drag dismissal of a
/// floating preview. Pure so it can be tested headless.
struct ThumbnailDismissMetrics {
    static func completionThreshold(forWidth width: CGFloat) -> CGFloat {
        min(max(width * 0.15, 24), 48)
    }

    static func progressDistance(forWidth width: CGFloat) -> CGFloat {
        completionThreshold(forWidth: width) * 1.4
    }

    static func shouldDismiss(offset: CGFloat, width: CGFloat) -> Bool {
        offset >= completionThreshold(forWidth: width)
    }
}

/// Single scroll-wheel sample normalized for trackpad swipe-to-dismiss logic.
struct ThumbnailScrollDismissSample: Equatable, Sendable {
    let rawDX: CGFloat
    let rawDY: CGFloat
    let didBegin: Bool
    let didEnd: Bool
    let hasGesturePhase: Bool
    let isTrackpadLike: Bool
}

/// Pure state machine for two-finger trackpad swipe-to-dismiss on a floating
/// preview. Tracks both edgeward and reverse (pull-back) deltas so pulling back
/// smoothly restores the preview and cancels dismissal instead of leaving it
/// shifted or stuck.
struct ThumbnailScrollDismissState: Equatable, Sendable {
    enum Effect: Equatable, Sendable {
        case started
        case changed(offset: CGFloat)
        case scheduleEnd(delay: TimeInterval)
        case ended(offset: CGFloat)
        case cancelled
    }

    var dismissesTowardLeft: Bool = false
    private(set) var offset: CGFloat = 0
    private(set) var isActive: Bool = false
    private(set) var startedOnButton: Bool = false

    var dismissDirection: CGFloat { dismissesTowardLeft ? -1 : 1 }

    mutating func handle(
        _ sample: ThumbnailScrollDismissSample,
        isOverButton: Bool?,
        hasPendingEnd: Bool
    ) -> [Effect] {
        guard sample.isTrackpadLike else { return [] }

        var effects: [Effect] = []

        if sample.didBegin {
            if isActive {
                offset = 0
                isActive = false
                effects.append(.cancelled)
            } else {
                offset = 0
            }
            startedOnButton = isOverButton ?? false
        } else if !isActive && offset == 0 && !hasPendingEnd {
            startedOnButton = isOverButton ?? startedOnButton
        }

        guard !startedOnButton else {
            if sample.didEnd {
                startedOnButton = false
            }
            return effects
        }

        guard isActive || abs(sample.rawDX) > max(0.5, abs(sample.rawDY) * 0.35) else {
            return effects
        }

        let directionalDelta = sample.rawDX * dismissDirection
        let fallbackDelay: TimeInterval = sample.hasGesturePhase ? 0.8 : 0.45
        var pendingEndDelay: TimeInterval?

        if directionalDelta > 0 {
            if !isActive {
                isActive = true
                effects.append(.started)
            }
            offset += directionalDelta
            effects.append(.changed(offset: offset))
            pendingEndDelay = fallbackDelay
        } else if directionalDelta < 0, isActive {
            let nextOffset = max(0, offset + directionalDelta)
            offset = nextOffset
            effects.append(.changed(offset: nextOffset))
            if nextOffset == 0 {
                isActive = false
                startedOnButton = false
                effects.append(.cancelled)
            } else {
                pendingEndDelay = fallbackDelay
            }
        } else if offset > 0 {
            pendingEndDelay = fallbackDelay
        }

        if sample.didEnd {
            startedOnButton = false
            if isActive {
                pendingEndDelay = 0.04
            }
        }

        if let delay = pendingEndDelay {
            effects.append(.scheduleEnd(delay: delay))
        }

        return effects
    }

    mutating func finish() -> Effect? {
        let wasActive = isActive
        let finalOffset = offset
        offset = 0
        isActive = false
        startedOnButton = false

        guard wasActive || finalOffset > 0 else { return nil }
        if finalOffset > 0 {
            return .ended(offset: finalOffset)
        }
        return .cancelled
    }

    @discardableResult
    mutating func cancel() -> Bool {
        let wasActive = isActive || offset > 0
        offset = 0
        isActive = false
        startedOnButton = false
        return wasActive
    }
}

/// Pure state machine for mouse-dragging a floating preview toward the screen
/// edge to dismiss (vs. dragging inward to export as a file, or clicking).
struct ThumbnailMouseDismissState: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case idle
        case button
        case pending
        case dismissing
        case exporting
    }

    enum DragEffect: Equatable, Sendable {
        case none
        case startedDismiss(offset: CGFloat)
        case updatedDismiss(offset: CGFloat)
        case startFileExport
    }

    enum MouseUpEffect: Equatable, Sendable {
        case endDismiss(offset: CGFloat)
        case handleClick
        case ignore
    }

    var dismissesTowardLeft: Bool = false
    private(set) var startPoint: NSPoint?
    private(set) var mode: Mode = .idle
    private(set) var offset: CGFloat = 0

    var dismissDirection: CGFloat { dismissesTowardLeft ? -1 : 1 }

    mutating func mouseDown(at screenPoint: NSPoint, isOverButton: Bool) {
        startPoint = screenPoint
        offset = 0
        mode = isOverButton ? .button : .pending
    }

    mutating func mouseDragged(to current: NSPoint) -> DragEffect {
        guard let start = startPoint else { return .none }

        switch mode {
        case .button, .exporting:
            return .none
        case .dismissing:
            offset = max(0, (current.x - start.x) * dismissDirection)
            return .updatedDismiss(offset: offset)
        case .idle, .pending:
            break
        }

        let dx = current.x - start.x
        let dy = current.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 4 else { return .none }

        let directionalOffset = dx * dismissDirection
        let isEdgewardDismiss = directionalOffset > 6 && abs(dx) >= max(6, abs(dy) * 0.35)
        if isEdgewardDismiss {
            mode = .dismissing
            offset = directionalOffset
            return .startedDismiss(offset: offset)
        } else if distance > 8 {
            mode = .exporting
            startPoint = nil
            return .startFileExport
        }
        return .none
    }

    mutating func mouseUp() -> MouseUpEffect {
        defer { reset() }
        if mode == .dismissing {
            return .endDismiss(offset: offset)
        }
        guard startPoint != nil else { return .ignore }
        return .handleClick
    }

    mutating func reset() {
        startPoint = nil
        mode = .idle
        offset = 0
    }
}

@MainActor
class FloatingThumbnailController: NSObject, NSDraggingSource, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    private var window: NSPanel?
    private var dismissTask: DispatchWorkItem?
    private(set) var image: NSImage
    private var thumbnailView: ThumbnailView?
    private var corner: FloatingThumbnailCorner = .bottomRight
    /// History entry ID — used to match and update the thumbnail when the editor saves.
    var historyEntryID: String?
    /// Editable raw image + annotations for opening the thumbnail back in the editor.
    var annotationData: CaptureAnnotationData?
    /// The intended final frame — used instead of window.frame to avoid reading
    /// intermediate positions during slide-in or reflow animations.
    private var targetFrame: NSRect = .zero
    private var dismissDragStartFrame: NSRect?
    private var isInteractiveDismissActive = false
    private var isScrollDismissHostActive = false
    /// True while `window` is widened to the scroll-dismiss host frame,
    /// including during a snap-back animation until the frame is restored.
    private var isWindowExpandedForScrollHost = false
    private var quickLookURL: URL?
    var onDismiss: (() -> Void)?
    /// Editors opened from this preview, and whether it waits off the stack.
    private var editing = ThumbnailEditingState()
    var isEditing: Bool { editing.isEditing }
    /// Window opacity when no gesture is fading it: half-transparent while editing.
    private var restingAlpha: CGFloat { isEditing ? 0.5 : 1 }
    /// True while the preview is hidden from the stack until its editor closes.
    var isSuspended: Bool { editing.isSuspended }
    /// False once the preview is on its way out (auto-dismiss animation or a
    /// dismiss gesture): an output must then stack a fresh preview instead of
    /// updating one that is about to disappear.
    var canUpdateInPlace: Bool { window != nil && !isInteractiveDismissActive }
    /// The next editor close brings this hidden preview back on the stack.
    var returnsToStackOnNextEditorClose: Bool { editing.returnsOnNextEditorClose }
    /// Called when the preview leaves the stack to wait for its editor.
    var onSuspended: (() -> Void)?

    // Action callbacks
    var onCopy:     (() -> Void)?
    var onSave:     (() -> Void)?
    var onSaveAs:   (() -> Void)?
    var onPin:      (() -> Void)?
    var onEdit:     (() -> Void)?
    #if !OFFLINE
    var onUpload:   (() -> Void)?
    #endif
    var onDelete:   (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onSaveAll:  (() -> Void)?
    var onTransform: ((NSImage) -> Void)?
    var onOCR: (() -> Void)?

    init(image: NSImage) {
        self.image = image
        super.init()
    }

    static func currentThumbnailSize() -> NSSize {
        let scale = CGFloat(UserDefaults.standard.object(forKey: "thumbnailScale") as? Double ?? 1.0)
        return NSSize(width: round(240 * scale), height: round(160 * scale))
    }

    // MARK: - Show

    func show(at origin: NSPoint, corner: FloatingThumbnailCorner) {
        self.corner = corner
        guard let screen = NSScreen.preferred else { return }
        let screenFrame = screen.visibleFrame

        // Fit image within max bounds preserving aspect ratio, then enforce
        // a minimum window size so hover buttons always fit (letterbox if needed).
        let padding: CGFloat = 16
        guard image.size.width > 0 && image.size.height > 0 else { return }

        // Fixed thumbnail size scaled by user preference (default 1.0 = 240x160)
        let thumbSize = Self.currentThumbnailSize()

        // Clamp so the thumbnail always fits within the visible screen.
        let clampedX = min(origin.x, screenFrame.maxX - thumbSize.width - padding)
        let finalX = max(screenFrame.minX + padding, clampedX)
        let clampedY = min(origin.y, screenFrame.maxY - thumbSize.height - padding)
        let finalY   = max(screenFrame.minY + padding, clampedY)

        let startX = corner.isLeft ? screenFrame.minX - thumbSize.width - 10 : screenFrame.maxX + 10

        let panel = NSPanel(
            contentRect: NSRect(x: startX, y: finalY, width: thumbSize.width, height: thumbSize.height),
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

        let view = ThumbnailView(image: image, thumbSize: thumbSize)
        view.frame = NSRect(origin: .zero, size: thumbSize)
        view.autoresizingMask = [.width, .height]
        view.dismissesTowardLeft = corner.isLeft

        view.onDragStarted = { [weak self] event in self?.startDrag(event: event) }
        view.onDismissDragStarted = { [weak self] kind in self?.beginDismissDrag(kind: kind) }
        view.onDismissDragChanged = { [weak self] offset in self?.updateDismissDrag(offset: offset) }
        view.onDismissDragEnded = { [weak self] offset in self?.endDismissDrag(offset: offset) }
        view.onDismissDragCancelled = { [weak self] in self?.cancelDismissDrag() }
        view.onContextMenu = { [weak self] event, view in self?.showContextMenu(event: event, in: view) }
        view.onClose    = { [weak self] in self?.dismiss() }
        view.onCopy     = { [weak self] in self?.onCopy?();     self?.dismiss() }
        view.onSave     = { [weak self] in self?.onSave?();     self?.dismiss() }
        view.onPin      = { [weak self] in self?.onPin?();      self?.dismiss() }
        view.onEdit     = { [weak self] in self?.openEditor() }
        view.onBodyClick = { [weak self] in self?.handleBodyClick() }
        #if !OFFLINE
        view.onUpload   = { [weak self] in self?.onUpload?();   self?.dismiss() }
        #endif
        view.onDelete   = { [weak self] in self?.onDelete?();   self?.dismiss() }
        view.onCloseAll = { [weak self] in self?.onCloseAll?() }
        view.onSaveAll  = { [weak self] in self?.onSaveAll?() }
        view.onHoverEnter = { [weak self] in self?.pauseAutoDismiss() }
        view.onHoverExit  = { [weak self] in self?.scheduleAutoDismiss() }

        panel.contentView = view
        self.window = panel
        self.thumbnailView = view

        let finalFrame = NSRect(x: finalX, y: finalY, width: thumbSize.width, height: thumbSize.height)
        targetFrame = finalFrame

        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(finalFrame, display: true)
        })

        scheduleAutoDismiss()
    }

    private func pauseAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
    }

    private func scheduleAutoDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        guard !isEditing else { return }
        let seconds = UserDefaults.standard.object(forKey: "thumbnailAutoDismiss") as? Int ?? 5
        guard seconds > 0 else { return }
        let task = DispatchWorkItem { [weak self] in self?.animateOut() }
        dismissTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(seconds), execute: task)
    }

    // MARK: - Editing

    /// Open this preview in the editor, applying the "While editing" preference.
    func openEditor() {
        switch editing.editorWillOpen(ThumbnailEditBehavior.current) {
        case .dismissPreview:
            onEdit?()
            dismiss()
            return
        case .keepPreview:
            updateEditingAppearance()
            pauseAutoDismiss()
        case .suspendPreview:
            updateEditingAppearance()
            pauseAutoDismiss()
            window?.orderOut(nil)
            onSuspended?()
        }
        onEdit?()
    }

    /// Called when an editor opened from this preview closes. When the preview
    /// was hidden, `origin` is where it should slide back in.
    func editorDidClose(returnTo origin: NSPoint?) {
        switch editing.editorDidClose() {
        case .ignored, .stillEditing:
            return
        case .finishedEditing:
            updateEditingAppearance()
        case .returnToStack:
            thumbnailView?.isDimmed = false
            slideBackIn(to: origin ?? targetFrame.origin)
        }
        // A preview under the pointer is rescheduled when the pointer leaves
        // it (onHoverExit). Ask where the pointer is rather than the hover
        // flag: a preview hidden while its editor was open never saw the
        // pointer leave.
        if !targetFrame.contains(NSEvent.mouseLocation) { scheduleAutoDismiss() }
    }

    /// An output re-showed this preview's capture: give it a full auto-dismiss
    /// period again (unless it is being edited or hovered).
    func restartAutoDismiss() {
        guard window != nil, !isEditing, !isInteractiveDismissActive,
              thumbnailView?.isHovering != true else { return }
        scheduleAutoDismiss()
    }

    /// Gray out and fade the preview while its editor is open, restore it after.
    private func updateEditingAppearance() {
        thumbnailView?.isDimmed = isEditing
        guard let window, !isInteractiveDismissActive else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            window.animator().alphaValue = restingAlpha
        }
    }

    private func slideBackIn(to origin: NSPoint) {
        guard let window = window, let screen = NSScreen.preferred else { return }
        let finalFrame = NSRect(origin: origin, size: targetFrame.size)
        targetFrame = finalFrame
        let screenFrame = screen.visibleFrame
        let startX = corner.isLeft ? screenFrame.minX - finalFrame.width - 10 : screenFrame.maxX + 10
        window.alphaValue = restingAlpha
        window.setFrame(NSRect(x: startX, y: finalFrame.minY, width: finalFrame.width, height: finalFrame.height), display: false)
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(finalFrame, display: true)
        })
    }

    private func handleBodyClick() {
        switch ThumbnailClickAction.current {
        case .dismiss:    dismiss()
        case .openEditor: openEditor()
        case .copy:       onCopy?(); dismiss()
        case .nothing:    break
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        isInteractiveDismissActive = false
        isScrollDismissHostActive = false
        isWindowExpandedForScrollHost = false
        dismissDragStartFrame = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        thumbnailView = nil
        onDismiss?()
        onDismiss = nil
    }

    var windowFrame: NSRect { targetFrame }

    /// The CGWindowID of the thumbnail panel, used for ScreenCaptureKit exclusion.
    var windowNumber: CGWindowID? {
        guard let w = window else { return nil }
        return CGWindowID(w.windowNumber)
    }

    func hideWindow() { window?.orderOut(nil) }
    func showWindow() {
        guard !isSuspended else { return }
        window?.orderFront(nil)
    }

    /// Update the displayed image (e.g. after editor saves new annotations).
    func updateImage(_ newImage: NSImage, annotationData: CaptureAnnotationData? = nil) {
        image = newImage
        self.annotationData = annotationData
        thumbnailView?.updateImage(newImage)
    }

    private func makeCurrentImageFileURL() -> URL? {
        guard let encodedData = ImageEncoder.encode(image) else { return nil }
        let url = TmpScratchDirectory.makeURL(filename: FilenameFormatter.defaultImageFilename())
        do {
            try encodedData.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    private func showContextMenu(event: NSEvent, in view: NSView) {
        let menu = NSMenu()

        let copyItem = ImageContextMenu.item(title: L("Copy"), symbolName: "doc.on.doc", action: #selector(contextCopy), target: self, keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        menu.addItem(copyItem)

        menu.addItem(ImageContextMenu.item(title: L("Save"), symbolName: "square.and.arrow.down", action: #selector(contextSave), target: self))
        menu.addItem(ImageContextMenu.item(title: L("Save As..."), symbolName: "square.and.arrow.down.on.square", action: #selector(contextSaveAs), target: self))

        menu.addItem(NSMenuItem.separator())

        menu.addItem(ImageContextMenu.item(title: L("Open in Editor"), symbolName: "pencil", action: #selector(contextOpenEditor), target: self, keyEquivalent: "e"))
        menu.addItem(ImageContextMenu.item(title: L("Pin to Screen"), symbolName: "pin.fill", action: #selector(contextPin), target: self))
        #if !OFFLINE
        menu.addItem(ImageContextMenu.item(title: L("Upload"), symbolName: "icloud.and.arrow.up", action: #selector(contextUpload), target: self))
        #endif
        let quickLookItem = ImageContextMenu.item(title: L("Quick Look"), symbolName: "eye", action: #selector(contextQuickLook), target: self, keyEquivalent: " ")
        quickLookItem.keyEquivalentModifierMask = []
        menu.addItem(quickLookItem)
        menu.addItem(ImageContextMenu.item(title: L("Run OCR & QR"), symbolName: "text.viewfinder", action: #selector(contextOCR), target: self))

        menu.addItem(NSMenuItem.separator())
        ImageContextMenu.addTransformItems(to: menu, target: self, action: #selector(contextTransform(_:)))

        if let fileURL = makeCurrentImageFileURL() {
            menu.addItem(NSMenuItem.separator())
            menu.addItem(ImageContextMenu.openWithItem(fileURL: fileURL, target: self, action: #selector(contextOpenWith(_:))))
            menu.addItem(ImageContextMenu.shareItem(fileURL: fileURL, target: self, action: #selector(contextShare(_:))))
        }

        menu.addItem(NSMenuItem.separator())
        let deleteItem = ImageContextMenu.item(title: L("Delete"), symbolName: "trash", action: #selector(contextDelete), target: self, keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = []
        menu.addItem(deleteItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(ImageContextMenu.item(title: L("Close All"), symbolName: "xmark.circle", action: #selector(contextCloseAll), target: self))
        menu.addItem(ImageContextMenu.item(title: L("Save All to Folder…"), symbolName: "folder", action: #selector(contextSaveAll), target: self))

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func contextCopy() { onCopy?(); dismiss() }
    @objc private func contextSave() { onSave?(); dismiss() }
    @objc private func contextSaveAs() { onSaveAs?(); dismiss() }
    @objc private func contextPin() { onPin?(); dismiss() }
    #if !OFFLINE
    @objc private func contextUpload() { onUpload?(); dismiss() }
    #endif
    @objc private func contextOpenEditor() { openEditor() }
    @objc private func contextDelete() { onDelete?(); dismiss() }
    @objc private func contextCloseAll() { onCloseAll?() }
    @objc private func contextSaveAll() { onSaveAll?() }
    @objc private func contextOCR() { onOCR?() }

    @objc private func contextTransform(_ sender: NSMenuItem) {
        guard let transform = ImageContextTransform(rawValue: sender.tag),
              let transformed = image.macshotTransformed(transform) else { return }
        updateImage(transformed)
        onTransform?(transformed)
    }

    @objc private func contextQuickLook() {
        quickLookURL = makeCurrentImageFileURL()
        guard quickLookURL != nil, let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func contextOpenWith(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL,
              let fileURL = makeCurrentImageFileURL() else { return }
        NSWorkspace.shared.open(
            [fileURL],
            withApplicationAt: appURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    @objc private func contextShare(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? NSSharingService,
              let fileURL = makeCurrentImageFileURL() else { return }
        service.perform(withItems: [fileURL])
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { quickLookURL == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookURL as NSURL?
    }

    /// Animate this thumbnail to a new Y position (used when a lower thumbnail is dismissed).
    func moveTo(origin: NSPoint) {
        guard let window = window else { return }
        guard !isInteractiveDismissActive else { return }
        guard targetFrame.origin != origin else { return }
        if isWindowExpandedForScrollHost {
            window.setFrame(targetFrame, display: true, animate: false)
            thumbnailView?.resetDismissContentPosition()
            isWindowExpandedForScrollHost = false
        }
        let newFrame = NSRect(x: origin.x, y: origin.y, width: targetFrame.width, height: targetFrame.height)
        targetFrame = newFrame
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(newFrame, display: true)
        }
    }

    private func animateOut() {
        guard let window = window else { return }
        isInteractiveDismissActive = true
        if isScrollDismissHostActive {
            animateScrollDismissHostOut()
            return
        }

        let frame = window.frame
        let offscreenX = offscreenX(for: frame)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.4
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().setFrame(
                NSRect(x: offscreenX, y: frame.minY, width: frame.width, height: frame.height),
                display: true
            )
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                self.dismiss()
            }
        })
    }

    private var dismissDirection: CGFloat {
        corner.isLeft ? -1 : 1
    }

    private func visibleScreenFrame(for frame: NSRect) -> NSRect {
        if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) || $0.frame.intersects(frame) }) {
            return screen.visibleFrame
        }
        return NSScreen.preferredVisibleFrame
    }

    private func offscreenX(for frame: NSRect) -> CGFloat {
        let screenFrame = visibleScreenFrame(for: frame)
        return corner.isLeft ? screenFrame.minX - frame.width - 10 : screenFrame.maxX + 10
    }

    private func dismissCompletionThreshold(for frame: NSRect) -> CGFloat {
        ThumbnailDismissMetrics.completionThreshold(forWidth: frame.width)
    }

    private func dismissProgressDistance(for frame: NSRect) -> CGFloat {
        ThumbnailDismissMetrics.progressDistance(forWidth: frame.width)
    }

    private func beginDismissDrag(kind: ThumbnailDismissGesture) {
        guard let window = window else { return }
        dismissTask?.cancel()
        dismissTask = nil
        isInteractiveDismissActive = true

        if isWindowExpandedForScrollHost && !isScrollDismissHostActive {
            // A previous scroll cancel snap-back was still finishing; restore
            // the resting frame so we never capture the widened host frame.
            window.setFrame(targetFrame, display: true, animate: false)
            thumbnailView?.resetDismissContentPosition()
            isWindowExpandedForScrollHost = false
        }

        if dismissDragStartFrame == nil {
            let currentFrame = window.frame
            dismissDragStartFrame = currentFrame
            window.setFrame(currentFrame, display: true, animate: false)
        }

        if kind == .scroll {
            prepareScrollDismissHost()
        }
    }

    private func updateDismissDrag(offset: CGFloat) {
        guard let window = window else { return }
        if dismissDragStartFrame == nil {
            beginDismissDrag(kind: .mouseDrag)
        }
        let startFrame = dismissDragStartFrame ?? window.frame
        let clampedOffset = max(0, offset)
        let progress = min(1, clampedOffset / dismissProgressDistance(for: startFrame))

        if isScrollDismissHostActive {
            thumbnailView?.dismissContentOffsetX = clampedOffset * dismissDirection
            window.alphaValue = restingAlpha * (1 - progress * 0.45)
            return
        }

        let frame = NSRect(
            x: startFrame.minX + clampedOffset * dismissDirection,
            y: startFrame.minY,
            width: startFrame.width,
            height: startFrame.height
        )
        window.setFrame(frame, display: true)
        window.alphaValue = restingAlpha * (1 - progress * 0.45)
    }

    private func endDismissDrag(offset: CGFloat) {
        let startFrame = dismissDragStartFrame ?? targetFrame
        if ThumbnailDismissMetrics.shouldDismiss(offset: offset, width: startFrame.width) {
            dismissDragStartFrame = nil
            animateOut()
        } else {
            cancelDismissDrag()
        }
    }

    private func cancelDismissDrag() {
        guard let window = window else { return }
        let restoreFrame = dismissDragStartFrame ?? targetFrame
        let wasScrollDismissHostActive = isScrollDismissHostActive
        dismissDragStartFrame = nil
        isInteractiveDismissActive = false
        isScrollDismissHostActive = false

        if wasScrollDismissHostActive, abs(thumbnailView?.dismissContentOffsetX ?? 0) < 0.5 {
            window.alphaValue = restingAlpha
            window.setFrame(targetFrame, display: true, animate: false)
            thumbnailView?.resetDismissContentPosition()
            isWindowExpandedForScrollHost = false
            if thumbnailView?.isHovering != true {
                scheduleAutoDismiss()
            }
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if wasScrollDismissHostActive {
                thumbnailView?.animator().dismissContentOffsetX = 0
            } else {
                window.animator().setFrame(restoreFrame, display: true)
            }
            window.animator().alphaValue = restingAlpha
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                guard !self.isInteractiveDismissActive, !self.isScrollDismissHostActive else { return }
                if wasScrollDismissHostActive, let window = self.window {
                    window.setFrame(self.targetFrame, display: true, animate: false)
                    self.thumbnailView?.resetDismissContentPosition()
                    self.isWindowExpandedForScrollHost = false
                }
            }
        })

        if thumbnailView?.isHovering != true {
            scheduleAutoDismiss()
        }
    }

    private func prepareScrollDismissHost() {
        guard let window = window, !isScrollDismissHostActive else { return }
        let startFrame = dismissDragStartFrame ?? window.frame
        let offscreenX = offscreenX(for: startFrame)
        let hostX = min(startFrame.minX, offscreenX)
        let hostMaxX = max(startFrame.maxX, offscreenX + startFrame.width)
        let hostFrame = NSRect(
            x: hostX,
            y: startFrame.minY,
            width: hostMaxX - hostX,
            height: startFrame.height
        )

        isScrollDismissHostActive = true
        isWindowExpandedForScrollHost = true
        window.setFrame(hostFrame, display: true, animate: false)
        thumbnailView?.dismissContentBaseX = startFrame.minX - hostFrame.minX
        thumbnailView?.dismissContentOffsetX = 0
    }

    private func animateScrollDismissHostOut() {
        guard let window = window else { return }
        let startFrame = dismissDragStartFrame ?? targetFrame
        let finalOffset = offscreenX(for: startFrame) - startFrame.minX

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            thumbnailView?.animator().dismissContentOffsetX = finalOffset
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [self] in
                self.dismiss()
            }
        })
    }

    // MARK: - Drag as file

    private func startDrag(event: NSEvent) {
        guard let view = thumbnailView else { return }
        guard let encodedData = ImageEncoder.encode(image) else { return }

        let tempURL = TmpScratchDirectory.makeURL(filename: FilenameFormatter.defaultImageFilename())
        do { try encodedData.write(to: tempURL) } catch { return }

        let draggingItem = NSDraggingItem(pasteboardWriter: tempURL as NSURL)
        draggingItem.setDraggingFrame(view.bounds, contents: image)
        view.beginDraggingSession(with: [draggingItem], event: event, source: self)
        dismissTask?.cancel()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { dismiss() }
}

// MARK: - Thumbnail View

private class ThumbnailView: NSView {

    var onDragStarted: ((NSEvent) -> Void)?
    var onClose:    (() -> Void)?
    var onCopy:     (() -> Void)?
    var onSave:     (() -> Void)?
    var onPin:      (() -> Void)?
    var onEdit:     (() -> Void)?
    /// Click on the image itself (outside the buttons).
    var onBodyClick: (() -> Void)?
    #if !OFFLINE
    var onUpload:   (() -> Void)?
    #endif
    var onDelete:   (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onSaveAll:  (() -> Void)?
    var onHoverEnter: (() -> Void)?
    var onHoverExit:  (() -> Void)?
    var onDismissDragStarted: ((ThumbnailDismissGesture) -> Void)?
    var onDismissDragChanged: ((CGFloat) -> Void)?
    var onDismissDragEnded: ((CGFloat) -> Void)?
    var onDismissDragCancelled: (() -> Void)?
    var onContextMenu: ((NSEvent, NSView) -> Void)?
    var dismissesTowardLeft: Bool = false {
        didSet {
            mouseDismiss.dismissesTowardLeft = dismissesTowardLeft
            scrollDismiss.dismissesTowardLeft = dismissesTowardLeft
        }
    }
    @objc dynamic var dismissContentBaseX: CGFloat = 0 {
        didSet { needsDisplay = true }
    }
    @objc dynamic var dismissContentOffsetX: CGFloat = 0 {
        didSet { needsDisplay = true }
    }
    /// Drawn grayed out while the capture is open in an editor.
    var isDimmed: Bool = false {
        didSet { if isDimmed != oldValue { needsDisplay = true } }
    }

    private var image: NSImage
    private let thumbSize: NSSize
    private let fitsImageInPreview = UserDefaults.standard.bool(forKey: "thumbnailLetterbox")
    private var mouseDismiss = ThumbnailMouseDismissState()
    private var scrollDismiss = ThumbnailScrollDismissState()
    private var scrollDismissEndTask: DispatchWorkItem?
    private var scrollDismissGlobalMonitor: Any?
    private var scrollDismissLocalMonitor: Any?
    private(set) var isHovering: Bool = false
    private var trackingArea: NSTrackingArea?

    // Corner button hit rects (in view coords, updated in draw)
    private var closeBtnRect:  NSRect = .zero
    private var pinBtnRect:    NSRect = .zero
    private var editBtnRect:   NSRect = .zero
    #if !OFFLINE
    private var uploadBtnRect: NSRect = .zero
    #endif
    private var copyBtnRect:   NSRect = .zero
    private var saveBtnRect:   NSRect = .zero

    private var hoveredRect: NSRect = .zero

    deinit {
        removeScrollDismissMonitors()
    }

    func resetDismissContentPosition() {
        dismissContentBaseX = 0
        dismissContentOffsetX = 0
        frame = NSRect(origin: .zero, size: thumbSize)
        needsDisplay = true
    }

    private var controlScale: CGFloat {
        guard thumbSize.width > 0, thumbSize.height > 0 else { return 1 }
        let baseScale = min(bounds.width / 240, bounds.height / 160)
        return min(max(baseScale, 0.55), 2.0)
    }

    private var thumbnailDrawRect: NSRect {
        NSRect(
            x: dismissContentBaseX + dismissContentOffsetX,
            y: 0,
            width: thumbSize.width,
            height: thumbSize.height
        )
    }

    private func scaled(_ value: CGFloat, minimum: CGFloat = 0) -> CGFloat {
        max(minimum, round(value * controlScale))
    }

    init(image: NSImage, thumbSize: NSSize) {
        self.image = image
        self.thumbSize = thumbSize
        super.init(frame: .zero)
        updateTrackingArea()
    }
    required init?(coder: NSCoder) { fatalError() }

    func updateImage(_ newImage: NSImage) {
        image = newImage
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    private func updateTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
        onHoverEnter?()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        hoveredRect = .zero
        needsDisplay = true
        onHoverExit?()
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        var rects = [closeBtnRect, pinBtnRect, editBtnRect, copyBtnRect, saveBtnRect]
        #if !OFFLINE
        rects.insert(uploadBtnRect, at: 3)
        #endif
        let hit = rects.first { $0.contains(p) } ?? .zero
        if hit != hoveredRect {
            hoveredRect = hit
            needsDisplay = true
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let r = thumbnailDrawRect
        let cr: CGFloat = 12

        // Rounded clip for entire thumbnail
        let path = NSBezierPath(roundedRect: r, xRadius: cr, yRadius: cr)
        path.addClip()

        // Dark background doubles as the letterbox surface when fitting the image.
        NSColor(white: 0.12, alpha: 1.0).setFill()
        NSBezierPath(roundedRect: r, xRadius: cr, yRadius: cr).fill()

        let scale = fitsImageInPreview
            ? min(r.width / image.size.width, r.height / image.size.height)
            : max(r.width / image.size.width, r.height / image.size.height)
        let drawW = image.size.width * scale
        let drawH = image.size.height * scale
        let drawRect = NSRect(
            x: r.midX - drawW / 2,
            y: r.midY - drawH / 2,
            width: drawW,
            height: drawH
        )
        image.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)

        if isDimmed {
            // A zero-saturation fill in saturation mode keeps only luminosity.
            NSColor.gray.setFill()
            r.fill(using: .saturation)
        }

        // White border
        NSColor.white.withAlphaComponent(0.4).setStroke()
        let border = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: cr, yRadius: cr)
        border.lineWidth = 1.5
        border.stroke()

        guard isHovering else { return }

        // Semi-transparent dark overlay
        NSColor.black.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: r, xRadius: cr, yRadius: cr).fill()

        let pad = scaled(10, minimum: 5)
        let cornerD = scaled(28, minimum: 18)

        // Corner button definitions: (center, symbol, keyPath to write rect)
        var cornerDefs: [(NSPoint, String)] = [
            (NSPoint(x: r.minX + pad + cornerD/2, y: r.maxY - pad - cornerD/2), "xmark"),
            (NSPoint(x: r.maxX - pad - cornerD/2, y: r.maxY - pad - cornerD/2), "pin.fill"),
            (NSPoint(x: r.minX + pad + cornerD/2, y: r.minY + pad + cornerD/2), "pencil"),
        ]
        #if !OFFLINE
        cornerDefs.append((NSPoint(x: r.maxX - pad - cornerD/2, y: r.minY + pad + cornerD/2), "icloud.and.arrow.up"))
        #endif

        var cornerRects: [NSRect] = []
        for (center, symbol) in cornerDefs {
            let circleRect = NSRect(x: center.x - cornerD/2, y: center.y - cornerD/2, width: cornerD, height: cornerD)
            cornerRects.append(circleRect)
            let isHit = circleRect == hoveredRect

            let circlePath = NSBezierPath(ovalIn: circleRect)
            (isHit ? NSColor.white.withAlphaComponent(0.35) : NSColor.white.withAlphaComponent(0.18)).setFill()
            circlePath.fill()
            NSColor.white.withAlphaComponent(0.5).setStroke()
            circlePath.lineWidth = 1
            circlePath.stroke()

            if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: scaled(11, minimum: 8), weight: .semibold)
                let colored = sym.withSymbolConfiguration(cfg) ?? sym
                let tinted = tintedWhite(colored)
                let iconSide = scaled(13, minimum: 9)
                let iconSize = NSSize(width: iconSide, height: iconSide)
                let iconRect = NSRect(x: center.x - iconSize.width/2, y: center.y - iconSize.height/2,
                                     width: iconSize.width, height: iconSize.height)
                tinted.draw(in: iconRect, from: NSRect.zero, operation: .sourceOver, fraction: 1.0)
            }
        }
        if cornerRects.count >= 3 {
            closeBtnRect  = cornerRects[0]
            pinBtnRect    = cornerRects[1]
            editBtnRect   = cornerRects[2]
            #if !OFFLINE
            uploadBtnRect = cornerRects[3]
            #endif
        }

        // Center action buttons: Copy + Save
        let centerBtnH = scaled(32, minimum: 18)
        let centerGap = scaled(8, minimum: 4)
        let fontSize = scaled(13, minimum: 9)
        let titleFont = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: titleFont]
        let maxTitleW = max(
            (L("Copy") as NSString).size(withAttributes: titleAttrs).width,
            (L("Save") as NSString).size(withAttributes: titleAttrs).width
        )
        let horizontalTextPadding = scaled(32, minimum: 18)
        let preferredCenterW = max(scaled(110, minimum: 64), ceil(maxTitleW + horizontalTextPadding))
        let centerBtnW = min(r.width - pad * 2, preferredCenterW)
        let totalH = centerBtnH * 2 + centerGap
        let btnsY = r.midY - totalH/2

        let copyRect = NSRect(x: r.midX - centerBtnW/2, y: btnsY + centerBtnH + centerGap, width: centerBtnW, height: centerBtnH)
        let saveRect = NSRect(x: r.midX - centerBtnW/2, y: btnsY,                  width: centerBtnW, height: centerBtnH)
        copyBtnRect = copyRect
        saveBtnRect = saveRect

        for (rect, title) in [(copyRect, L("Copy")), (saveRect, L("Save"))] {
            let isHit = rect == hoveredRect
            let bg = NSBezierPath(roundedRect: rect, xRadius: centerBtnH/2, yRadius: centerBtnH/2)
            if isHit {
                NSColor.white.withAlphaComponent(0.95).setFill()
            } else {
                NSColor.white.withAlphaComponent(0.85).setFill()
            }
            bg.fill()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: isHit ? NSColor.black : NSColor(white: 0.1, alpha: 1),
            ]
            let str = title as NSString
            let strSize = str.size(withAttributes: attrs)
            str.draw(at: NSPoint(x: rect.midX - strSize.width/2, y: rect.midY - strSize.height/2), withAttributes: attrs)
        }
    }

    private func tintedWhite(_ img: NSImage) -> NSImage {
        let result = NSImage(size: img.size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            img.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        return result
    }

    // MARK: - Mouse events

    override func mouseDown(with event: NSEvent) {
        if scrollDismiss.cancel() {
            scrollDismissEndTask?.cancel()
            scrollDismissEndTask = nil
            removeScrollDismissMonitors()
            onDismissDragCancelled?()
        }
        let point = convert(event.locationInWindow, from: nil)
        mouseDismiss.mouseDown(
            at: screenPoint(for: event),
            isOverButton: actionButtonRect(containing: point) != nil
        )
    }

    override func mouseDragged(with event: NSEvent) {
        switch mouseDismiss.mouseDragged(to: screenPoint(for: event)) {
        case .none:
            return
        case .startedDismiss(let offset):
            onDismissDragStarted?(.mouseDrag)
            onDismissDragChanged?(offset)
        case .updatedDismiss(let offset):
            onDismissDragChanged?(offset)
        case .startFileExport:
            onDragStarted?(event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch mouseDismiss.mouseUp() {
        case .endDismiss(let offset):
            onDismissDragEnded?(offset)
            return
        case .ignore:
            return
        case .handleClick:
            break
        }

        let p = convert(event.locationInWindow, from: nil)

        if closeBtnRect.contains(p)  { onClose?();  return }
        if pinBtnRect.contains(p)    { onPin?();    return }
        if editBtnRect.contains(p)   { onEdit?();   return }
        #if !OFFLINE
        if uploadBtnRect.contains(p) { onUpload?(); return }
        #endif
        if copyBtnRect.contains(p)   { onCopy?();   return }
        if saveBtnRect.contains(p)   { onSave?();   return }

        // Click anywhere else on the thumbnail: the action chosen in Settings
        if isHovering { onBodyClick?() }
    }

    override func scrollWheel(with event: NSEvent) {
        handleScrollDismiss(sample: Self.scrollDismissSample(from: event), isOverButton: false)
    }

    private func handleScrollDismiss(sample: ThumbnailScrollDismissSample, isOverButton: Bool?) {
        let hadPendingEnd = scrollDismissEndTask != nil
        if sample.didBegin {
            scrollDismissEndTask?.cancel()
            scrollDismissEndTask = nil
        }
        let effects = scrollDismiss.handle(
            sample,
            isOverButton: isOverButton,
            hasPendingEnd: hadPendingEnd
        )
        applyScrollDismissEffects(effects)
    }

    private func applyScrollDismissEffects(_ effects: [ThumbnailScrollDismissState.Effect]) {
        for effect in effects {
            switch effect {
            case .started:
                installScrollDismissMonitors()
                onDismissDragStarted?(.scroll)
            case .changed(let offset):
                onDismissDragChanged?(offset)
            case .scheduleEnd(let delay):
                scheduleScrollDismissEnd(after: delay)
            case .ended(let offset):
                scrollDismissEndTask?.cancel()
                scrollDismissEndTask = nil
                removeScrollDismissMonitors()
                onDismissDragEnded?(offset)
            case .cancelled:
                scrollDismissEndTask?.cancel()
                scrollDismissEndTask = nil
                removeScrollDismissMonitors()
                onDismissDragCancelled?()
            }
        }
    }

    override func swipe(with event: NSEvent) {
        let directionalDelta = event.deltaX * dismissDirection
        guard directionalDelta > 0 else { return }
        scrollDismissEndTask?.cancel()
        scrollDismissEndTask = nil
        scrollDismiss.cancel()
        removeScrollDismissMonitors()
        onDismissDragStarted?(.scroll)
        onDismissDragChanged?(120)
        onDismissDragEnded?(120)
    }

    private var dismissDirection: CGFloat {
        dismissesTowardLeft ? -1 : 1
    }

    private func screenPoint(for event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private func actionButtonRect(containing point: NSPoint) -> NSRect? {
        var rects = [closeBtnRect, pinBtnRect, editBtnRect, copyBtnRect, saveBtnRect]
        #if !OFFLINE
        rects.insert(uploadBtnRect, at: 3)
        #endif
        return rects.first { !$0.isEmpty && $0.contains(point) }
    }

    private static func scrollDismissSample(from event: NSEvent) -> ThumbnailScrollDismissSample {
        let didEnd = event.phase.contains(.ended)
            || event.phase.contains(.cancelled)
            || event.momentumPhase.contains(.ended)
            || event.momentumPhase.contains(.cancelled)
        let hasGesturePhase = event.phase != [] || event.momentumPhase != []
        return ThumbnailScrollDismissSample(
            rawDX: event.scrollingDeltaX,
            rawDY: event.scrollingDeltaY,
            didBegin: event.phase.contains(.began),
            didEnd: didEnd,
            hasGesturePhase: hasGesturePhase,
            isTrackpadLike: hasGesturePhase || event.hasPreciseScrollingDeltas
        )
    }

    private func installScrollDismissMonitors() {
        guard scrollDismissGlobalMonitor == nil && scrollDismissLocalMonitor == nil else { return }

        scrollDismissGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let sample = Self.scrollDismissSample(from: event)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.scrollDismiss.isActive else { return }
                self.handleScrollDismiss(sample: sample, isOverButton: nil)
            }
        }

        scrollDismissLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self = self, self.scrollDismiss.isActive else { return event }
            if let eventWindow = event.window, eventWindow === self.window { return event }
            self.handleScrollDismiss(sample: Self.scrollDismissSample(from: event), isOverButton: nil)
            return event
        }
    }

    private func removeScrollDismissMonitors() {
        if let monitor = scrollDismissGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            scrollDismissGlobalMonitor = nil
        }
        if let monitor = scrollDismissLocalMonitor {
            NSEvent.removeMonitor(monitor)
            scrollDismissLocalMonitor = nil
        }
    }

    private func scheduleScrollDismissEnd(after delay: TimeInterval = 0.12) {
        scrollDismissEndTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.finishScrollDismiss()
        }
        scrollDismissEndTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func finishScrollDismiss() {
        scrollDismissEndTask?.cancel()
        scrollDismissEndTask = nil
        removeScrollDismissMonitors()
        if let effect = scrollDismiss.finish() {
            applyScrollDismissEffects([effect])
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(event, self)
    }
}
