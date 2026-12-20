import AVFoundation
import Cocoa
import QuickLookUI

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Filter, Unified Item & Pure Layout (Headless-Testable)

enum HistoryFilter: String, CaseIterable {
    case all = "All"
    case screenshots = "Screenshots"
    case videos = "Videos"
    case gifs = "GIFs"

    func matches(_ entry: HistoryEntry) -> Bool {
        switch self {
        case .all: return true
        case .screenshots: return entry.fileExtension.lowercased() != "gif"
        case .videos: return false
        case .gifs: return entry.fileExtension.lowercased() == "gif"
        }
    }

    func matches(_ item: HistoryItem) -> Bool {
        switch self {
        case .all: return true
        case .screenshots: return !item.isVideo && !item.isGIF
        case .videos: return item.isVideo
        case .gifs: return item.isGIF
        }
    }

    var symbolName: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .screenshots: return "photo"
        case .videos: return "video"
        case .gifs: return "play.rectangle"
        }
    }
}

enum HistoryItem {
    case screenshot(HistoryEntry, historyIndex: Int)
    case video(RecordingHistoryItem)

    var id: String {
        switch self {
        case .screenshot(let entry, _): return "s:\(entry.id)"
        case .video(let rec): return "v:\(rec.id)"
        }
    }

    var revision: String? {
        switch self {
        case .screenshot(let entry, _): return entry.revision
        case .video: return nil
        }
    }

    var fileExtension: String {
        switch self {
        case .screenshot(let entry, _): return entry.fileExtension.lowercased()
        case .video(let rec): return rec.fileExtension.lowercased()
        }
    }

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }

    var isGIF: Bool {
        fileExtension == "gif"
    }

    var timestamp: Date {
        switch self {
        case .screenshot(let entry, _): return entry.timestamp
        case .video(let rec): return rec.timestamp
        }
    }

    var sortDate: Date {
        switch self {
        case .screenshot(let entry, _): return entry.effectiveSortDate
        case .video(let rec): return rec.timestamp
        }
    }

    var timeAgoString: String {
        switch self {
        case .screenshot(let entry, _):
            return entry.timeAgoString
        case .video(let rec):
            return Self.formatTimeAgo(rec.timestamp)
        }
    }

    @MainActor
    var fileURL: URL {
        switch self {
        case .screenshot(let entry, _):
            return ScreenshotHistory.shared.fileURL(for: entry)
        case .video(let rec):
            return rec.mediaURL
        }
    }

    static func formatTimeAgo(_ timestamp: Date) -> String {
        guard timestamp.timeIntervalSinceReferenceDate.isFinite,
              timestamp >= .distantPast, timestamp <= .distantFuture else { return "-" }
        let seconds = SafeNumerics.int((-timestamp.timeIntervalSinceNow).rounded(.towardZero))
        if seconds < 5 { return L("just now") }
        if seconds < 60 { return String(format: L("%ds ago"), seconds) }
        let minutes = seconds / 60
        if minutes < 60 { return String(format: L("%dm ago"), minutes) }
        let hours = minutes / 60
        if hours < 24 { return String(format: L("%dh ago"), hours) }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter.string(from: timestamp)
    }
}

private struct HistoryVideoMetadata {
    let pixelWidth: Int
    let pixelHeight: Int
    let durationSeconds: TimeInterval
}

/// Pure geometry and hit-layout for the compact left-rail History Panel.
/// Kept separate from NSWindow so every dimension and range calculation can be
/// verified in headless unit tests.
struct HistoryPanelLayout {
    static let panelHeight: CGFloat = 172
    static let maxPanelWidth: CGFloat = 1104
    static let screenMarginX: CGFloat = 20
    static let menuBarGap: CGFloat = 6
    static let cornerRadius: CGFloat = 14

    static let railWidth: CGFloat = 152
    static let dividerWidth: CGFloat = 1
    static let railPadding: CGFloat = 10
    static let railRowHeight: CGFloat = 25
    static let railRowGap: CGFloat = 3
    static let clearButtonHeight: CGFloat = 26

    static let cardWidth: CGFloat = 212
    static let cardHeight: CGFloat = 148
    static let cardGap: CGFloat = 10
    static let stripPaddingX: CGFloat = 12
    static let stripPaddingY: CGFloat = 12
    static let cardImagePadding: CGFloat = 5
    static let cardFooterHeight: CGFloat = 24
    static let quickActionSize: CGFloat = 22
    static let quickActionGap: CGFloat = 4
    static let quickActionInset: CGFloat = 6

    /// Compute the resting panel frame dropped just below the menu bar.
    static func panelRect(in screenFrame: NSRect, visibleFrame: NSRect) -> NSRect {
        let menuBarHeight = max(
            0,
            screenFrame.height - visibleFrame.height - visibleFrame.origin.y + screenFrame.origin.y
        )
        let width = min(max(screenFrame.width - screenMarginX * 2, railWidth + cardWidth + stripPaddingX * 2), maxPanelWidth)
        let x = round(screenFrame.midX - width / 2)
        let topY = screenFrame.maxY - menuBarHeight - menuBarGap
        return NSRect(x: x, y: topY - panelHeight, width: width, height: panelHeight)
    }

    static func railRect(panelSize: NSSize) -> NSRect {
        NSRect(x: 0, y: 0, width: railWidth, height: panelSize.height)
    }

    static func stripViewportRect(panelSize: NSSize) -> NSRect {
        let x = railWidth + dividerWidth
        return NSRect(x: x, y: 0, width: max(0, panelSize.width - x), height: panelSize.height)
    }

    /// Flipped-coordinate rects for the filter buttons inside the left rail.
    static func filterRowRects(panelHeight: CGFloat = panelHeight) -> [NSRect] {
        let w = railWidth - railPadding * 2
        return HistoryFilter.allCases.indices.map { i in
            let y = railPadding + CGFloat(i) * (railRowHeight + railRowGap)
            return NSRect(x: railPadding, y: y, width: w, height: railRowHeight)
        }
    }

    /// Flipped-coordinate rect for the Clear History action pinned to the bottom of the left rail.
    static func clearButtonRect(panelHeight: CGFloat = panelHeight) -> NSRect {
        let w = railWidth - railPadding * 2
        return NSRect(
            x: railPadding,
            y: panelHeight - railPadding - clearButtonHeight,
            width: w,
            height: clearButtonHeight
        )
    }

    /// Width of the horizontal scroll document containing `cardCount` cards.
    static func documentWidth(cardCount: Int, viewportWidth: CGFloat) -> CGFloat {
        guard cardCount > 0 else { return viewportWidth }
        let cardsW = CGFloat(cardCount) * cardWidth
            + CGFloat(max(cardCount - 1, 0)) * cardGap
            + stripPaddingX * 2
        return max(viewportWidth, cardsW)
    }

    /// Flipped-coordinate frame of card `index` inside the scroll document view.
    static func cardFrame(at index: Int) -> NSRect {
        let x = stripPaddingX + CGFloat(index) * (cardWidth + cardGap)
        return NSRect(x: x, y: stripPaddingY, width: cardWidth, height: cardHeight)
    }

    /// Preview image area inside a card (flipped coordinates).
    static func cardImageRect(for cardRect: NSRect) -> NSRect {
        NSRect(
            x: cardRect.minX + cardImagePadding,
            y: cardRect.minY + cardImagePadding,
            width: cardRect.width - cardImagePadding * 2,
            height: cardRect.height - cardFooterHeight - cardImagePadding
        )
    }

    /// Quick action buttons (Edit, Pin/Reveal, Delete) anchored to the top-right of the preview area.
    static func quickActionRects(for cardRect: NSRect) -> (edit: NSRect, secondary: NSRect, delete: NSRect) {
        let imgRect = cardImageRect(for: cardRect)
        let s = quickActionSize
        let y = imgRect.minY + quickActionInset
        let deleteX = imgRect.maxX - quickActionInset - s
        let secondaryX = deleteX - quickActionGap - s
        let editX = secondaryX - quickActionGap - s
        return (
            edit: NSRect(x: editX, y: y, width: s, height: s),
            secondary: NSRect(x: secondaryX, y: y, width: s, height: s),
            delete: NSRect(x: deleteX, y: y, width: s, height: s)
        )
    }

    /// Visible range of card indices overlapping `[visibleMinX, visibleMaxX]`.
    static func visibleCardIndexRange(
        visibleMinX: CGFloat,
        visibleMaxX: CGFloat,
        cardCount: Int
    ) -> ClosedRange<Int>? {
        guard cardCount > 0, visibleMaxX > visibleMinX else { return nil }
        let stride = cardWidth + cardGap
        let first = max(0, Int(floor((visibleMinX - stripPaddingX) / stride)))
        let last = min(cardCount - 1, Int(floor((visibleMaxX - stripPaddingX) / stride)))
        guard first <= last else { return nil }
        return first...last
    }

    /// Merge screenshots and recordings into a single newest-first timeline.
    static func mergedItems(
        screenshots: [HistoryEntry],
        recordings: [RecordingHistoryItem]
    ) -> [HistoryItem] {
        var combined: [HistoryItem] = screenshots.enumerated().map { .screenshot($0.element, historyIndex: $0.offset) }
        combined.append(contentsOf: recordings.map { .video($0) })
        return combined.sorted { $0.sortDate > $1.sortDate }
    }

    static func filterCounts(for items: [HistoryItem]) -> [HistoryFilter: Int] {
        var counts: [HistoryFilter: Int] = [.all: items.count, .screenshots: 0, .videos: 0, .gifs: 0]
        for item in items {
            if item.isVideo {
                counts[.videos, default: 0] += 1
            } else if item.isGIF {
                counts[.gifs, default: 0] += 1
            } else {
                counts[.screenshots, default: 0] += 1
            }
        }
        return counts
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

/// Drop-down panel showing recent screenshot & video recording history as a
/// compact horizontal filmstrip with a left filter rail. Slides down from below
/// the menu bar. Left-click to copy, hover buttons for quick actions, drag out
/// to any app, right-click for full menu, ESC or click outside to dismiss.
final class HistoryOverlayController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    private var panel: NSPanel?
    private var contentView: HistoryPanelView?
    private var backdropWindow: NSWindow?
    var onDismiss: (() -> Void)?

    // Quick Look & context menu targets
    private var quickLookFileURL: URL?
    private var contextMenuItem: HistoryItem?

    private static let animationDuration: TimeInterval = 0.14

    func show() {
        guard let screen = NSScreen.main else { return }

        // Transparent click-catching backdrop (dismisses on click)
        let backdrop = NSWindow(
            contentRect: screen.frame, styleMask: [.borderless],
            backing: .buffered, defer: false)
        backdrop.level = NSWindow.Level(256)
        backdrop.isOpaque = false
        backdrop.backgroundColor = NSColor.black.withAlphaComponent(0.001)
        backdrop.hasShadow = false
        backdrop.ignoresMouseEvents = false
        backdrop.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backdrop.isReleasedWhenClosed = false

        let backdropView = BackdropView(frame: screen.frame)
        backdropView.controller = self
        backdrop.contentView = backdropView
        backdrop.makeKeyAndOrderFront(nil)
        self.backdropWindow = backdrop

        // Panel window — starts slightly above its resting position and slides down
        let endFrame = HistoryPanelLayout.panelRect(in: screen.frame, visibleFrame: screen.visibleFrame)
        let startFrame = NSRect(
            x: endFrame.origin.x,
            y: endFrame.origin.y + 24,
            width: endFrame.width,
            height: endFrame.height
        )

        let win = KeyablePanel(
            contentRect: startFrame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        win.level = NSWindow.Level(257)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.isMovableByWindowBackground = false
        win.alphaValue = 0.0

        let view = HistoryPanelView(
            frame: NSRect(origin: .zero, size: startFrame.size))
        view.controller = self
        win.contentView = view
        win.orderFront(nil)

        self.panel = win
        self.contentView = view

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.animationDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            win.animator().setFrame(endFrame, display: true)
            win.animator().alphaValue = 1.0
        }, completionHandler: {
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(view)
        })

        view.loadEntries()

        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(historyDidChange),
            name: ScreenshotHistory.didChange, object: ScreenshotHistory.shared)
    }

    @objc private func historyDidChange() { contentView?.loadEntries() }

    @objc private func appDidResignActive() {
        dismiss()
    }

    /// Hide windows immediately so drag-and-drop can reach target apps.
    func hideForDrag() {
        backdropWindow?.orderOut(nil)
        panel?.alphaValue = 0.0
    }

    func confirmClearHistory() {
        dismiss()
        MainActor.assumeIsolated {
            (NSApp.delegate as? AppDelegate)?.confirmClearHistory()
        }
    }

    func dismiss() {
        dismiss(immediate: false)
    }

    private func dismiss(immediate: Bool) {
        NotificationCenter.default.removeObserver(self, name: ScreenshotHistory.didChange, object: nil)
        NotificationCenter.default.removeObserver(self,
            name: NSApplication.didResignActiveNotification, object: nil)

        // Always tear down the backdrop immediately so it never blocks input
        if let bd = backdropWindow {
            bd.orderOut(nil)
            bd.close()
            backdropWindow = nil
        }

        guard let win = panel else {
            contentView = nil
            onDismiss?()
            return
        }
        panel = nil

        if immediate {
            win.orderOut(nil)
            win.close()
            contentView = nil
            onDismiss?()
            return
        }

        let hiddenFrame = NSRect(
            x: win.frame.origin.x, y: win.frame.origin.y + 24,
            width: win.frame.width, height: win.frame.height)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.animationDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            win.animator().setFrame(hiddenFrame, display: true)
            win.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            win.orderOut(nil)
            win.close()
            self?.contentView = nil
            self?.onDismiss?()
        })
    }

    // MARK: - Actions

    func copyAndDismiss(item: HistoryItem) {
        switch item {
        case .screenshot(_, let historyIndex):
            ScreenshotHistory.shared.copyEntry(at: historyIndex)
        case .video(let recording):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([recording.mediaURL as NSURL])
        }
        let soundEnabled = UserDefaults.standard.object(forKey: "playCopySound") as? Bool ?? true
        if soundEnabled {
            CaptureSound.shared.play()
        }
        dismiss()
    }

    func deleteItem(_ item: HistoryItem) {
        switch item {
        case .screenshot(let entry, _):
            ScreenshotHistory.shared.removeEntry(id: entry.id)
            contentView?.loadEntries()
        case .video(let recording):
            let dir = recording.sessionDirectoryURL
            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = RecordingSessionStore.deleteRecording(sessionDirectoryURL: dir)
                DispatchQueue.main.async {
                    self?.contentView?.loadEntries()
                }
            }
        }
    }

    func openInEditor(item: HistoryItem) {
        switch item {
        case .screenshot(let entry, _):
            if entry.hasAnnotations,
               let editable = ScreenshotHistory.shared.loadEditableCapture(for: entry) {
                dismiss()
                let entryID = entry.id
                DispatchQueue.main.async {
                    DetachedEditorWindowController.open(
                        image: editable.rawImage,
                        annotations: editable.annotations,
                        historyEntryID: entryID,
                        editState: editable.editState
                    )
                }
                return
            }

            guard let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
            dismiss()
            let entryID = entry.id
            DispatchQueue.main.async {
                DetachedEditorWindowController.open(image: image, historyEntryID: entryID, disableBeautify: true)
            }

        case .video(let recording):
            let url = recording.mediaURL
            dismiss()
            DispatchQueue.main.async {
                VideoEditorWindowController.open(url: url, deleteOnClose: false)
            }
        }
    }

    func performSecondaryQuickAction(item: HistoryItem) {
        switch item {
        case .screenshot:
            pinToScreen(item: item)
        case .video(let recording):
            let url = recording.mediaURL
            dismiss(immediate: true)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func pinToScreen(item: HistoryItem) {
        guard case .screenshot(let entry, _) = item,
              let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
        dismiss()
        NotificationCenter.default.post(name: .init("macshot.pinFromHistory"), object: image)
    }

    func showInFinder(item: HistoryItem) {
        let url = item.fileURL
        dismiss(immediate: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func quickLook(item: HistoryItem) {
        quickLookFileURL = item.fileURL
        dismiss()
        guard let qlPanel = QLPreviewPanel.shared() else { return }
        qlPanel.dataSource = self
        qlPanel.delegate = self
        qlPanel.reloadData()
        qlPanel.makeKeyAndOrderFront(nil)
    }

    func saveToFile(item: HistoryItem) {
        switch item {
        case .screenshot(let entry, _):
            guard let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
            let template = UserDefaults.standard.string(forKey: FilenameFormatter.userDefaultsKey) ?? FilenameFormatter.defaultTemplate
            let base = FilenameFormatter.format(template: template, date: entry.timestamp)
            ImageSaveService.showSavePanel(
                for: image,
                suggestedFilename: "\(base).\(ImageEncoder.fileExtension)",
                panelLevel: .floating
            )

        case .video(let recording):
            let sourceURL = recording.mediaURL
            dismiss(immediate: true)
            let savePanel = NSSavePanel()
            savePanel.nameFieldStringValue = sourceURL.lastPathComponent
            savePanel.canCreateDirectories = true
            savePanel.level = .floating
            if savePanel.runModal() == .OK, let destURL = savePanel.url {
                DispatchQueue.global(qos: .userInitiated).async {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destURL.path) {
                        try? fm.removeItem(at: destURL)
                    }
                    try? fm.copyItem(at: sourceURL, to: destURL)
                }
            }
        }
    }

    #if !OFFLINE
    func uploadEntry(item: HistoryItem) {
        guard case .screenshot(let entry, _) = item,
              let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
        dismiss()
        (NSApp.delegate as? AppDelegate)?.uploadImage(image)
    }
    #endif

    func runOCR(item: HistoryItem) {
        guard case .screenshot(let entry, _) = item,
              let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
        dismiss()
        (NSApp.delegate as? AppDelegate)?.runOCR(on: image)
    }

    func transformEntry(item: HistoryItem, transform: ImageContextTransform) {
        guard case .screenshot(let entry, _) = item,
              let image = ScreenshotHistory.shared.loadImage(for: entry),
              let transformed = image.macshotTransformed(transform) else { return }
        ScreenshotHistory.shared.updateEntry(id: entry.id, compositedImage: transformed, rawImage: nil, annotations: nil)
        contentView?.loadEntries()
    }

    func openEntry(item: HistoryItem, with appURL: URL) {
        let fileURL = item.fileURL
        dismiss(immediate: true)
        NSWorkspace.shared.open(
            [fileURL],
            withApplicationAt: appURL,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    func shareEntry(item: HistoryItem, service: NSSharingService) {
        let fileURL = item.fileURL
        dismiss(immediate: true)
        service.perform(withItems: [fileURL])
    }

    // MARK: - Context Menu

    func showContextMenu(for item: HistoryItem, at point: NSPoint, in view: NSView) {
        contextMenuItem = item
        let fileURL = item.fileURL
        let menu = NSMenu()

        let copyItem = ImageContextMenu.item(title: L("Copy"), symbolName: "doc.on.doc", action: #selector(contextCopy(_:)), target: self, keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        menu.addItem(copyItem)

        let saveItem = ImageContextMenu.item(title: L("Save As..."), symbolName: "square.and.arrow.down", action: #selector(contextSave(_:)), target: self, keyEquivalent: "s")
        saveItem.keyEquivalentModifierMask = [.command]
        menu.addItem(saveItem)

        menu.addItem(NSMenuItem.separator())

        let editorItem = ImageContextMenu.item(title: L("Open in Editor"), symbolName: "pencil", action: #selector(contextOpenEditor(_:)), target: self, keyEquivalent: "e")
        editorItem.keyEquivalentModifierMask = [.command]
        menu.addItem(editorItem)

        if !item.isVideo {
            let pinItem = ImageContextMenu.item(title: L("Pin to Screen"), symbolName: "pin.fill", action: #selector(contextPin(_:)), target: self)
            menu.addItem(pinItem)

            #if !OFFLINE
            let uploadItem = ImageContextMenu.item(title: L("Upload"), symbolName: "icloud.and.arrow.up", action: #selector(contextUpload(_:)), target: self)
            menu.addItem(uploadItem)
            #endif
        }

        let qlItem = ImageContextMenu.item(title: L("Quick Look"), symbolName: "eye", action: #selector(contextQuickLook(_:)), target: self, keyEquivalent: " ")
        qlItem.keyEquivalentModifierMask = []
        menu.addItem(qlItem)

        let finderItem = ImageContextMenu.item(title: L("Show in Finder"), symbolName: "folder", action: #selector(contextShowInFinder(_:)), target: self)
        menu.addItem(finderItem)

        if !item.isVideo {
            let ocrItem = ImageContextMenu.item(title: L("Run OCR & QR"), symbolName: "text.viewfinder", action: #selector(contextOCR(_:)), target: self)
            menu.addItem(ocrItem)

            menu.addItem(NSMenuItem.separator())
            ImageContextMenu.addTransformItems(to: menu, target: self, action: #selector(contextTransform(_:)), representedObject: nil)
        }

        menu.addItem(NSMenuItem.separator())
        let openWith = ImageContextMenu.openWithItem(fileURL: fileURL, target: self, action: #selector(contextOpenWith(_:)))
        menu.addItem(openWith)

        let share = ImageContextMenu.shareItem(fileURL: fileURL, target: self, action: #selector(contextShare(_:)))
        menu.addItem(share)

        menu.addItem(NSMenuItem.separator())

        let deleteItem = ImageContextMenu.item(title: L("Delete"), symbolName: "trash", action: #selector(contextDelete(_:)), target: self, keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = []
        menu.addItem(deleteItem)

        if let event = NSApp.currentEvent {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    @objc private func contextCopy(_ sender: NSMenuItem) {
        if let item = contextMenuItem { copyAndDismiss(item: item) }
    }
    @objc private func contextSave(_ sender: NSMenuItem) {
        if let item = contextMenuItem { saveToFile(item: item) }
    }
    @objc private func contextOpenEditor(_ sender: NSMenuItem) {
        if let item = contextMenuItem { openInEditor(item: item) }
    }
    @objc private func contextPin(_ sender: NSMenuItem) {
        if let item = contextMenuItem { pinToScreen(item: item) }
    }
    @objc private func contextShowInFinder(_ sender: NSMenuItem) {
        if let item = contextMenuItem { showInFinder(item: item) }
    }
    #if !OFFLINE
    @objc private func contextUpload(_ sender: NSMenuItem) {
        if let item = contextMenuItem { uploadEntry(item: item) }
    }
    #endif
    @objc private func contextQuickLook(_ sender: NSMenuItem) {
        if let item = contextMenuItem { quickLook(item: item) }
    }
    @objc private func contextOCR(_ sender: NSMenuItem) {
        if let item = contextMenuItem { runOCR(item: item) }
    }
    @objc private func contextDelete(_ sender: NSMenuItem) {
        if let item = contextMenuItem { deleteItem(item) }
    }
    @objc private func contextTransform(_ sender: NSMenuItem) {
        guard let item = contextMenuItem,
              let transform = ImageContextTransform(rawValue: sender.tag) else { return }
        transformEntry(item: item, transform: transform)
    }
    @objc private func contextOpenWith(_ sender: NSMenuItem) {
        guard let item = contextMenuItem,
              let appURL = sender.representedObject as? URL else { return }
        openEntry(item: item, with: appURL)
    }
    @objc private func contextShare(_ sender: NSMenuItem) {
        guard let item = contextMenuItem,
              let service = sender.representedObject as? NSSharingService else { return }
        shareEntry(item: item, service: service)
    }

    // MARK: - QLPreviewPanelDataSource

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        quickLookFileURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookFileURL as NSURL?
    }
}

// MARK: - Backdrop View

private final class BackdropView: NSView {
    weak var controller: HistoryOverlayController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        controller?.dismiss()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            controller?.dismiss()
        }
    }
}

// MARK: - Horizontal Wheel Scroll View

/// Native NSScrollView with elastic horizontal scrolling that remaps vertical
/// mouse wheel / trackpad scrolls onto the horizontal axis while preserving
/// AppKit's native momentum and rubber-banding.
private final class HorizontalWheelScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
              let cg = event.cgEvent?.copy() else {
            super.scrollWheel(with: event)
            return
        }
        for (vertical, horizontal): (CGEventField, CGEventField) in [
            (.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2),
            (.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2),
            (.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2),
        ] {
            cg.setDoubleValueField(horizontal, value: cg.getDoubleValueField(vertical))
            cg.setDoubleValueField(vertical, value: 0)
        }
        super.scrollWheel(with: NSEvent(cgEvent: cg) ?? event)
    }
}

// MARK: - Edge Fade Overlay

private final class EdgeFadeOverlayView: NSView {
    private let leftFade = CAGradientLayer()
    private let rightFade = CAGradientLayer()
    private let fadeWidth: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(leftFade)
        layer?.addSublayer(rightFade)
        leftFade.startPoint = CGPoint(x: 0, y: 0.5)
        leftFade.endPoint = CGPoint(x: 1, y: 0.5)
        rightFade.startPoint = CGPoint(x: 0, y: 0.5)
        rightFade.endPoint = CGPoint(x: 1, y: 0.5)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leftFade.frame = CGRect(x: 0, y: 0, width: fadeWidth, height: bounds.height)
        rightFade.frame = CGRect(x: bounds.width - fadeWidth, y: 0, width: fadeWidth, height: bounds.height)
        CATransaction.commit()
    }

    func updateColors() {
        let base = ToolbarLayout.usesLightPalette
            ? NSColor(white: 0.96, alpha: 0.94)
            : NSColor(white: 0.10, alpha: 0.94)
        let clear = base.withAlphaComponent(0)
        leftFade.colors = [base.cgColor, clear.cgColor]
        rightFade.colors = [clear.cgColor, base.cgColor]
    }

    func updateVisibility(showLeft: Bool, showRight: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leftFade.opacity = showLeft ? 1 : 0
        rightFade.opacity = showRight ? 1 : 0
        CATransaction.commit()
    }
}

// MARK: - Left Filter Rail View

private final class HistoryRailView: NSView {
    var activeFilter: HistoryFilter = .all { didSet { needsDisplay = true } }
    var counts: [HistoryFilter: Int] = [:] { didSet { needsDisplay = true } }
    var hasClearableScreenshots: Bool = false { didSet { needsDisplay = true } }
    var onSelectFilter: ((HistoryFilter) -> Void)?
    var onClearHistory: (() -> Void)?

    private var hoveredFilterIndex: Int = -1
    private var isClearHovered: Bool = false
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func localizedFilterLabel(_ filter: HistoryFilter) -> String {
        switch filter {
        case .all: return L("All")
        case .screenshots: return L("Screenshots")
        case .videos: return L("Videos")
        case .gifs: return L("GIFs")
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let isLight = ToolbarLayout.usesLightPalette
        let fg = ToolbarLayout.iconColor
        let filterRects = HistoryPanelLayout.filterRowRects(panelHeight: bounds.height)
        let filters = HistoryFilter.allCases
        let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let countFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)

        for (i, filter) in filters.enumerated() {
            let rect = filterRects[i]
            let isActive = filter == activeFilter
            let isHovered = i == hoveredFilterIndex

            if isActive {
                ToolbarLayout.accentColor.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            } else if isHovered {
                fg.withAlphaComponent(isLight ? 0.08 : 0.10).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            }

            let contentColor: NSColor = isActive
                ? .white
                : fg.withAlphaComponent(isHovered ? 0.90 : 0.68)

            // Leading SF Symbol
            let iconRect = NSRect(x: rect.minX + 8, y: rect.midY - 6.5, width: 13, height: 13)
            drawTintedSymbol(filter.symbolName, in: iconRect, color: contentColor, pointSize: 11)

            // Trailing count
            let countStr = "\(counts[filter] ?? 0)" as NSString
            let countColor: NSColor = isActive
                ? NSColor.white.withAlphaComponent(0.85)
                : fg.withAlphaComponent(0.42)
            let countAttrs: [NSAttributedString.Key: Any] = [
                .font: countFont,
                .foregroundColor: countColor,
            ]
            let countSize = countStr.size(withAttributes: countAttrs)
            let countX = rect.maxX - 8 - countSize.width
            countStr.draw(at: NSPoint(x: countX, y: rect.midY - countSize.height / 2), withAttributes: countAttrs)

            // Label (fits cleanly inside 152pt rail, clips gracefully for very long translations)
            let labelX = iconRect.maxX + 6
            let maxLabelW = max(12, countX - labelX - 4)
            let labelParagraph = NSMutableParagraphStyle()
            labelParagraph.lineBreakMode = .byTruncatingTail
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: labelFont,
                .foregroundColor: contentColor,
                .paragraphStyle: labelParagraph,
            ]
            let labelStr = localizedFilterLabel(filter) as NSString
            let labelSize = labelStr.size(withAttributes: labelAttrs)
            labelStr.draw(
                in: NSRect(x: labelX, y: rect.midY - labelSize.height / 2, width: maxLabelW, height: labelSize.height),
                withAttributes: labelAttrs
            )
        }

        // Divider above Clear History
        let clearRect = HistoryPanelLayout.clearButtonRect(panelHeight: bounds.height)
        let sepY = clearRect.minY - 7
        fg.withAlphaComponent(0.10).setFill()
        NSRect(x: HistoryPanelLayout.railPadding, y: sepY, width: bounds.width - HistoryPanelLayout.railPadding * 2, height: 1).fill()

        // Clear History button
        let clearColor: NSColor
        if !hasClearableScreenshots {
            clearColor = fg.withAlphaComponent(0.25)
        } else if isClearHovered {
            NSColor.systemRed.withAlphaComponent(isLight ? 0.14 : 0.18).setFill()
            NSBezierPath(roundedRect: clearRect, xRadius: 7, yRadius: 7).fill()
            clearColor = NSColor.systemRed
        } else {
            clearColor = fg.withAlphaComponent(0.50)
        }

        let trashRect = NSRect(x: clearRect.minX + 8, y: clearRect.midY - 6, width: 12, height: 12)
        drawTintedSymbol("trash", in: trashRect, color: clearColor, pointSize: 10.5)

        let clearParagraph = NSMutableParagraphStyle()
        clearParagraph.lineBreakMode = .byTruncatingTail
        let clearAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: clearColor,
            .paragraphStyle: clearParagraph,
        ]
        let clearStr = L("Clear History") as NSString
        let clearSize = clearStr.size(withAttributes: clearAttrs)
        let clearTextX = trashRect.maxX + 6
        clearStr.draw(
            in: NSRect(
                x: clearTextX,
                y: clearRect.midY - clearSize.height / 2,
                width: max(12, clearRect.maxX - clearTextX - 6),
                height: clearSize.height
            ),
            withAttributes: clearAttrs
        )
    }

    private func drawTintedSymbol(_ name: String, in rect: NSRect, color: NSColor, pointSize: CGFloat) {
        guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium)) else { return }
        let tinted = NSImage(size: sym.size, flipped: false) { drawRect in
            color.setFill()
            drawRect.fill()
            sym.draw(in: drawRect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        let drawSize = tinted.size
        let target = NSRect(
            x: rect.midX - drawSize.width / 2,
            y: rect.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        tinted.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let filterRects = HistoryPanelLayout.filterRowRects(panelHeight: bounds.height)
        let newFilterHover = filterRects.firstIndex { $0.contains(p) } ?? -1
        let clearRect = HistoryPanelLayout.clearButtonRect(panelHeight: bounds.height)
        let newClearHover = hasClearableScreenshots && clearRect.contains(p)

        if newFilterHover != hoveredFilterIndex || newClearHover != isClearHovered {
            hoveredFilterIndex = newFilterHover
            isClearHovered = newClearHover
            if newFilterHover >= 0 || newClearHover {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredFilterIndex != -1 || isClearHovered {
            hoveredFilterIndex = -1
            isClearHovered = false
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let filterRects = HistoryPanelLayout.filterRowRects(panelHeight: bounds.height)
        for (i, rect) in filterRects.enumerated() where rect.contains(p) {
            let filters = HistoryFilter.allCases
            if i < filters.count {
                onSelectFilter?(filters[i])
            }
            return
        }
        let clearRect = HistoryPanelLayout.clearButtonRect(panelHeight: bounds.height)
        if hasClearableScreenshots && clearRect.contains(p) {
            onClearHistory?()
        }
    }
}

// MARK: - Strip Document View (Cards inside NSScrollView)

private enum HistoryQuickAction: Equatable {
    case edit
    case secondary // Pin for screenshots, Show in Finder for videos
    case delete
}

private final class HistoryStripDocumentView: NSView, NSDraggingSource {
    weak var panelView: HistoryPanelView?

    private var hoveredIndex: Int = -1
    private var hoveredQuickAction: HistoryQuickAction?
    private var mouseDownPoint: NSPoint = .zero
    private var mouseDownCardIndex: Int = -1
    private var mouseDownQuickAction: HistoryQuickAction?
    private var isDragging = false
    private var trackingArea: NSTrackingArea?
    private static let dragThreshold: CGFloat = 4

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    func resetHover() {
        hoveredIndex = -1
        hoveredQuickAction = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pv = panelView else { return }
        let filteredIndices = pv.filteredIndices
        if filteredIndices.isEmpty {
            drawEmptyState()
            return
        }

        guard let range = HistoryPanelLayout.visibleCardIndexRange(
            visibleMinX: dirtyRect.minX,
            visibleMaxX: dirtyRect.maxX,
            cardCount: filteredIndices.count
        ) else { return }

        for fi in range {
            let globalIndex = filteredIndices[fi]
            guard pv.items.indices.contains(globalIndex) else { continue }
            let item = pv.items[globalIndex]
            let rect = HistoryPanelLayout.cardFrame(at: fi)
            let isHovered = (fi == hoveredIndex)
            let isSelected = (fi == pv.selectedIndex)
            drawCard(
                item: item,
                rect: rect,
                preview: pv.cachedPreview(for: item),
                videoMeta: pv.cachedVideoMetadata(for: item),
                isHovered: isHovered,
                isSelected: isSelected,
                hoveredAction: isHovered ? hoveredQuickAction : nil
            )
        }
    }

    private func drawCard(
        item: HistoryItem,
        rect: NSRect,
        preview: NSImage?,
        videoMeta: HistoryVideoMetadata?,
        isHovered: Bool,
        isSelected: Bool,
        hoveredAction: HistoryQuickAction?
    ) {
        let isLight = ToolbarLayout.usesLightPalette
        let fg = ToolbarLayout.iconColor
        let lifted = isHovered || isSelected

        // Card container
        let cardBg = lifted
            ? fg.withAlphaComponent(isLight ? 0.10 : 0.12)
            : fg.withAlphaComponent(isLight ? 0.04 : 0.05)
        cardBg.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()

        if lifted {
            ToolbarLayout.accentColor.withAlphaComponent(0.80).setStroke()
            let border = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
            border.lineWidth = 1.5
            border.stroke()
        } else {
            fg.withAlphaComponent(0.08).setStroke()
            let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 9.5, yRadius: 9.5)
            border.lineWidth = 1.0
            border.stroke()
        }

        // Image area (202 x 119 pt)
        let imgArea = HistoryPanelLayout.cardImageRect(for: rect)
        let imgClip = NSBezierPath(roundedRect: imgArea, xRadius: 6, yRadius: 6)

        // Subtle backdrop behind letterboxed thumbnails
        (isLight ? NSColor.black.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.32)).setFill()
        imgClip.fill()

        if let img = preview {
            let aspect = img.size.width / max(img.size.height, 1)
            let drawRect: NSRect
            if aspect > imgArea.width / imgArea.height {
                let h = imgArea.width / aspect
                drawRect = NSRect(x: imgArea.minX, y: imgArea.midY - h / 2, width: imgArea.width, height: h)
            } else {
                let w = imgArea.height * aspect
                drawRect = NSRect(x: imgArea.midX - w / 2, y: imgArea.minY, width: w, height: imgArea.height)
            }

            NSGraphicsContext.current?.saveGraphicsState()
            imgClip.addClip()
            img.draw(
                in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0,
                respectFlipped: true,
                hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
            )
            NSGraphicsContext.current?.restoreGraphicsState()
        }

        // Type badge (GIF or Video duration + subtle play badge)
        if item.isGIF {
            drawMediaBadge("GIF", at: NSPoint(x: imgArea.minX + 6, y: imgArea.minY + 6))
        } else if item.isVideo {
            let badgeLabel = videoMeta.map { HistoryPanelLayout.formatDuration($0.durationSeconds) }
                ?? item.fileExtension.uppercased()
            drawMediaBadge(badgeLabel, at: NSPoint(x: imgArea.minX + 6, y: imgArea.minY + 6))

            if !isHovered {
                drawCenterPlayBadge(in: imgArea)
            }
        }

        // Hover overlay: quick action buttons (top-right) + subtle bottom hint pill
        if isHovered {
            NSGraphicsContext.current?.saveGraphicsState()
            imgClip.addClip()
            NSColor.black.withAlphaComponent(0.22).setFill()
            imgArea.fill()

            let actions = HistoryPanelLayout.quickActionRects(for: rect)
            drawQuickActionButton(
                symbol: "pencil",
                rect: actions.edit,
                isHovered: hoveredAction == .edit,
                isDestructive: false
            )
            drawQuickActionButton(
                symbol: item.isVideo ? "folder" : "pin.fill",
                rect: actions.secondary,
                isHovered: hoveredAction == .secondary,
                isDestructive: false
            )
            drawQuickActionButton(
                symbol: "trash",
                rect: actions.delete,
                isHovered: hoveredAction == .delete,
                isDestructive: true
            )

            // Bottom hint pill inside preview
            let hint = L("Click to copy · Drag to app") as NSString
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92),
            ]
            let hintSize = hint.size(withAttributes: hintAttrs)
            let pillW = min(imgArea.width - 12, hintSize.width + 12)
            let pillH = hintSize.height + 4
            let pillRect = NSRect(
                x: imgArea.midX - pillW / 2,
                y: imgArea.maxY - pillH - 5,
                width: pillW,
                height: pillH
            )
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2).fill()
            hint.draw(
                at: NSPoint(x: pillRect.midX - hintSize.width / 2, y: pillRect.midY - hintSize.height / 2),
                withAttributes: hintAttrs
            )
            NSGraphicsContext.current?.restoreGraphicsState()
        }

        // Compact footer: dimensions (or format) left, relative time right
        let footerY = rect.maxY - HistoryPanelLayout.cardFooterHeight
        let footerFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let leftMeta: String
        switch item {
        case .screenshot(let entry, _):
            leftMeta = "\(entry.pixelWidth) × \(entry.pixelHeight)"
        case .video(let rec):
            if let meta = videoMeta, meta.pixelWidth > 0, meta.pixelHeight > 0 {
                leftMeta = "\(meta.pixelWidth) × \(meta.pixelHeight)"
            } else {
                leftMeta = rec.fileExtension.uppercased()
            }
        }
        let dimsStr = leftMeta as NSString
        let timeStr = item.timeAgoString as NSString
        let dimsAttrs: [NSAttributedString.Key: Any] = [
            .font: footerFont,
            .foregroundColor: fg.withAlphaComponent(lifted ? 0.85 : 0.55),
        ]
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: footerFont,
            .foregroundColor: fg.withAlphaComponent(lifted ? 0.65 : 0.40),
        ]
        let dimsSize = dimsStr.size(withAttributes: dimsAttrs)
        let timeSize = timeStr.size(withAttributes: timeAttrs)
        let textY = footerY + (HistoryPanelLayout.cardFooterHeight - dimsSize.height) / 2
        dimsStr.draw(at: NSPoint(x: rect.minX + 8, y: textY), withAttributes: dimsAttrs)
        timeStr.draw(at: NSPoint(x: rect.maxX - 8 - timeSize.width, y: textY), withAttributes: timeAttrs)
    }

    private func drawMediaBadge(_ text: String, at origin: NSPoint) {
        let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
        let badgeText = text as NSString
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: NSColor.white,
        ]
        let ts = badgeText.size(withAttributes: badgeAttrs)
        let badgeRect = NSRect(x: origin.x, y: origin.y, width: ts.width + 10, height: ts.height + 4)
        NSColor.black.withAlphaComponent(0.68).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill()
        badgeText.draw(at: NSPoint(x: badgeRect.minX + 5, y: badgeRect.minY + 2), withAttributes: badgeAttrs)
    }

    private func drawCenterPlayBadge(in imgArea: NSRect) {
        let d: CGFloat = 28
        let circleRect = NSRect(x: imgArea.midX - d / 2, y: imgArea.midY - d / 2, width: d, height: d)
        NSColor.black.withAlphaComponent(0.55).setFill()
        let circle = NSBezierPath(ovalIn: circleRect)
        circle.fill()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()

        guard let sym = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) else { return }
        let tinted = NSImage(size: sym.size, flipped: false) { drawRect in
            NSColor.white.withAlphaComponent(0.92).setFill()
            drawRect.fill()
            sym.draw(in: drawRect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        let s = tinted.size
        tinted.draw(
            in: NSRect(x: circleRect.midX - s.width / 2 + 1, y: circleRect.midY - s.height / 2, width: s.width, height: s.height),
            from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil
        )
    }

    private func drawQuickActionButton(
        symbol: String,
        rect: NSRect,
        isHovered: Bool,
        isDestructive: Bool
    ) {
        let bg: NSColor
        if isHovered {
            bg = isDestructive ? NSColor.systemRed.withAlphaComponent(0.90) : ToolbarLayout.accentColor.withAlphaComponent(0.92)
        } else {
            bg = NSColor.black.withAlphaComponent(0.62)
        }
        bg.setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        path.fill()
        NSColor.white.withAlphaComponent(isHovered ? 0.35 : 0.18).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        guard let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) else { return }
        let tinted = NSImage(size: sym.size, flipped: false) { drawRect in
            NSColor.white.setFill()
            drawRect.fill()
            sym.draw(in: drawRect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        let s = tinted.size
        tinted.draw(
            in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height),
            from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil
        )
    }

    private func drawEmptyState() {
        let fg = ToolbarLayout.iconColor
        let str = L("No captures yet") as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: fg.withAlphaComponent(0.38),
        ]
        let size = str.size(withAttributes: attrs)
        let visible = visibleRect
        str.draw(
            at: NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2),
            withAttributes: attrs
        )
    }

    private func cardIndex(at point: NSPoint) -> Int {
        guard let count = panelView?.filteredIndices.count, count > 0 else { return -1 }
        let stride = HistoryPanelLayout.cardWidth + HistoryPanelLayout.cardGap
        let candidate = Int(floor((point.x - HistoryPanelLayout.stripPaddingX) / stride))
        guard candidate >= 0, candidate < count else { return -1 }
        return HistoryPanelLayout.cardFrame(at: candidate).contains(point) ? candidate : -1
    }

    private func quickAction(at point: NSPoint, in cardIndex: Int) -> HistoryQuickAction? {
        guard cardIndex >= 0 else { return nil }
        let actions = HistoryPanelLayout.quickActionRects(for: HistoryPanelLayout.cardFrame(at: cardIndex))
        if actions.edit.contains(point) { return .edit }
        if actions.secondary.contains(point) { return .secondary }
        if actions.delete.contains(point) { return .delete }
        return nil
    }

    // MARK: - Mouse & Drag

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let newHovered = cardIndex(at: point)
        let newAction = newHovered >= 0 ? quickAction(at: point, in: newHovered) : nil

        if newHovered != hoveredIndex || newAction != hoveredQuickAction {
            hoveredIndex = newHovered
            hoveredQuickAction = newAction
            if newHovered >= 0 {
                panelView?.setSelectedIndexFromHover(newHovered)
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != -1 || hoveredQuickAction != nil {
            hoveredIndex = -1
            hoveredQuickAction = nil
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isDragging = false
        mouseDownPoint = point
        mouseDownCardIndex = cardIndex(at: point)
        mouseDownQuickAction = mouseDownCardIndex >= 0 ? quickAction(at: point, in: mouseDownCardIndex) : nil

        if mouseDownCardIndex < 0 {
            panelView?.controller?.dismiss()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseDownCardIndex >= 0, mouseDownQuickAction == nil, !isDragging else { return }
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= Self.dragThreshold {
            isDragging = true
            beginDragSession(filterIndex: mouseDownCardIndex, event: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownCardIndex = -1
            mouseDownQuickAction = nil
        }
        guard !isDragging,
              let pv = panelView,
              mouseDownCardIndex >= 0,
              mouseDownCardIndex < pv.filteredIndices.count else { return }

        let globalIndex = pv.filteredIndices[mouseDownCardIndex]
        guard pv.items.indices.contains(globalIndex) else { return }
        let item = pv.items[globalIndex]
        let point = convert(event.locationInWindow, from: nil)

        if let action = mouseDownQuickAction {
            guard quickAction(at: point, in: mouseDownCardIndex) == action else { return }
            switch action {
            case .edit: pv.controller?.openInEditor(item: item)
            case .secondary: pv.controller?.performSecondaryQuickAction(item: item)
            case .delete: pv.controller?.deleteItem(item)
            }
            return
        }

        pv.controller?.copyAndDismiss(item: item)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedCard = cardIndex(at: point)
        guard let pv = panelView, clickedCard >= 0, clickedCard < pv.filteredIndices.count else { return }
        let globalIndex = pv.filteredIndices[clickedCard]
        guard pv.items.indices.contains(globalIndex) else { return }
        pv.controller?.showContextMenu(for: pv.items[globalIndex], at: point, in: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        panelView?.controller?.dismiss()
        isDragging = false
    }

    private func beginDragSession(filterIndex: Int, event: NSEvent) {
        guard let pv = panelView,
              filterIndex >= 0,
              filterIndex < pv.filteredIndices.count else { return }
        let globalIndex = pv.filteredIndices[filterIndex]
        guard pv.items.indices.contains(globalIndex) else { return }
        let item = pv.items[globalIndex]
        let fileURL = item.fileURL as NSURL

        let dragItem = NSDraggingItem(pasteboardWriter: fileURL)
        let cardRect = HistoryPanelLayout.cardFrame(at: filterIndex)
        if let preview = pv.cachedPreview(for: item) {
            dragItem.setDraggingFrame(cardRect, contents: preview)
        }

        pv.controller?.hideForDrag()
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }
}

// MARK: - History Panel View (Container: Left Rail + Native Horizontal Filmstrip)

private final class HistoryPanelView: NSView {

    weak var controller: HistoryOverlayController?

    private(set) var items: [HistoryItem] = []
    private(set) var filteredIndices: [Int] = []
    private var recordings: [RecordingHistoryItem] = []
    private var recordingScanToken = UUID()

    /// Bounded preview cache (MRU LRU eviction, dropped on dismiss).
    private var previews: [String: NSImage] = [:]
    private var videoMetadata: [String: HistoryVideoMetadata] = [:]
    private var previewLRU: [String] = []
    private var previewLoadsInFlight: [String: UUID] = [:]
    private static let previewCacheLimit = 150
    private static let previewPrefetchLookahead = 12

    private(set) var selectedIndex: Int = -1
    private var activeFilter: HistoryFilter = .all

    private let effectView = NSVisualEffectView()
    private let tintOverlay = NSView()
    private let railView: HistoryRailView
    private let dividerView = NSView()
    private let scrollView: HorizontalWheelScrollView
    private let documentView: HistoryStripDocumentView
    private let fadeOverlay: EdgeFadeOverlayView

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        let railRect = HistoryPanelLayout.railRect(panelSize: frame.size)
        let stripRect = HistoryPanelLayout.stripViewportRect(panelSize: frame.size)
        railView = HistoryRailView(frame: railRect)
        scrollView = HorizontalWheelScrollView(frame: stripRect)
        documentView = HistoryStripDocumentView(frame: NSRect(origin: .zero, size: stripRect.size))
        fadeOverlay = EdgeFadeOverlayView(frame: stripRect)
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = HistoryPanelLayout.cornerRadius
        layer?.masksToBounds = true
        appearance = ToolbarLayout.appearance

        effectView.frame = bounds
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        addSubview(effectView)

        tintOverlay.frame = bounds
        tintOverlay.autoresizingMask = [.width, .height]
        tintOverlay.wantsLayer = true
        addSubview(tintOverlay)

        railView.autoresizingMask = [.height]
        railView.onSelectFilter = { [weak self] filter in
            self?.selectFilter(filter)
        }
        railView.onClearHistory = { [weak self] in
            self?.controller?.confirmClearHistory()
        }
        addSubview(railView)

        dividerView.frame = NSRect(
            x: HistoryPanelLayout.railWidth,
            y: 0,
            width: HistoryPanelLayout.dividerWidth,
            height: frame.height
        )
        dividerView.autoresizingMask = [.height]
        dividerView.wantsLayer = true
        addSubview(dividerView)

        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.contentView.postsBoundsChangedNotifications = true

        documentView.panelView = self
        scrollView.documentView = documentView
        addSubview(scrollView)

        fadeOverlay.autoresizingMask = [.width, .height]
        addSubview(fadeOverlay)

        applyPalette()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paletteDidChange),
            name: .toolbarColorsDidChange,
            object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func paletteDidChange() {
        applyPalette()
    }

    private func applyPalette() {
        appearance = ToolbarLayout.appearance
        let isLight = ToolbarLayout.usesLightPalette
        let baseBg = isLight
            ? NSColor(white: 0.96, alpha: 0.78)
            : NSColor(white: 0.10, alpha: 0.78)
        tintOverlay.layer?.backgroundColor = baseBg.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = ToolbarLayout.iconColor.withAlphaComponent(isLight ? 0.14 : 0.10).cgColor
        dividerView.layer?.backgroundColor = ToolbarLayout.iconColor.withAlphaComponent(0.10).cgColor
        fadeOverlay.updateColors()
        railView.needsDisplay = true
        documentView.needsDisplay = true
    }

    // MARK: - Data Loading & Filtering

    func loadEntries() {
        rebuildMergedItems(screenshots: ScreenshotHistory.shared.entries, recordings: recordings)

        let token = UUID()
        recordingScanToken = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scanned = RecordingSessionStore.listCompletedRecordings()
            DispatchQueue.main.async {
                guard let self, self.recordingScanToken == token else { return }
                if scanned != self.recordings {
                    self.recordings = scanned
                    self.rebuildMergedItems(
                        screenshots: ScreenshotHistory.shared.entries,
                        recordings: scanned
                    )
                }
            }
        }
    }

    private func rebuildMergedItems(
        screenshots: [HistoryEntry],
        recordings: [RecordingHistoryItem]
    ) {
        let updated = HistoryPanelLayout.mergedItems(screenshots: screenshots, recordings: recordings)
        let updatedByID = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        let changedIDs = Set(items.compactMap { old -> String? in
            guard let new = updatedByID[old.id],
                  new.revision == old.revision else { return old.id }
            return nil
        })
        for id in changedIDs {
            previews.removeValue(forKey: id)
            videoMetadata.removeValue(forKey: id)
            previewLoadsInFlight.removeValue(forKey: id)
        }
        previewLRU.removeAll { changedIDs.contains($0) }
        items = updated
        railView.counts = HistoryPanelLayout.filterCounts(for: items)
        railView.hasClearableScreenshots = !screenshots.isEmpty
        applyFilter()
        prefetchPreviewsAroundVisible()
    }

    private func selectFilter(_ filter: HistoryFilter) {
        guard filter != activeFilter else { return }
        activeFilter = filter
        railView.activeFilter = filter
        documentView.resetHover()
        applyFilter()
    }

    private func applyFilter() {
        filteredIndices = items.enumerated().compactMap { (i, item) in
            activeFilter.matches(item) ? i : nil
        }
        selectedIndex = filteredIndices.isEmpty ? -1 : 0
        layoutStripDocument()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateEdgeFades()
        prefetchPreviewsAroundVisible()
        documentView.needsDisplay = true
    }

    private func layoutStripDocument() {
        let viewportW = scrollView.contentView.bounds.width > 0
            ? scrollView.contentView.bounds.width
            : HistoryPanelLayout.stripViewportRect(panelSize: bounds.size).width
        let docW = HistoryPanelLayout.documentWidth(cardCount: filteredIndices.count, viewportWidth: viewportW)
        documentView.frame = NSRect(x: 0, y: 0, width: docW, height: bounds.height)
    }

    func setSelectedIndexFromHover(_ index: Int) {
        if selectedIndex != index {
            selectedIndex = index
        }
    }

    // MARK: - Lazy Preview Loading (Images + Video First Frame)

    func cachedPreview(for item: HistoryItem) -> NSImage? {
        if let img = previews[item.id] {
            if let pos = previewLRU.firstIndex(of: item.id) {
                previewLRU.remove(at: pos)
            }
            previewLRU.append(item.id)
            return img
        }
        requestPreviewIfNeeded(for: item)
        return nil
    }

    func cachedVideoMetadata(for item: HistoryItem) -> HistoryVideoMetadata? {
        videoMetadata[item.id]
    }

    private func requestPreviewIfNeeded(for item: HistoryItem) {
        let id = item.id
        guard previews[id] == nil, previewLoadsInFlight[id] == nil else { return }
        let token = UUID()
        previewLoadsInFlight[id] = token

        switch item {
        case .screenshot(let entry, _):
            let urls = ScreenshotHistory.shared.previewURLs(for: entry)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let pixels = HistoryImageSnapshot.preview(at: urls)
                DispatchQueue.main.async {
                    guard let self, self.previewLoadsInFlight[id] == token else { return }
                    self.previewLoadsInFlight.removeValue(forKey: id)
                    guard let pixels else { return }
                    self.previews[id] = NSImage(cgImage: pixels, size: .zero)
                    self.previewLRU.append(id)
                    self.evictPreviewsIfNeeded()
                    self.documentView.needsDisplay = true
                }
            }

        case .video(let recording):
            let url = recording.mediaURL
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let (cgImage, meta) = Self.extractVideoPreview(at: url)
                DispatchQueue.main.async {
                    guard let self, self.previewLoadsInFlight[id] == token else { return }
                    self.previewLoadsInFlight.removeValue(forKey: id)
                    if let meta {
                        self.videoMetadata[id] = meta
                    }
                    if let cgImage {
                        self.previews[id] = NSImage(cgImage: cgImage, size: .zero)
                        self.previewLRU.append(id)
                        self.evictPreviewsIfNeeded()
                    }
                    self.documentView.needsDisplay = true
                }
            }
        }
    }

    private nonisolated static func extractVideoPreview(at url: URL) -> (CGImage?, HistoryVideoMetadata?) {
        let asset = AVURLAsset(url: url)
        let durationSeconds = CMTimeGetSeconds(asset.duration)
        let validDuration = durationSeconds.isFinite && durationSeconds >= 0 ? durationSeconds : 0

        var width = 0
        var height = 0
        if let track = asset.tracks(withMediaType: .video).first {
            let transformed = track.naturalSize.applying(track.preferredTransform)
            width = Int(abs(transformed.width).rounded())
            height = Int(abs(transformed.height).rounded())
        }
        let meta = HistoryVideoMetadata(pixelWidth: width, pixelHeight: height, durationSeconds: validDuration)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 320)

        let sampleSeconds = validDuration > 0.6 ? min(0.5, validDuration / 3) : 0
        let sampleTime = CMTime(seconds: sampleSeconds, preferredTimescale: 600)
        let image = (try? generator.copyCGImage(at: sampleTime, actualTime: nil))
            ?? (try? generator.copyCGImage(at: .zero, actualTime: nil))
        return (image, meta)
    }

    private func evictPreviewsIfNeeded() {
        guard previewLRU.count > Self.previewCacheLimit else { return }
        let visibleIDs = currentVisibleAndPrefetchIDs()
        var i = 0
        while i < previewLRU.count && previews.count > Self.previewCacheLimit {
            let id = previewLRU[i]
            if visibleIDs.contains(id) { i += 1; continue }
            previews.removeValue(forKey: id)
            previewLRU.remove(at: i)
        }
    }

    private func currentVisibleAndPrefetchIDs() -> Set<String> {
        guard !filteredIndices.isEmpty else { return [] }
        let vis = scrollView.contentView.bounds
        let look = Self.previewPrefetchLookahead
        let visibleRange = HistoryPanelLayout.visibleCardIndexRange(
            visibleMinX: vis.minX,
            visibleMaxX: vis.maxX,
            cardCount: filteredIndices.count
        ) ?? (0...min(filteredIndices.count - 1, look * 2))

        let lo = max(0, visibleRange.lowerBound - look)
        let hi = min(filteredIndices.count - 1, visibleRange.upperBound + look)
        var ids: Set<String> = []
        for fi in lo...hi {
            let globalIndex = filteredIndices[fi]
            if globalIndex < items.count {
                ids.insert(items[globalIndex].id)
            }
        }
        return ids
    }

    private func prefetchPreviewsAroundVisible() {
        let ids = currentVisibleAndPrefetchIDs()
        guard !ids.isEmpty else { return }
        let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for id in ids {
            if let item = itemsByID[id] {
                requestPreviewIfNeeded(for: item)
            }
        }
    }

    @objc private func clipBoundsDidChange() {
        updateEdgeFades()
        prefetchPreviewsAroundVisible()
    }

    private func updateEdgeFades() {
        let vis = scrollView.contentView.bounds
        let docW = documentView.bounds.width
        let showLeft = vis.minX > 2
        let showRight = docW - vis.maxX > 2
        fadeOverlay.updateVisibility(showLeft: showLeft, showRight: showRight)
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if KeyboardShortcutMatcher.matches(event, character: "c", modifiers: .command) {
            activateSelectedForCopy()
            return
        }
        if KeyboardShortcutMatcher.matches(event, character: "s", modifiers: .command) {
            activateSelectedForSave()
            return
        }
        if KeyboardShortcutMatcher.matches(event, character: "e", modifiers: .command) {
            activateSelectedForOpenEditor()
            return
        }

        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty {
            switch event.charactersIgnoringModifiers {
            case "1":
                selectFilter(.all)
                return
            case "2":
                selectFilter(.screenshots)
                return
            case "3":
                selectFilter(.videos)
                return
            case "4":
                selectFilter(.gifs)
                return
            default:
                break
            }
        }

        let cmd = event.modifierFlags.contains(.command)

        switch event.keyCode {
        case 53: // ESC
            controller?.dismiss()
        case 123: // Left arrow
            moveSelection(by: -1)
        case 124: // Right arrow
            moveSelection(by: +1)
        case 36, 76: // Return / Enter
            activateSelectedForCopy()
        case 49 where !cmd: // Space
            activateSelectedForQuickLook()
        case 51, 117: // Delete / Forward-Delete
            activateSelectedForDelete()
        default:
            super.keyDown(with: event)
        }
    }

    private func moveSelection(by delta: Int) {
        guard !filteredIndices.isEmpty else { return }
        let current = selectedIndex
        let next: Int
        if current < 0 {
            next = delta > 0 ? 0 : filteredIndices.count - 1
        } else {
            next = max(0, min(filteredIndices.count - 1, current + delta))
        }
        guard next != current else { return }
        selectedIndex = next
        scrollSelectedCardIntoView()
        prefetchPreviewsAroundVisible()
        documentView.needsDisplay = true
    }

    private func scrollSelectedCardIntoView() {
        guard selectedIndex >= 0, selectedIndex < filteredIndices.count else { return }
        let target = HistoryPanelLayout.cardFrame(at: selectedIndex).insetBy(dx: -24, dy: 0)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            let vis = scrollView.contentView.bounds
            var origin = vis.origin
            let maxX = max(0, documentView.bounds.width - vis.width)
            if target.minX < vis.minX {
                origin.x = max(0, target.minX)
            } else if target.maxX > vis.maxX {
                origin.x = min(maxX, target.maxX - vis.width)
            }
            if origin != vis.origin {
                scrollView.contentView.animator().setBoundsOrigin(origin)
            }
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateEdgeFades()
    }

    private func selectedItem() -> HistoryItem? {
        guard selectedIndex >= 0, selectedIndex < filteredIndices.count else { return nil }
        let globalIndex = filteredIndices[selectedIndex]
        guard items.indices.contains(globalIndex) else { return nil }
        return items[globalIndex]
    }

    private func activateSelectedForCopy() {
        guard let item = selectedItem() else { return }
        controller?.copyAndDismiss(item: item)
    }

    private func activateSelectedForOpenEditor() {
        guard let item = selectedItem() else { return }
        controller?.openInEditor(item: item)
    }

    private func activateSelectedForSave() {
        guard let item = selectedItem() else { return }
        controller?.saveToFile(item: item)
    }

    private func activateSelectedForQuickLook() {
        guard let item = selectedItem() else { return }
        controller?.quickLook(item: item)
    }

    private func activateSelectedForDelete() {
        guard let item = selectedItem() else { return }
        controller?.deleteItem(item)
    }
}
