import Cocoa
import Carbon
import Sparkle
import ServiceManagement
import UniformTypeIdentifiers
import AVFoundation
import Vision
import WebP

enum CaptureMenuItemID: String, CaseIterable {
    case captureArea = "captureArea"
    case captureScreen = "captureScreen"
    case captureOCR = "captureOCR"
    case quickCapture = "quickCapture"
    case captureLastArea = "captureLastArea"
    case scrollCapture = "scrollCapture"

    static let userDefaultsKey = "captureMenuItemOrder"
    static let defaultOrder: [CaptureMenuItemID] = [
        .captureArea,
        .captureScreen,
        .captureOCR,
        .quickCapture,
        .captureLastArea,
        .scrollCapture,
    ]

    var title: String {
        switch self {
        case .captureArea: return L("Capture Area")
        case .captureScreen: return L("Capture Screen")
        case .captureOCR: return L("Capture OCR & QR")
        case .quickCapture: return L("Quick Capture")
        case .captureLastArea: return L("Capture Last Area")
        case .scrollCapture: return L("Scroll Capture")
        }
    }

    var symbolName: String {
        switch self {
        case .captureArea: return "crop"
        case .captureScreen: return "desktopcomputer"
        case .captureOCR: return "text.viewfinder"
        case .quickCapture: return "square.and.arrow.down"
        case .captureLastArea: return "arrow.counterclockwise.circle"
        case .scrollCapture: return "scroll"
        }
    }

    var hotkeySlot: HotkeyManager.HotkeySlot {
        switch self {
        case .captureArea: return .captureArea
        case .captureScreen: return .captureFullScreen
        case .captureOCR: return .captureOCR
        case .quickCapture: return .quickCapture
        case .captureLastArea: return .captureLastArea
        case .scrollCapture: return .scrollCapture
        }
    }

    static func orderedItems(defaults: UserDefaults = .standard) -> [CaptureMenuItemID] {
        let saved = defaults.stringArray(forKey: userDefaultsKey) ?? []
        var result: [CaptureMenuItemID] = []
        for rawValue in saved {
            guard let item = CaptureMenuItemID(rawValue: rawValue), !result.contains(item) else { continue }
            result.append(item)
        }
        for item in defaultOrder where !result.contains(item) {
            result.append(item)
        }
        return result
    }

    static func saveOrder(_ items: [CaptureMenuItemID], defaults: UserDefaults = .standard) {
        let sanitized = items.filter { defaultOrder.contains($0) }
        let completed = sanitized + defaultOrder.filter { !sanitized.contains($0) }
        defaults.set(completed.map(\.rawValue), forKey: userDefaultsKey)
    }

    static func resetOrder(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: userDefaultsKey)
    }
}

import os.log

private let timingLog = OSLog(subsystem: "com.sw33tlie.macshot.macshot", category: "capture-timing")

// MARK: - Signal-safe diagnostic logging

/// Async-signal-safe write(2)-only log fd for Jetsam/SIGTERM diagnostics.
/// Opened at launch in `AppDelegate.setupSignalHandlers()` and written to
/// by `sigtermHandler` when the system sends SIGTERM before SIGKILL.
private var macshotSignalLogFd: Int32 = -1

/// Async-signal-safe SIGTERM handler. Writes a one-line diagnostic to the
/// pre-opened `macshotSignalLogFd`, then resets the handler to default and
/// re-raises so `applicationWillTerminate` runs the normal cleanup path.
private let sigtermHandler: @convention(c) (Int32) -> Void = { _ in
    guard macshotSignalLogFd >= 0 else {
        signal(SIGTERM, SIG_DFL)
        return
    }
    // Only async-signal-safe operations below.
    let msg: StaticString = "SIGTERM received — likely Jetsam memory-pressure kill\n"
    _ = write(macshotSignalLogFd, msg.utf8Start, msg.utf8CodeUnitCount)
    _ = close(macshotSignalLogFd)
    macshotSignalLogFd = -1
    // Re-raise with default handler so applicationWillTerminate runs.
    signal(SIGTERM, SIG_DFL)
    kill(getpid(), SIGTERM)
}

/// Tracks whether the first (cursor-display) overlay has already been shown,
/// so only that one marks the capture INTERACTIVE.
private final class ProgressiveOverlayState {
    var shownAny = false
    /// Controllers already showing their display's capture.
    var installed = Set<ObjectIdentifier>()
}

private final class CaptureTimingTrace: @unchecked Sendable {
    private struct Entry {
        let label: String
        let elapsed: TimeInterval
        let delta: TimeInterval
        let thread: String
    }

    private let lock = NSLock()
    private let startTime: CFAbsoluteTime
    private var lastTime: CFAbsoluteTime
    private var entries: [Entry] = []

    init(startAbsoluteTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        self.startTime = startAbsoluteTime
        self.lastTime = startAbsoluteTime
        os_log("=== TRACE START ===", log: timingLog, type: .info)
    }

    func mark(_ label: String) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let entry = Entry(
            label: label,
            elapsed: now - startTime,
            delta: now - lastTime,
            thread: Thread.isMainThread ? "main" : "bg")
        entries.append(entry)
        lastTime = now
        lock.unlock()
        os_log("%{public}.1fms (+%{public}.1f) [%{public}@] %{public}@",
               log: timingLog, type: .info,
               entry.elapsed * 1000, entry.delta * 1000, entry.thread, label)
    }

    func measure<T>(_ label: String, _ work: () -> T) -> T {
        mark("\(label) begin")
        let result = work()
        mark("\(label) end")
        return result
    }

    func report(finalLabel: String) -> String {
        mark(finalLabel)

        lock.lock()
        let snapshot = entries
        lock.unlock()

        let total = snapshot.last?.elapsed ?? 0
        var lines: [String] = []
        lines.append("macshot capture timing — total: \(Self.format(total))")
        lines.append("")
        lines.append(" elapsed    delta  thread  event")
        lines.append("-----------------------------------------------")
        for entry in snapshot {
            lines.append(String(
                format: "%8.1f  %7.1f  %-6@  %@",
                entry.elapsed * 1000,
                entry.delta * 1000,
                entry.thread as NSString,
                entry.label as NSString))
        }
        return lines.joined(separator: "\n")
    }

    private static func format(_ interval: TimeInterval) -> String {
        String(format: "%.1f ms", interval * 1000)
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {

    private var statusItem: NSStatusItem!
    private var hudAppearanceObserver: HUDSystemAppearanceObserver?
    private var updaterController: SPUStandardUpdaterController!
    private var overlayControllers: [OverlayWindowController] = []
    private var settingsController: SettingsWindowController?
    private var onboardingController: PermissionOnboardingController?
    // Snapshot before Sparkle starts and can mark this as a previous launch.
    private let hasUsedMacshotBefore = PermissionOnboardingController.isReturningUser()
    private var pinControllers: [PinWindowController] = []
    private var thumbnailControllers: [FloatingThumbnailController] = []
    private var thumbnailCollapseState = FloatingThumbnailCollapseState()
    private var thumbnailDrawerController: FloatingThumbnailDrawerController?
    private var ocrController: OCRResultController?
    private var historyMenu: NSMenu?
    private var historyOverlayController: HistoryOverlayController?
    private var isCapturing = false
    private var delayCountdownWindow: NSWindow?
    private var delayTimer: Timer?
    private var delayEscMonitor: Any?
    #if !OFFLINE
    private var uploadToastController: UploadToastController?
    #endif
    /// Transient toast for failures that would otherwise be invisible — a save
    /// that couldn't be written, a recording that produced no file.
    private var errorToastController: UploadToastController?
    private var recordingEngine: RecordingEngine?
    private var terminatingAfterRecording = false
    private let terminationCoordinator = ApplicationTerminationCoordinator()
    private var recordingTerminationWaiter: CheckedContinuation<Void, Never>?
    private var audioMergeControllers: [UUID: AudioMergeController] = [:]
    private var recordingOverlayController: OverlayWindowController?
    private var recordingHUDPanel: RecordingHUDPanel?
    private var recordingScreenRect: NSRect = .zero  // screen-space capture rect
    private var recordingScreen: NSScreen?
    private var mouseHighlightOverlay: MouseHighlightOverlay?
    private var keystrokeOverlay: KeystrokeOverlay?
    private var webcamOverlay: WebcamOverlay?
    private var selectionBorderOverlay: SelectionBorderOverlay?
    private var menuBarIconWasHidden: Bool = false  // restore after recording if user had it hidden
    private var scrollCaptureController: ScrollCaptureController?
    /// Set when the session is stopped with ⌘C: copy the result whatever the mode.
    private var scrollCaptureCopyRequested = false
    /// The overlay controller whose selection is being scroll-captured.
    private var scrollCaptureOverlayController: OverlayWindowController?
    private var scrollCapturePreviewPanel: ScrollCapturePreviewPanel?
    private var statusBarMenu: NSMenu?
    private var captureSessionID: UInt = 0
    private var captureTimingTrace: CaptureTimingTrace?
    /// Launch Services can deliver file/URL open requests before
    /// `applicationDidFinishLaunching`. Defer them until launch setup and the
    /// initial overlay-pool prewarm have completed; otherwise a cold-launch
    /// capture can be torn down by `rebuildOverlayPool()` later in startup.
    private var isReadyForOpenRequests = false
    private var pendingOpenURLs: [URL] = []
    /// Capture and record actions wait for Screen Recording permission.
    /// URL actions are queued during onboarding; non-capture actions remain usable.
    private var isReadyForScreenCapture = false
    private var pendingScreenCaptureURLs: [URL] = []
    /// App Nap suppression assertion. Held for the app's lifetime so global
    /// hotkeys respond instantly instead of paying a wake-up penalty when
    /// macshot has been idle. Use the idle-sleep-safe variant: plain
    /// `.userInitiated` creates a `PreventUserIdleSystemSleep` assertion and
    /// keeps Macs awake indefinitely.
    private var appNapAssertion: NSObjectProtocol?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Prevent multiple instances — if already running, activate the existing one and quit
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sw33tlie.macshot.macshot"
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let otherPIDs = running.map(\.processIdentifier).filter { $0 != ownPID }
        // A replacement started by `relaunchApp()` overlaps the instance that
        // launched it until that one quits; it must not quit itself as a duplicate.
        let isReplacement = RelaunchHandoff.claim(otherPIDs: otherPIDs)
        if !otherPIDs.isEmpty && !isReplacement {
            // Tell the existing instance to show its icon and open Settings
            DistributedNotificationCenter.default().postNotificationName(
                .init("com.sw33tlie.macshot.showAndOpenPrefs"),
                object: nil, userInfo: nil, deliverImmediately: true
            )
            NSApp.terminate(nil)
            return
        }

        // Clear image-effect state written by a pre-June-2026 build, which
        // otherwise leaves Vivid silently applied to every capture (#345).
        EffectsMigration.runIfNeeded()
        MicrophoneDeviceSelection.repairLegacyPreference()

        // Surface save failures — otherwise a capture that can't be written
        // (full disk, unmounted volume) disappears without a word.
        ImageSaveService.onFailure = { [weak self] message in
            self?.showFailureToast(message)
        }

        // Disable App Nap. macshot is LSUIElement with no visible windows
        // when idle, so macOS can add wake-up latency to global hotkey
        // captures. The "allowing idle system sleep" variant keeps the
        // responsiveness hint without creating a PreventUserIdleSystemSleep
        // assertion that blocks normal sleep.
        appNapAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Global hotkey responsiveness")

        // Open a signal-safe log fd and register the SIGTERM handler.
        // When macOS Jetsam kills the process, any SIGTERM sent before
        // SIGKILL is captured here, and the re-raise ensures
        // applicationWillTerminate also fires — giving us two diagnostic
        // traces to distinguish Jetsam kills from normal termination.
        setupSignalHandlers()

        // Offer to move to /Applications if running from a DMG or translocated path
        promptToMoveToApplicationsIfNeeded()

        migrateFilenameTemplateIfNeeded()

        // Reclaim disk from stale tmp leftovers (cancelled recordings,
        // legacy clipboard PNGs, share-sheet scratch). Runs off the main
        // thread so it can't delay launch.
        LaunchCleanup.runAll()

        // Force-init the history singleton so its launch-time orphan
        // prune runs even if the user doesn't take a screenshot this
        // session. Without this, the prune only fires the first time
        // something references ScreenshotHistory.shared.
        _ = ScreenshotHistory.shared

        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        // Disable silent update downloads — updates should only apply
        // via explicit user action ("Check for Updates..." / Install),
        // so an automatic update can't be mistaken for a silent crash.
        updaterController.updater.automaticallyDownloadsUpdates = false
        setupMainMenu()
        setupStatusBar()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(keyboardInputSourceDidChange),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil)
        if UserDefaults.standard.bool(forKey: "hideMenuBarIcon") {
            setMenuBarIconVisible(false)
        }
        registerHotkey()
        // Load the capture sound ahead of the first capture, off the main thread.
        CaptureSound.shared.warmUp()

        // Listen for duplicate-launch notification to restore icon
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleShowAndOpenPrefs),
            name: .init("com.sw33tlie.macshot.showAndOpenPrefs"), object: nil
        )

        // Dismiss overlays when the user switches spaces
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )

        // Pin from history panel
        NotificationCenter.default.addObserver(
            self, selector: #selector(pinFromHistory(_:)),
            name: .init("macshot.pinFromHistory"), object: nil
        )

        // Check screen recording permission. If not yet granted, show the
        // custom onboarding window instead of letting macOS throw its own dialogs.
        PermissionOnboardingController.checkPermissionSync { [weak self] granted in
            guard let self = self else { return }
            if granted {
                PermissionOnboardingController.rememberGranted()
                self.markScreenCaptureReady()
            } else {
                self.showOnboarding()
            }
        }

        // Replay requests on the next run-loop turn so AppKit has completely
        // finished its launch lifecycle before an action presents UI or starts
        // a capture. Keep accepting requests into the queue until this runs so
        // their delivery order is preserved.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isReadyForOpenRequests = true
            let urls = self.pendingOpenURLs
            self.pendingOpenURLs.removeAll()
            self.handleOpenURLs(urls)
        }
    }

    private func showOnboarding() {
        // If already open, just bring it to front
        if let existing = onboardingController {
            existing.show()
            return
        }
        let oc = PermissionOnboardingController(returningUser: hasUsedMacshotBefore || isReadyForScreenCapture)
        oc.onPermissionGranted = { [weak self] in
            guard let self = self else { return }
            self.onboardingController = nil
            self.markScreenCaptureReady()
        }
        oc.onClose = { [weak self, weak oc] in
            guard let self = self, self.onboardingController === oc else { return }
            self.onboardingController = nil
            // Closing onboarding abandons any action that was waiting for its
            // permission; never surprise the user by replaying it much later.
            self.pendingScreenCaptureURLs.removeAll()
        }
        onboardingController = oc
        oc.show()
    }

    private func prewarmCapturePath() {
        // Warm the SCShareableContent cache (cheap, async).
        ScreenCaptureManager.prewarm()
        // Build (or rebuild) the per-screen overlay controller pool. Each
        // controller owns a permanent NSPanel; on hotkey we reuse it rather
        // than creating fresh. This is what keeps captures fast — WindowServer
        // caches composition state per-window, and reused windows stay hot.
        rebuildOverlayPool()
    }

    private func markScreenCaptureReady() {
        guard !isReadyForScreenCapture else { return }
        // Do not rebuild underneath a capture started through another entry
        // point. A later capture can create any missing pooled controller on
        // demand.
        if !isCapturing && recordingEngine == nil {
            prewarmCapturePath()
        }
        isReadyForScreenCapture = true
        let urls = pendingScreenCaptureURLs
        pendingScreenCaptureURLs.removeAll()
        handleOpenURLs(urls)
    }

    /// Persistent per-screen overlay controller pool. Held for the app's
    /// lifetime so each panel's CGSWindow stays alive in WindowServer.
    /// Rebuilt on screen-config change.
    private var overlayControllerPool: [ObjectIdentifier: OverlayWindowController] = [:]

    private func rebuildOverlayPool() {
        // Tear down stale controllers (screens removed, etc.) before rebuilding.
        for (_, controller) in overlayControllerPool {
            controller.tearDown()
        }
        overlayControllerPool.removeAll()
        for screen in NSScreen.screens {
            let controller = OverlayWindowController(screen: screen)
            overlayControllerPool[ObjectIdentifier(screen)] = controller
            // Warm the panel: brief invisible orderFront so WindowServer
            // allocates the surface + composes one frame. This is what the
            // first real capture would otherwise pay.
            controller.warmPanel()
        }
    }

    private func pooledController(for screen: NSScreen) -> OverlayWindowController {
        if let existing = overlayControllerPool[ObjectIdentifier(screen)] {
            return existing
        }
        // New screen showed up between prewarms — create on demand.
        let controller = OverlayWindowController(screen: screen)
        overlayControllerPool[ObjectIdentifier(screen)] = controller
        controller.warmPanel()
        return controller
    }

    @objc private func systemDidWake() {
        guard !isCapturing, recordingEngine == nil else { return }
        refreshCapturePathAfterSystemChange()
    }

    @objc private func screenParametersDidChange() {
        guard !isCapturing, recordingEngine == nil else { return }
        refreshCapturePathAfterSystemChange()
    }

    /// The overlay pool never touches ScreenCaptureKit, so it keeps following
    /// display changes; the ScreenCaptureKit prewarm waits for access because
    /// it can raise the system prompt.
    private func refreshCapturePathAfterSystemChange() {
        if isReadyForScreenCapture {
            prewarmCapturePath()
        } else {
            rebuildOverlayPool()
        }
    }

    /// Captured at the very start of every hotkey callback (before main thread
    /// dispatch hop). Lets the trace include runloop wake-up delay that
    /// happens BEFORE startCapture runs.
    var pendingCaptureEntryTime: CFAbsoluteTime?

    private func makeCaptureTimingTrace() -> CaptureTimingTrace? {
        let start = pendingCaptureEntryTime ?? CFAbsoluteTimeGetCurrent()
        pendingCaptureEntryTime = nil
        // Always-on while we hunt the cold-hotkey latency bug.
        return CaptureTimingTrace(startAbsoluteTime: start)
    }

    private func measureCaptureTiming<T>(_ label: String, _ work: () -> T) -> T {
        if let trace = captureTimingTrace {
            return trace.measure(label, work)
        }
        return work()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Re-launching macshot while it's running: show the menu bar icon
        if UserDefaults.standard.bool(forKey: "hideMenuBarIcon") {
            UserDefaults.standard.set(false, forKey: "hideMenuBarIcon")
            setMenuBarIconVisible(true)
        }
        // Only open settings if no windows are visible (e.g. pure menu-bar state).
        // If editor/video editor is already open, just bring the app to the front.
        if !flag {
            openSettings()
        }
        return false
    }

    func setMenuBarIconVisible(_ visible: Bool) {
        statusItem.isVisible = visible
    }

    /// Dock menu shown on right-click of the Dock icon.
    ///
    /// macOS only auto-populates the Dock menu's window list for document-based
    /// apps (apps using `NSDocumentController`). Our editor windows aren't
    /// documents, so we build the list ourselves: each visible titled window
    /// gets an entry that brings that specific window forward when clicked.
    /// Without this users only see "Show All Windows" and can't jump directly
    /// to a particular editor session.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let windows = NSApp.windows.filter {
            $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized)
        }
        guard !windows.isEmpty else { return nil }
        let menu = NSMenu()
        // Sort by title so the menu order is stable across dock-menu openings.
        for window in windows.sorted(by: { $0.title < $1.title }) {
            let item = NSMenuItem(
                title: window.title.isEmpty ? L("Untitled") : window.title,
                action: #selector(activateWindowFromDockMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = window
            if window.isMiniaturized {
                // Visual cue so users know clicking will also de-minimize.
                item.state = .mixed
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func activateWindowFromDockMenu(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? NSWindow else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// One-shot migration from the legacy `useWindowTitleInFilename` checkbox
    /// to the new `filenameTemplate` string. Runs once — seeds the template
    /// from the old bool then clears the legacy key.
    private func migrateFilenameTemplateIfNeeded() {
        let d = UserDefaults.standard
        guard d.object(forKey: FilenameFormatter.userDefaultsKey) == nil else { return }
        let hadWindowTitle = d.bool(forKey: "useWindowTitleInFilename")
        let template = hadWindowTitle
            ? "Screenshot {date} at {time} — {window}"
            : FilenameFormatter.defaultTemplate
        d.set(template, forKey: FilenameFormatter.userDefaultsKey)
        d.removeObject(forKey: "useWindowTitleInFilename")
    }

    /// If the app is running from a DMG volume or a translocated path,
    /// offer to move it to /Applications for proper operation (auto-updates,
    /// persistent preferences, no translocation issues).
    private func promptToMoveToApplicationsIfNeeded() {
        let bundlePath = Bundle.main.bundlePath
        let isOnDMG = bundlePath.hasPrefix("/Volumes/")
        let isTranslocated = bundlePath.contains("/AppTranslocation/")
        guard isOnDMG || isTranslocated else { return }
        guard !UserDefaults.standard.bool(forKey: "suppressMoveToApplications") else { return }

        let alert = NSAlert()
        alert.messageText = "Move to Applications folder?"
        alert.informativeText = "\(BuildVariant.displayName) is running from a disk image. Move it to your Applications folder for auto-updates and best experience."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: "suppressMoveToApplications")
        }
        guard response == .alertFirstButtonReturn else { return }

        let dest = URL(fileURLWithPath: "/Applications/\(BuildVariant.displayName).app")
        let src = URL(fileURLWithPath: bundlePath)
        do {
            // Remove old version if present
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: src, to: dest)
            // Relaunch from /Applications
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            // Preserve any cold-launch request that arrived before the user
            // accepted this move prompt. `-a` makes the copied bundle the
            // explicit recipient of both custom URLs and file URLs.
            task.arguments = ["-n", "-a", dest.path]
                + pendingOpenURLs.map(\.absoluteString)
            try task.run()
            NSApp.terminate(nil)
        } catch {
            let errAlert = NSAlert()
            errAlert.messageText = "Could not move to Applications"
            errAlert.informativeText = "Please drag macshot to your Applications folder manually.\n\n\(error.localizedDescription)"
            errAlert.runModal()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationCoordinator.request(hasActiveWork: recordingEngine != nil || MediaExportCoordinator.shared.hasActiveJobs || ScreenshotHistory.shared.hasPendingWrites,
            drain: { [weak self] in
                if let self, let engine = self.recordingEngine {
                    self.terminatingAfterRecording = true
                    await withCheckedContinuation { continuation in
                        self.recordingTerminationWaiter = continuation
                        engine.stopRecording()
                    }
                }
                await MediaExportCoordinator.shared.waitUntilIdle()
                await ScreenshotHistory.shared.waitUntilIdle()
            }, terminate: { sender.terminate(nil) })
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        os_log(.fault, log: timingLog, "macshot terminating — thermalState=%d", ProcessInfo.processInfo.thermalState.rawValue)
        // Normal quit drains the recording writer and coordinated exports.
        // A force quit leaves the durable take in place.
        for (_, controller) in overlayControllerPool {
            controller.tearDown()
        }
        overlayControllerPool.removeAll()
        dismissThumbnailDrawer(animated: false)
        HotkeyManager.shared.unregister()
        DistributedNotificationCenter.default().removeObserver(self)
        if macshotSignalLogFd >= 0 {
            close(macshotSignalLogFd)
            macshotSignalLogFd = -1
        }
    }

    // MARK: - Signal Handlers

    /// Opens a write-only log fd and registers the SIGTERM handler.
    /// The fd is used by the signal handler (which can only call
    /// async-signal-safe functions; os_log is NOT safe in that context).
    private func setupSignalHandlers() {
        let logDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/macshot", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logPath = logDir.appendingPathComponent("termination.log")
        macshotSignalLogFd = open(logPath.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        signal(SIGTERM, sigtermHandler)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

    // MARK: - Main Menu (required when no storyboard)

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About macshot", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit macshot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)

        let fileMenu = NSMenu(title: "File")
        // Standard Close Window (Cmd+W) — routes to NSWindow.performClose(_:) via the
        // responder chain, so it closes whichever window is key (editor, settings, etc.)
        // without any window-specific handling.
        let openItem = NSMenuItem(title: L("Open..."), action: #selector(openImageFromMenu), keyEquivalent: "o")
        openItem.target = self
        fileMenu.addItem(openItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        // Sent up the responder chain; only an editor window's delegate answers.
        let saveProjectItem = NSMenuItem(title: L("Save Project"),
            action: #selector(DetachedEditorWindowController.saveMacshotProject(_:)), keyEquivalent: "s")
        saveProjectItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(saveProjectItem)
        let saveProjectAsItem = NSMenuItem(title: L("Save Project As..."),
            action: #selector(DetachedEditorWindowController.saveMacshotProjectAs(_:)), keyEquivalent: "s")
        saveProjectAsItem.keyEquivalentModifierMask = [.command, .shift, .option]
        fileMenu.addItem(saveProjectAsItem)
        fileMenuItem.submenu = fileMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)

        let editMenu = NSMenu(title: "Edit")
        let undoItem = NSMenuItem(title: L("Undo"), action: Selector(("undo:")), keyEquivalent: "")
        EditorCommandShortcutManager.applyPrimaryMenuShortcut(for: .undo, to: undoItem)
        editMenu.addItem(undoItem)
        let redoItem = NSMenuItem(title: L("Redo"), action: Selector(("redo:")), keyEquivalent: "")
        EditorCommandShortcutManager.applyPrimaryMenuShortcut(for: .redo, to: redoItem)
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Status Bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        applyNormalStatusBarIcon()
        rebuildStatusBarMenu()
        // Lets "Follow System" toolbars repaint when macOS switches light/dark.
        if hudAppearanceObserver == nil {
            hudAppearanceObserver = HUDSystemAppearanceObserver(application: NSApp)
        }
    }

    // User-customizable menu bar icon (see Settings → General → Appearance).
    // Mode is "default" (bundled StatusBarIcon asset) or "symbol" (a user-chosen SF Symbol).
    static let statusBarIconModeKey = "statusBarIconMode"
    static let statusBarIconSymbolNameKey = "statusBarIconSymbolName"

    private func applyNormalStatusBarIcon() {
        if let button = statusItem.button {
            applyPreferredIconImage(to: button)
            if #available(macOS 27.0, *) {
                // macOS 27 can open the native status-item menu behind an app
                // in a fullscreen Space (#511). Pop the same menu up ourselves
                // after the click (see `showStatusBarMenu`). Right-click and
                // Control-click open it too, as they do with the native menu.
                button.target = self
                button.action = #selector(showStatusBarMenu(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            } else {
                // Use the NATIVE status-item menu (no custom click action).
                // Showing the menu by synthesizing a click from the button's
                // mouse-down action re-enters AppKit's mouse-tracking loop and
                // can hang the main thread (which also kills the global hotkey).
                // The menu's delegate handles modal dismissal + prewarm in
                // menuWillOpen instead.
                button.target = nil
                button.action = nil
                statusItem.menu = statusBarMenu
            }
        }
    }

    /// macOS 27+: a status-bar click is waiting for its menu to pop up.
    private var isStatusBarMenuPopUpPending = false

    /// macOS 27+ only. Runs on mouse-up, once the button has finished tracking,
    /// and pops the menu up on a later run-loop turn, so the menu's tracking
    /// loop never nests inside the click (the hang described in
    /// `applyNormalStatusBarIcon`). `menuWillOpen` still runs for a pop-up menu.
    @objc private func showStatusBarMenu(_ button: NSStatusBarButton) {
        guard !isStatusBarMenuPopUpPending, let window = button.window else { return }
        let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        let leading = NSApp.userInterfaceLayoutDirection == .rightToLeft
            ? button.bounds.maxX : button.bounds.minX
        let anchor = window.convertPoint(toScreen: button.convert(
            NSPoint(x: leading, y: bottom), to: nil
        ))

        // Use a screen-space anchor so AppKit does not attach the menu to
        // the status item's window in a different Space. Wait for the click
        // to finish before starting the menu's own mouse-tracking loop.
        isStatusBarMenuPopUpPending = true
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self, weak button] in
            MainActor.assumeIsolated {
                self?.isStatusBarMenuPopUpPending = false
                guard let self, let button, self.recordingEngine == nil,
                      let menu = self.statusBarMenu else { return }
                button.highlight(true)
                defer { button.highlight(false) }
                menu.popUp(positioning: nil, at: anchor, in: nil)
            }
        }
    }

    /// Sets the button image/title from the user's icon preference. "symbol" mode renders
    /// the chosen SF Symbol as a 22pt template image; anything else — including an empty or
    /// invalid symbol name — falls back to the bundled icon so the item is never blank.
    private func applyPreferredIconImage(to button: NSStatusBarButton) {
        let mode = UserDefaults.standard.string(forKey: Self.statusBarIconModeKey) ?? "default"
        let symbolName = UserDefaults.standard.string(forKey: Self.statusBarIconSymbolNameKey) ?? ""

        if mode == "symbol", !symbolName.isEmpty,
           let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "macshot") {
            symbol.isTemplate = true
            symbol.size = NSSize(width: 22, height: 22)
            button.image = symbol
            button.title = ""
        } else if let img = NSImage(named: "StatusBarIcon") {
            img.isTemplate = true
            img.size = NSSize(width: 22, height: 22)
            button.image = img
            button.title = ""
        } else {
            button.image = nil
            button.title = "macshot"
        }
    }

    /// Re-applies the menu bar icon to reflect the user's current preference. Invoked live
    /// from Settings so changes take effect without a relaunch. No-op while recording — the
    /// recording state owns the icon then and restores the preferred one when it ends.
    func refreshStatusBarIcon() {
        guard recordingEngine == nil, let button = statusItem.button else { return }
        applyPreferredIconImage(to: button)
    }

    /// Re-apply the live side-effects of settings that were just bulk-imported
    /// (SettingsPortability). Cheap, well-defined effects are applied immediately;
    /// everything read once at launch takes effect after the relaunch prompt.
    func reapplySettingsAfterImport() {
        // Hotkeys: re-register every slot with the imported keycodes/modifiers.
        HotkeyManager.shared.unregisterAll()
        registerHotkey()

        // Launch-at-login: sync the login item to the imported value.
        if #available(macOS 13.0, *) {
            let enabled = UserDefaults.standard.bool(forKey: "launchAtLogin")
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                #if DEBUG
                print("reapplySettingsAfterImport: login item update failed: \(error)")
                #endif
            }
        }

        // Menu bar icon visibility + appearance.
        setMenuBarIconVisible(!UserDefaults.standard.bool(forKey: "hideMenuBarIcon"))
        refreshStatusBarIcon()
        rebuildStatusBarMenu()
    }

    /// Relaunch the app so settings read once at launch take effect. Launches a fresh
    /// instance via NSWorkspace (no shell, no sleep), then terminates this one once the
    /// new copy is up. `createsNewApplicationInstance` lets the replacement start before
    /// this process exits, so there's no window where no instance is running.
    /// `RelaunchHandoff` keeps the single-instance check at launch from making the
    /// replacement quit while this one is still alive. If the launch fails, this
    /// instance keeps running rather than leaving none.
    static func relaunchApp() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        RelaunchHandoff.record()
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in
            DispatchQueue.main.async {
                guard app != nil else {
                    RelaunchHandoff.clear()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func rebuildStatusBarMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        for itemID in CaptureMenuItemID.orderedItems() {
            menu.addItem(makeCaptureMenuItem(itemID))
        }

        // Capture Delay submenu
        let delayItem = NSMenuItem(title: L("Capture Delay"), action: nil, keyEquivalent: "")
        delayItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        delayItem.keepImageVisible()
        let delaySubmenu = NSMenu()
        delaySubmenu.autoenablesItems = false
        let currentDelay = UserDefaults.standard.integer(forKey: "captureDelaySeconds")
        for seconds in [0, 3, 5, 10, 30] {
            let title = seconds == 0 ? L("None") : String(format: L("%d seconds"), seconds)
            let item = NSMenuItem(title: title, action: #selector(setDelaySeconds(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            item.state = seconds == currentDelay ? .on : .off
            delaySubmenu.addItem(item)
        }
        delayItem.submenu = delaySubmenu
        menu.addItem(delayItem)

        menu.addItem(NSMenuItem.separator())

        let recordAreaItem = NSMenuItem(title: L("Record Area"), action: #selector(recordArea), keyEquivalent: "")
        recordAreaItem.target = self
        recordAreaItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        recordAreaItem.keepImageVisible()
        HotkeyManager.applyMenuShortcut(for: .recordArea, to: recordAreaItem)
        menu.addItem(recordAreaItem)

        let recordGIFItem = NSMenuItem(title: "\(L("Record")) \(L("GIF"))", action: #selector(recordGIF), keyEquivalent: "")
        recordGIFItem.target = self
        recordGIFItem.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: nil)
        recordGIFItem.keepImageVisible()
        HotkeyManager.applyMenuShortcut(for: .recordGIF, to: recordGIFItem)
        menu.addItem(recordGIFItem)

        let recordScreenItem = NSMenuItem(title: L("Record Screen"), action: #selector(recordFullScreen), keyEquivalent: "")
        recordScreenItem.target = self
        recordScreenItem.image = NSImage(systemSymbolName: "menubar.dock.rectangle", accessibilityDescription: nil)
        recordScreenItem.keepImageVisible()
        HotkeyManager.applyMenuShortcut(for: .recordScreen, to: recordScreenItem)
        menu.addItem(recordScreenItem)

        menu.addItem(NSMenuItem.separator())

        // Recent Captures submenu
        let historyItem = NSMenuItem(title: L("Recent Captures"), action: nil, keyEquivalent: "")
        historyItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        let historySubmenu = NSMenu()
        historySubmenu.delegate = self
        historyItem.submenu = historySubmenu
        self.historyMenu = historySubmenu
        menu.addItem(historyItem)

        let historyOverlayItem = NSMenuItem(title: L("Show History Panel"), action: #selector(showHistoryOverlay), keyEquivalent: "")
        historyOverlayItem.target = self
        historyOverlayItem.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        HotkeyManager.applyMenuShortcut(for: .historyOverlay, to: historyOverlayItem)
        menu.addItem(historyOverlayItem)

        menu.addItem(NSMenuItem.separator())

        let openImageItem = NSMenuItem(title: L("Open Image..."), action: #selector(openImageFromMenu), keyEquivalent: "")
        openImageItem.target = self
        openImageItem.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
        menu.addItem(openImageItem)

        let openVideoItem = NSMenuItem(title: L("Open Video..."), action: #selector(openVideoFromMenu), keyEquivalent: "")
        openVideoItem.target = self
        openVideoItem.image = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
        menu.addItem(openVideoItem)

        let recordingsItem = NSMenuItem(title: L("Show Recordings in Finder"),
            action: #selector(showRecordingsInFinder), keyEquivalent: "")
        recordingsItem.target = self
        recordingsItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(recordingsItem)

        let pasteImageItem = NSMenuItem(title: L("Open from Clipboard"), action: #selector(openImageFromClipboard), keyEquivalent: "")
        pasteImageItem.target = self
        pasteImageItem.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        HotkeyManager.applyMenuShortcut(for: .openFromClipboard, to: pasteImageItem)
        menu.addItem(pasteImageItem)

        let pinClipboardTitle = L("Pin from Clipboard")
        let pinClipboardItem = NSMenuItem(title: pinClipboardTitle, action: #selector(pinFromClipboard), keyEquivalent: "")
        pinClipboardItem.target = self
        pinClipboardItem.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: pinClipboardTitle)
        HotkeyManager.applyMenuShortcut(for: .pinFromClipboard, to: pinClipboardItem)
        menu.addItem(pinClipboardItem)

        menu.addItem(NSMenuItem.separator())

        let prefsItem = NSMenuItem(title: L("Settings..."), action: #selector(openSettings), keyEquivalent: ",")
        prefsItem.target = self
        prefsItem.image = NSImage(systemSymbolName: "gear", accessibilityDescription: nil)
        menu.addItem(prefsItem)

        let updateItem = NSMenuItem(title: L("Check for Updates..."), action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: L("Quit macshot"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        // While the menu is open, ⌘V opens the clipboard image and ⌘O opens a
        // file, unless the user gave those items a global shortcut of their own
        // or another item already claims the chord.
        Self.applyDefaultMenuKeyEquivalent("v", to: pasteImageItem, in: menu)
        Self.applyDefaultMenuKeyEquivalent("o", to: openImageItem, in: menu)

        menu.delegate = self  // menuWillOpen dismisses any modal + prewarms capture
        statusBarMenu = menu
        // Re-attach to the status item unless we're in recording mode (which owns
        // the icon and uses a custom stop action with no menu). macOS 27 pops the
        // menu up from the button action instead (see `applyNormalStatusBarIcon`).
        if #unavailable(macOS 27.0), recordingEngine == nil {
            statusItem?.menu = menu
        }
    }

    private func makeCaptureMenuItem(_ itemID: CaptureMenuItemID) -> NSMenuItem {
        let action: Selector
        switch itemID {
        case .captureArea: action = #selector(captureScreen)
        case .captureScreen: action = #selector(captureFullScreen)
        case .captureOCR: action = #selector(captureOCR)
        case .quickCapture: action = #selector(quickCapture)
        case .captureLastArea: action = #selector(captureLastArea)
        case .scrollCapture: action = #selector(scrollCapture)
        }

        let item = NSMenuItem(title: itemID.title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: itemID.symbolName, accessibilityDescription: nil)
        item.keepImageVisible()
        HotkeyManager.applyMenuShortcut(for: itemID.hotkeySlot, to: item)
        return item
    }

    // MARK: - Hotkey

    private func registerHotkey() {
        // Stamp entry time at the very FIRST instruction of each callback so
        // any runloop wake-up cost before startCapture is attributed.
        let stamp: () -> Void = { [weak self] in
            let now = CFAbsoluteTimeGetCurrent()
            self?.pendingCaptureEntryTime = now
            os_log("HOTKEY CALLBACK FIRED at abs=%{public}.6f", log: timingLog, type: .info, now)
        }
        HotkeyManager.shared.registerAll(
            captureArea: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.captureScreenFromHotkey))
            },
            captureFullScreen: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.captureFullScreenFromHotkey))
            },
            recordArea: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.recordAreaFromHotkey))
            },
            recordScreen: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.recordFullScreenFromHotkey))
            },
            historyOverlay: { [weak self] in
                DispatchQueue.main.async { self?.showHistoryOverlay() }
            },
            captureOCR: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.captureOCRFromHotkey))
            },
            quickCapture: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.quickCaptureFromHotkey))
            },
            scrollCapture: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.scrollCaptureFromHotkey))
            },
            openFromClipboard: { [weak self] in
                DispatchQueue.main.async { self?.openImageFromClipboard() }
            },
            captureLastArea: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.captureLastAreaFromHotkey))
            },
            pinFromClipboard: { [weak self] in
                DispatchQueue.main.async { self?.pinFromClipboard() }
            },
            clearHistory: { [weak self] in
                DispatchQueue.main.async { self?.clearHistorySilently() }
            },
            recordGIF: { [weak self] in
                stamp()
                self?.perform(#selector(AppDelegate.recordGIFFromHotkey))
            }
        )
    }

    private var pendingRecordMode: Bool = false
    /// Assigned for every accepted capture, including ordinary screenshots
    /// whose overlay can subsequently start a recording.
    private var nextRecordingIsGIF: Bool = false
    /// Output details of the recording being set up, captured from the overlay
    /// before it is dismissed (used for GIF conversion and archive naming).
    private var pendingRecordingOutput = RecordingOutput()

    private struct RecordingOutput {
        var isGIF = false
        var appName: String?
        var startDate = Date()
        var backingScale: CGFloat = 1
    }
    private var pendingFullScreen: Bool = false
    private var pendingFullScreenRecord: Bool = false
    private var pendingFullScreenRecordAutoStart: Bool = false
    private var pendingOCRMode: Bool = false
    private var pendingTranslateOverlayMode: Bool = false
    private var pendingTranslateOverlayLang: String?
    private var pendingQuickCaptureMode: Bool = false
    private var pendingScrollCaptureMode: Bool = false
    private var capturedWindowTitle: String?
    /// The app that was active before the overlay appeared — re-activated on dismiss.
    /// The app that was active before macshot showed its overlay.
    private var previousApp: NSRunningApplication?

    /// Titled macshot windows (editors, preferences, Sparkle, etc.) that were
    /// visible when capture started. We `orderOut` them so `NSApp.activate`
    /// during capture can't drag them in front of the user's frontmost app,
    /// then `orderFront` them when the overlay dismisses. Kept in the order
    /// they appeared so restoring preserves relative z-order.
    private var backgroundWindowRestoration = DeferredRestoration<NSWindow>()
    private var stashedBackgroundWindows: [NSWindow] { backgroundWindowRestoration.pending }
    private var backgroundWindowRestoreObserver: NSObjectProtocol?
    private var stashedWindowCloseObserver: NSObjectProtocol?

    /// True when floating thumbnails or pin windows are visible.
    var hasVisibleFloatingPanels: Bool {
        !thumbnailControllers.isEmpty || !pinControllers.isEmpty
    }

    /// Call when a macshot window closes. If no titled windows remain,
    /// switches to accessory activation policy and returns focus to
    /// the previous app (or the next regular app in line).
    func returnFocusIfNeeded() {
        captureTimingTrace?.mark("returnFocusIfNeeded entered")
        let appToActivate = previousApp
        previousApp = nil
        DispatchQueue.main.async { [weak self] in
            // Don't hide the app while a recording is in progress — the HUD
            // and selection border are non-titled panels that would be killed.
            if self?.recordingEngine != nil { return }
            let hasVisibleWindows = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
            // Windows we hid for the screenshot count as "visible" for
            // activation-policy purposes — they're coming back as soon as
            // the previous app regains focus, so we mustn't downgrade.
            let hasStashedWindows = !(self?.stashedBackgroundWindows.isEmpty ?? true)
            guard !hasVisibleWindows else { return }
            if !hasStashedWindows {
                NSApp.setActivationPolicy(.accessory)
            }
            if let prev = appToActivate, !prev.isTerminated,
               prev.bundleIdentifier != Bundle.main.bundleIdentifier {
                self?.captureTimingTrace?.mark("activate previous app")
                Self.activateApp(prev)
            } else {
                // No known previous app — yield focus to whatever is frontmost.
                // Avoid NSApp.hide(nil) which can suspend the Carbon event loop
                // and break global hotkeys until the app is reactivated.
                self?.captureTimingTrace?.mark("activate fallback app")
                Self.activateApp(
                    NSWorkspace.shared.runningApplications.first {
                        $0.isActive && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                    } ?? NSWorkspace.shared.frontmostApplication ?? NSRunningApplication.current
                )
            }
        }
    }

    /// Activate another app using the modern cooperative activation API.
    static func activateApp(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: app)
            app.activate()
        } else {
            app.activate(options: .activateIgnoringOtherApps)
        }
    }

    // MARK: - Capture

    @objc private func captureScreen() {
        beginCaptureArea(fromMenu: true)
    }

    @objc private func captureScreenFromHotkey() {
        beginCaptureArea(fromMenu: false)
    }

    private func beginCaptureArea(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        startCapture(fromMenu: fromMenu)
    }

    @objc private func captureFullScreen() {
        beginCaptureFullScreen(fromMenu: true)
    }

    @objc private func captureFullScreenFromHotkey() {
        beginCaptureFullScreen(fromMenu: false)
    }

    private func beginCaptureFullScreen(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingFullScreen = true
        startCapture(fromMenu: fromMenu)
    }

    @objc private func showHistoryOverlay() {
        if let existing = historyOverlayController {
            existing.dismiss()
            historyOverlayController = nil
            return
        }
        let controller = HistoryOverlayController()
        controller.onDismiss = { [weak self] in
            self?.historyOverlayController = nil
        }
        controller.show()
        historyOverlayController = controller
    }

    @objc private func captureOCR() {
        beginCaptureOCR(fromMenu: true)
    }

    @objc private func captureOCRFromHotkey() {
        beginCaptureOCR(fromMenu: false)
    }

    private func beginCaptureOCR(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingOCRMode = true
        startCapture(fromMenu: fromMenu)
    }

    /// Region-capture → OCR → translate → draw the translation in place over the
    /// original text on the screenshot (macshot://ocr-translate). `target` nil
    /// uses the saved default language.
    private func beginCaptureTranslate(target: String?, fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingTranslateOverlayMode = true
        pendingTranslateOverlayLang = target
        startCapture(fromMenu: fromMenu)
    }

    @objc private func quickCapture() {
        beginQuickCapture(fromMenu: true)
    }

    @objc private func quickCaptureFromHotkey() {
        beginQuickCapture(fromMenu: false)
    }

    private func beginQuickCapture(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingQuickCaptureMode = true
        startCapture(fromMenu: fromMenu)
    }

    @objc private func scrollCapture() {
        beginScrollCapture(fromMenu: true)
    }

    @objc private func scrollCaptureFromHotkey() {
        beginScrollCapture(fromMenu: false)
    }

    private func beginScrollCapture(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingScrollCaptureMode = true
        startCapture(fromMenu: fromMenu)
    }

    /// Open the capture overlay with the last selection area pre-applied.
    /// If no previous selection exists, falls back to a normal capture.
    @objc private func captureLastArea() {
        beginCaptureLastArea(fromMenu: true)
    }

    @objc private func captureLastAreaFromHotkey() {
        beginCaptureLastArea(fromMenu: false)
    }

    private func beginCaptureLastArea(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingRestoreLastArea = true
        startCapture(fromMenu: fromMenu)
    }
    private var pendingRestoreLastArea: Bool = false

    @objc private func recordArea() {
        beginRecordArea(fromMenu: true)
    }

    @objc private func recordAreaFromHotkey() {
        // Pressing the record hotkey again stops the take.
        if recordingEngine != nil { stopRecording(); return }
        beginRecordArea(fromMenu: false)
    }

    private func beginRecordArea(fromMenu: Bool, asGIF: Bool = false) {
        guard prepareToStartCapture() else { return }
        pendingRecordMode = true
        startCapture(fromMenu: fromMenu, recordingAsGIF: asGIF)
    }

    @objc private func recordGIF() {
        beginRecordArea(fromMenu: true, asGIF: true)
    }

    @objc private func recordGIFFromHotkey() {
        if recordingEngine != nil { stopRecording(); return }
        beginRecordArea(fromMenu: false, asGIF: true)
    }

    @objc private func recordFullScreen() {
        beginRecordFullScreen(fromMenu: true)
    }

    @objc private func recordFullScreenFromHotkey() {
        beginRecordFullScreen(fromMenu: false)
    }

    private func beginRecordFullScreen(fromMenu: Bool) {
        guard prepareToStartCapture() else { return }
        pendingFullScreenRecord = true
        if UserDefaults.standard.integer(forKey: "captureDelaySeconds") > 0 {
            pendingFullScreenRecordAutoStart = true
        }
        startCapture(fromMenu: fromMenu)
    }

    @objc private func setDelaySeconds(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "captureDelaySeconds")
        // Update checkmarks
        if let menu = sender.menu {
            for item in menu.items {
                item.state = item.tag == sender.tag ? .on : .off
            }
        }
    }

    /// Whether a new capture can start right now. The `begin*` entry points set
    /// their pending mode flag (pendingOCRMode, pendingRecordMode, …) BEFORE
    /// calling `startCapture`. If `startCapture` were to bail at its guards after
    /// the flag was set, the flag would strand and get applied to the *next*
    /// capture — e.g. a stranded `pendingOCRMode` makes a later screenshot spawn
    /// an unexpected OCR window (issue #276). So each `begin*` checks
    /// `prepareToStartCapture()` FIRST and only sets its flag when a capture will
    /// actually run. We must not clear the flags inside `startCapture`'s
    /// `!isCapturing` guard, because during a delay-capture countdown
    /// `isCapturing` is already true and the pending mode belongs to that
    /// accepted (not-yet-consumed) capture.
    private var canStartCapture: Bool {
        !isCapturing && recordingEngine == nil
    }

    /// `canStartCapture`, plus the permission gate. While access is missing,
    /// menu and hotkey actions open onboarding instead of asking
    /// ScreenCaptureKit, which would raise the system prompt again (#493).
    /// The preflight can lag behind a grant the capture itself would accept,
    /// so once the user has been sent to Settings from onboarding, a capture
    /// may try anyway; if it fails it lands on onboarding as before.
    private func prepareToStartCapture() -> Bool {
        guard canStartCapture else { return false }
        if !isReadyForScreenCapture {
            if PermissionOnboardingController.hasScreenRecordingPermission() {
                // Granted since launch without onboarding noticing (e.g. it
                // was closed). This also replays capture URLs queued behind
                // onboarding, which may have started a capture already.
                markScreenCaptureReady()
                guard canStartCapture else { return false }
            } else if !PermissionOnboardingController.didOpenScreenRecordingSettings {
                showOnboarding()
                return false
            }
        }
        return true
    }

    private func startCapture(fromMenu: Bool = false, recordingAsGIF: Bool = false) {
        // Every caller checked `prepareToStartCapture()`; keep the guards so a
        // future caller can't start a second capture over a running one.
        guard canStartCapture else { return }
        nextRecordingIsGIF = recordingAsGIF
        let trace = makeCaptureTimingTrace()
        captureTimingTrace = trace
        trace?.mark("startCapture entered fromMenu=\(fromMenu)")
        isCapturing = true
        captureSessionID &+= 1
        let sessionID = captureSessionID
        trace?.mark("capture session created id=\(sessionID)")
        previousApp = NSWorkspace.shared.frontmostApplication
        trace?.mark("frontmost application captured")
        capturedWindowTitle = nil
        let focusedWindowPID = previousApp?.processIdentifier
        resolveFocusedWindowTitleAsync(for: focusedWindowPID, sessionID: sessionID)

        // When "remember last tool" is off, clear persisted effects/beautify
        // so new OverlayView instances start clean.
        let rememberTool = UserDefaults.standard.object(forKey: "rememberLastTool") as? Bool ?? true
        if !rememberTool {
            OverlayView.resetRememberedTool()
            UserDefaults.standard.removeObject(forKey: "effectsPreset")
            UserDefaults.standard.removeObject(forKey: "effectsBrightness")
            UserDefaults.standard.removeObject(forKey: "effectsContrast")
            UserDefaults.standard.removeObject(forKey: "effectsSaturation")
            UserDefaults.standard.removeObject(forKey: "effectsSharpness")
            UserDefaults.standard.set(false, forKey: "beautifyEnabled")
        }

        // Clean up stale overlays without consuming previousApp — we just set it.
        measureCaptureTiming("dismiss stale overlays") {
            dismissOverlays(refocusPreviousApp: false)
        }
        isCapturing = true

        // Hide non-overlay titled windows so they don't end up in the screenshot.
        // Restored in dismissOverlays once capture is over.
        measureCaptureTiming("stash background windows") {
            stashBackgroundWindows()
        }

        // Hide floating thumbnails so they don't appear in the captured image.
        measureCaptureTiming("hide thumbnails before capture") {
            for tc in thumbnailControllers { tc.hideWindow() }
            thumbnailDrawerController?.hideWindow()
        }

        let delay = UserDefaults.standard.integer(forKey: "captureDelaySeconds")
        trace?.mark("capture delay read delay=\(delay)")

        if delay > 0 {
            captureTimingTrace?.mark("showPreCaptureCountdown requested")
            showPreCaptureCountdown(seconds: delay)
            return
        }

        performCapture(fromMenu: fromMenu)
    }

    private func showPreCaptureCountdown(seconds: Int) {
        // No display to show a countdown on (all asleep, or headless).
        guard let screen = NSScreen.preferred else { return }
        let size = NSSize(width: 140, height: 140)
        let origin = NSPoint(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.midY - size.height / 2
        )

        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let countdownView = CountdownView(frame: NSRect(origin: .zero, size: size))
        countdownView.remaining = seconds
        window.contentView = countdownView
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        delayCountdownWindow = window

        // Listen for Escape to cancel countdown — use both local and global monitors
        // Local catches keys when macshot is active; global catches when another app has focus
        delayEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancelPreCaptureCountdown()
                return nil
            }
            return event
        }

        var remaining = seconds
        delayTimer?.invalidate()
        delayTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            remaining -= 1
            if remaining <= 0 {
                timer.invalidate()
                self?.delayTimer = nil
                self?.delayCountdownWindow?.orderOut(nil)
                self?.delayCountdownWindow = nil
                self?.removeDelayEscMonitors()
                self?.performCapture(fromMenu: false)
            } else {
                countdownView.remaining = remaining
                countdownView.needsDisplay = true
            }
        }
    }

    private func removeDelayEscMonitors() {
        if let m = delayEscMonitor { NSEvent.removeMonitor(m); delayEscMonitor = nil }
    }

    private func cancelPreCaptureCountdown() {
        delayTimer?.invalidate()
        delayTimer = nil
        delayCountdownWindow?.orderOut(nil)
        delayCountdownWindow = nil
        removeDelayEscMonitors()
        isCapturing = false
        pendingRecordMode = false
        pendingFullScreen = false
        pendingFullScreenRecord = false
        pendingFullScreenRecordAutoStart = false
        pendingOCRMode = false
        pendingTranslateOverlayMode = false
        pendingTranslateOverlayLang = nil
        pendingQuickCaptureMode = false
        pendingScrollCaptureMode = false
        pendingRestoreLastArea = false
    }

    private func performCapture(fromMenu: Bool) {
        captureTimingTrace?.mark("performCapture entered fromMenu=\(fromMenu)")
        let screens = measureCaptureTiming("NSScreen.screens") {
            NSScreen.screens
        }
        let mouseLocation = NSEvent.mouseLocation
        let mouseScreen = screens.first { $0.frame.contains(mouseLocation) }

        // Kick off the screenshot capture on a background queue. Window
        // creation runs on main concurrently — both costs are paid in parallel.
        // CGWindowListCreateImage is used because it preserves transient UI
        // (menu extras, app menus, Raycast-style panels) that disappears once
        // anything steals focus. Overlay windows haven't been ordered-front yet
        // so they won't appear in the capture.
        let captureContext = measureCaptureTiming("makeImmediateCaptureContext") {
            ScreenCaptureManager.makeImmediateCaptureContext()
        }
        let trace = captureTimingTrace
        let sessionID = captureSessionID

        // Pull (don't construct) overlay controllers from the persistent pool.
        // Each controller's NSPanel was created and warmed at launch / pool
        // rebuild, so WindowServer's per-window cache is already hot.
        var controllers: [OverlayWindowController] = []
        for screen in screens {
            let controller = measureCaptureTiming("acquire pooled overlay") {
                pooledController(for: screen)
            }
            controller.overlayDelegate = self
            if let trace = captureTimingTrace {
                controller.timingMark = { label in trace.mark(label) }
            }
            controller.capturedWindowTitle = capturedWindowTitle
            controller.capturedAppName = FilenameFormatter.appNameForTemplate(previousApp?.localizedName)
            if pendingRecordMode { controller.setAutoRecordMode() }
            if pendingOCRMode { controller.setAutoOCRMode() }
            if pendingTranslateOverlayMode { controller.setAutoTranslateOverlayMode(targetLang: pendingTranslateOverlayLang) }
            if pendingQuickCaptureMode { controller.setAutoQuickSaveMode() }
            if pendingScrollCaptureMode { controller.setAutoScrollCaptureMode() }
            controllers.append(controller)
        }
        overlayControllers.append(contentsOf: controllers)

        pendingRecordMode = false
        let didApplyFullScreenRecord = pendingFullScreenRecord
        let didApplyFullScreenRecordAutoStart = pendingFullScreenRecordAutoStart
        let didApplyFullScreen = pendingFullScreen
        pendingFullScreenRecordAutoStart = false
        pendingOCRMode = false
        pendingTranslateOverlayMode = false
        pendingTranslateOverlayLang = nil
        pendingQuickCaptureMode = false
        pendingScrollCaptureMode = false
        pendingFullScreen = false
        pendingFullScreenRecord = false

        // Run the screenshot capture now and dispatch back to main when done.
        // Window creation above already ran in parallel with the prep that the
        // background work still has to do.
        //
        // Prefer SCScreenshotManager: it honors the "Capture mouse cursor"
        // toggle even for the enlarged shake-to-find / accessibility cursor,
        // which CGWindowListCreateImage cannot exclude (the cursor is a
        // WindowServer layer, not a window). On macOS 26+, use the rect-based
        // screenshot API to avoid SCShareableContent enumeration in the hot
        // path. Older SCK fallback still fetches fresh shareable content so
        // transient UI (menus, Spotlight) is preserved. If SCK fails or can't
        // cover every display, fall back to the synchronous CGWindowListCreateImage
        // path (which manually composites the cursor from the prebuilt context).
        let progressive = ProgressiveOverlayState()
        Task { [weak self] in
            trace?.mark("background screenshot begin")
            var captures: [ScreenCapture]? = nil
            if #available(macOS 14.0, *) {
                // Install each display's overlay as soon as its own capture
                // lands, cursor display first, instead of waiting for all of them.
                captures = await ScreenCaptureManager.captureAllScreensImmediatelySCK(
                    priorityScreen: mouseScreen,
                    timing: { label in trace?.mark(label) },
                    onCapture: { capture in
                        guard let self = self, self.isCapturing,
                              self.captureSessionID == sessionID else { return }
                        guard let controller = controllers.first(where: { $0.screen === capture.screen })
                        else { return }
                        let isFirst = !progressive.shownAny
                        progressive.shownAny = true
                        progressive.installed.insert(ObjectIdentifier(controller))
                        self.installAndShowOverlays(
                            captures: [capture],
                            controllers: [controller],
                            mouseScreen: mouseScreen,
                            applyFullScreen: didApplyFullScreen,
                            applyFullScreenRecord: didApplyFullScreenRecord,
                            autoStartRecord: didApplyFullScreenRecordAutoStart,
                            markInteractive: isFirst)
                        // Showing a later display makes it key; keep the keyboard
                        // on the display the user is working on.
                        if !isFirst { self.refocusOverlay(among: controllers, installed: progressive.installed) }
                    })
            }
            let remaining = controllers.filter { !progressive.installed.contains(ObjectIdentifier($0)) }
            if let captures, progressive.shownAny, remaining.isEmpty {
                trace?.mark("background screenshot end count=\(captures.count) (progressive)")
                return
            }
            // No SCK result, or some displays failed after others were already
            // shown (SCK may still have captured them through its content-filter
            // path): install only the displays not yet shown.
            let finalCaptures = captures ?? ScreenCaptureManager.captureAllScreensImmediately(
                context: captureContext,
                timing: { label in trace?.mark(label) })
            trace?.mark("background screenshot end count=\(finalCaptures.count)")
            await MainActor.run {
                guard let self = self, self.isCapturing,
                      self.captureSessionID == sessionID else { return }
                if progressive.shownAny {
                    // Only displays this fallback actually captured. With none,
                    // keep the overlays already shown: an empty install would
                    // end the capture the user is working in.
                    let fallback = finalCaptures.filter { capture in remaining.contains { $0.screen == capture.screen } }
                    let covered = remaining.filter { controller in fallback.contains { $0.screen == controller.screen } }
                    guard !covered.isEmpty else {
                        trace?.mark("fallback covered none of the remaining displays")
                        return
                    }
                    self.installAndShowOverlays(
                        captures: fallback,
                        controllers: covered,
                        mouseScreen: mouseScreen,
                        applyFullScreen: didApplyFullScreen,
                        applyFullScreenRecord: didApplyFullScreenRecord,
                        autoStartRecord: didApplyFullScreenRecordAutoStart,
                        markInteractive: false)
                    // Only overlays that are actually showing a capture may take focus.
                    self.refocusOverlay(among: controllers,
                                        installed: progressive.installed.union(covered.map { ObjectIdentifier($0) }))
                    return
                }
                self.installAndShowOverlays(
                    captures: finalCaptures,
                    controllers: controllers,
                    mouseScreen: mouseScreen,
                    applyFullScreen: didApplyFullScreen,
                    applyFullScreenRecord: didApplyFullScreenRecord,
                    autoStartRecord: didApplyFullScreenRecordAutoStart)
            }
        }
    }

    /// Keeps keyboard focus on the overlay the user is working on while other
    /// displays appear: the one with a selection, else the one under the pointer.
    private func refocusOverlay(among controllers: [OverlayWindowController], installed: Set<ObjectIdentifier>?) {
        let shown = controllers.filter { installed?.contains(ObjectIdentifier($0)) ?? true }
        if let selected = shown.first(where: { $0.hasSelection }) {
            selected.makeKey()
            return
        }
        let pointer = NSEvent.mouseLocation
        shown.first { $0.screen.frame.contains(pointer) }?.makeKey()
    }

    /// Install screenshots into the pre-built overlay controllers and order
    /// them front. This is the single moment the overlay becomes visible.
    private func installAndShowOverlays(
        captures: [ScreenCapture],
        controllers: [OverlayWindowController],
        mouseScreen: NSScreen?,
        applyFullScreen: Bool,
        applyFullScreenRecord: Bool,
        autoStartRecord: Bool,
        markInteractive: Bool = true
    ) {
        if captures.isEmpty {
            captureTimingTrace?.mark("no captures returned — bailing out")
            // This accepted capture is ending without a selection, so nothing
            // consumes the remaining pending flags. Clear them here so they don't
            // strand into the next capture (e.g. pendingRestoreLastArea, which
            // performCapture doesn't clear). See issue #276.
            pendingRestoreLastArea = false
            dismissOverlays(refocusPreviousApp: true)
            showOnboarding()
            return
        }

        let capturesByScreen = Dictionary(uniqueKeysWithValues: captures.map { ($0.screen, $0.image) })

        for controller in controllers {
            if let image = capturesByScreen[controller.screen] {
                measureCaptureTiming("set screenshot") {
                    controller.setScreenshot(image)
                }
            }
            measureCaptureTiming("show overlay") {
                controller.showOverlay()
            }
            let isMouseScreen = (controller.screen == mouseScreen)
                || (mouseScreen == nil && controller.screen == NSScreen.main)
            if (applyFullScreen || applyFullScreenRecord) && isMouseScreen {
                measureCaptureTiming("apply full screen selection") {
                    controller.applyFullScreenSelection()
                }
            }
            if applyFullScreenRecord && isMouseScreen {
                controller.enterRecordingMode()
                if autoStartRecord {
                    controller.autoStartRecording()
                }
            }
        }

        guard markInteractive else { return }
        captureTimingTrace?.mark("overlays installed and shown — INTERACTIVE")
        // Beacon: schedule periodic main-runloop marks so we can see if the
        // runloop is alive between INTERACTIVE and the first user event.
        // Fires every 50ms for 3 seconds, then auto-cancels.
        if let trace = captureTimingTrace {
            let report = trace.report(finalLabel: "INTERACTIVE-checkpoint")
            os_log("=== TRACE @ INTERACTIVE ===\n%{public}@", log: timingLog, type: .info, report)
            startRunloopBeacon()
        }
        applyPendingRestoredSelectionIfNeeded()
    }

    private var runloopBeaconTimer: Timer?
    private func startRunloopBeacon() {
        stopRunloopBeacon()
        var ticks = 0
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] t in
            ticks += 1
            self?.captureTimingTrace?.mark("BEACON tick=\(ticks)")
            if ticks >= 60 {  // 3 seconds
                t.invalidate()
                self?.runloopBeaconTimer = nil
            }
        }
        timer.tolerance = 0.005
        RunLoop.main.add(timer, forMode: .common)
        runloopBeaconTimer = timer
    }
    private func stopRunloopBeacon() {
        runloopBeaconTimer?.invalidate()
        runloopBeaconTimer = nil
    }

    private func applyPendingRestoredSelectionIfNeeded() {
        guard pendingRestoreLastArea else { return }
        pendingRestoreLastArea = false
        restoreLastSelection(controllers: overlayControllers)
    }

    /// Apply the stored last selection rect to the matching overlay controller.
    private func restoreLastSelection(controllers: [OverlayWindowController]) {
        guard let rectStr = UserDefaults.standard.string(forKey: "lastSelectionRect"),
              let screenStr = UserDefaults.standard.string(forKey: "lastSelectionScreenFrame") else { return }
        let savedRect = NSRectFromString(rectStr)
        let savedScreenFrame = NSRectFromString(screenStr)
        guard savedRect.width > 1, savedRect.height > 1 else { return }
        for controller in controllers where controller.screen.frame == savedScreenFrame {
            controller.applySelection(savedRect)
            // The install loop made the LAST overlay it showed the key window,
            // but keyboard handling (Cmd+C, F, Enter) is per-window and gated
            // on that window's own selection state — so key focus must follow
            // the overlay that received the restored selection (#281).
            controller.showOverlay()
            break
        }
    }

    /// Returns the title of the frontmost window via CGWindowList (requires Screen Recording permission).
    nonisolated private static func focusedWindowTitle(forPID pid: pid_t) -> String? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let name = info[kCGWindowName as String] as? String, !name.isEmpty else { continue }
            return name
        }
        return nil
    }

    private func resolveFocusedWindowTitleAsync(for pid: pid_t?, sessionID: UInt) {
        guard let pid = pid else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let title = Self.focusedWindowTitle(forPID: pid)
            DispatchQueue.main.async {
                guard let self = self, self.isCapturing, self.captureSessionID == sessionID else { return }
                self.capturedWindowTitle = title
                for controller in self.overlayControllers {
                    controller.capturedWindowTitle = title
                }
            }
        }
    }


    @objc private func handleShowAndOpenPrefs() {
        if UserDefaults.standard.bool(forKey: "hideMenuBarIcon") {
            UserDefaults.standard.set(false, forKey: "hideMenuBarIcon")
            setMenuBarIconVisible(true)
        }
        openSettings()
    }

    @objc private func keyboardInputSourceDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rebuildStatusBarMenu()
            self.settingsController?.refreshShortcutDisplaysForKeyboardLayout()
        }
    }

    @objc private func spaceDidChange() {
        guard !overlayControllers.isEmpty else { return }
        dismissOverlays()
    }

    private func dismissOverlays(refocusPreviousApp: Bool = true) {
        captureTimingTrace?.mark("dismissOverlays entered refocus=\(refocusPreviousApp)")
        autoreleasepool {
            for controller in overlayControllers {
                controller.dismiss()
            }
            overlayControllers.removeAll()
        }
        captureTimingTrace?.mark("overlay controllers dismissed")
        isCapturing = false
        // Restore hidden thumbnails (or the collapsed drawer if tucked away)
        measureCaptureTiming("restore thumbnails") {
            for tc in thumbnailControllers { tc.showWindow() }
            if thumbnailCollapseState.isCollapsed {
                thumbnailDrawerController?.showWindow()
            }
        }
        if refocusPreviousApp {
            // Restore AFTER another app takes focus so the stashed windows
            // come back behind it instead of on top. See
            // `scheduleBackgroundWindowRestore` for the timing logic.
            captureTimingTrace?.mark("schedule focus restore")
            scheduleBackgroundWindowRestore()
            returnFocusIfNeeded()
        } else {
            // No focus switch coming — just bring them back immediately.
            captureTimingTrace?.mark("restore background windows immediately")
            restoreBackgroundWindowsNow()
        }
        captureTimingTrace?.mark("dismissOverlays completed")
        if refocusPreviousApp, let trace = captureTimingTrace {
            let report = trace.report(finalLabel: "OVERLAY DISMISSED")
            os_log("=== FINAL TRACE ===\n%{public}@", log: timingLog, type: .info, report)
            Self.appendTimingReport(report)
            captureTimingTrace = nil
        }
    }

    /// Path to the rolling timing log inside the sandbox container.
    /// Real path on disk:
    ///   ~/Library/Containers/com.sw33tlie.macshot.macshot/Data/Library/Application Support/macshot/timing.log
    static let timingLogURL: URL = {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("macshot", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("timing.log")
    }()

    /// Append a timing report to the rolling log file. Each entry is prefixed
    /// with a wall-clock timestamp so cold vs warm runs are easy to compare.
    /// Runs synchronously on whatever queue calls it — file writes are fast.
    static func appendTimingReport(_ report: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let entry = "\n========== \(ts) ==========\n\(report)\n"
        let url = timingLogURL
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                handle.seekToEndOfFile()
                if let data = entry.data(using: .utf8) {
                    handle.write(data)
                }
                try? handle.close()
            } else {
                try entry.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch {
            os_log("appendTimingReport failed: %{public}@", log: timingLog, type: .error, "\(error)")
        }
    }

    /// Hide non-overlay titled macshot windows so they can't be dragged in
    /// front of the user's frontmost app when the overlay activates.
    ///
    /// We only stash when another app was frontmost — that means the user is
    /// trying to screenshot something *other than* macshot, and any macshot
    /// windows still on screen are unintended background clutter. When
    /// macshot itself is frontmost the user presumably wants to capture one
    /// of its own windows, so we leave everything alone.
    private func stashBackgroundWindows() {
        clearBackgroundRestoreObservers()
        let macshotWasFrontmost = previousApp?.bundleIdentifier == Bundle.main.bundleIdentifier
        let additions = macshotWasFrontmost ? [] : NSApp.windows.filter {
            $0.isVisible && $0.styleMask.contains(.titled)
        }
        // Keep windows hidden by the preceding capture until this one can
        // restore them. Clearing the list here loses those windows permanently.
        backgroundWindowRestoration.begin(adding: additions)
        for window in additions { window.orderOut(nil) }
        guard !stashedBackgroundWindows.isEmpty else { return }
        stashedWindowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self = self, let window = note.object as? NSWindow else { return }
                    self.backgroundWindowRestoration.remove(window)
                    if self.stashedBackgroundWindows.isEmpty { self.clearBackgroundRestoreObservers() }
                }
            }
    }

    /// Restore only after another app regains focus, with a short fallback.
    /// Both callbacks belong to the scheduled generation, never a later stash.
    private func scheduleBackgroundWindowRestore() {
        if let observer = backgroundWindowRestoreObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            backgroundWindowRestoreObserver = nil
        }
        guard let token = backgroundWindowRestoration.schedule() else { return }
        backgroundWindowRestoreObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                    self?.restoreBackgroundWindows(ifCurrent: token)
                }
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.restoreBackgroundWindows(ifCurrent: token)
        }
    }

    private func restoreBackgroundWindows(ifCurrent token: UInt64) {
        guard let windows = backgroundWindowRestoration.take(ifCurrent: token) else { return }
        clearBackgroundRestoreObservers()
        for window in windows { window.orderBack(nil) }
    }

    private func restoreBackgroundWindowsNow() {
        let windows = backgroundWindowRestoration.takeNow()
        clearBackgroundRestoreObservers()
        for window in windows { window.orderBack(nil) }
    }

    private func clearBackgroundRestoreObservers() {
        if let observer = backgroundWindowRestoreObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        backgroundWindowRestoreObserver = nil
        if let observer = stashedWindowCloseObserver { NotificationCenter.default.removeObserver(observer) }
        stashedWindowCloseObserver = nil
    }

    private func finishCaptureTimingReport(_ finalLabel: String) -> String? {
        #if DEBUG
        guard let trace = captureTimingTrace else { return nil }
        let report = trace.report(finalLabel: finalLabel)
        captureTimingTrace = nil
        return report
        #else
        captureTimingTrace = nil
        return nil
        #endif
    }

    private func showCaptureTimingDialog(_ report: String) {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "Capture Timing"
        alert.informativeText = "Timing for the last screenshot capture."
        alert.addButton(withTitle: "OK")

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 620, height: 360))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false

        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .textColor
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = report
        textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false

        scrollView.documentView = textView
        alert.accessoryView = scrollView
        alert.runModal()
    }

    func showFloatingThumbnail(image: NSImage, annotationData: CaptureAnnotationData? = nil, historyEntryID: String? = nil) {
        let enabled = UserDefaults.standard.object(forKey: "showFloatingThumbnail") as? Bool ?? true
        guard enabled else { return }

        // The editor re-shows its capture on Done/Copy/Save. If that capture's
        // preview is still in the stack (kept or waiting while editing), update
        // it in place instead of stacking a duplicate. Replace mode still
        // closes every other preview.
        let stacking = UserDefaults.standard.object(forKey: "thumbnailStacking") as? Bool ?? true
        let plan = FloatingThumbnailStackPlan(
            existingEntryIDs: thumbnailControllers.map { $0.canUpdateInPlace ? $0.historyEntryID : nil },
            newEntryID: historyEntryID, stacking: stacking)
        let existing = plan.updateIndex.map { thumbnailControllers[$0] }
        let replaced = plan.dismissIndices.map { thumbnailControllers[$0] }
        let collapseAction = thumbnailCollapseState.handleNewCapture(
            stacking: stacking,
            updatingExisting: existing != nil
        )
        if !replaced.isEmpty {
            thumbnailControllers.removeAll { controller in replaced.contains { $0 === controller } }
            replaced.forEach { $0.dismiss() }
        }
        switch collapseAction {
        case .normal:
            break
        case .restoreAndContinue:
            dismissThumbnailDrawer(animated: true)
            animateCollapsedThumbnailsBack()
        case .replaceAndDismissDrawer(let restoreExisting):
            dismissThumbnailDrawer(animated: true)
            if restoreExisting {
                animateCollapsedThumbnailsBack()
            }
        }
        if let existing {
            existing.updateImage(image, annotationData: annotationData)
            existing.restartAutoDismiss()
            return
        }

        guard let screen = NSScreen.preferred else { return }
        let screenFrame = screen.visibleFrame
        let padding: CGFloat = 16
        let gap: CGFloat = 8
        let corner = thumbnailCorner()
        let thumbSize = FloatingThumbnailController.currentThumbnailSize()
        let xOrigin = thumbnailX(for: thumbSize.width, in: screenFrame, corner: corner, padding: padding)

        let yOrigin = nextThumbnailY(height: thumbSize.height, in: screenFrame, corner: corner, padding: padding, gap: gap)

        let controller = FloatingThumbnailController(image: image)
        controller.historyEntryID = historyEntryID
        controller.annotationData = annotationData
        controller.onDismiss = { [weak self] in
            guard let self else { return }
            self.thumbnailControllers.removeAll { $0 === controller }
            if self.thumbnailCollapseState.isCollapsed {
                self.syncCollapsedThumbnailCount()
            } else {
                self.reflowThumbnails()
            }
        }
        controller.onSuspended = { [weak self] in
            guard let self else { return }
            if self.thumbnailCollapseState.isCollapsed {
                self.syncCollapsedThumbnailCount()
            } else {
                self.reflowThumbnails()
            }
        }
        controller.onCollapse = { [weak self] in
            self?.collapseThumbnails()
        }
        controller.onCopy = { [weak controller] in
            guard let image = controller?.image else { return }
            ImageEncoder.copyToClipboard(image)
        }
        controller.onSave = { [weak self, weak controller] in
            guard let self = self, let image = controller?.image else { return }
            self.saveThumbnailImage(image)
        }
        controller.onSaveAs = { [weak self, weak controller] in
            guard let self = self, let image = controller?.image else { return }
            self.saveThumbnailImageAs(image)
        }
        controller.onPin = { [weak self, weak controller] in
            guard let self = self, let controller = controller else { return }
            let image = controller.image
            let data = controller.annotationData
            ScreenshotHistory.shared.add(
                image: image,
                rawImage: data?.rawImage,
                annotations: data?.annotations,
                editState: data?.editState
            )
            self.showPin(image: image)
        }
        controller.onEdit = { [weak self, weak controller] in
            guard let controller else { return }
            let image = controller.image
            let id = controller.historyEntryID ?? historyEntryID
            let hooks = DetachedEditorWindowController.Hooks(
                onSaved: { [weak controller] savedImage, savedData, savedID in
                    guard let controller else { return }
                    if let savedID { controller.historyEntryID = savedID }
                    controller.updateImage(savedImage, annotationData: savedData)
                },
                onClose: { [weak self, weak controller] in
                    guard let self, let controller else { return }
                    self.thumbnailEditorDidClose(controller)
                }
            )
            if let data = controller.annotationData {
                DetachedEditorWindowController.open(
                    image: data.rawImage,
                    annotations: data.annotations,
                    historyEntryID: id,
                    editState: data.editState,
                    hooks: hooks
                )
                return
            }
            if let id,
               let entry = ScreenshotHistory.shared.entries.first(where: { $0.id == id }),
               let editable = ScreenshotHistory.shared.loadEditableCapture(for: entry) {
                DetachedEditorWindowController.open(
                    image: editable.rawImage,
                    annotations: editable.annotations,
                    historyEntryID: id,
                    editState: editable.editState,
                    hooks: hooks
                )
                return
            }
            // Image already has beautify/effects baked in — disable to avoid double-applying
            DetachedEditorWindowController.open(image: image, historyEntryID: id, disableBeautify: true, hooks: hooks)
        }
        #if !OFFLINE
        controller.onUpload = { [weak self, weak controller] in
            guard let self = self, let controller = controller else { return }
            let image = controller.image
            let data = controller.annotationData
            ScreenshotHistory.shared.add(
                image: image,
                rawImage: data?.rawImage,
                annotations: data?.annotations,
                editState: data?.editState
            )
            self.showUploadProgress(image: image)
        }
        #endif
        controller.onTransform = { transformed in
            if let id = historyEntryID {
                ScreenshotHistory.shared.updateEntry(id: id, compositedImage: transformed, rawImage: nil, annotations: nil)
            }
        }
        controller.onOCR = { [weak self, weak controller] in
            guard let image = controller?.image else { return }
            self?.runOCR(on: image)
        }
        controller.onDelete = {
            if let id = historyEntryID {
                ScreenshotHistory.shared.removeEntry(id: id)
            }
        }
        controller.onCloseAll = { [weak self] in
            self?.closeAllActiveThumbnails()
        }
        controller.onSaveAll = { [weak self] in
            self?.saveAllThumbnailsToFolder()
        }
        thumbnailControllers.append(controller)
        controller.show(at: NSPoint(x: xOrigin, y: yOrigin), corner: corner)
    }

    private func saveAllThumbnailsToFolder() {
        // Only what the user can see: not a preview hidden while it's edited.
        let images = thumbnailControllers.filter { !$0.isSuspended }.map { $0.image }
        guard !images.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.message = "Choose a folder to save \(images.count) screenshot\(images.count == 1 ? "" : "s")"
        panel.level = .floating

        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            panel.begin { [weak self] response in
                guard response == .OK, let dirURL = panel.url else { return }
                let rawTemplate = UserDefaults.standard.string(forKey: FilenameFormatter.userDefaultsKey) ?? FilenameFormatter.defaultTemplate
                // Ensure batch writes don't collide when the template lacks {index}.
                let template = rawTemplate.contains("{index}") ? rawTemplate : "\(rawTemplate)-{index}"
                let batchDate = Date()

                DispatchQueue.global(qos: .userInitiated).async {
                    for (i, image) in images.enumerated() {
                        guard let data = ImageEncoder.encode(image) else { continue }
                        let base = FilenameFormatter.format(template: template, index: i + 1, date: batchDate)
                        let filename = "\(base).\(ImageEncoder.fileExtension)"
                        let fileURL = dirURL.appendingPathComponent(filename)
                        try? data.write(to: fileURL)
                    }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.playCopySound()
                        self.closeAllActiveThumbnails()
                    }
                }
            }
        }
    }

    private func collapseThumbnails() {
        let active = thumbnailControllers.filter { !$0.isSuspended }
        guard case .collapse(let count) = thumbnailCollapseState.collapse(activeCount: active.count) else { return }
        guard let screen = NSScreen.preferred else {
            _ = thumbnailCollapseState.restore(activeCount: 0)
            return
        }
        let screenFrame = screen.visibleFrame
        for controller in active {
            controller.collapseToBottom(screenFrame: screenFrame)
        }
        let drawer = thumbnailDrawerController ?? FloatingThumbnailDrawerController()
        drawer.onRestore = { [weak self] in self?.restoreCollapsedThumbnails() }
        drawer.onCloseAll = { [weak self] in self?.closeAllActiveThumbnails() }
        thumbnailDrawerController = drawer
        drawer.show(count: count, corner: thumbnailCorner())
    }

    private func restoreCollapsedThumbnails() {
        let activeCount = thumbnailControllers.filter { !$0.isSuspended }.count
        let action = thumbnailCollapseState.restore(activeCount: activeCount)
        dismissThumbnailDrawer(animated: true)
        guard case .restore = action else { return }
        animateCollapsedThumbnailsBack()
    }

    private func animateCollapsedThumbnailsBack() {
        guard let screen = NSScreen.preferred else { return }
        let frame = screen.visibleFrame
        let corner = thumbnailCorner()
        for (controller, origin) in stackedThumbnailOrigins(in: frame, corner: corner) {
            if controller.isCollapsed {
                controller.restoreFromBottom(to: origin, screenFrame: frame)
            } else {
                controller.moveTo(origin: origin)
            }
        }
    }

    private func closeAllActiveThumbnails() {
        if thumbnailCollapseState.closeAll() {
            dismissThumbnailDrawer(animated: true)
        }
        // A preview hidden while its editor is open isn't on screen; it
        // stays so it can come back when that editor closes.
        let visible = thumbnailControllers.filter { !$0.isSuspended }
        thumbnailControllers.removeAll { controller in visible.contains { $0 === controller } }
        for c in visible { c.dismiss() }
    }

    private func syncCollapsedThumbnailCount() {
        let activeCount = thumbnailControllers.filter { !$0.isSuspended }.count
        switch thumbnailCollapseState.syncActiveCount(activeCount) {
        case .none:
            break
        case .updateDrawer(let count):
            thumbnailDrawerController?.update(count: count, corner: thumbnailCorner())
        case .dismissDrawer:
            dismissThumbnailDrawer(animated: true)
        }
    }

    private func dismissThumbnailDrawer(animated: Bool) {
        thumbnailDrawerController?.dismiss(animated: animated)
        thumbnailDrawerController = nil
    }

    private func stackedThumbnailOrigins(
        in frame: NSRect,
        corner: FloatingThumbnailCorner
    ) -> [(FloatingThumbnailController, NSPoint)] {
        let padding: CGFloat = 16
        let gap: CGFloat = 8
        var y = corner.isTop ? frame.maxY - padding : frame.minY + padding
        var result: [(FloatingThumbnailController, NSPoint)] = []
        for c in thumbnailControllers where !c.isSuspended {
            let size = c.windowFrame.size
            let x = thumbnailX(for: size.width, in: frame, corner: corner, padding: padding)
            let yOrigin: CGFloat
            if corner.isTop {
                y -= size.height
                yOrigin = y
                y -= gap
            } else {
                yOrigin = y
                y += size.height + gap
            }
            result.append((c, NSPoint(x: x, y: yOrigin)))
        }
        return result
    }

    private func reflowThumbnails() {
        // Thumbnails reflow from a timer, which can fire while displays sleep.
        guard let screen = NSScreen.preferred else { return }
        let frame = screen.visibleFrame
        let corner = thumbnailCorner()
        for (c, origin) in stackedThumbnailOrigins(in: frame, corner: corner) {
            c.moveTo(origin: origin)
        }
    }

    /// Y origin of the next free slot on top of the visible stack.
    private func nextThumbnailY(
        height: CGFloat,
        in frame: NSRect,
        corner: FloatingThumbnailCorner,
        padding: CGFloat,
        gap: CGFloat
    ) -> CGFloat {
        guard let top = thumbnailControllers.last(where: { !$0.isSuspended }) else {
            return corner.isTop ? frame.maxY - height - padding : frame.minY + padding
        }
        let topFrame = top.windowFrame
        return corner.isTop ? topFrame.minY - height - gap : topFrame.maxY + gap
    }

    /// An editor opened from a floating preview closed. A preview that waited
    /// off-screen ("return after editor closes") goes back on top of the stack.
    private func thumbnailEditorDidClose(_ controller: FloatingThumbnailController) {
        guard thumbnailControllers.contains(where: { $0 === controller }) else { return }
        // Only reposition when this close actually brings the preview back;
        // another editor opened from it may still be open.
        guard controller.returnsToStackOnNextEditorClose, let screen = NSScreen.preferred else {
            controller.editorDidClose(returnTo: nil)
            return
        }
        if thumbnailCollapseState.isCollapsed {
            restoreCollapsedThumbnails()
        }
        thumbnailControllers.removeAll { $0 === controller }
        reflowThumbnails()
        let frame = screen.visibleFrame
        let corner = thumbnailCorner()
        let size = controller.windowFrame.size
        let origin = NSPoint(
            x: thumbnailX(for: size.width, in: frame, corner: corner, padding: 16),
            y: nextThumbnailY(height: size.height, in: frame, corner: corner, padding: 16, gap: 8)
        )
        thumbnailControllers.append(controller)
        controller.editorDidClose(returnTo: origin)
    }

    private func thumbnailCorner() -> FloatingThumbnailCorner {
        let rawValue = UserDefaults.standard.string(forKey: "thumbnailCorner") ?? FloatingThumbnailCorner.bottomRight.rawValue
        return FloatingThumbnailCorner(rawValue: rawValue) ?? .bottomRight
    }

    private func thumbnailX(
        for width: CGFloat,
        in frame: NSRect,
        corner: FloatingThumbnailCorner,
        padding: CGFloat
    ) -> CGFloat {
        corner.isLeft ? frame.minX + padding : frame.maxX - width - padding
    }

    /// Update a floating thumbnail's image if it matches the given history entry.
    func refreshThumbnail(for entryID: String, image: NSImage, annotationData: CaptureAnnotationData? = nil) {
        for tc in thumbnailControllers where tc.historyEntryID == entryID {
            tc.updateImage(image, annotationData: annotationData)
        }
    }

    private func playCopySound() {
        let soundEnabled = UserDefaults.standard.object(forKey: "playCopySound") as? Bool ?? true
        guard soundEnabled else { return }
        CaptureSound.shared.play()
    }

    func runOCR(on image: NSImage) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        DispatchQueue.global(qos: .userInitiated).async {
            VisionOCR.performTextAndQRCodeRecognition(cgImage: cgImage) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let ocrAction = UserDefaults.standard.integer(forKey: "ocrAction")
                    let shouldCopy = ocrAction == 0 || ocrAction == 2
                    let shouldShowWindow = ocrAction == 0 || ocrAction == 1

                    if shouldCopy && !result.copyText.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.copyText, forType: .string)
                    }

                    if shouldShowWindow {
                        self.ocrController?.close()
                        let ocr = OCRResultController(text: result.text, image: image, qrCodes: result.qrCodes)
                        // Drop our reference when the window closes (incl. red-X),
                        // but only if it's still this controller (a newer OCR run
                        // may have replaced it).
                        ocr.onClose = { [weak self, weak ocr] in
                            if self?.ocrController === ocr { self?.ocrController = nil }
                        }
                        self.ocrController = ocr
                        ocr.show()
                    }
                }
            }
        }
    }

    private func saveThumbnailImage(_ image: NSImage) {
        ImageSaveService.save(image, panelLevel: .floating, activateApp: true) { [weak self] success in
            if success {
                self?.playCopySound()
            }
        }
    }

    private func saveThumbnailImageAs(_ image: NSImage) {
        ImageSaveService.showSavePanel(for: image, panelLevel: .floating, activateApp: true) { [weak self] success in
            if success {
                self?.playCopySound()
            }
        }
    }

    private func saveImageToConfiguredFolder(_ image: NSImage, copyPathToClipboard: Bool? = nil) {
        ImageSaveService.saveToConfiguredFolder(
            image,
            panelLevel: .floating,
            activateApp: true,
            copyPathToClipboard: copyPathToClipboard)
    }

    #if !OFFLINE
    // MARK: - Upload

    func uploadImage(_ image: NSImage) {
        showUploadProgress(image: image)
    }
    #endif

    @objc private func pinFromHistory(_ notification: Notification) {
        guard let image = notification.object as? NSImage else { return }
        showPin(image: image)
    }

    /// Reports a failure the user needs to know about. Losing a capture without
    /// any indication is worse than any error message.
    func showFailureToast(_ message: String) {
        errorToastController?.dismiss()
        let toast = UploadToastController()
        errorToastController = toast
        toast.onDismiss = { [weak self] in
            self?.errorToastController = nil
        }
        toast.show(status: message)
        toast.showError(message: message, asUploadFailure: false)
    }

    func showPin(image: NSImage) {
        let pin = PinWindowController(image: image)
        pin.delegate = self
        pin.show()
        pinControllers.append(pin)
    }

    #if !OFFLINE
    private func showUploadProgress(image: NSImage) {
        uploadToastController?.dismiss()
        let toast = UploadToastController()
        uploadToastController = toast
        toast.onDismiss = { [weak self] in
            self?.uploadToastController = nil
        }
        toast.show(status: "Uploading...")

        let provider = UserDefaults.standard.string(forKey: "uploadProvider") ?? "imgbb"

        if provider == "gdrive" && !GoogleDriveUploader.shared.isSignedIn {
            toast.showError(message: "Google Drive not signed in")
            return
        }

        if provider == "s3" && !S3Uploader.shared.isConfigured {
            toast.showError(message: "S3 not configured. Check Settings.")
            return
        }

        if provider == "gdrive" {
            GoogleDriveUploader.shared.uploadImage(image) { result in
                switch result {
                case .success(let link):
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(link, forType: .string)
                    toast.showSuccess(link: link, deleteURL: "")
                case .failure(let error):
                    toast.showError(message: error.localizedDescription)
                }
            }
        } else if provider == "s3" {
            S3Uploader.shared.uploadImage(image, progress: { fraction in
                toast.updateProgress(fraction)
            }) { result in
                switch result {
                case .success(let link):
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(link, forType: .string)
                    toast.showSuccess(link: link, deleteURL: "")
                case .failure(let error):
                    toast.showError(message: error.localizedDescription)
                }
            }
        } else {
            ImageUploader.upload(image: image) { result in
                switch result {
                case .success(let uploadResult):
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(uploadResult.link, forType: .string)

                    var uploads = UserDefaults.standard.array(forKey: "imgbbUploads") as? [[String: String]] ?? []
                    uploads.append([
                        "deleteURL": uploadResult.deleteURL,
                        "link": uploadResult.link,
                    ])
                    UserDefaults.standard.set(uploads, forKey: "imgbbUploads")

                    toast.showSuccess(link: uploadResult.link, deleteURL: uploadResult.deleteURL)
                case .failure(let error):
                    toast.showError(message: error.localizedDescription)
                }
            }
        }
    }
    #endif

    // MARK: - Open Image

    @objc private func openImageFromMenu() {
        openImageWithPanel()
    }

    static func applyDefaultMenuKeyEquivalent(_ key: String, to item: NSMenuItem, in menu: NSMenu) {
        guard item.keyEquivalent.isEmpty else { return }
        let taken = menu.items.contains {
            $0 !== item && $0.keyEquivalent.lowercased() == key
                && $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command
        }
        guard !taken else { return }
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = .command
    }

    @objc private func openImageFromClipboard() {
        let pasteboard = NSPasteboard.general
        guard let image = NSImage(pasteboard: pasteboard), image.isValid,
              image.size.width > 0, image.size.height > 0 else {
            let alert = NSAlert()
            alert.messageText = L("No Image on Clipboard")
            alert.informativeText = L("Copy an image to the clipboard first, then try again.")
            alert.alertStyle = .informational
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
            return
        }
        DetachedEditorWindowController.open(image: image)
    }

    @objc private func pinFromClipboard() {
        guard let item = NSPasteboard.general.pasteboardItems?.first else {
            showNoPinClipboardContentAlert()
            return
        }

        switch ClipboardPinService.image(from: item) {
        case .image(let image):
            showPin(image: image)
        case .unsupported:
            showNoPinClipboardContentAlert()
        }
    }

    private func showNoPinClipboardContentAlert() {
        let alert = NSAlert()
        alert.messageText = L("No Image or Text on Clipboard")
        alert.informativeText = L("Copy an image or text to the clipboard first, then try again.")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    private func openImageWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [MacshotProjectFile.contentType, .png, .jpeg, .tiff, .bmp, .gif, .heic, .webP, .image]
        panel.message = L("Choose an image or macshot project to open in the editor")

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                if MacshotProjectFile.isProjectURL(url) {
                    self.openProjectFile(url: url)
                } else {
                    self.openImageFile(url: url)
                }
            }
        }
    }

    /// Open a `.macshot` project with every annotation editable. Decoding runs
    /// off the main thread; a project whose annotations can't all be restored
    /// opens its flattened copy instead (and is not linked, so saving can't
    /// overwrite the original with the flattened version).
    private func openProjectFile(url: URL) {
        if DetachedEditorWindowController.focusEditor(forProjectURL: url) { return }
        let accessing = url.startAccessingSecurityScopedResource()
        Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) {
                Result { try MacshotProjectFile.decode(contentsOf: url) }
            }.value
            if accessing { url.stopAccessingSecurityScopedResource() }
            guard let self else { return }
            let contents = decoded.flatMap { archive in Result { try MacshotProjectFile.contents(of: archive) } }
            switch contents {
            case .failure(let error):
                self.showProjectOpenFailure(url: url, error: error)
            case .success(let contents):
                // A second open request may have arrived while this one decoded.
                if DetachedEditorWindowController.focusEditor(forProjectURL: url) { return }
                switch contents {
                case .editable(let rawImage, let annotations, let editState):
                    DetachedEditorWindowController.open(
                        image: rawImage, annotations: annotations, editState: editState, projectURL: url)
                    NSDocumentController.shared.noteNewRecentDocumentURL(url)
                case .flattened(let image):
                    DetachedEditorWindowController.open(image: image, disableBeautify: true)
                    self.showFailureToast(L("Some annotations in this project could not be restored, so it opened flattened. The original file is unchanged."))
                }
            }
        }
    }

    private func showProjectOpenFailure(url: URL, error: Error) {
        let alert = NSAlert()
        alert.messageText = String(format: L("Could not open “%@”"), url.lastPathComponent)
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func openImageFile(url: URL) {
        let image: NSImage
        if url.pathExtension.lowercased() == "webp",
           let data = try? Data(contentsOf: url),
           let decoded = try? WebPDecoder().decode(toNSImage: data, options: WebPDecoderOptions()) {
            image = decoded
        } else if let loaded = NSImage(contentsOf: url) {
            image = loaded
        } else {
            return
        }
        DetachedEditorWindowController.open(image: image)
    }

    /// Open a history entry in the editor by its id, restoring editable annotations when
    /// available (falls back to the flattened image, like the history overlay does). Lets
    /// external tools re-open a specific capture for editing — `macshot://edit?id=<id>` —
    /// without flattening it, which `open?file=` cannot do.
    private func openHistoryEntryInEditor(id: String) {
        guard let entry = ScreenshotHistory.shared.entries.first(where: { $0.id == id }) else { return }

        if entry.hasAnnotations,
           let editable = ScreenshotHistory.shared.loadEditableCapture(for: entry) {
            DetachedEditorWindowController.open(
                image: editable.rawImage,
                annotations: editable.annotations,
                historyEntryID: id,
                editState: editable.editState
            )
            return
        }

        // Fall back to the flattened image — beautify already baked in.
        guard let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }
        DetachedEditorWindowController.open(image: image, historyEntryID: id, disableBeautify: true)
    }

    @objc private func showRecordingsInFinder() {
        let folder = RecordingSessionStore.rootURL
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch {
            showFailureToast(error.localizedDescription)
        }
    }

    // MARK: - Open Video

    @objc private func openVideoFromMenu() {
        openVideoWithPanel()
    }

    private func openVideoWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie, .video, .gif]
        panel.message = L("Choose a video to open in macshot editor")

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                self.openVideoFile(url: url)
            }
        }
    }

    private func openVideoFile(url: URL) {
        // Never let the editor delete the user's source file on close.
        VideoEditorWindowController.open(url: url, deleteOnClose: false)
    }

    /// Handle files opened via Finder "Open With", drag-to-dock, or command line.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard isReadyForOpenRequests else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        handleOpenURLs(urls)
    }

    private func handleOpenURLs(_ urls: [URL]) {
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tiff", "tif", "bmp", "gif", "heic", "heif", "webp", "icns"]
        let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
        for url in urls {
            if url.scheme == "macshot" {
                let urlSchemeEnabled = UserDefaults.standard.object(forKey: "urlSchemeEnabled") as? Bool ?? true
                guard urlSchemeEnabled else { continue }
                if Self.screenCaptureURLActions.contains(url.host ?? "") {
                    if !isReadyForScreenCapture,
                       PermissionOnboardingController.hasScreenRecordingPermission() {
                        markScreenCaptureReady()
                    }
                    // Same way through as the menu and hotkeys: once the user
                    // has opened Screen Recording settings from onboarding, let
                    // the capture try even if the preflight still says no.
                    if !isReadyForScreenCapture,
                       !PermissionOnboardingController.didOpenScreenRecordingSettings {
                        pendingScreenCaptureURLs.append(url)
                        showOnboarding()
                        continue
                    }
                }
                handleURLSchemeAction(url)
                continue
            }
            let ext = url.pathExtension.lowercased()
            // GIFs can be opened in either the image editor or the video
            // editor. Default to image editor (matches prior behavior) — users
            // wanting to trim a GIF use "Open Video..." explicitly.
            if ext == MacshotProjectFile.fileExtension {
                openProjectFile(url: url)
            } else if imageExtensions.contains(ext) {
                openImageFile(url: url)
            } else if videoExtensions.contains(ext) {
                openVideoFile(url: url)
            }
        }
    }

    /// Handle macshot:// URL scheme actions from external tools (Raycast, Alfred, etc.).
    /// Usage: `open macshot://capture`, `open macshot://ocr`, etc.
    private static let screenCaptureURLActions: Set<String> = [
        "capture", "capture-fullscreen", "capture-last", "quick-capture",
        "ocr", "ocr-translate", "record", "record-fullscreen", "scroll-capture",
    ]

    private func handleURLSchemeAction(_ url: URL) {
        guard let action = url.host else { return }
        switch action {
        case "capture":             captureScreen()
        case "capture-fullscreen":  captureFullScreen()
        case "quick-capture":       quickCapture()
        case "ocr":                 captureOCR()
        case "ocr-translate":
            // ?target=<lang code, e.g. zh-CN>; omitted → saved default language.
            let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "target" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            beginCaptureTranslate(target: (target?.isEmpty == false) ? target : nil, fromMenu: true)
        case "record":              recordArea()
        case "record-fullscreen":   recordFullScreen()
        case "scroll-capture":      scrollCapture()
        case "history":             showHistoryOverlay()
        case "settings":            openSettings()
        case "stop-recording":      stopRecording()
        case "capture-last":        captureLastArea()
        case "open":
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let path = components.queryItems?.first(where: { $0.name == "file" })?.value {
                let fileURL = URL(fileURLWithPath: path)
                if MacshotProjectFile.isProjectURL(fileURL) {
                    openProjectFile(url: fileURL)
                } else {
                    openImageFile(url: fileURL)
                }
            }
        case "edit":
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let id = components.queryItems?.first(where: { $0.name == "id" })?.value {
                openHistoryEntryInEditor(id: id)
            }
        default: break
        }
    }

    // MARK: - Settings

    @objc private func openSettings() {
        if settingsController == nil {
            settingsController = SettingsWindowController()
            settingsController?.onHotkeyChanged = { [weak self] in
                self?.registerHotkey()
                self?.rebuildStatusBarMenu()
            }
            settingsController?.onEditorCommandShortcutChanged = { [weak self] in
                self?.setupMainMenu()
            }
        }
        settingsController?.showWindow()
    }

    // MARK: - Quit

    @objc private func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - SPUUpdaterDelegate

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UserDefaults.standard.bool(forKey: "betaUpdatesEnabled") ? ["beta"] : []
    }
}

// MARK: - OverlayWindowControllerDelegate

extension AppDelegate: OverlayWindowControllerDelegate {
    func overlayDidRequestRestoreLastSelection(_ controller: OverlayWindowController) {
        restoreLastSelection(controllers: overlayControllers)
    }

    func overlayDidCancel(_ controller: OverlayWindowController) {
        // If the user cancels while in recording setup (before capture started),
        // just dismiss. If recording is actively capturing, stop it.
        if controller === recordingOverlayController, let engine = recordingEngine {
            engine.stopRecording()
            // stopRecordingUI() will be called by onCompletion callback
        }
        dismissOverlays()

        // Focus is returned to the previous app by dismissOverlays() above.
    }

    func overlayDidConfirm(_ controller: OverlayWindowController, capturedImage: NSImage?, annotationData: CaptureAnnotationData?) {
        captureTimingTrace?.mark("overlayDidConfirm entered image=\(capturedImage != nil)")
        dismissOverlays()
        captureTimingTrace?.mark("overlayDidConfirm after dismissOverlays")
        if let image = capturedImage {
            let entryID = ScreenshotHistory.shared.add(
                image: image,
                rawImage: annotationData?.rawImage,
                annotations: annotationData?.annotations,
                editState: annotationData?.editState)
            captureTimingTrace?.mark("screenshot added to history")
            // Defer thumbnail to next runloop cycle so overlay teardown completes first
            // and the main thread is free for the next capture trigger
            let annData = annotationData
            DispatchQueue.main.async { [weak self] in
                self?.showFloatingThumbnail(image: image, annotationData: annData, historyEntryID: entryID)
            }

            // "Also open in Editor" preference — open with history entry ID so Done saves back
            if UserDefaults.standard.bool(forKey: "quickCaptureOpenEditor") {
                if let data = annotationData {
                    DetachedEditorWindowController.open(
                        image: data.rawImage,
                        annotations: data.annotations,
                        historyEntryID: entryID,
                        editState: data.editState
                    )
                } else {
                    DetachedEditorWindowController.open(image: image, historyEntryID: entryID, disableBeautify: true)
                }
            }

            if let report = finishCaptureTimingReport("timing report generated") {
                DispatchQueue.main.async { [weak self] in
                    self?.showCaptureTimingDialog(report)
                }
            }
        }
    }

    private func stitchCrossScreenCapture(primary: OverlayWindowController, others: [OverlayWindowController]) -> NSImage? {
        let primaryOrigin = primary.screen.frame.origin
        let primarySelRect = primary.selectionRect
        // Global selection rect
        let globalRect = NSRect(x: primarySelRect.origin.x + primaryOrigin.x,
                                y: primarySelRect.origin.y + primaryOrigin.y,
                                width: primarySelRect.width, height: primarySelRect.height)

        // Determine scale from primary screen
        let scale: CGFloat
        if let screenshot = primary.screenshotImage,
           let cg = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            scale = CGFloat(cg.width) / screenshot.size.width
        } else {
            scale = primary.screen.backingScaleFactor
        }

        let pixelW = Int(globalRect.width * scale)
        let pixelH = Int(globalRect.height * scale)
        // Use the source image's color space to avoid expensive conversion
        let cs: CGColorSpace
        if let screenshot = primary.screenshotImage,
           let cg = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let srcCS = cg.colorSpace {
            cs = srcCS
        } else {
            cs = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        guard let cgCtx = CGContext(data: nil, width: pixelW, height: pixelH,
                                     bitsPerComponent: 8, bytesPerRow: pixelW * 4,
                                     space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

        cgCtx.scaleBy(x: scale, y: scale)

        // Draw each screen's contribution
        let allControllers = [primary] + others
        for controller in allControllers {
            guard let screenshot = controller.screenshotImage else { continue }
            let screenFrame = controller.screen.frame
            // Where this screen sits relative to the global selection rect
            let drawX = screenFrame.origin.x - globalRect.origin.x
            let drawY = screenFrame.origin.y - globalRect.origin.y
            let drawRect = NSRect(x: drawX, y: drawY, width: screenFrame.width, height: screenFrame.height)

            cgCtx.saveGState()
            // Clip to only the portion within our output bounds
            cgCtx.clip(to: CGRect(x: 0, y: 0, width: globalRect.width, height: globalRect.height))
            let nsContext = NSGraphicsContext(cgContext: cgCtx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsContext
            screenshot.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            cgCtx.restoreGState()
        }

        guard let cgImage = cgCtx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: globalRect.size)
    }

    func overlayDidRequestPin(_ controller: OverlayWindowController, image: NSImage, annotationData: CaptureAnnotationData?, source: PinSource?) {
        ScreenshotHistory.shared.add(
            image: image,
            rawImage: annotationData?.rawImage,
            annotations: annotationData?.annotations,
            editState: annotationData?.editState
        )
        let appToRefocus = previousApp
        dismissOverlays(refocusPreviousApp: false)
        let pin = PinWindowController(image: image, source: source)
        pin.delegate = self
        pin.show()
        pinControllers.append(pin)
        // Return focus to previous app — pin stays visible (hidesOnDeactivate=false, orderFrontRegardless)
        if let app = appToRefocus, !app.isTerminated, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            DispatchQueue.main.async { AppDelegate.activateApp(app) }
        }
    }

    func overlayDidRequestOCR(_ controller: OverlayWindowController, result: OCRScanResult, image: NSImage?) {
        // OCR & QR action: 0 = window + copy (default), 1 = window only, 2 = copy only
        let ocrAction = UserDefaults.standard.integer(forKey: "ocrAction")
        let shouldCopy = ocrAction == 0 || ocrAction == 2
        let shouldShowWindow = ocrAction == 0 || ocrAction == 1
        dismissOverlays(refocusPreviousApp: !shouldShowWindow)

        if shouldCopy && !result.copyText.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result.copyText, forType: .string)
        }

        if shouldShowWindow {
            ocrController?.close()
            let ocr = OCRResultController(text: result.text, image: image, qrCodes: result.qrCodes)
            ocr.onClose = { [weak self, weak ocr] in
                if self?.ocrController === ocr { self?.ocrController = nil }
            }
            ocrController = ocr
            ocr.show()
        }
    }

    func overlayDidRequestUpload(_ controller: OverlayWindowController, image: NSImage, annotationData: CaptureAnnotationData?) {
        #if !OFFLINE
        ScreenshotHistory.shared.add(
            image: image,
            rawImage: annotationData?.rawImage,
            annotations: annotationData?.annotations,
            editState: annotationData?.editState
        )
        let appToRefocus = previousApp
        dismissOverlays(refocusPreviousApp: false)
        showUploadProgress(image: image)
        // Return focus — upload toast stays visible (hidesOnDeactivate=false)
        if let app = appToRefocus, !app.isTerminated, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            DispatchQueue.main.async { AppDelegate.activateApp(app) }
        }
        #endif
    }

    func overlayDidRequestStartRecording(_ controller: OverlayWindowController, rect: NSRect, screen: NSScreen) {
        recordingScreenRect = rect
        recordingScreen = screen

        // Capture session overrides before dismissing overlays (which destroys the overlay view)
        let fpsOverride = controller.sessionRecordingFPS
        let onStopOverride = controller.sessionRecordingOnStop
        let delayOverride = controller.sessionRecordingDelay
        let hideHUD = controller.sessionHideRecordingHUD ?? UserDefaults.standard.bool(forKey: "hideRecordingHUD")
        pendingRecordingOutput = RecordingOutput(isGIF: nextRecordingIsGIF, appName: controller.resolvedAppName(),
                                                 startDate: Date(), backingScale: screen.backingScaleFactor)
        nextRecordingIsGIF = false

        // Detach webcam preview before dismissing overlays so we can reuse the live session
        let existingWebcam = controller.detachWebcamPreview()

        // Use the same focus return path as normal screenshot confirm:
        // dismissOverlays with refocus → returnFocusIfNeeded → NSApp.hide(nil).
        // This reliably transfers focus AND mouse event routing.
        // Then create recording UI on the next run loop — all non-activating
        // panels, so they appear without stealing focus back.
        dismissOverlays()  // refocusPreviousApp: true (default) — handles focus
        previousApp = nil

        let delay = delayOverride ?? UserDefaults.standard.integer(forKey: "captureDelaySeconds")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if delay > 0 {
                existingWebcam?.stopPreview()
                existingWebcam?.close()
                self.startRecordingCountdown(seconds: delay, rect: rect, screen: screen,
                                        fpsOverride: fpsOverride,
                                        onStopOverride: onStopOverride)
            } else {
                self.beginRecording(rect: rect, screen: screen,
                               fpsOverride: fpsOverride,
                               onStopOverride: onStopOverride,
                               existingWebcam: existingWebcam,
                               hideHUD: hideHUD)
            }
        }
    }

    private func startRecordingCountdown(seconds: Int, rect: NSRect, screen: NSScreen,
                                          fpsOverride: Int?,
                                          onStopOverride: String?) {
        let size = NSSize(width: 140, height: 140)
        let origin = NSPoint(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2
        )

        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let countdownView = CountdownView(frame: NSRect(origin: .zero, size: size))
        countdownView.remaining = seconds
        window.contentView = countdownView
        window.makeKeyAndOrderFront(nil)
        delayCountdownWindow = window

        // Show selection border during countdown so user sees what area will be recorded
        let border = SelectionBorderOverlay(screen: screen)
        border.setSelectionRect(rect)
        border.orderFrontRegardless()
        selectionBorderOverlay = border

        // Escape to cancel
        delayEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancelRecordingCountdown()
                return nil
            }
            return event
        }

        var remaining = seconds
        delayTimer?.invalidate()
        delayTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            remaining -= 1
            if remaining <= 0 {
                timer.invalidate()
                self?.delayTimer = nil
                self?.delayCountdownWindow?.orderOut(nil)
                self?.delayCountdownWindow = nil
                self?.removeDelayEscMonitors()
                self?.beginRecording(rect: rect, screen: screen,
                                     fpsOverride: fpsOverride,
                                     onStopOverride: onStopOverride)
            } else {
                countdownView.remaining = remaining
                countdownView.needsDisplay = true
            }
        }
    }

    private func cancelRecordingCountdown() {
        delayTimer?.invalidate()
        delayTimer = nil
        delayCountdownWindow?.orderOut(nil)
        delayCountdownWindow = nil
        selectionBorderOverlay?.close()
        selectionBorderOverlay = nil
        removeDelayEscMonitors()
    }

    /// Recordings that open in the video editor keep the pointer, clicks and
    /// keystrokes as data (default on).
    static let editablePointerDefaultsKey = "recordEditablePointer"
    static var recordsEditablePointer: Bool {
        UserDefaults.standard.object(forKey: editablePointerDefaultsKey) as? Bool ?? true
    }

    private func beginRecording(rect: NSRect, screen: NSScreen,
                                 fpsOverride: Int?,
                                 onStopOverride: String?,
                                 existingWebcam: WebcamOverlay? = nil,
                                 hideHUD: Bool = false) {
        let engine = RecordingEngine()
        let output = pendingRecordingOutput
        pendingRecordingOutput = RecordingOutput()
        engine.onProgress = { [weak self] seconds in
            self?.updateRecordingHUD(seconds: seconds)
        }
        // Capture audio settings before recording starts (they may change during)
        let hadSystemAudio = UserDefaults.standard.bool(forKey: "recordSystemAudio")
        let hadMicAudio = UserDefaults.standard.bool(forKey: "recordMicAudio")

        engine.onCompletion = { [weak self] url, error in
            guard let self = self else { return }
            self.stopRecordingUI()
            if self.terminatingAfterRecording {
                self.terminatingAfterRecording = false
                self.recordingTerminationWaiter?.resume()
                self.recordingTerminationWaiter = nil
                return
            }

            if let error = error {
                // Interrupted capture can still have a playable partial file.
                // Explain the interruption while delivering that file below.
                self.showFailureToast(String(format: L("Recording failed: %@"), error.localizedDescription))
            }

            if let url = url {
                let deliverRecording: (URL) -> Void = { [weak self] finalURL in
                    guard let self = self else { return }
                    let onStop = onStopOverride ?? UserDefaults.standard.string(forKey: "recordingOnStop") ?? "editor"
                    // The editor exports GIFs itself; every other destination
                    // receives the converted GIF.
                    if output.isGIF, onStop != "editor", finalURL.pathExtension.lowercased() != "gif" {
                        self.convertRecordingToGIF(finalURL, backingScale: output.backingScale) { [weak self] gifURL in
                            self?.deliverFinishedRecording(gifURL, onStop: onStop, output: output)
                        }
                        return
                    }
                    self.deliverFinishedRecording(finalURL, onStop: onStop, output: output)
                }

                // Offer audio merge when both mic + system audio were recorded
                if hadSystemAudio && hadMicAudio {
                    let merger = AudioMergeController()
                    let mergeID = UUID()
                    self.audioMergeControllers[mergeID] = merger
                    merger.show(url: url) { [weak self] finalURL in
                        self?.audioMergeControllers.removeValue(forKey: mergeID)
                        deliverRecording(finalURL)
                    }
                } else {
                    deliverRecording(url)
                }
            }
        }
        recordingEngine = engine

        // Always show selection border so user knows what area is being recorded
        // (may already exist from countdown — recreate to be safe)
        selectionBorderOverlay?.close()
        let border = SelectionBorderOverlay(screen: screen)
        border.setSelectionRect(rect)
        border.orderFrontRegardless()
        selectionBorderOverlay = border

        if !hideHUD {
            // Show the floating timer HUD
            let hud = RecordingHUDPanel()
            hud.update(elapsedSeconds: 0)
            hud.positionOnScreen(relativeTo: rect, screen: screen)
            hud.onStopRecording = { [weak self] in
                self?.stopRecording()
            }
            hud.onPauseRecording = { [weak self] in
                self?.recordingEngine?.pauseRecording()
            }
            hud.onResumeRecording = { [weak self] in
                self?.recordingEngine?.resumeRecording()
            }
            hud.orderFrontRegardless()
            recordingHUDPanel = hud

            engine.onPauseChanged = { [weak self] paused in
                self?.recordingHUDPanel?.setPaused(paused)
            }
        }

        // Start mouse highlight overlay if enabled (requires Input Monitoring permission)
        if UserDefaults.standard.bool(forKey: "recordMouseHighlight") && CGPreflightListenEventAccess() {
            let overlay = MouseHighlightOverlay(screen: screen)
            overlay.orderFrontRegardless()
            overlay.startMonitoring()
            mouseHighlightOverlay = overlay
        }

        // Start keystroke overlay if enabled
        if UserDefaults.standard.bool(forKey: "recordKeystroke") && KeystrokeOverlay.hasInputMonitoringPermission {
            let overlay = KeystrokeOverlay(screen: screen)
            overlay.setRecordingRect(rect)
            overlay.orderFrontRegardless()
            overlay.startMonitoring()
            keystrokeOverlay = overlay
        }

        // Start webcam overlay if enabled — reuse existing session to avoid camera restart flash
        if UserDefaults.standard.bool(forKey: "recordWebcam") &&
           AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
            if let existing = existingWebcam {
                // Reuse the live preview; it stays movable and resizable
                // inside the recorded area while recording (#425).
                existing.setDraggable(true)
                existing.orderFrontRegardless()
                webcamOverlay = existing
            } else {
                let overlay = WebcamOverlay(screen: screen)
                let shape = WebcamShape(rawValue: UserDefaults.standard.string(forKey: "webcamShape") ?? "circle") ?? .circle
                overlay.configure(
                    position: WebcamPlacement.savedPosition, size: WebcamSize.savedPoints,
                    shape: shape, recordingRect: rect, freeCenter: WebcamPlacement.savedFreeCenter)
                overlay.startPreview(deviceUID: UserDefaults.standard.string(forKey: "selectedCameraDeviceUID"))
                overlay.setDraggable(true)
                overlay.orderFrontRegardless()
                webcamOverlay = overlay
            }
        } else {
            // Webcam not enabled — clean up any detached preview
            existingWebcam?.stopPreview()
            existingWebcam?.close()
        }

        // Turn menu bar icon into a stop button (ensure it's visible even if user hid it)
        enterRecordingMenuBarMode()

        // Collect window IDs of UI chrome to exclude from the recording
        // (selection border + HUD). Webcam, mouse highlight, and keystroke
        // overlays are captured, unless the take opens in the video editor
        // with an editable pointer: then the editor renders the pointer,
        // clicks and keystrokes from recorded data, restyleable afterwards.
        var excludeIDs: [CGWindowID] = []
        if let w = selectionBorderOverlay { excludeIDs.append(CGWindowID(w.windowNumber)) }
        if let w = recordingHUDPanel { excludeIDs.append(CGWindowID(w.windowNumber)) }
        let onStop = onStopOverride ?? UserDefaults.standard.string(forKey: "recordingOnStop") ?? "editor"
        let editable = onStop == "editor" && Self.recordsEditablePointer
        if editable {
            if let w = mouseHighlightOverlay { excludeIDs.append(CGWindowID(w.windowNumber)) }
            if let w = keystrokeOverlay { excludeIDs.append(CGWindowID(w.windowNumber)) }
            // The camera records to its own file when its frames can be
            // tapped; otherwise it stays in the pixels as before.
            if let webcam = webcamOverlay {
                let recorder = VideoCameraRecorder()
                if webcam.startFrameTap({ sample, host in recorder.append(sample, hostTime: host) }) {
                    engine.cameraRecorder = recorder
                    // Moves and resizes during the take are replayed by the editor (#425).
                    recorder.recordPlacement(frame: webcam.frame, in: rect)
                    webcam.onFrameChanged = { [weak recorder] frame in
                        recorder?.recordPlacement(frame: frame, in: rect)
                    }
                    engine.onCameraFinished = { [weak webcam] in
                        webcam?.onFrameChanged = nil
                        webcam?.stopFrameTap()
                    }
                    excludeIDs.append(CGWindowID(webcam.windowNumber))
                }
            }
        }
        let cameraWindowID = engine.cameraRecorder != nil ? webcamOverlay.map { CGWindowID($0.windowNumber) } : nil
        engine.onTelemetryStarted = { [weak self] telemetry in
            guard editable else { return }
            self?.keystrokeOverlay?.onKey = { [weak telemetry] code, mods, text in
                telemetry?.recordKey(down: true, keyCode: code, modifiers: mods, characters: text)
            }
        }

        // Start recording
        engine.startRecording(rect: rect, screen: screen, fpsOverride: fpsOverride, excludeWindowNumbers: excludeIDs,
                              editablePointer: editable, cameraWindowID: cameraWindowID, appName: output.appName)
    }

    func overlayDidRequestStopRecording(_ controller: OverlayWindowController) {
        if let engine = recordingEngine {
            engine.stopRecording()
        } else {
            // Recording mode was entered but capture never started — just dismiss
            dismissOverlays()
        }
    }

    // MARK: - Recording UI

    @objc private func stopRecording() {
        guard let engine = recordingEngine else { return }
        engine.stopRecording()
    }

    private func updateRecordingHUD(seconds: Int) {
        recordingHUDPanel?.update(elapsedSeconds: seconds)
        if let screen = recordingScreen, !(recordingHUDPanel?.userHasDragged ?? false) {
            recordingHUDPanel?.positionOnScreen(relativeTo: recordingScreenRect, screen: screen)
        }
    }

    private func enterRecordingMenuBarMode() {
        menuBarIconWasHidden = UserDefaults.standard.bool(forKey: "hideMenuBarIcon")
        if menuBarIconWasHidden {
            setMenuBarIconVisible(true)
        }
        // Replace menu with a single stop action, change icon to stop symbol
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop Recording")
            button.image?.isTemplate = true
            button.image?.size = NSSize(width: 22, height: 22)
        }
        statusItem.menu = nil
        statusItem.button?.target = self
        statusItem.button?.action = #selector(stopRecording)
        if #available(macOS 27.0, *) {
            // The normal macOS 27 icon also acts on right-click; stopping a take
            // stays left-click only, as on earlier versions.
            statusItem.button?.sendAction(on: .leftMouseUp)
        }
    }

    private func exitRecordingMenuBarMode() {
        applyNormalStatusBarIcon()
        rebuildStatusBarMenu()

        // Hide icon again if user had it hidden before recording
        if menuBarIconWasHidden {
            setMenuBarIconVisible(false)
            menuBarIconWasHidden = false
        }
    }

    private func deliverFinishedRecording(_ finalURL: URL, onStop: String, output: RecordingOutput) {
        switch onStop {
        case "finder":
            // Publish a user-visible copy while keeping the
            // original take available in the recording library.
            revealRecordingInFinder(tmpURL: finalURL, appName: output.appName, date: output.startDate)
        case "clipboard":
            copyRecordingToClipboard(url: finalURL)
        case "save":
            archiveRecording(tmpURL: finalURL, appName: output.appName, date: output.startDate)
        default:
            // Record GIF keeps the take editable and opens it ready to export a GIF.
            VideoEditorWindowController.open(url: finalURL, exportFormat: output.isGIF ? .gif : nil)
        }
    }

    /// Record GIF: encode the finished take as a looping GIF at point size.
    /// On failure the MP4 is delivered instead, so a take is never lost.
    private func convertRecordingToGIF(_ source: URL, backingScale: CGFloat, completion: @escaping (URL) -> Void) {
        let gifName = source.deletingPathExtension().lastPathComponent + ".gif"
        let gifURL = TmpScratchDirectory.makeURL(filename: gifName)
        let savedFPS = UserDefaults.standard.integer(forKey: VideoExportSettings.gifFPSKey)
        let fps = (5...30).contains(savedFPS) ? savedFPS : 15
        let job = MediaExportCoordinator.shared.start(title: gifName, status: L("Exporting..."),
            operation: { cancellation, progress in
                try await RecordingGIFConverter.convert(source: source, to: gifURL, fps: fps,
                                                        scale: 1 / max(1, backingScale),
                                                        cancellation: cancellation, progress: progress)
            }, completion: { [weak self] result in
                switch result {
                case .success:
                    completion(gifURL)
                case .failure(let error):
                    guard !(error is CancellationError) else { return }
                    self?.showFailureToast(L("Export failed") + ": " + error.localizedDescription)
                    completion(source)
                }
            })
        MediaExportProgressController.show(for: job)
    }

    /// `recordingOnStop = "save"`: publish the take into the recording folder
    /// (screenshot folder as fallback) using the recording filename template,
    /// whose `/` separators may create dated subfolders, then copy the saved
    /// file to the clipboard, like a screenshot's "Save + copy".
    private func archiveRecording(tmpURL: URL, appName: String?, date: Date) {
        let copySaved: (URL) -> Void = { [weak self] in self?.copyRecordingToClipboard(url: $0) }
        guard let directory = SaveDirectoryAccess.resolveRecordingDirectoryIfAccessible()
            ?? SaveDirectoryAccess.resolveIfAccessible() else {
            promptToSaveRecording(tmpURL: tmpURL, revealInFinder: false, onSuccess: copySaved)
            return
        }
        let destination = recordingDestination(for: tmpURL, in: directory, appName: appName, date: date)
        let access = SaveDirectoryLease(alreadyAccessing: directory)
        saveRecordingCopy(source: tmpURL, destination: destination, avoidCollisions: true, access: access,
                          revealInFinder: false, subfoldersBelow: directory,
                          onSuccess: copySaved) { [weak self] error in
            guard !(error is CancellationError) else { return }
            self?.showFailureToast(L("Save failed") + ": " + error.localizedDescription)
        }
    }

    /// Where a take is published inside the save folder: the recording
    /// filename template, whose `/` separators create subfolders, exactly as
    /// Settings previews it.
    private func recordingDestination(for tmpURL: URL, in directory: URL, appName: String?, date: Date) -> URL {
        let defaults = UserDefaults.standard
        let components = FilenameFormatter.formatRelativePath(
            template: defaults.string(forKey: FilenameFormatter.recordingUserDefaultsKey)
                ?? FilenameFormatter.defaultRecordingTemplate,
            noAppTemplate: defaults.string(forKey: FilenameFormatter.recordingNoAppUserDefaultsKey),
            appName: appName, date: date, fallback: FilenameFormatter.defaultRecordingTemplate)
        let ext = tmpURL.pathExtension.isEmpty ? "mp4" : tmpURL.pathExtension
        return directory.appendingPathComponent(components.joined(separator: "/")).appendingPathExtension(ext)
    }

    /// Copy a recording to a user-visible directory
    /// and reveal it in Finder. Used by the `recordingOnStop = "finder"`
    /// flow so the user doesn't end up staring at a deep sandbox path.
    ///
    /// Resolution order:
    ///   1. Recording save directory (if configured + bookmark still valid)
    ///   2. Same as screenshots (if configured + bookmark still valid)
    ///   3. Save panel — user picks a location explicitly
    ///
    /// On a collision at the destination, we append " (N)" to the filename
    /// so nothing gets silently overwritten.
    private func revealRecordingInFinder(tmpURL: URL, appName: String?, date: Date) {
        guard let directory = SaveDirectoryAccess.resolveRecordingDirectoryIfAccessible()
            ?? SaveDirectoryAccess.resolveIfAccessible() else {
            promptToSaveRecording(tmpURL: tmpURL)
            return
        }
        let access = SaveDirectoryLease(alreadyAccessing: directory)
        saveRecordingCopy(source: tmpURL,
            destination: recordingDestination(for: tmpURL, in: directory, appName: appName, date: date),
            avoidCollisions: true, access: access, subfoldersBelow: directory) { [weak self] error in
            guard !(error is CancellationError) else { return }
            if self?.terminationCoordinator.isWaiting != true {
                self?.promptToSaveRecording(tmpURL: tmpURL)
            } else {
                self?.showFailureToast(L("Save failed") + ": " + error.localizedDescription)
            }
        }
    }

    /// Cancelling Save leaves the original in the recording library.
    private func promptToSaveRecording(tmpURL: URL, revealInFinder: Bool = true,
                                       onSuccess: ((URL) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = tmpURL.lastPathComponent
        panel.title = L("Save Recording")
        panel.prompt = L("Save")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            self?.saveRecordingCopy(source: tmpURL, destination: destination, avoidCollisions: false,
                                   revealInFinder: revealInFinder, onSuccess: onSuccess) { [weak self] error in
                guard !(error is CancellationError) else { return }
                self?.showFailureToast(L("Save failed") + ": " + error.localizedDescription)
            }
        }
    }

    private func saveRecordingCopy(source: URL, destination: URL, avoidCollisions: Bool,
                                   access: SaveDirectoryLease? = nil, revealInFinder: Bool = true,
                                   subfoldersBelow root: URL? = nil,
                                   onSuccess: ((URL) -> Void)? = nil,
                                   onFailure: @escaping (Error) -> Void) {
        var publishedURL = destination
        let job = MediaExportCoordinator.shared.start(title: destination.lastPathComponent, status: L("Saving..."),
            operation: { cancellation, progress in
                publishedURL = try await MediaExportIO.perform {
                    try cancellation.check()
                    try ImageSaveService.createSubfolders(for: destination, below: root)
                    var selectedURL = destination
                    if avoidCollisions {
                        let base = destination.deletingPathExtension().lastPathComponent
                        let ext = destination.pathExtension
                        var counter = 2
                        while FileManager.default.fileExists(atPath: selectedURL.path), counter <= 1000 {
                            selectedURL = destination.deletingLastPathComponent()
                                .appendingPathComponent("\(base) (\(counter)).\(ext)")
                            counter += 1
                        }
                    }
                    let save = try AtomicMediaSave(destinationURL: selectedURL)
                    try save.copySource(source, checkCancellation: cancellation.check, progress: progress)
                    // Exclusive publication also protects a file created after
                    // the name check. Every failure retains the durable take.
                    try save.commit(overwritingExisting: !avoidCollisions,
                                    beforePublish: cancellation.beginPublication)
                    return selectedURL
                }
            }, completion: { result in
                withExtendedLifetime(access) {}
                switch result {
                case .success:
                    if revealInFinder { NSWorkspace.shared.activateFileViewerSelecting([publishedURL]) }
                    onSuccess?(publishedURL)
                case .failure(let error): onFailure(error)
                }
            })
        MediaExportProgressController.show(for: job)
    }

    private func copyRecordingToClipboard(url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        // Each take has a durable, unique URL. A later copy must not replace
        // the bytes behind an earlier clipboard/history reference.
        let ext = url.pathExtension.lowercased()
        let pasteURL = url
        let byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max

        if ext == "gif", byteCount <= 32_000_000, let data = try? Data(contentsOf: pasteURL) {
            // Write raw GIF data so apps can render the animation inline
            let item = NSPasteboardItem()
            item.setData(data, forType: NSPasteboard.PasteboardType("com.compuserve.gif"))
            // Also add file URL for Finder compatibility
            item.setString(pasteURL.absoluteString, forType: .fileURL)
            pasteboard.writeObjects([item])
        } else {
            // MP4: write file URL (apps like Slack/Discord accept file drops)
            pasteboard.writeObjects([pasteURL as NSURL])
        }
        playCopySound()
    }

    private func stopRecordingUI() {
        recordingHUDPanel?.close()
        recordingHUDPanel = nil
        selectionBorderOverlay?.close()
        selectionBorderOverlay = nil
        mouseHighlightOverlay?.stopMonitoring()
        mouseHighlightOverlay?.close()
        mouseHighlightOverlay = nil
        keystrokeOverlay?.stopMonitoring()
        keystrokeOverlay?.close()
        keystrokeOverlay = nil
        webcamOverlay?.stopPreview()
        webcamOverlay?.close()
        webcamOverlay = nil
        recordingEngine = nil
        recordingOverlayController = nil
        recordingScreenRect = .zero
        recordingScreen = nil
        exitRecordingMenuBarMode()
    }

    func overlayDidRequestScrollCapture(_ controller: OverlayWindowController, rect: NSRect, screen: NSScreen) {
        if !AXIsProcessTrusted() {
            dismissOverlays()
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
            let alert = NSAlert()
            alert.messageText = L("Accessibility Access Required")
            alert.informativeText = L("macshot needs Accessibility permission for scroll capture. Please grant access in System Settings, then try again.")
            alert.alertStyle = .warning
            alert.addButton(withTitle: L("Open Settings"))
            alert.addButton(withTitle: L("Cancel"))
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            return
        }

        scrollCaptureOverlayController = controller

        scrollCaptureCopyRequested = false
        let scc = ScrollCaptureController(captureRect: rect, screen: screen)
        scc.excludedWindowIDs = overlayControllers.map { $0.windowNumber }
        scrollCaptureController = scc

        // Read max height for the overlay HUD progress bar
        let maxH = UserDefaults.standard.object(forKey: "scrollMaxHeight") as? Int ?? 30000

        // Tell the triggering overlay to enter scroll capture mode
        controller.setScrollCaptureState(isActive: true, maxHeight: maxH)

        // Create live preview panel if there's space beside the capture region
        let overlayLevel = 257  // matches overlay window level
        if let previewPanel = ScrollCapturePreviewPanel(captureRect: rect, screen: screen, overlayLevel: overlayLevel) {
            previewPanel.orderFront(nil)
            scrollCapturePreviewPanel = previewPanel
        }

        scc.onStripAdded = { [weak self, weak controller] count in
            guard let self = self, let scc = self.scrollCaptureController else { return }
            controller?.updateScrollCaptureProgress(
                stripCount: count, pixelSize: scc.stitchedPixelSize,
                autoScrolling: scc.autoScrollActive)
        }
        scc.onPreviewUpdated = { [weak self] image in
            self?.scrollCapturePreviewPanel?.updatePreview(image: image)
        }
        scc.onAutoScrollStarted = { [weak self, weak controller] in
            guard let self = self, let scc = self.scrollCaptureController else { return }
            controller?.updateScrollCaptureProgress(
                stripCount: scc.stripCount, pixelSize: scc.stitchedPixelSize,
                autoScrolling: true)
        }
        scc.onSessionDone = { [weak self] finalImage in
            self?.handleScrollCaptureCompleted(finalImage: finalImage)
        }

        Task { await scc.startSession() }
    }

    func overlayDidRequestStopScrollCapture(_ controller: OverlayWindowController) {
        scrollCaptureController?.stopSession()
        // onSessionDone fires asynchronously via handleScrollCaptureCompleted
    }

    func overlayDidRequestCopyScrollCapture(_ controller: OverlayWindowController) {
        guard scrollCaptureController != nil else { return }
        scrollCaptureCopyRequested = true
        scrollCaptureController?.stopSession()
    }

    func overlayDidRequestCancelScrollCapture(_ controller: OverlayWindowController) {
        // Esc cancels scroll capture: tear down WITHOUT delivering an image
        // (cancelSession never fires onSessionDone), so nothing is saved, copied,
        // or added to history. Mirrors the Accessibility-denied teardown block.
        let captureController = scrollCaptureController
        scrollCaptureController = nil
        // Detach callbacks first so even an already-in-flight initial capture
        // cannot report completion after cancellation.
        captureController?.onStripAdded = nil
        captureController?.onPreviewUpdated = nil
        captureController?.onAutoScrollStarted = nil
        captureController?.onSessionDone = nil
        captureController?.cancelSession()
        scrollCapturePreviewPanel?.close()
        scrollCapturePreviewPanel = nil
        scrollCaptureOverlayController?.setScrollCaptureState(isActive: false)
        scrollCaptureOverlayController = nil
        dismissOverlays()
    }

    func overlayDidRequestAccessibilityPermission(_ controller: OverlayWindowController) {
        dismissOverlays()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
        let alert = NSAlert()
        alert.messageText = L("Accessibility Access Required")
        alert.informativeText = L("macshot needs Accessibility permission to snap to individual interface elements. Please grant access in System Settings, then try again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Open Settings"))
        alert.addButton(withTitle: L("Cancel"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func overlayDidRequestInputMonitoringPermission(_ controller: OverlayWindowController) {
        dismissOverlays()
        KeystrokeOverlay.requestInputMonitoringPermission()
        let alert = NSAlert()
        alert.messageText = L("Input Monitoring Required")
        alert.informativeText = L("macshot needs Input Monitoring permission to highlight mouse clicks or show keystrokes during recording. Please grant access in System Settings, then try again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Open Settings"))
        alert.addButton(withTitle: L("Cancel"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func overlayDidRequestToggleAutoScroll(_ controller: OverlayWindowController) {
        guard let scc = scrollCaptureController else { return }

        // If turning on, check Accessibility permission first
        if !scc.autoScrollActive {
            if !AXIsProcessTrusted() {
                // Cancel session without delivering a result, then dismiss overlays
                scc.cancelSession()
                scrollCaptureController = nil
                scrollCapturePreviewPanel?.close()
                scrollCapturePreviewPanel = nil
                scrollCaptureOverlayController?.setScrollCaptureState(isActive: false)
                scrollCaptureOverlayController = nil
                dismissOverlays()

                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
                AXIsProcessTrustedWithOptions(opts)
                let alert = NSAlert()
                alert.messageText = L("Accessibility Access Required")
                alert.informativeText = L("macshot needs Accessibility permission to auto-scroll other apps. Please grant access in System Settings, then try again.")
                alert.alertStyle = .warning
                alert.addButton(withTitle: L("Open Settings"))
                alert.addButton(withTitle: L("Cancel"))
                let response = alert.runModal()
                if response == .alertFirstButtonReturn {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                return
            }
        }

        scc.toggleAutoScroll()
        let autoScrolling = scc.isActive && scc.autoScrollActive
        controller.updateScrollCaptureProgress(
            stripCount: scc.stripCount, pixelSize: scc.stitchedPixelSize,
            autoScrolling: autoScrolling)
    }

    func overlayDidBeginSelection(_ controller: OverlayWindowController) {
        captureTimingTrace?.mark("user began selection")
        // The user committed to one screen. Also drop the auto-translate flag on
        // the other overlays: this mode leaves overlays open, so a still-set flag
        // there would auto-translate again if the user later drew on that screen.
        pendingTranslateOverlayMode = false
        pendingTranslateOverlayLang = nil
        for other in overlayControllers where other !== controller {
            other.clearSelection()
            other.setRemoteSelection(.zero)
            other.clearAutoTranslateOverlayMode()
        }
    }

    func overlayDidChangeSelection(_ controller: OverlayWindowController, globalRect: NSRect) {
        for other in overlayControllers where other !== controller {
            let otherOrigin = other.screen.frame.origin
            let localRect = NSRect(x: globalRect.origin.x - otherOrigin.x,
                                   y: globalRect.origin.y - otherOrigin.y,
                                   width: globalRect.width, height: globalRect.height)
            let clipped = localRect.intersection(NSRect(origin: .zero, size: other.screen.frame.size))
            other.setRemoteSelection(clipped.isEmpty ? .zero : clipped, fullRect: localRect)
        }
    }

    func overlayDidRemoteResizeSelection(_ controller: OverlayWindowController, globalRect: NSRect) {
        // Update the primary screen's actual selection
        guard let primary = overlayControllers.first(where: { $0 !== controller && $0.selectionRect.width >= 1 }) else { return }
        let primaryOrigin = primary.screen.frame.origin
        let primaryLocal = NSRect(x: globalRect.origin.x - primaryOrigin.x,
                                  y: globalRect.origin.y - primaryOrigin.y,
                                  width: globalRect.width, height: globalRect.height)
        primary.applySelection(primaryLocal)

        // Update other secondary screens (not the caller — it manages its own remoteSelectionRect during drag)
        for other in overlayControllers where other !== controller && other !== primary {
            let otherOrigin = other.screen.frame.origin
            let localRect = NSRect(x: globalRect.origin.x - otherOrigin.x,
                                   y: globalRect.origin.y - otherOrigin.y,
                                   width: globalRect.width, height: globalRect.height)
            let clipped = localRect.intersection(NSRect(origin: .zero, size: other.screen.frame.size))
            other.setRemoteSelection(clipped.isEmpty ? .zero : clipped, fullRect: localRect)
        }
    }

    func overlayDidFinishRemoteResize(_ controller: OverlayWindowController, globalRect: NSRect) {
        // Final sync after remote resize — update primary, re-sync ALL secondaries, transfer focus
        guard let primary = overlayControllers.first(where: { $0 !== controller && $0.selectionRect.width >= 1 }) else { return }
        let primaryOrigin = primary.screen.frame.origin
        let primaryLocal = NSRect(x: globalRect.origin.x - primaryOrigin.x,
                                  y: globalRect.origin.y - primaryOrigin.y,
                                  width: globalRect.width, height: globalRect.height)
        primary.applySelection(primaryLocal)
        primary.makeKey()

        // Re-sync ALL secondary screens (including the caller) from the primary's authoritative rect
        let primarySel = primary.selectionRect
        let primaryGlobal = NSRect(x: primarySel.origin.x + primaryOrigin.x,
                                   y: primarySel.origin.y + primaryOrigin.y,
                                   width: primarySel.width, height: primarySel.height)
        for other in overlayControllers where other !== primary {
            let otherOrigin = other.screen.frame.origin
            let localRect = NSRect(x: primaryGlobal.origin.x - otherOrigin.x,
                                   y: primaryGlobal.origin.y - otherOrigin.y,
                                   width: primaryGlobal.width, height: primaryGlobal.height)
            let clipped = localRect.intersection(NSRect(origin: .zero, size: other.screen.frame.size))
            other.setRemoteSelection(clipped.isEmpty ? .zero : clipped, fullRect: localRect)
        }
    }

    func overlayCrossScreenImage(_ controller: OverlayWindowController) -> NSImage? {
        let others = overlayControllers.filter { $0 !== controller && $0.remoteSelectionRect.width >= 1 && $0.remoteSelectionRect.height >= 1 }
        guard !others.isEmpty else { return nil }
        return stitchCrossScreenCapture(primary: controller, others: others)
    }

    func overlayDidChangeSnapMode(_ controller: OverlayWindowController) {
        // Notify all other overlays to redraw (for multi-monitor setups)
        // When snap mode changes via Tab, all overlays need to update their helper text.
        for other in overlayControllers where other !== controller {
            other.refreshSnapMode()
        }
    }

    private func handleScrollCaptureCompleted(finalImage: NSImage?) {
        scrollCapturePreviewPanel?.close()
        scrollCapturePreviewPanel = nil
        scrollCaptureOverlayController?.setScrollCaptureState(isActive: false)
        scrollCaptureOverlayController = nil
        scrollCaptureController = nil
        let copyRequested = scrollCaptureCopyRequested
        scrollCaptureCopyRequested = false

        dismissOverlays()

        guard let image = finalImage else { return }

        let entryID = ScreenshotHistory.shared.add(image: image)
        let delivery = QuickCaptureMode.current.scrollCaptureDelivery(copyRequested: copyRequested)
        if delivery.copyImage {
            ImageEncoder.copyToClipboard(image)
        }
        if delivery.save {
            saveImageToConfiguredFolder(image, copyPathToClipboard: delivery.copyPath)
        }
        playCopySound()
        showFloatingThumbnail(image: image)

        if UserDefaults.standard.bool(forKey: "quickCaptureOpenEditor") {
            DetachedEditorWindowController.open(image: image, historyEntryID: entryID, disableBeautify: true)
        }
    }

}

// MARK: - PinWindowControllerDelegate

extension AppDelegate: PinWindowControllerDelegate {
    func pinWindowDidClose(_ controller: PinWindowController) {
        pinControllers.removeAll { $0 === controller }
    }
}

// MARK: - Menu validation

extension AppDelegate: NSMenuItemValidation {
    /// ⌘O would open a panel underneath a capture overlay; the overlay owns
    /// the keyboard until the capture ends.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openImageFromMenu) {
            return overlayControllers.isEmpty
        }
        return true
    }
}

// MARK: - NSMenuDelegate (status bar menu + Recent Captures submenu)

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        // Only for the main status-bar menu (the history submenu rebuilds via
        // menuNeedsUpdate). Dismiss any active modal before the menu shows, and
        // pre-warm ScreenCaptureKit content while the user browses.
        guard menu === statusBarMenu else { return }
        if isReadyForScreenCapture {
            ScreenCaptureManager.prewarm()
        }
        if let modalWin = NSApp.modalWindow {
            NSApp.stopModal()
            modalWin.close()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Only rebuild the history submenu, not the main status bar menu
        guard menu === historyMenu else { return }

        menu.removeAllItems()

        let entries = ScreenshotHistory.shared.entries
        if entries.isEmpty {
            let emptyItem = NSMenuItem(title: L("No recent captures"), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        for (i, entry) in entries.enumerated() {
            let title = "\(entry.pixelWidth) \u{00D7} \(entry.pixelHeight)  ·  \(entry.timeAgoString)"
            let item = NSMenuItem(title: title, action: #selector(copyHistoryEntry(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.image = ScreenshotHistory.shared.loadThumbnail(for: entry)
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let clearItem = NSMenuItem(title: L("Clear History"), action: #selector(clearHistory), keyEquivalent: "")
        clearItem.target = self
        clearItem.tag = 9000
        menu.addItem(clearItem)
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        let index = sender.tag
        let entries = ScreenshotHistory.shared.entries
        guard index >= 0, index < entries.count else { return }
        let entry = entries[index]
        guard let image = ScreenshotHistory.shared.loadImage(for: entry) else { return }

        ImageEncoder.copyToClipboard(image)
        showFloatingThumbnail(image: image, historyEntryID: entry.id)

        let soundEnabled = UserDefaults.standard.object(forKey: "playCopySound") as? Bool ?? true
        if soundEnabled {
            CaptureSound.shared.play()
        }
    }

    @objc private func clearHistory() {
        confirmClearHistory()
    }

    private func clearHistorySilently() {
        ScreenshotHistory.shared.clear()
    }

    /// Show a confirmation dialog before clearing all history. Reused by history panel trash button.
    func confirmClearHistory() {
        let alert = NSAlert()
        alert.messageText = L("Clear History?")
        alert.informativeText = L("This will permanently delete all screenshots from history.")
        alert.addButton(withTitle: L("Clear All"))
        alert.addButton(withTitle: L("Cancel"))
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenshotHistory.shared.clear()
        }
    }
}
