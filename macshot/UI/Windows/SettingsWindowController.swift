import Cocoa
import Carbon
import ServiceManagement
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Settings window that intercepts Cmd+Q to close itself instead of quitting the app.
private class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if KeyboardShortcutMatcher.matches(event, character: "q", modifiers: .command) {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {

    // MARK: - Toolbar tab definitions
    private struct TabDef {
        let id: String
        let label: String
        let symbolName: String
        let legacyImageName: String  // fallback for older macOS if needed
    }
    private static var tabDefs: [TabDef] {
        var tabs: [TabDef] = [
            TabDef(id: "general",   label: "General",   symbolName: "gearshape",                 legacyImageName: NSImage.preferencesGeneralName),
            TabDef(id: "capture",   label: "Capture",   symbolName: "camera.viewfinder",         legacyImageName: NSImage.preferencesGeneralName),
            TabDef(id: "shortcuts", label: "Shortcuts", symbolName: "keyboard",                  legacyImageName: NSImage.preferencesGeneralName),
            TabDef(id: "tools",     label: "Tools",     symbolName: "paintbrush",                legacyImageName: NSImage.preferencesGeneralName),
            TabDef(id: "recording", label: "Recording", symbolName: "record.circle",             legacyImageName: NSImage.preferencesGeneralName),
        ]
        #if !OFFLINE
        tabs.append(TabDef(id: "uploads", label: "Uploads", symbolName: "icloud.and.arrow.up", legacyImageName: NSImage.preferencesGeneralName))
        #endif
        tabs.append(TabDef(id: "about", label: "About", symbolName: "info.circle", legacyImageName: NSImage.preferencesGeneralName))
        return tabs
    }

    private var tabContentContainer: NSView!
    private var tabContentViews: [String: NSView] = [:]
    private var currentTabID: String = "general"


    private var hotkeyFields: [HotkeyManager.HotkeySlot: NSTextField] = [:]
    private var hotkeyButtons: [HotkeyManager.HotkeySlot: NSButton] = [:]
    private var recordingSlot: HotkeyManager.HotkeySlot?
    private var commandShortcutFields: [EditorCommandShortcutManager.Action: NSTextField] = [:]
    private var commandShortcutButtons: [EditorCommandShortcutManager.Action: NSButton] = [:]
    private var recordingCommandAction: EditorCommandShortcutManager.Action?
    private var toolShortcutFields: [ToolShortcutManager.Action: NSTextField] = [:]
    private var toolShortcutButtons: [ToolShortcutManager.Action: NSButton] = [:]
    private var showToolShortcutsInTooltipsCheckbox: NSButton!
    private var recordingToolAction: ToolShortcutManager.Action?
    private var savePathField: NSTextField!
    private var saveActionPopup: NSPopUpButton!
    private var copyPathAfterSaveCheckbox: NSButton!
    private var ocrActionPopup: NSPopUpButton!
    private var pinPlacementPopup: NSPopUpButton!
    private var copySoundCheckbox: NSButton!
    private let soundVolumeSlider = NSSlider()
    private let soundVolumeLabel = NSTextField(labelWithString: "")
    // rememberSelectionCheckbox removed — selection is always saved for "Capture Last Area"
    private var rememberToolCheckbox: NSButton!
    private var startCapturesInMoveModeCheckbox: NSButton!
    private var thumbnailCheckbox: NSButton!
    private var thumbnailAutoDismissStepper: NSStepper!
    private var thumbnailAutoDismissField: NSTextField!
    private var thumbnailStackingPopup: NSPopUpButton!
    private var thumbnailClickActionPopup: NSPopUpButton!
    private var thumbnailEditBehaviorPopup: NSPopUpButton!
    private var thumbnailCornerPopup: NSPopUpButton!
    private var thumbnailLetterboxCheckbox: NSButton!
    private var historyUnlimitedCheckbox: NSButton!
    private var historyOrderByLastEditCheckbox: NSButton!
    private var thumbnailScaleLabel: NSTextField!
    private var launchAtLoginCheckbox: NSButton!
    private var hideMenuBarIconCheckbox: NSButton!
    private var menuBarIconModePopup: NSPopUpButton!
    private var menuBarIconPresetPopup: NSPopUpButton!
    private var menuBarIconSymbolField: NSTextField!

    /// Curated SF Symbol quick-picks for the menu bar icon. Free text is still allowed.
    private static let menuBarIconPresetSymbols = [
        "camera.viewfinder", "camera", "camera.fill", "camera.aperture",
        "viewfinder", "crop", "crop.rotate", "scissors",
        "rectangle.dashed", "square.dashed", "photo", "record.circle",
    ]
    private var historySizeField: NSTextField!
    private var historySizeStepper: NSStepper!
    private var snapGuidesCheckbox: NSButton!
    private var boundarySnapCheckbox: NSButton!
    private var browserElementSnapCheckbox: NSButton!
    private var captureCursorCheckbox: NSButton!
    private var overlayPointerDisplayOnlyCheckbox: NSButton!
    private var doubleClickToCopyCheckbox: NSButton!
    private var hideCaptureInstructionsCheckbox: NSButton!
    private var disableSelectionShadowCheckbox: NSButton!
    private var filenameTemplateField: NSTextField!
    private var filenameTemplatePreview: NSTextField!
    private var recordingFilenameTemplateField: NSTextField!
    private var recordingFilenameTemplatePreview: NSTextField!
    private var autoUpdateCheckbox: NSButton!
    private var betaUpdateCheckbox: NSButton!
    private var accentColorWell: NSColorWell!
    private var iconColorWell: NSColorWell!
    private var bgColorWell: NSColorWell!
    private var presetColorStack: NSStackView?
    private weak var presetColorAddButton: NSButton?
    private var themePresetPopup: NSPopUpButton!
    private var hudAppearancePopup: NSPopUpButton!
    private var quickModePopup: NSPopUpButton!
    private var quickCaptureOpenEditorCheckbox: NSButton!
    private var openEditorAfterSelectionCheckbox: NSButton!
    private var closeEditorAfterCopyCheckbox: NSButton!
    private var imageFormatPopup: NSPopUpButton!
    private var clipboardFormatCheckbox: NSButton!
    private var qualitySlider: NSSlider!
    private var qualityLabel: NSTextField!
    private var qualityRowLabel: NSTextField!
    private var downscaleRetinaCheckbox: NSButton!
    private var captureMenuOrder: [CaptureMenuItemID] = []
    private var captureMenuOrderRowsStack: NSStackView?
    // embedColorProfileCheckbox removed — native color profile is always embedded
    private var localMonitor: Any?
    #if !OFFLINE
    private var imgbbKeyField: NSTextField!
    private weak var uploadsStack: NSStackView?
    private var providerPopup: NSPopUpButton!
    private var gdriveSignInBtn: NSButton!
    private var gdriveStatusLabel: NSTextField!
    private var gdriveFolderField: NSTextField!
    // S3 tab controls
    private var s3EndpointField: NSTextField!
    private var s3RegionField: NSTextField!
    private var s3BucketField: NSTextField!
    private var s3AccessKeyField: NSTextField!
    private var s3SecretKeyField: NSSecureTextField!
    private var s3PublicURLField: NSTextField!
    private var s3PathPrefixField: NSTextField!
    private var s3PublicReadCheckbox: NSButton!
    private var s3TestBtn: NSButton!
    private var s3StatusLabel: NSTextField!
    #endif
    // Recording tab controls
    private var recordingFPSPopup: NSPopUpButton!
    private var recordingOnStopPopup: NSPopUpButton!
    private var recSavePathField: NSTextField!
    // Webcam controls
    private var webcamPositionPopup: NSPopUpButton!
    private var webcamSizeSlider: NSSlider!
    private var webcamSizeLabel: NSTextField!
    private var webcamShapePopup: NSPopUpButton!
    private var webcamSnapCheckbox: NSButton!
    // Scroll capture controls
    private var scrollAutoScrollCheckbox: NSButton!
    private var scrollSpeedPopup: NSPopUpButton!
    private var scrollMaxHeightField: NSTextField!
    private var scrollMaxHeightStepper: NSStepper!
    private var scrollFrozenDetectionCheckbox: NSButton!
    private var languagePopup: NSPopUpButton!

    var onHotkeyChanged: (() -> Void)?
    var onEditorCommandShortcutChanged: (() -> Void)?

    init() {
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(BuildVariant.displayName) \(L("Settings"))"
        window.center()
        window.isReleasedWhenClosed = false
        // Window is non-resizable (no .resizable in styleMask), so content size
        // is locked. We also set the content size explicitly after the toolbar
        // is installed (in setupUI) to override NSToolbar's auto-sizing.
        super.init(window: window)
        window.delegate = self
        setupUI()
        loadSettings()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Top-level layout

    private func setupUI() {
        guard let window = window, let cv = window.contentView else { return }

        // Toolbar (preference style — icon + label, Shottr-like)
        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        if #available(macOS 11.0, *) {
            window.toolbarStyle = .preference
        }
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier("general")
        // Re-apply content size after toolbar install, since NSToolbar can
        // resize the window to fit its items.
        //
        // Width went from 560 → 620 to accommodate longer translated
        // strings (issue #130 — Polish "Szybkie przechwycenie:" + the
        // "Automatycznie zamazuj dane wrażliwe" checkbox both overflowed
        // the old layout). The extra 60pt flows evenly across the two
        // toggle-grid columns so Polish/German/Dutch labels fit on one
        // line instead of wrapping.
        window.setContentSize(NSSize(width: 620, height: 520))

        // Build all tab content views up front (preserves existing behavior — nothing lazy-created)
        tabContentViews["general"]   = makeGeneralTabView()
        tabContentViews["capture"]   = makeCaptureTabView()
        tabContentViews["shortcuts"] = makeShortcutsTabView()
        tabContentViews["tools"]     = makeToolsTabView()
        tabContentViews["recording"] = makeRecordingTabView()
        #if !OFFLINE
        tabContentViews["uploads"] = makeUploadsTabView()
        #endif
        tabContentViews["about"]     = makeAboutTabView()

        // Container that swaps content views
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        tabContentContainer = container

        // Footer separator
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        // Footer labels
        let madeBy = NSTextField(labelWithString: "\(L("Made by")) sw33tLie")
        madeBy.font = NSFont.systemFont(ofSize: 11)
        madeBy.textColor = .secondaryLabelColor
        madeBy.translatesAutoresizingMaskIntoConstraints = false

        let linkBtn = NSButton(title: "github.com/sw33tLie/macshot", target: self, action: #selector(openGitHub))
        linkBtn.bezelStyle = .inline
        linkBtn.isBordered = false
        linkBtn.font = NSFont.systemFont(ofSize: 11)
        linkBtn.attributedTitle = NSAttributedString(string: "github.com/sw33tLie/macshot", attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        linkBtn.translatesAutoresizingMaskIntoConstraints = false

        let footerStack = NSStackView(views: [madeBy, NSView(), linkBtn])
        footerStack.orientation = .horizontal
        footerStack.spacing = 0
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        cv.addSubview(container)
        cv.addSubview(sep)
        cv.addSubview(footerStack)

        NSLayoutConstraint.activate([
            // Content container fills above the footer
            container.topAnchor.constraint(equalTo: cv.topAnchor),
            container.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: sep.topAnchor),

            // Footer separator
            sep.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -6),
            sep.heightAnchor.constraint(equalToConstant: 1),

            // Footer
            footerStack.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 20),
            footerStack.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -20),
            footerStack.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -8),
            footerStack.heightAnchor.constraint(equalToConstant: 20),
        ])

        // Show initial tab
        showTab(id: "general")
    }

    private func showTab(id: String) {
        guard let container = tabContentContainer, let view = tabContentViews[id] else { return }
        // Remove existing content
        for sub in container.subviews { sub.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        currentTabID = id
        window?.title = "\(BuildVariant.displayName) \(L("Settings")) · \(L(Self.tabDefs.first(where: { $0.id == id })?.label ?? ""))"
        #if !OFFLINE
        if id == "uploads" {
            reloadUploadsTab()
        }
        #endif
    }

    @objc private func toolbarTabSelected(_ sender: NSToolbarItem) {
        showTab(id: sender.itemIdentifier.rawValue)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return Self.tabDefs.map { NSToolbarItem.Identifier($0.id) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let def = Self.tabDefs.first(where: { $0.id == itemIdentifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = L(def.label)
        item.paletteLabel = L(def.label)
        if #available(macOS 11.0, *) {
            item.image = NSImage(systemSymbolName: def.symbolName, accessibilityDescription: def.label)
        } else {
            item.image = NSImage(named: def.legacyImageName)
        }
        item.target = self
        item.action = #selector(toolbarTabSelected(_:))
        return item
    }

    // MARK: - General Tab

    /// NSStackView subclass with flipped coordinates so content pins to the top
    /// of its scroll view (default AppKit origin is bottom-left, which would
    /// push short content to the bottom of a tall clip view).
    private final class FlippedStackView: NSStackView {
        override var isFlipped: Bool { true }
    }

    /// Small SF Symbol icon that reports hover enter/exit via callback. Used for
    /// hover-to-show info popovers next to settings controls.
    fileprivate final class HoverPopoverIconView: NSImageView {
        /// Called with (the view, true) on hover enter and (view, false) on exit.
        var onHover: ((NSView, Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        init(image: NSImage?, tintColor: NSColor, toolTip: String?) {
            super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
            self.image = image
            self.contentTintColor = tintColor
            self.toolTip = toolTip
            self.imageScaling = .scaleProportionallyDown
            self.translatesAutoresizingMaskIntoConstraints = false
            self.widthAnchor.constraint(equalToConstant: 16).isActive = true
            self.heightAnchor.constraint(equalToConstant: 16).isActive = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea { removeTrackingArea(existing) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) { onHover?(self, true) }
        override func mouseExited(with event: NSEvent)  { onHover?(self, false) }
    }

    /// Creates a scrollable vertical stack matching the layout used by all settings tabs.
    private func makeSettingsScrollStack() -> (NSScrollView, NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let stack = FlippedStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        return (scroll, stack)
    }

    /// Finalizes a settings tab by wiring the stack into the scroll view.
    private func finalizeSettingsStack(scroll: NSScrollView, stack: NSStackView) {
        let clipView = scroll.contentView
        scroll.documentView = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clipView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            // no bottom constraint — stack grows to fit content, scroll handles overflow
        ])
    }

    private func makeGeneralTabView() -> NSView {
        let (scroll, stack) = makeSettingsScrollStack()

        // ── Language ──────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Language")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        languagePopup = NSPopUpButton()
        for lang in LanguageManager.availableLanguages {
            languagePopup.addItem(withTitle: lang.name)
        }
        let currentLang = LanguageManager.shared.currentLanguage
        if let idx = LanguageManager.availableLanguages.firstIndex(where: { $0.code == currentLang }) {
            languagePopup.selectItem(at: idx)
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))

        stack.addArrangedSubview(labeledRow(L("Language:"), controls: [languagePopup]))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let langNote = NSTextField(wrappingLabelWithString: L("Restart the app to fully apply the new language."))
        langNote.font = NSFont.systemFont(ofSize: 10)
        langNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(langNote))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Application ──────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Application")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        launchAtLoginCheckbox = NSButton(checkboxWithTitle: L("Launch at login"), target: self, action: #selector(launchAtLoginChanged(_:)))
        stack.addArrangedSubview(indented(launchAtLoginCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        hideMenuBarIconCheckbox = NSButton(checkboxWithTitle: L("Hide menu bar icon"), target: self, action: #selector(hideMenuBarIconChanged(_:)))
        stack.addArrangedSubview(indented(hideMenuBarIconCheckbox))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let hideNote = NSTextField(wrappingLabelWithString: L("Hotkeys still work. To show the icon again, re-launch macshot."))
        hideNote.font = NSFont.systemFont(ofSize: 10)
        hideNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(hideNote))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        // Menu bar icon: keep the bundled icon or pick any SF Symbol.
        menuBarIconModePopup = NSPopUpButton()
        menuBarIconModePopup.addItem(withTitle: L("Default"))
        menuBarIconModePopup.addItem(withTitle: L("Custom symbol"))
        menuBarIconModePopup.target = self
        menuBarIconModePopup.action = #selector(menuBarIconModeChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Menu bar icon:"), controls: [menuBarIconModePopup]))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        menuBarIconSymbolField = NSTextField()
        menuBarIconSymbolField.placeholderString = "camera.viewfinder"
        menuBarIconSymbolField.translatesAutoresizingMaskIntoConstraints = false
        menuBarIconSymbolField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        menuBarIconSymbolField.target = self
        menuBarIconSymbolField.action = #selector(menuBarIconSymbolChanged(_:))
        menuBarIconSymbolField.delegate = self

        // Pull-down quick-picker: index 0 is the "Presets" label, symbols follow.
        menuBarIconPresetPopup = NSPopUpButton(frame: .zero, pullsDown: true)
        menuBarIconPresetPopup.addItem(withTitle: L("Presets"))
        for symbol in Self.menuBarIconPresetSymbols {
            menuBarIconPresetPopup.addItem(withTitle: symbol)
        }
        menuBarIconPresetPopup.target = self
        menuBarIconPresetPopup.action = #selector(menuBarIconPresetChanged(_:))

        let iconSymbolRow = NSStackView(views: [menuBarIconSymbolField, menuBarIconPresetPopup])
        iconSymbolRow.orientation = .horizontal
        iconSymbolRow.spacing = 8
        iconSymbolRow.alignment = .centerY
        stack.addArrangedSubview(indented(iconSymbolRow))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let iconNote = NSTextField(wrappingLabelWithString: L("Enter any SF Symbol name (e.g. camera.fill) or pick a preset. Browse names in Apple's SF Symbols app. Invalid names fall back to the default icon."))
        iconNote.font = NSFont.systemFont(ofSize: 10)
        iconNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(iconNote))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        let urlSchemeCheckbox = NSButton(checkboxWithTitle: L("Enable macshot:// URL scheme"), target: self, action: #selector(urlSchemeChanged(_:)))
        urlSchemeCheckbox.state = (UserDefaults.standard.object(forKey: "urlSchemeEnabled") as? Bool ?? true) ? .on : .off

        let urlSchemeInfoIcon = HoverPopoverIconView(
            image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: L("URL scheme info")),
            tintColor: .secondaryLabelColor,
            toolTip: L("Show supported URL scheme commands")
        )
        urlSchemeInfoIcon.onHover = { [weak self] sourceView, shown in
            if shown { self?.showURLSchemeInfoPopover(near: sourceView) }
            // On exit, do nothing — the popover is .transient, so clicking
            // anywhere outside it closes it. This lets the user move into the
            // popover to read/copy without it vanishing.
        }

        let urlSchemeRow = NSStackView(views: [urlSchemeCheckbox, urlSchemeInfoIcon])
        urlSchemeRow.orientation = .horizontal
        urlSchemeRow.spacing = 4
        urlSchemeRow.alignment = .centerY
        stack.addArrangedSubview(indented(urlSchemeRow))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        autoUpdateCheckbox = NSButton(checkboxWithTitle: L("Check for updates automatically"), target: self, action: #selector(autoUpdateChanged(_:)))
        stack.addArrangedSubview(indented(autoUpdateCheckbox))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        betaUpdateCheckbox = NSButton(checkboxWithTitle: L("Check for beta updates"), target: self, action: #selector(betaUpdateChanged(_:)))
        stack.addArrangedSubview(indented(betaUpdateCheckbox))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Appearance ───────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Appearance")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        hudAppearancePopup = NSPopUpButton()
        for mode in HUDAppearance.allCases {
            hudAppearancePopup.addItem(withTitle: mode.settingsTitle)
        }
        hudAppearancePopup.target = self
        hudAppearancePopup.action = #selector(hudAppearanceChanged(_:))
        if let index = HUDAppearance.allCases.firstIndex(of: HUDAppearance.current) {
            hudAppearancePopup.selectItem(at: index)
        }
        stack.addArrangedSubview(labeledRow(L("Toolbar appearance:"), controls: [hudAppearancePopup]))
        stack.setCustomSpacing(12, after: stack.arrangedSubviews.last!)

        // Theme preset dropdown
        themePresetPopup = NSPopUpButton()
        for preset in ThemePreset.all {
            themePresetPopup.addItem(withTitle: L(preset.name))
        }
        themePresetPopup.addItem(withTitle: L("Custom"))
        themePresetPopup.target = self
        themePresetPopup.action = #selector(themePresetChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Theme:"), controls: [themePresetPopup]))
        stack.setCustomSpacing(12, after: stack.arrangedSubviews.last!)

        // Three color wells in a single row with labels underneath
        accentColorWell = NSColorWell(frame: NSRect(x: 0, y: 0, width: 44, height: 32))
        accentColorWell.color = ToolbarLayout.accentColor
        accentColorWell.target = self
        accentColorWell.action = #selector(accentColorChanged(_:))

        iconColorWell = NSColorWell(frame: NSRect(x: 0, y: 0, width: 44, height: 32))
        iconColorWell.color = ToolbarLayout.storedIconColor
        iconColorWell.target = self
        iconColorWell.action = #selector(iconColorChanged(_:))

        bgColorWell = NSColorWell(frame: NSRect(x: 0, y: 0, width: 44, height: 32))
        bgColorWell.color = ToolbarLayout.storedBgColor
        bgColorWell.target = self
        bgColorWell.action = #selector(bgColorChanged(_:))

        let accentCol = makeColorColumn(well: accentColorWell, caption: L("Accent"))
        let iconCol   = makeColorColumn(well: iconColorWell,   caption: L("Icon"))
        let bgCol     = makeColorColumn(well: bgColorWell,     caption: L("Background"))

        let colorsRow = NSStackView(views: [accentCol, iconCol, bgCol])
        colorsRow.orientation = .horizontal
        colorsRow.alignment = .top
        colorsRow.spacing = 20
        stack.addArrangedSubview(indented(colorsRow))
        updateThemeColorWellsEnabled()
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // Sync preset popup to current colors
        updateThemePresetSelection()

        // ── Settings Backup ──────────────────────────────────
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(sectionHeader(L("Settings Backup")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let exportBtn = NSButton(title: L("Export Settings…"), target: self, action: #selector(exportSettingsClicked(_:)))
        exportBtn.bezelStyle = .rounded
        let importBtn = NSButton(title: L("Import Settings…"), target: self, action: #selector(importSettingsClicked(_:)))
        importBtn.bezelStyle = .rounded

        let backupButtonsRow = NSStackView(views: [exportBtn, importBtn])
        backupButtonsRow.orientation = .horizontal
        backupButtonsRow.spacing = 8
        backupButtonsRow.alignment = .centerY
        stack.addArrangedSubview(indented(backupButtonsRow))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        let backupNote = NSTextField(wrappingLabelWithString: L("Export your preferences to a file to move them to another Mac or a clean install. Upload credentials, your save folder, and screenshot history are not included. Settings are stored inside macshot's app container."))
        backupNote.font = NSFont.systemFont(ofSize: 10)
        backupNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(backupNote))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        let revealSettingsBtn = NSButton(title: L("Reveal Settings File in Finder"), target: self, action: #selector(revealSettingsFileClicked(_:)))
        revealSettingsBtn.bezelStyle = .inline
        revealSettingsBtn.controlSize = .small
        stack.addArrangedSubview(indented(revealSettingsBtn))

        finalizeSettingsStack(scroll: scroll, stack: stack)
        return scroll
    }

    // MARK: - Settings Backup actions

    @objc private func exportSettingsClicked(_ sender: NSButton) {
        guard let window = window else { return }
        let result: SettingsPortability.ExportResult
        do {
            result = try SettingsPortability.exportData()
        } catch {
            presentBackupError(error, title: L("Export failed"))
            return
        }

        let panel = NSSavePanel()
        panel.title = L("Export Settings")
        panel.nameFieldStringValue = SettingsPortability.suggestedExportFilename()
        panel.allowedContentTypes = [.json]
        panel.isExtensionHidden = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try result.data.write(to: url)
                if !result.skippedLargeKeys.isEmpty {
                    let message: String
                    if result.skippedLargeKeys == ["beautifyCustomBgImageData"] {
                        message = L("Your custom Beautify background image was too large to include. Everything else was saved.")
                    } else {
                        message = L("A few large items were too big to include. Everything else was saved.")
                    }
                    self?.presentBackupInfo(title: L("Settings exported"), message: message)
                }
            } catch {
                self?.presentBackupError(error, title: L("Export failed"))
            }
        }
    }

    @objc private func importSettingsClicked(_ sender: NSButton) {
        guard let window = window else { return }
        let panel = NSOpenPanel()
        panel.title = L("Import Settings")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.confirmAndImport(from: url)
        }
    }

    private func confirmAndImport(from url: URL) {
        guard let window = window else { return }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            presentBackupError(error, title: L("Import failed"))
            return
        }

        let confirm = NSAlert()
        confirm.messageText = L("Replace your current settings?")
        confirm.informativeText = L("Importing will replace your current preferences with the ones in this file. Your save folder, upload credentials, and screenshot history are kept. This cannot be undone.")
        confirm.addButton(withTitle: L("Import"))
        confirm.addButton(withTitle: L("Cancel"))
        confirm.alertStyle = .warning
        confirm.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.performImport(data)
        }
    }

    private func performImport(_ data: Data) {
        let result: SettingsPortability.ImportResult
        do {
            result = try SettingsPortability.importData(data)
        } catch {
            presentBackupError(error, title: L("Import failed"))
            return
        }

        // Re-apply the cheap live side-effects immediately; everything else takes effect on relaunch.
        (NSApp.delegate as? AppDelegate)?.reapplySettingsAfterImport()

        // Rebuild this window's controls so the visible tabs reflect the imported values.
        rebuildAllTabsAfterImport()

        let alert = NSAlert()
        alert.messageText = L("Settings imported")
        alert.informativeText = String(format: L("%d settings were applied. Relaunch macshot to apply all changes."), result.appliedCount)
        alert.addButton(withTitle: L("Relaunch Now"))
        alert.addButton(withTitle: L("Later"))
        guard let window = window else { return }
        alert.beginSheetModal(for: window) { resp in
            guard resp == .alertFirstButtonReturn else { return }
            AppDelegate.relaunchApp()
        }
    }

    private func rebuildAllTabsAfterImport() {
        let previouslySelected = currentTabID
        tabContentViews.removeAll()
        tabContentViews["general"] = makeGeneralTabView()
        tabContentViews["capture"] = makeCaptureTabView()
        tabContentViews["shortcuts"] = makeShortcutsTabView()
        tabContentViews["tools"] = makeToolsTabView()
        tabContentViews["recording"] = makeRecordingTabView()
        #if !OFFLINE
        tabContentViews["uploads"] = makeUploadsTabView()
        #endif
        tabContentViews["about"] = makeAboutTabView()
        showTab(id: previouslySelected)
    }

    @objc private func revealSettingsFileClicked(_ sender: NSButton) {
        let prefsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Preferences", isDirectory: true)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sw33tlie.macshot.macshot"
        let plist = prefsDir.appendingPathComponent("\(bundleID).plist")
        if FileManager.default.fileExists(atPath: plist.path) {
            NSWorkspace.shared.activateFileViewerSelecting([plist])
        } else {
            NSWorkspace.shared.open(prefsDir)
        }
    }

    private func presentBackupError(_ error: Error, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("OK"))
        if let window = window { alert.beginSheetModal(for: window, completionHandler: nil) }
        else { alert.runModal() }
    }

    private func presentBackupInfo(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L("OK"))
        if let window = window { alert.beginSheetModal(for: window, completionHandler: nil) }
        else { alert.runModal() }
    }

    // MARK: - Capture Tab

    private func makeCaptureTabView() -> NSView {
        let (scroll, stack) = makeSettingsScrollStack()

        // ── Capture ──────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Capture")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        // Enter key action
        quickModePopup = NSPopUpButton()
        for mode in QuickCaptureMode.settingsOrder {
            quickModePopup.addItem(withTitle: mode.title)
            quickModePopup.lastItem?.representedObject = mode.rawValue
        }
        quickModePopup.target = self
        quickModePopup.action = #selector(quickModeChanged(_:))

        stack.addArrangedSubview(labeledRow(L("Enter / Quick Capture:"), controls: [quickModePopup]))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        quickCaptureOpenEditorCheckbox = NSButton(checkboxWithTitle: L("Also open in Editor"), target: self, action: #selector(quickCaptureOpenEditorChanged(_:)))
        stack.addArrangedSubview(indented(quickCaptureOpenEditorCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        closeEditorAfterCopyCheckbox = NSButton(checkboxWithTitle: L("Close editor after copying"), target: self, action: #selector(closeEditorAfterCopyChanged(_:)))
        stack.addArrangedSubview(indented(closeEditorAfterCopyCheckbox))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Where pins from the capture overlay open
        pinPlacementPopup = NSPopUpButton()
        for placement in PinPlacement.allCases {
            pinPlacementPopup.addItem(withTitle: placement.title)
            pinPlacementPopup.lastItem?.representedObject = placement.rawValue
        }
        pinPlacementPopup.target = self
        pinPlacementPopup.action = #selector(pinPlacementChanged(_:))

        stack.addArrangedSubview(labeledRow(L("Pin position:"), controls: [pinPlacementPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // OCR & QR action dropdown
        ocrActionPopup = NSPopUpButton()
        ocrActionPopup.addItems(withTitles: [
            L("Show window + copy to clipboard"),
            L("Show window only"),
            L("Copy to clipboard only"),
        ])
        ocrActionPopup.target = self
        ocrActionPopup.action = #selector(ocrActionChanged(_:))

        stack.addArrangedSubview(labeledRow(L("OCR & QR Capture:"), controls: [ocrActionPopup]))
        stack.setCustomSpacing(12, after: stack.arrangedSubviews.last!)

        // Checkboxes
        openEditorAfterSelectionCheckbox = NSButton(checkboxWithTitle: L("Open in Editor right after selection"), target: self, action: #selector(openEditorAfterSelectionChanged(_:)))
        copySoundCheckbox = NSButton(checkboxWithTitle: L("Play sound on capture"), target: self, action: #selector(copySoundChanged(_:)))
        rememberToolCheckbox = NSButton(checkboxWithTitle: L("Remember last selected tool"), target: self, action: #selector(rememberToolChanged(_:)))
        startCapturesInMoveModeCheckbox = NSButton(checkboxWithTitle: L("Start captures in move mode"), target: self, action: #selector(startCapturesInMoveModeChanged(_:)))
        thumbnailCheckbox = NSButton(checkboxWithTitle: L("Show floating thumbnail after capture"), target: self, action: #selector(thumbnailChanged(_:)))
        snapGuidesCheckbox = NSButton(checkboxWithTitle: L("Show snap alignment guides"), target: self, action: #selector(snapGuidesChanged(_:)))
        boundarySnapCheckbox = NSButton(checkboxWithTitle: L("Snap selection edges to image boundaries"), target: self, action: #selector(boundarySnapChanged(_:)))
        browserElementSnapCheckbox = NSButton(
            checkboxWithTitle: L("Enhance browser and Electron element snapping"),
            target: self,
            action: #selector(browserElementSnapChanged(_:)))
        captureCursorCheckbox = NSButton(checkboxWithTitle: L("Capture mouse cursor in screenshot"), target: self, action: #selector(captureCursorChanged(_:)))
        overlayPointerDisplayOnlyCheckbox = NSButton(
            checkboxWithTitle: L("Show capture overlay only on the display under the pointer"),
            target: self,
            action: #selector(overlayPointerDisplayOnlyChanged(_:)))
        doubleClickToCopyCheckbox = NSButton(checkboxWithTitle: L("Double-click selection to copy"), target: self, action: #selector(doubleClickToCopyChanged(_:)))
        hideCaptureInstructionsCheckbox = NSButton(checkboxWithTitle: L("Hide capture instructions"), target: self, action: #selector(hideCaptureInstructionsChanged(_:)))
        disableSelectionShadowCheckbox = NSButton(checkboxWithTitle: L("Disable shadow outside selection"), target: self, action: #selector(disableSelectionShadowChanged(_:)))
        filenameTemplateField = NSTextField()
        filenameTemplateField.placeholderString = FilenameFormatter.defaultTemplate
        filenameTemplateField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        filenameTemplateField.stringValue = UserDefaults.standard.string(forKey: FilenameFormatter.userDefaultsKey) ?? FilenameFormatter.defaultTemplate
        filenameTemplateField.target = self
        filenameTemplateField.action = #selector(filenameTemplateCommitted(_:))
        filenameTemplateField.delegate = self
        filenameTemplateField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        filenameTemplatePreview = NSTextField(labelWithString: "")
        filenameTemplatePreview.font = NSFont.systemFont(ofSize: 10)
        filenameTemplatePreview.textColor = .secondaryLabelColor
        filenameTemplatePreview.lineBreakMode = .byTruncatingMiddle

        soundVolumeSlider.minValue = 0
        soundVolumeSlider.maxValue = 100
        soundVolumeSlider.target = self
        soundVolumeSlider.action = #selector(soundVolumeChanged(_:))
        soundVolumeSlider.setAccessibilityLabel(copySoundCheckbox.title)
        soundVolumeSlider.widthAnchor.constraint(equalToConstant: 112).isActive = true
        soundVolumeLabel.alignment = .right
        soundVolumeLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let volumeRow = NSStackView(views: [soundVolumeSlider, soundVolumeLabel])
        volumeRow.alignment = .centerY
        for control: NSView in [openEditorAfterSelectionCheckbox!, copySoundCheckbox!, volumeRow,
                                startCapturesInMoveModeCheckbox!, rememberToolCheckbox!, thumbnailCheckbox!] {
            stack.addArrangedSubview(indented(control))
            stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)
        }

        // Thumbnail auto-dismiss stepper
        thumbnailAutoDismissField = NSTextField()
        thumbnailAutoDismissField.isEditable = false
        thumbnailAutoDismissField.isSelectable = false
        thumbnailAutoDismissField.alignment = .center
        thumbnailAutoDismissField.widthAnchor.constraint(equalToConstant: 40).isActive = true

        thumbnailAutoDismissStepper = NSStepper()
        thumbnailAutoDismissStepper.minValue = 0
        thumbnailAutoDismissStepper.maxValue = 60
        thumbnailAutoDismissStepper.increment = 1
        thumbnailAutoDismissStepper.target = self
        thumbnailAutoDismissStepper.action = #selector(thumbnailAutoDismissChanged(_:))

        let dismissNote = NSTextField(labelWithString: L("sec (0 = never)"))
        dismissNote.font = NSFont.systemFont(ofSize: 11)
        dismissNote.textColor = .secondaryLabelColor

        stack.addArrangedSubview(indented(labeledRow(L("  Dismiss after:"), controls: [thumbnailAutoDismissField!, thumbnailAutoDismissStepper!, dismissNote])))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        // Thumbnail stacking popup
        thumbnailStackingPopup = NSPopUpButton()
        thumbnailStackingPopup.addItems(withTitles: [L("Stack (keep all)"), L("Replace (show only latest)")])
        thumbnailStackingPopup.target = self
        thumbnailStackingPopup.action = #selector(thumbnailStackingChanged(_:))

        stack.addArrangedSubview(indented(labeledRow(L("  Multiple previews:"), controls: [thumbnailStackingPopup!])))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Click on the preview image itself
        thumbnailClickActionPopup = NSPopUpButton()
        let clickTitles: [(ThumbnailClickAction, String)] = [
            (.dismiss, L("Dismiss")),
            (.openEditor, L("Open in Editor")),
            (.copy, L("Copy & dismiss")),
            (.nothing, L("Do nothing")),
        ]
        for (action, title) in clickTitles {
            thumbnailClickActionPopup.addItem(withTitle: title)
            thumbnailClickActionPopup.lastItem?.representedObject = action.rawValue
        }
        thumbnailClickActionPopup.target = self
        thumbnailClickActionPopup.action = #selector(thumbnailClickActionChanged(_:))
        stack.addArrangedSubview(indented(labeledRow(L("  Click on preview:"), controls: [thumbnailClickActionPopup!])))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // What happens to the preview while it is open in the editor
        thumbnailEditBehaviorPopup = NSPopUpButton()
        let editTitles: [(ThumbnailEditBehavior, String)] = [
            (.dismiss, L("Close preview")),
            (.keep, L("Keep in stack")),
            (.returnAfterClose, L("Return to stack when editor closes")),
        ]
        for (behavior, title) in editTitles {
            thumbnailEditBehaviorPopup.addItem(withTitle: title)
            thumbnailEditBehaviorPopup.lastItem?.representedObject = behavior.rawValue
        }
        thumbnailEditBehaviorPopup.target = self
        thumbnailEditBehaviorPopup.action = #selector(thumbnailEditBehaviorChanged(_:))
        stack.addArrangedSubview(indented(labeledRow(L("  When opened in Editor:"), controls: [thumbnailEditBehaviorPopup!])))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        thumbnailCornerPopup = NSPopUpButton()
        thumbnailCornerPopup.addItems(withTitles: [L("Bottom Right"), L("Bottom Left"), L("Top Right"), L("Top Left")])
        thumbnailCornerPopup.target = self
        thumbnailCornerPopup.action = #selector(thumbnailCornerChanged(_:))
        stack.addArrangedSubview(indented(labeledRow(L("  Position:"), controls: [thumbnailCornerPopup!])))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        let sizeSlider = NSSlider(value: UserDefaults.standard.object(forKey: "thumbnailScale") as? Double ?? 1.0,
                                   minValue: 0.5, maxValue: 2.0, target: self, action: #selector(thumbnailScaleChanged(_:)))
        sizeSlider.controlSize = .small
        sizeSlider.widthAnchor.constraint(equalToConstant: 120).isActive = true
        thumbnailScaleLabel = NSTextField(labelWithString: scalePercentString(sizeSlider.doubleValue))
        thumbnailScaleLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        thumbnailScaleLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(labeledRow(L("  Preview size:"), controls: [sizeSlider, thumbnailScaleLabel])))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        thumbnailLetterboxCheckbox = NSButton(
            checkboxWithTitle: L("Fit image in preview (letterbox)"),
            target: self,
            action: #selector(thumbnailLetterboxChanged(_:))
        )
        stack.addArrangedSubview(indented(thumbnailLetterboxCheckbox))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(snapGuidesCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(indented(boundarySnapCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(browserElementSnapCheckbox))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)
        let browserElementSnapNote = NSTextField(wrappingLabelWithString: L("Builds the target app's accessibility tree in Element mode. Disable this if a browser or Electron app becomes slow or has input issues."))
        browserElementSnapNote.font = NSFont.systemFont(ofSize: 10)
        browserElementSnapNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(browserElementSnapNote))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(captureCursorCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(overlayPointerDisplayOnlyCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(doubleClickToCopyCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(hideCaptureInstructionsCheckbox))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(indented(disableSelectionShadowCheckbox))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Output ───────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Output")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        // Default save action
        saveActionPopup = NSPopUpButton()
        for action in SaveActionPreference.allCases {
            saveActionPopup.addItem(withTitle: action.title)
            saveActionPopup.lastItem?.representedObject = action.rawValue
        }
        saveActionPopup.target = self
        saveActionPopup.action = #selector(saveActionChanged(_:))

        stack.addArrangedSubview(labeledRow(L("Save action:"), controls: [saveActionPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Save folder
        savePathField = NSTextField()
        savePathField.isEditable = false
        savePathField.isSelectable = false
        savePathField.lineBreakMode = .byTruncatingMiddle

        let browseBtn = NSButton(title: L("Browse…"), target: self, action: #selector(browseSavePath(_:)))
        browseBtn.bezelStyle = .rounded

        stack.addArrangedSubview(labeledRow(L("Save folder:"), controls: [savePathField, browseBtn]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        copyPathAfterSaveCheckbox = NSButton(
            checkboxWithTitle: L("Copy Path"),
            target: self,
            action: #selector(copyPathAfterSaveChanged(_:))
        )
        stack.addArrangedSubview(indented(copyPathAfterSaveCheckbox))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Filename template
        let filenameResetBtn = NSButton(title: L("Reset"), target: self, action: #selector(filenameTemplateReset(_:)))
        filenameResetBtn.bezelStyle = .rounded

        let filenameInfoIcon = HoverPopoverIconView(
            image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: L("Filename tokens")),
            tintColor: .secondaryLabelColor,
            toolTip: L("Show available filename tokens")
        )
        filenameInfoIcon.onHover = { [weak self] sourceView, shown in
            if shown { self?.showFilenameTemplateInfoPopover(near: sourceView) }
        }

        stack.addArrangedSubview(labeledRow(L("Filename:"), controls: [filenameTemplateField, filenameInfoIcon, filenameResetBtn]))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(indented(filenameTemplatePreview))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        updateFilenamePreview()

        // Image format
        imageFormatPopup = NSPopUpButton()
        for format in ImageEncoder.availableFormats {
            imageFormatPopup.addItem(withTitle: format.displayName)
            imageFormatPopup.lastItem?.representedObject = format.rawValue
        }
        imageFormatPopup.target = self
        imageFormatPopup.action = #selector(imageFormatChanged(_:))

        stack.addArrangedSubview(labeledRow(L("Image format:"), controls: [imageFormatPopup]))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        clipboardFormatCheckbox = NSButton(checkboxWithTitle: L("Also copy to the clipboard in this format"),
                                           target: self, action: #selector(clipboardFormatChanged(_:)))
        stack.addArrangedSubview(indented(clipboardFormatCheckbox))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)

        let clipboardFormatNote = NSTextField(labelWithString: L("PNG is always included so every app can paste"))
        clipboardFormatNote.font = NSFont.systemFont(ofSize: 10)
        clipboardFormatNote.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(indented(clipboardFormatNote))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Quality (applies to lossy formats: JPEG, HEIC, WebP, AVIF)
        qualitySlider = NSSlider()
        qualitySlider.minValue = 10
        qualitySlider.maxValue = 100
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged(_:))
        qualitySlider.widthAnchor.constraint(equalToConstant: 160).isActive = true

        qualityLabel = NSTextField(labelWithString: String(format: L("%d%%"), 85))
        qualityLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        qualityLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true

        qualityRowLabel = NSTextField(labelWithString: L("Quality:"))
        qualityRowLabel.font = NSFont.systemFont(ofSize: 13)
        qualityRowLabel.alignment = .right
        qualityRowLabel.translatesAutoresizingMaskIntoConstraints = false
        qualityRowLabel.widthAnchor.constraint(equalToConstant: 140).isActive = true

        let qualityRow = NSStackView(views: [qualityRowLabel, qualitySlider, qualityLabel])
        qualityRow.orientation = .horizontal
        qualityRow.spacing = 8
        qualityRow.alignment = .centerY
        qualityRow.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(qualityRow)
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Downscale Retina
        downscaleRetinaCheckbox = NSButton(checkboxWithTitle: L("Save at standard resolution (1x)"), target: self, action: #selector(downscaleRetinaChanged(_:)))
        stack.addArrangedSubview(indented(downscaleRetinaCheckbox))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)

        let downscaleNote = NSTextField(labelWithString: L("Halves dimensions on Retina displays, ~4x smaller files"))
        downscaleNote.font = NSFont.systemFont(ofSize: 10)
        downscaleNote.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(indented(downscaleNote))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        // Color profile is always embedded (native display profile) — no toggle needed.

        // History size
        historySizeField = NSTextField()
        historySizeField.isEditable = false
        historySizeField.isSelectable = false
        historySizeField.alignment = .center
        historySizeField.widthAnchor.constraint(equalToConstant: 40).isActive = true

        historySizeStepper = NSStepper()
        historySizeStepper.minValue = 0
        historySizeStepper.maxValue = 50
        historySizeStepper.increment = 1
        historySizeStepper.target = self
        historySizeStepper.action = #selector(historySizeChanged(_:))

        historyUnlimitedCheckbox = NSButton(checkboxWithTitle: L("Unlimited"), target: self, action: #selector(historyUnlimitedChanged(_:)))
        historyUnlimitedCheckbox.font = NSFont.systemFont(ofSize: 11)

        let histNote = NSTextField(labelWithString: L("(0 = off)"))
        histNote.font = NSFont.systemFont(ofSize: 11)
        histNote.textColor = .secondaryLabelColor

        stack.addArrangedSubview(labeledRow(L("History size:"), controls: [historySizeField, historySizeStepper, histNote, historyUnlimitedCheckbox]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        historyOrderByLastEditCheckbox = NSButton(
            checkboxWithTitle: L("Order history by last edit"),
            target: self, action: #selector(historyOrderByLastEditChanged(_:)))
        historyOrderByLastEditCheckbox.state = ScreenshotHistory.orderByLastEdit ? .on : .off
        stack.addArrangedSubview(indented(historyOrderByLastEditCheckbox))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)

        let orderNote = NSTextField(labelWithString: L("Edited screenshots move to the top. Off keeps them in capture order."))
        orderNote.font = NSFont.systemFont(ofSize: 10)
        orderNote.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(indented(orderNote))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        addTranslationSettings(to: stack)

        // ── Menu Bar Order ──────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Menu Bar Order")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let menuOrderNote = NSTextField(wrappingLabelWithString: L("Choose the order of capture actions in the macshot menu bar menu."))
        menuOrderNote.font = NSFont.systemFont(ofSize: 10)
        menuOrderNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(menuOrderNote))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        captureMenuOrder = CaptureMenuItemID.orderedItems()
        stack.addArrangedSubview(indented(makeCaptureMenuOrderView()))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        let resetMenuOrderButton = NSButton(title: L("Reset to default"), target: self, action: #selector(resetCaptureMenuOrder(_:)))
        resetMenuOrderButton.bezelStyle = .rounded
        stack.addArrangedSubview(indented(resetMenuOrderButton))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        finalizeSettingsStack(scroll: scroll, stack: stack)
        return scroll
    }

    private func makeCaptureMenuOrderView() -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.5).cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        box.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        rows.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(rows)
        captureMenuOrderRowsStack = rows

        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            rows.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            rows.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            rows.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])

        rebuildCaptureMenuOrderRows()
        return box
    }

    private func rebuildCaptureMenuOrderRows() {
        guard let rows = captureMenuOrderRowsStack else { return }
        rows.arrangedSubviews.forEach {
            rows.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        for (index, itemID) in captureMenuOrder.enumerated() {
            let icon = NSImageView(image: NSImage(systemSymbolName: itemID.symbolName, accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 18).isActive = true

            let label = NSTextField(labelWithString: itemID.title)
            label.font = NSFont.systemFont(ofSize: 13)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let spacer = NSView()

            let upButton = captureMenuOrderButton(
                symbolName: "chevron.up",
                action: #selector(moveCaptureMenuItemUp(_:)),
                tag: index,
                toolTip: L("Move up"))
            upButton.isEnabled = index > 0

            let downButton = captureMenuOrderButton(
                symbolName: "chevron.down",
                action: #selector(moveCaptureMenuItemDown(_:)),
                tag: index,
                toolTip: L("Move down"))
            downButton.isEnabled = index < captureMenuOrder.count - 1

            let row = NSStackView(views: [icon, label, spacer, upButton, downButton])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 30).isActive = true

            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
    }

    private func captureMenuOrderButton(symbolName: String, action: Selector, tag: Int, toolTip: String) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)
        button.bezelStyle = .texturedRounded
        button.imagePosition = .imageOnly
        button.toolTip = toolTip
        button.tag = tag
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 26).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    private func saveCaptureMenuOrderAndRefreshMenu() {
        CaptureMenuItemID.saveOrder(captureMenuOrder)
        onHotkeyChanged?()
    }

    @objc private func moveCaptureMenuItemUp(_ sender: NSButton) {
        let index = sender.tag
        guard index > 0, index < captureMenuOrder.count else { return }
        captureMenuOrder.swapAt(index, index - 1)
        rebuildCaptureMenuOrderRows()
        saveCaptureMenuOrderAndRefreshMenu()
    }

    @objc private func moveCaptureMenuItemDown(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0, index < captureMenuOrder.count - 1 else { return }
        captureMenuOrder.swapAt(index, index + 1)
        rebuildCaptureMenuOrderRows()
        saveCaptureMenuOrderAndRefreshMenu()
    }

    @objc private func resetCaptureMenuOrder(_ sender: NSButton) {
        CaptureMenuItemID.resetOrder()
        captureMenuOrder = CaptureMenuItemID.defaultOrder
        rebuildCaptureMenuOrderRows()
        onHotkeyChanged?()
    }

    // MARK: - Shortcuts Tab

    private func makeShortcutsTabView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 16, right: 20)

        stack.addArrangedSubview(sectionHeader(L("Keyboard Shortcuts")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        for slot in HotkeyManager.HotkeySlot.allCases {
            let field = NSTextField()
            field.isEditable = false
            field.isSelectable = false
            field.alignment = .center
            field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
            field.stringValue = HotkeyManager.displayString(for: slot)

            let btn = NSButton(title: L("Set"), target: self, action: #selector(recordShortcut(_:)))
            btn.bezelStyle = .rounded
            btn.tag = slot.rawValue

            let clearBtn = NSButton(title: "", target: self, action: #selector(clearShortcut(_:)))
            clearBtn.bezelStyle = .inline
            clearBtn.isBordered = false
            clearBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("None"))
            clearBtn.contentTintColor = .secondaryLabelColor
            clearBtn.imagePosition = .imageOnly
            clearBtn.tag = slot.rawValue
            clearBtn.toolTip = L("None")
            clearBtn.widthAnchor.constraint(equalToConstant: 20).isActive = true

            let resetBtn = NSButton(title: "", target: self, action: #selector(resetShortcut(_:)))
            resetBtn.bezelStyle = .inline
            resetBtn.isBordered = false
            resetBtn.image = NSImage(systemSymbolName: "arrow.counterclockwise.circle.fill", accessibilityDescription: L("Reset to default"))
            resetBtn.contentTintColor = .secondaryLabelColor
            resetBtn.imagePosition = .imageOnly
            resetBtn.tag = slot.rawValue
            resetBtn.toolTip = L("Reset to default")
            resetBtn.widthAnchor.constraint(equalToConstant: 20).isActive = true

            hotkeyFields[slot] = field
            hotkeyButtons[slot] = btn

            stack.addArrangedSubview(labeledRow("\(slot.label):", controls: [field, btn, clearBtn, resetBtn]))
            stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        }

        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        let note = NSTextField(wrappingLabelWithString: L("Click \"Set\" and press a key combination with at least one modifier (⌘, ⌥, ⌃, ⇧) to set a shortcut."))
        note.font = NSFont.systemFont(ofSize: 10)
        note.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(note))

        // ── Undo / Redo command shortcuts ───────────────────
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(sectionHeader("\(L("Undo")) / \(L("Redo"))"))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        for action in EditorCommandShortcutManager.Action.allCases {
            let index = EditorCommandShortcutManager.Action.allCases.firstIndex(of: action)!
            let field = NSTextField()
            field.isEditable = false
            field.isSelectable = false
            field.alignment = .center
            field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            field.widthAnchor.constraint(equalToConstant: 100).isActive = true
            field.stringValue = EditorCommandShortcutManager.displayString(for: action)

            let button = NSButton(title: L("Set"), target: self, action: #selector(recordCommandShortcut(_:)))
            button.bezelStyle = .rounded
            button.tag = index

            let clearButton = NSButton(title: "", target: self, action: #selector(clearCommandShortcut(_:)))
            clearButton.bezelStyle = .inline
            clearButton.isBordered = false
            clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("None"))
            clearButton.contentTintColor = .secondaryLabelColor
            clearButton.imagePosition = .imageOnly
            clearButton.tag = index
            clearButton.toolTip = L("None")
            clearButton.widthAnchor.constraint(equalToConstant: 20).isActive = true

            let resetButton = NSButton(title: "", target: self, action: #selector(resetCommandShortcut(_:)))
            resetButton.bezelStyle = .inline
            resetButton.isBordered = false
            resetButton.image = NSImage(systemSymbolName: "arrow.counterclockwise.circle.fill", accessibilityDescription: L("Reset to default"))
            resetButton.contentTintColor = .secondaryLabelColor
            resetButton.imagePosition = .imageOnly
            resetButton.tag = index
            resetButton.toolTip = L("Reset to default")
            resetButton.widthAnchor.constraint(equalToConstant: 20).isActive = true

            commandShortcutFields[action] = field
            commandShortcutButtons[action] = button
            stack.addArrangedSubview(labeledRow("\(action.label):", controls: [field, button, clearButton, resetButton]))
            stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        }

        // ── Overlay / Editor Tool Shortcuts ──────────────────
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(sectionHeader(L("Overlay / Editor Shortcuts")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        showToolShortcutsInTooltipsCheckbox = NSButton(
            checkboxWithTitle: L("Show shortcuts in tooltips"),
            target: self,
            action: #selector(showToolShortcutsInTooltipsChanged(_:)))
        stack.addArrangedSubview(indented(showToolShortcutsInTooltipsCheckbox))
        stack.setCustomSpacing(12, after: stack.arrangedSubviews.last!)

        for action in ToolShortcutManager.Action.allCases {
            let field = NSTextField()
            field.isEditable = false
            field.isSelectable = false
            field.alignment = .center
            field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
            field.stringValue = ToolShortcutManager.displayString(for: action)

            let btn = NSButton(title: L("Set"), target: self, action: #selector(recordToolShortcut(_:)))
            btn.bezelStyle = .rounded
            btn.tag = ToolShortcutManager.Action.allCases.firstIndex(of: action)!

            let clearBtn = NSButton(title: "", target: self, action: #selector(clearToolShortcut(_:)))
            clearBtn.bezelStyle = .inline
            clearBtn.isBordered = false
            clearBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("None"))
            clearBtn.contentTintColor = .secondaryLabelColor
            clearBtn.imagePosition = .imageOnly
            clearBtn.tag = ToolShortcutManager.Action.allCases.firstIndex(of: action)!
            clearBtn.toolTip = L("None")
            clearBtn.widthAnchor.constraint(equalToConstant: 20).isActive = true

            let resetBtn = NSButton(title: "", target: self, action: #selector(resetToolShortcut(_:)))
            resetBtn.bezelStyle = .inline
            resetBtn.isBordered = false
            resetBtn.image = NSImage(systemSymbolName: "arrow.counterclockwise.circle.fill", accessibilityDescription: L("Reset to default"))
            resetBtn.contentTintColor = .secondaryLabelColor
            resetBtn.imagePosition = .imageOnly
            resetBtn.tag = ToolShortcutManager.Action.allCases.firstIndex(of: action)!
            resetBtn.toolTip = L("Reset to default")
            resetBtn.widthAnchor.constraint(equalToConstant: 20).isActive = true

            toolShortcutFields[action] = field
            toolShortcutButtons[action] = btn

            stack.addArrangedSubview(labeledRow("\(action.label):", controls: [field, btn, clearBtn, resetBtn]))
            stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        }

        let toolNote = NSTextField(wrappingLabelWithString: L("Press a single key to assign it as the shortcut for that tool. These work when the overlay or editor is active."))
        toolNote.font = NSFont.systemFont(ofSize: 10)
        toolNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(toolNote))

        // Spacer to push content to top
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.fittingSizeCompression, for: .vertical)
        stack.addArrangedSubview(spacer)

        let clipView = scroll.contentView
        scroll.documentView = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clipView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            stack.heightAnchor.constraint(greaterThanOrEqualTo: clipView.heightAnchor),
        ])

        return scroll
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        guard let slot = HotkeyManager.HotkeySlot(rawValue: sender.tag) else { return }

        // If already recording this slot, stop
        if recordingSlot == slot {
            stopShortcutRecording()
            return
        }
        // Stop any previous recording.
        stopShortcutRecording()
        stopCommandShortcutRecording()
        stopToolShortcutRecording()

        HotkeyManager.shared.suspend()
        recordingSlot = slot
        sender.title = L("Press keys...")
        hotkeyFields[slot]?.stringValue = L("Waiting...")

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53 {
                self.stopShortcutRecording()
                return nil
            }
            let modifiers = event.modifierFlags
            var carbonMods: UInt32 = 0
            if modifiers.contains(.command) { carbonMods |= UInt32(cmdKey) }
            if modifiers.contains(.shift)   { carbonMods |= UInt32(shiftKey) }
            if modifiers.contains(.option)  { carbonMods |= UInt32(optionKey) }
            if modifiers.contains(.control) { carbonMods |= UInt32(controlKey) }
            let keyCode = UInt32(event.keyCode)
            if carbonMods == 0 && !HotkeyManager.isFunctionKey(keyCode) { return nil }
            let displaced = HotkeyManager.assignHotkey(for: slot, keyCode: keyCode, modifiers: carbonMods)
            for other in displaced {
                self.hotkeyFields[other]?.stringValue = HotkeyManager.displayString(for: other)
            }
            self.hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
            self.stopShortcutRecording()
            self.onHotkeyChanged?()
            return nil
        }
    }

    @objc private func clearShortcut(_ sender: NSButton) {
        guard let slot = HotkeyManager.HotkeySlot(rawValue: sender.tag) else { return }
        stopShortcutRecording()
        HotkeyManager.disableHotkey(for: slot)
        hotkeyFields[slot]?.stringValue = L("None")
        onHotkeyChanged?()
    }

    @objc private func resetShortcut(_ sender: NSButton) {
        guard let slot = HotkeyManager.HotkeySlot(rawValue: sender.tag) else { return }
        stopShortcutRecording()
        let displaced = HotkeyManager.assignHotkey(for: slot, keyCode: slot.defaultKeyCode, modifiers: slot.defaultModifiers)
        for other in displaced {
            hotkeyFields[other]?.stringValue = HotkeyManager.displayString(for: other)
        }
        hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
        onHotkeyChanged?()
    }

    private func stopShortcutRecording() {
        let wasRecording = recordingSlot != nil
        if let slot = recordingSlot {
            hotkeyButtons[slot]?.title = L("Set")
            hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
        }
        recordingSlot = nil
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if wasRecording { HotkeyManager.shared.resume() }
    }

    // MARK: - Editor Command Shortcuts

    @objc private func recordCommandShortcut(_ sender: NSButton) {
        let actions = EditorCommandShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < actions.count else { return }
        let action = actions[sender.tag]
        if recordingCommandAction == action {
            stopCommandShortcutRecording()
            return
        }

        stopShortcutRecording()
        stopCommandShortcutRecording()
        stopToolShortcutRecording()
        // A global hotkey on the same chord would swallow the key press.
        HotkeyManager.shared.suspend()
        recordingCommandAction = action
        sender.title = L("Press keys...")
        commandShortcutFields[action]?.stringValue = L("Waiting...")

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.stopCommandShortcutRecording()
                return nil
            }
            let modifiers = KeyboardShortcutMatcher.modifiers(in: event)
            // Editor commands are menu key equivalents, so require Command;
            // Shift/Option/Control may be added to distinguish the chord.
            guard modifiers.contains(.command),
                  let character = KeyboardShortcutMatcher.semanticCharacter(for: event) else {
                return nil
            }
            let shortcut = EditorCommandShortcutManager.Shortcut(
                character: character,
                modifiers: modifiers)
            EditorCommandShortcutManager.setShortcut(shortcut, for: action)
            self.stopCommandShortcutRecording()
            self.refreshShortcutDisplaysForKeyboardLayout()
            self.onEditorCommandShortcutChanged?()
            return nil
        }
    }

    @objc private func clearCommandShortcut(_ sender: NSButton) {
        let actions = EditorCommandShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < actions.count else { return }
        let action = actions[sender.tag]
        stopCommandShortcutRecording()
        EditorCommandShortcutManager.disable(action)
        commandShortcutFields[action]?.stringValue = L("None")
        onEditorCommandShortcutChanged?()
    }

    @objc private func resetCommandShortcut(_ sender: NSButton) {
        let actions = EditorCommandShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < actions.count else { return }
        let action = actions[sender.tag]
        stopCommandShortcutRecording()
        EditorCommandShortcutManager.reset(action)
        commandShortcutFields[action]?.stringValue = EditorCommandShortcutManager.displayString(for: action)
        onEditorCommandShortcutChanged?()
    }

    private func stopCommandShortcutRecording() {
        let wasRecording = recordingCommandAction != nil
        if let action = recordingCommandAction {
            commandShortcutFields[action]?.stringValue = EditorCommandShortcutManager.displayString(for: action)
            commandShortcutButtons[action]?.title = L("Set")
        }
        recordingCommandAction = nil
        if let monitor = localMonitor { NSEvent.removeMonitor(monitor); localMonitor = nil }
        if wasRecording { HotkeyManager.shared.resume() }
    }

    // MARK: - Overlay Tool Shortcuts

    @objc private func recordToolShortcut(_ sender: NSButton) {
        let allActions = ToolShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < allActions.count else { return }
        let action = allActions[sender.tag]

        // If already recording this action, stop
        if recordingToolAction == action {
            stopToolShortcutRecording()
            return
        }
        // Stop any other recording.
        stopShortcutRecording()
        stopCommandShortcutRecording()
        stopToolShortcutRecording()

        recordingToolAction = action
        sender.title = L("Press...")
        toolShortcutFields[action]?.stringValue = "…"

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            // Only accept single keys without modifiers (or allow Escape to cancel)
            if event.keyCode == 53 { // Escape — cancel
                self.stopToolShortcutRecording()
                return nil
            }
            guard !event.modifierFlags.contains(.command),
                  !event.modifierFlags.contains(.option),
                  !event.modifierFlags.contains(.control),
                  let char = KeyboardShortcutMatcher.semanticCharacter(for: event) else { return nil }

            ToolShortcutManager.setKey(char, for: action)
            self.toolShortcutFields[action]?.stringValue = ToolShortcutManager.displayString(for: action)
            self.stopToolShortcutRecording()
            return nil
        }
    }

    @objc private func clearToolShortcut(_ sender: NSButton) {
        let allActions = ToolShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < allActions.count else { return }
        let action = allActions[sender.tag]
        stopToolShortcutRecording()
        ToolShortcutManager.setKey("", for: action)
        toolShortcutFields[action]?.stringValue = L("None")
    }

    @objc private func resetToolShortcut(_ sender: NSButton) {
        let allActions = ToolShortcutManager.Action.allCases
        guard sender.tag >= 0, sender.tag < allActions.count else { return }
        let action = allActions[sender.tag]
        stopToolShortcutRecording()
        ToolShortcutManager.setKey(action.defaultKey, for: action)
        toolShortcutFields[action]?.stringValue = ToolShortcutManager.displayString(for: action)
    }

    @objc private func showToolShortcutsInTooltipsChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "showToolShortcutsInTooltips")
    }

    private func stopToolShortcutRecording() {
        if let action = recordingToolAction {
            toolShortcutFields[action]?.stringValue = ToolShortcutManager.displayString(for: action)
            toolShortcutButtons[action]?.title = L("Set")
        }
        recordingToolAction = nil
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }

    // MARK: - Tools Tab

    private func makeToolsTabView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        // A checkbox leads this tab rather than a small section header, so it
        // needs some room under the toolbar's separator line.
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 16, right: 20)

        // ── Hide the whole bottom toolbar (#490) ─────────────
        let hideBottomToolbarCheckbox = NSButton(
            checkboxWithTitle: L("Hide the bottom toolbar"),
            target: self,
            action: #selector(hideBottomToolbarChanged(_:)))
        hideBottomToolbarCheckbox.state =
            UserDefaults.standard.bool(forKey: OverlayView.hideBottomToolbarKey) ? .on : .off
        stack.addArrangedSubview(hideBottomToolbarCheckbox)
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let hideBottomToolbarNote = NSTextField(
            labelWithString: L("Pick tools with their keyboard shortcuts instead."))
        hideBottomToolbarNote.font = NSFont.systemFont(ofSize: 11)
        hideBottomToolbarNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(hideBottomToolbarNote)
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Annotation Tools ─────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Annotation Tools")))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let noteA = NSTextField(labelWithString: L("Hidden tools are removed from the bottom toolbar."))
        noteA.font = NSFont.systemFont(ofSize: 11)
        noteA.textColor = .secondaryLabelColor
        stack.addArrangedSubview(noteA)
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let annotationTools: [(AnnotationTool, String)] = [
            (.select, L("Select & Move")),
            (.pencil, L("Pencil")), (.line, L("Line")), (.arrow, L("Arrow")),
            (.rectangle, L("Rectangle")),
            (.ellipse, L("Ellipse")), (.marker, L("Marker")), (.text, L("Text")),
            (.number, L("Number / Counter")), (.pixelate, L("Censor")),
            (.highlight, L("Highlight (Spotlight)")),
            (.loupe, L("Magnify (Loupe)")), (.stamp, L("Stamp / Emoji")), (.colorSampler, L("Color Picker")), (.measure, L("Measure")),
        ]
        let enabledTools = UserDefaults.standard.array(forKey: "enabledTools") as? [Int]
        let toolsGrid = makeToggleGrid(items: annotationTools.map { (tag: $0.rawValue, label: $1) },
                                       defaultsKey: "enabledTools", enabledValues: enabledTools)
        stack.addArrangedSubview(toolsGrid)
        toolsGrid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Bottom Toolbar Actions ───────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Bottom Toolbar Actions")))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let noteB = NSTextField(labelWithString: L("Hidden actions are removed from the bottom toolbar."))
        noteB.font = NSFont.systemFont(ofSize: 11)
        noteB.textColor = .secondaryLabelColor
        stack.addArrangedSubview(noteB)
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let bottomActionItems = ToolbarCustomAction.bottomSettingsActions.map {
            (tag: $0.rawValue, label: $0.settingsLabel)
        }
        let enabledActions = UserDefaults.standard.array(forKey: "enabledActions") as? [Int]
        let bottomActionsGrid = makeToggleGrid(items: bottomActionItems,
                                               defaultsKey: "enabledActions", enabledValues: enabledActions)
        stack.addArrangedSubview(bottomActionsGrid)
        bottomActionsGrid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Right Toolbar Actions ────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Right Toolbar Actions")))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let noteC = NSTextField(labelWithString: L("Hidden actions are removed from the right toolbar."))
        noteC.font = NSFont.systemFont(ofSize: 11)
        noteC.textColor = .secondaryLabelColor
        stack.addArrangedSubview(noteC)
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let rightActionItems = ToolbarCustomAction.rightSettingsActions.map {
            (tag: $0.rawValue, label: $0.settingsLabel)
        }
        let rightActionsGrid = makeToggleGrid(items: rightActionItems,
                                              defaultsKey: "enabledActions", enabledValues: enabledActions)
        stack.addArrangedSubview(rightActionsGrid)
        rightActionsGrid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Default Colors ───────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Default Colors")))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let colorsNote = NSTextField(labelWithString: L("The preset swatches in the color picker."))
        colorsNote.font = NSFont.systemFont(ofSize: 11)
        colorsNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(colorsNote)
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(makeDefaultColorsGrid())
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let addColorBtn = NSButton(title: L("Add Color"), target: self, action: #selector(addPresetColor(_:)))
        addColorBtn.bezelStyle = .rounded
        presetColorAddButton = addColorBtn
        updatePresetColorAddButton()
        let resetColorsBtn = NSButton(title: L("Reset to default"), target: self,
                                      action: #selector(resetPresetColorsClicked(_:)))
        resetColorsBtn.bezelStyle = .inline
        resetColorsBtn.controlSize = .small

        let colorsButtonsRow = NSStackView(views: [addColorBtn, resetColorsBtn])
        colorsButtonsRow.orientation = .horizontal
        colorsButtonsRow.spacing = 8
        colorsButtonsRow.alignment = .centerY
        stack.addArrangedSubview(colorsButtonsRow)

        let clipView = scroll.contentView
        scroll.documentView = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clipView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
        ])

        return scroll
    }

    // MARK: - Recording Tab

    private func makeRecordingTabView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 16, right: 20)

        // ── Output ────────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Output")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        recordingFPSPopup = NSPopUpButton()
        recordingFPSPopup.addItems(withTitles: [L("15 fps"), L("24 fps"), L("30 fps"), L("60 fps"), L("120 fps")])
        recordingFPSPopup.target = self
        recordingFPSPopup.action = #selector(recordingFPSChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Frame rate:"), controls: [recordingFPSPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        recSavePathField = NSTextField()
        recSavePathField.isEditable = false
        recSavePathField.isSelectable = false
        recSavePathField.lineBreakMode = .byTruncatingMiddle

        let recBrowseBtn = NSButton(title: L("Browse…"), target: self, action: #selector(browseRecSavePath(_:)))
        recBrowseBtn.bezelStyle = .rounded
        let recClearBtn = NSButton(title: L("Clear"), target: self, action: #selector(clearRecSavePath(_:)))
        recClearBtn.bezelStyle = .rounded

        stack.addArrangedSubview(labeledRow(L("Save folder:"), controls: [recSavePathField, recBrowseBtn, recClearBtn]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        // Recording filename template
        recordingFilenameTemplateField = NSTextField()
        recordingFilenameTemplateField.placeholderString = FilenameFormatter.defaultRecordingTemplate
        recordingFilenameTemplateField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        recordingFilenameTemplateField.stringValue = UserDefaults.standard.string(forKey: FilenameFormatter.recordingUserDefaultsKey) ?? FilenameFormatter.defaultRecordingTemplate
        recordingFilenameTemplateField.target = self
        recordingFilenameTemplateField.action = #selector(recordingFilenameTemplateCommitted(_:))
        recordingFilenameTemplateField.delegate = self
        recordingFilenameTemplateField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        recordingFilenameTemplatePreview = NSTextField(labelWithString: "")
        recordingFilenameTemplatePreview.font = NSFont.systemFont(ofSize: 10)
        recordingFilenameTemplatePreview.textColor = .secondaryLabelColor
        recordingFilenameTemplatePreview.lineBreakMode = .byTruncatingMiddle

        let recFilenameResetBtn = NSButton(title: L("Reset"), target: self, action: #selector(recordingFilenameTemplateReset(_:)))
        recFilenameResetBtn.bezelStyle = .rounded

        let recFilenameInfoIcon = HoverPopoverIconView(
            image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: L("Filename tokens")),
            tintColor: .secondaryLabelColor,
            toolTip: L("Show available filename tokens")
        )
        recFilenameInfoIcon.onHover = { [weak self] sourceView, shown in
            if shown { self?.showFilenameTemplateInfoPopover(near: sourceView) }
        }

        stack.addArrangedSubview(labeledRow(L("Filename:"), controls: [recordingFilenameTemplateField, recFilenameInfoIcon, recFilenameResetBtn]))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(indented(recordingFilenameTemplatePreview))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        updateRecordingFilenamePreview()

        // ── Behavior ──────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Behavior")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        recordingOnStopPopup = NSPopUpButton()
        recordingOnStopPopup.addItems(withTitles: [L("Open editor"), L("Show in Finder"), L("Copy to clipboard"), L("Save + copy to clipboard")])
        recordingOnStopPopup.target = self
        recordingOnStopPopup.action = #selector(recordingOnStopChanged(_:))
        stack.addArrangedSubview(labeledRow(L("When done:"), controls: [recordingOnStopPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        let editableCheckbox = NSButton(checkboxWithTitle: L("Editable pointer, clicks and keystrokes"),
                                        target: self, action: #selector(editablePointerChanged(_:)))
        editableCheckbox.state = AppDelegate.recordsEditablePointer ? .on : .off
        stack.addArrangedSubview(indented(editableCheckbox))
        let editableNote = NSTextField(wrappingLabelWithString: L("When recordings open in the editor, the pointer is recorded separately so you can smooth, resize, restyle or hide it, and add zooms that follow it."))
        editableNote.font = NSFont.systemFont(ofSize: 10)
        editableNote.textColor = .secondaryLabelColor
        editableNote.preferredMaxLayoutWidth = 420
        stack.addArrangedSubview(indented(editableNote))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        let hideHUDCheckbox = NSButton(checkboxWithTitle: L("Hide recording controls"), target: self, action: #selector(hideRecordingHUDChanged(_:)))
        hideHUDCheckbox.state = UserDefaults.standard.bool(forKey: "hideRecordingHUD") ? .on : .off
        stack.addArrangedSubview(indented(hideHUDCheckbox))

        let hideHUDNote = NSTextField(labelWithString: L("Stop recording from the menu bar icon instead."))
        hideHUDNote.font = NSFont.systemFont(ofSize: 10)
        hideHUDNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(hideHUDNote))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Webcam ───────────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Webcam")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        webcamPositionPopup = NSPopUpButton()
        webcamPositionPopup.addItems(withTitles: [L("Bottom Right"), L("Bottom Left"), L("Top Right"), L("Top Left")])
        webcamPositionPopup.target = self
        webcamPositionPopup.action = #selector(webcamPositionChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Position:"), controls: [webcamPositionPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        webcamSizeSlider = NSSlider(
            value: Double(WebcamSize.savedPoints),
            minValue: Double(WebcamSize.minPoints),
            maxValue: Double(WebcamSize.maxPoints),
            target: self, action: #selector(webcamSizeChanged(_:)))
        webcamSizeSlider.isContinuous = true
        webcamSizeSlider.translatesAutoresizingMaskIntoConstraints = false
        webcamSizeSlider.widthAnchor.constraint(equalToConstant: 220).isActive = true
        webcamSizeLabel = NSTextField(labelWithString: "")
        webcamSizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        webcamSizeLabel.alignment = .right
        webcamSizeLabel.translatesAutoresizingMaskIntoConstraints = false
        webcamSizeLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true
        updateWebcamSizeLabel()
        stack.addArrangedSubview(labeledRow(
            L("Size:"), controls: [webcamSizeSlider, webcamSizeLabel]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        webcamShapePopup = NSPopUpButton()
        webcamShapePopup.addItems(withTitles: [L("Circle"), L("Rounded Rectangle")])
        webcamShapePopup.target = self
        webcamShapePopup.action = #selector(webcamShapeChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Shape:"), controls: [webcamShapePopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        webcamSnapCheckbox = NSButton(checkboxWithTitle: L("Snap webcam to corners when moved"),
                                      target: self, action: #selector(webcamSnapChanged(_:)))
        stack.addArrangedSubview(webcamSnapCheckbox)
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Scroll Capture ────────────────────────────────────
        stack.addArrangedSubview(sectionHeader(L("Scroll Capture")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        scrollAutoScrollCheckbox = NSButton(checkboxWithTitle: L("Auto-scroll (sends synthetic scroll events)"),
                                            target: self, action: #selector(scrollAutoScrollChanged(_:)))
        stack.addArrangedSubview(scrollAutoScrollCheckbox)
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        scrollSpeedPopup = NSPopUpButton()
        scrollSpeedPopup.addItems(withTitles: [L("Slow"), L("Medium"), L("Fast"), L("Very fast")])
        scrollSpeedPopup.target = self
        scrollSpeedPopup.action = #selector(scrollSpeedChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Scroll speed:"), controls: [scrollSpeedPopup]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        scrollMaxHeightField = NSTextField()
        scrollMaxHeightField.isEditable = false
        scrollMaxHeightField.isSelectable = false
        scrollMaxHeightField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        scrollMaxHeightField.translatesAutoresizingMaskIntoConstraints = false
        scrollMaxHeightField.widthAnchor.constraint(equalToConstant: 60).isActive = true

        scrollMaxHeightStepper = NSStepper()
        scrollMaxHeightStepper.minValue = 0
        scrollMaxHeightStepper.maxValue = 100000
        scrollMaxHeightStepper.increment = 5000
        scrollMaxHeightStepper.valueWraps = false
        scrollMaxHeightStepper.target = self
        scrollMaxHeightStepper.action = #selector(scrollMaxHeightChanged(_:))

        let maxHeightNote = NSTextField(labelWithString: L("px (0 = unlimited)"))
        maxHeightNote.font = .systemFont(ofSize: 11)
        maxHeightNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(labeledRow(L("Max height:"), controls: [scrollMaxHeightField, scrollMaxHeightStepper, maxHeightNote]))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        scrollFrozenDetectionCheckbox = NSButton(checkboxWithTitle: L("Detect fixed/sticky headers"),
                                                 target: self, action: #selector(scrollFrozenDetectionChanged(_:)))
        stack.addArrangedSubview(scrollFrozenDetectionCheckbox)
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // Spacer to absorb remaining height, keeping content pinned to top
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.fittingSizeCompression, for: .vertical)
        stack.addArrangedSubview(spacer)

        let clipView = scroll.contentView
        scroll.documentView = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clipView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            stack.heightAnchor.constraint(greaterThanOrEqualTo: clipView.heightAnchor),
        ])

        return scroll
    }

    #if !OFFLINE
    // MARK: - Uploads Tab

    private func makeUploadsTabView() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 16, right: 20)

        // ── Upload Provider ──
        stack.addArrangedSubview(sectionHeader(L("Upload Provider")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        providerPopup = NSPopUpButton()
        providerPopup.addItems(withTitles: [L("imgbb (images only)"), L("Google Drive (images + videos)"), L("S3-Compatible (images + videos)")])
        let currentProvider = UserDefaults.standard.string(forKey: "uploadProvider") ?? "imgbb"
        switch currentProvider {
        case "gdrive": providerPopup.selectItem(at: 1)
        case "s3": providerPopup.selectItem(at: 2)
        default: providerPopup.selectItem(at: 0)
        }
        providerPopup.target = self
        providerPopup.action = #selector(uploadProviderChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Provider:"), controls: [providerPopup]))
        stack.setCustomSpacing(16, after: stack.arrangedSubviews.last!)

        // ── Google Drive ──
        stack.addArrangedSubview(sectionHeader(L("Google Drive")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        gdriveStatusLabel = NSTextField(labelWithString: "")
        gdriveStatusLabel.font = NSFont.systemFont(ofSize: 11)
        gdriveStatusLabel.textColor = .secondaryLabelColor
        updateGDriveStatus()

        gdriveSignInBtn = NSButton(title: L("Sign In with Google"), target: self, action: #selector(gdriveSignInTapped(_:)))
        gdriveSignInBtn.bezelStyle = .rounded
        updateGDriveButton()

        stack.addArrangedSubview(labeledRow(L("Account:"), controls: [gdriveStatusLabel]))
        stack.addArrangedSubview(indented(gdriveSignInBtn))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        gdriveFolderField = NSTextField()
        gdriveFolderField.placeholderString = "macshot"
        gdriveFolderField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        gdriveFolderField.stringValue = UserDefaults.standard.string(forKey: "gdriveFolderName") ?? ""
        gdriveFolderField.target = self
        gdriveFolderField.action = #selector(gdriveFolderChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Folder:"), controls: [gdriveFolderField]))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let gdriveNote = NSTextField(wrappingLabelWithString: L("Files are uploaded to this folder in your Google Drive. Leave empty to use \"macshot\". macshot can only use folders it created itself, so a folder you made in Drive with the same name won't be reused. A new one is created instead. Everything stays private and nothing is shared publicly."))
        gdriveNote.font = NSFont.systemFont(ofSize: 10)
        gdriveNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(gdriveNote))
        stack.setCustomSpacing(16, after: stack.arrangedSubviews.last!)

        // ── S3-Compatible ──
        stack.addArrangedSubview(sectionHeader(L("S3-Compatible Storage")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        s3EndpointField = NSTextField()
        s3EndpointField.placeholderString = "https://abc123.r2.cloudflarestorage.com"
        s3EndpointField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3EndpointField.stringValue = UserDefaults.standard.string(forKey: "s3Endpoint") ?? ""
        s3EndpointField.target = self
        s3EndpointField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Endpoint:"), controls: [s3EndpointField]))

        s3RegionField = NSTextField()
        s3RegionField.placeholderString = "auto"
        s3RegionField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3RegionField.stringValue = UserDefaults.standard.string(forKey: "s3Region") ?? "auto"
        s3RegionField.target = self
        s3RegionField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Region:"), controls: [s3RegionField]))

        s3BucketField = NSTextField()
        s3BucketField.placeholderString = "my-bucket"
        s3BucketField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3BucketField.stringValue = UserDefaults.standard.string(forKey: "s3Bucket") ?? ""
        s3BucketField.target = self
        s3BucketField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Bucket:"), controls: [s3BucketField]))

        s3AccessKeyField = NSTextField()
        s3AccessKeyField.placeholderString = "AKIAIOSFODNN7EXAMPLE"
        s3AccessKeyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3AccessKeyField.stringValue = UserDefaults.standard.string(forKey: "s3AccessKeyID") ?? ""
        s3AccessKeyField.target = self
        s3AccessKeyField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Access Key:"), controls: [s3AccessKeyField]))

        s3SecretKeyField = NSSecureTextField()
        s3SecretKeyField.placeholderString = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        s3SecretKeyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3SecretKeyField.stringValue = UserDefaults.standard.string(forKey: "s3SecretAccessKey") ?? ""
        s3SecretKeyField.target = self
        s3SecretKeyField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Secret Key:"), controls: [s3SecretKeyField]))

        s3PublicURLField = NSTextField()
        s3PublicURLField.placeholderString = "https://cdn.example.com"
        s3PublicURLField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3PublicURLField.stringValue = UserDefaults.standard.string(forKey: "s3PublicURLBase") ?? ""
        s3PublicURLField.target = self
        s3PublicURLField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Public URL:"), controls: [s3PublicURLField]))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let publicURLNote = NSTextField(wrappingLabelWithString: L("Base URL for public access. If empty, the S3 endpoint URL is used (may not be publicly accessible)."))
        publicURLNote.font = NSFont.systemFont(ofSize: 10)
        publicURLNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(publicURLNote))

        s3PathPrefixField = NSTextField()
        s3PathPrefixField.placeholderString = "screenshots/{year}/{month}/{day}/"
        s3PathPrefixField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        s3PathPrefixField.stringValue = UserDefaults.standard.string(forKey: "s3PathPrefix") ?? ""
        s3PathPrefixField.target = self
        s3PathPrefixField.action = #selector(s3FieldChanged(_:))
        stack.addArrangedSubview(labeledRow(L("Path Prefix:"), controls: [s3PathPrefixField]))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let pathPrefixNote = NSTextField(labelWithString:
            "{year}/{month}/{day} → " + S3Uploader.Config.expandDatePlaceholders(in: "{year}/{month}/{day}"))
        pathPrefixNote.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        pathPrefixNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(pathPrefixNote))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        s3PublicReadCheckbox = NSButton(checkboxWithTitle: L("Make uploads publicly readable"), target: self, action: #selector(s3PublicReadChanged(_:)))
        s3PublicReadCheckbox.state = UserDefaults.standard.bool(forKey: "s3PublicRead") ? .on : .off
        stack.addArrangedSubview(indented(s3PublicReadCheckbox))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let publicReadNote = NSTextField(wrappingLabelWithString: L("Sends the public-read ACL so uploaded files are viewable by anyone with the link. Needed for AWS S3, DigitalOcean Spaces, MinIO and Backblaze B2, which store objects privately by default. Leave off for Cloudflare R2, which has no ACLs and rejects the header."))
        publicReadNote.font = NSFont.systemFont(ofSize: 10)
        publicReadNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(publicReadNote))
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)

        s3TestBtn = NSButton(title: L("Test Connection"), target: self, action: #selector(s3TestTapped(_:)))
        s3TestBtn.bezelStyle = .rounded

        s3StatusLabel = NSTextField(labelWithString: "")
        s3StatusLabel.font = NSFont.systemFont(ofSize: 11)
        s3StatusLabel.textColor = .secondaryLabelColor
        s3StatusLabel.lineBreakMode = .byTruncatingTail

        let testRow = NSStackView(views: [s3TestBtn, s3StatusLabel])
        testRow.orientation = .horizontal
        testRow.spacing = 8
        stack.addArrangedSubview(indented(testRow))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let s3Note = NSTextField(wrappingLabelWithString: L("Works with AWS S3, Cloudflare R2, MinIO, DigitalOcean Spaces, Backblaze B2, and other S3-compatible services. Supports images and videos."))
        s3Note.font = NSFont.systemFont(ofSize: 10)
        s3Note.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(s3Note))
        stack.setCustomSpacing(16, after: stack.arrangedSubviews.last!)

        // ── imgbb ──
        stack.addArrangedSubview(sectionHeader("imgbb"))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        imgbbKeyField = NSTextField()
        imgbbKeyField.placeholderString = L("Leave empty to use default")
        imgbbKeyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        imgbbKeyField.target = self
        imgbbKeyField.action = #selector(imgbbKeyChanged(_:))
        if let key = UserDefaults.standard.string(forKey: "imgbbAPIKey") {
            imgbbKeyField.stringValue = key
        }

        stack.addArrangedSubview(labeledRow(L("API key:"), controls: [imgbbKeyField]))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)

        let imgbbNote = NSTextField(wrappingLabelWithString: L("A shared key is included. Get your own free key at imgbb.com/api if you hit rate limits. Images only (no video support)."))
        imgbbNote.font = NSFont.systemFont(ofSize: 10)
        imgbbNote.textColor = .secondaryLabelColor
        stack.addArrangedSubview(indented(imgbbNote))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)

        // ── Upload History ──
        stack.addArrangedSubview(sectionHeader(L("Upload History")))
        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)

        // Placeholder for upload history rows
        let historyContainer = NSStackView()
        historyContainer.orientation = .vertical
        historyContainer.alignment = .width
        historyContainer.spacing = 6
        historyContainer.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(historyContainer)
        // Stretch to full stack width
        historyContainer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        self.uploadsStack = historyContainer

        let clipView = scroll.contentView
        scroll.documentView = stack

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: clipView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
        ])

        return scroll
    }
    #endif

    // MARK: - About Tab

    private func makeAboutTabView() -> NSView {
        let container = NSView()
        container.autoresizingMask = [.width, .height]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 30),
            stack.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -40),
        ])

        // App icon
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 80).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 80).isActive = true
        stack.addArrangedSubview(icon)
        stack.setCustomSpacing(12, after: icon)

        // App name
        let name = NSTextField(labelWithString: BuildVariant.displayName)
        name.font = NSFont.systemFont(ofSize: 22, weight: .bold)
        name.textColor = .labelColor
        stack.addArrangedSubview(name)

        // Version
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let versionLabel = NSTextField(labelWithString: String(format: L("Version %@ (%@)"), version, build))
        versionLabel.font = NSFont.systemFont(ofSize: 12)
        versionLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(versionLabel)
        stack.setCustomSpacing(20, after: versionLabel)

        // Description
        let desc = NSTextField(wrappingLabelWithString: L("A free, open-source screenshot & screen recording tool for macOS.\nFully native, built with Swift and AppKit."))
        desc.font = NSFont.systemFont(ofSize: 13)
        desc.textColor = .labelColor
        desc.alignment = .center
        stack.addArrangedSubview(desc)
        stack.setCustomSpacing(20, after: desc)

        #if OFFLINE
        let offlineNote = NSTextField(wrappingLabelWithString: L("Offline build: upload and cloud storage integrations are removed. Update checks may still connect to MacShot's update server. Screenshots and recordings stay local unless you share or save them yourself."))
        offlineNote.font = NSFont.systemFont(ofSize: 12)
        offlineNote.textColor = .secondaryLabelColor
        offlineNote.alignment = .center
        stack.addArrangedSubview(offlineNote)
        stack.setCustomSpacing(20, after: offlineNote)
        #endif

        // License
        let license = NSTextField(labelWithString: L("Licensed under the GPLv3"))
        license.font = NSFont.systemFont(ofSize: 11)
        license.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(license)
        stack.setCustomSpacing(20, after: license)

        // Screen Info (debug) — gathers display & capture metadata, copies to clipboard
        let screenInfoBtn = NSButton(title: L("Copy Screen Info"), target: self, action: #selector(copyScreenInfo))
        screenInfoBtn.bezelStyle = .rounded
        screenInfoBtn.font = NSFont.systemFont(ofSize: 11)
        screenInfoBtn.tag = 9999  // tag for lookup in action handler
        stack.addArrangedSubview(screenInfoBtn)

        let screenInfoHint = NSTextField(labelWithString: L("Copies display and capture diagnostics to clipboard"))
        screenInfoHint.font = NSFont.systemFont(ofSize: 10)
        screenInfoHint.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(screenInfoHint)

        return container
    }

    @objc private func copyScreenInfo() {
        if #available(macOS 14.0, *) {
            Task { @MainActor in
                var lines: [String] = []
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                lines.append("macshot \(version) (\(build))")
                lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
                lines.append("")
                lines.append("=== NSScreen Info ===")
                for (i, screen) in NSScreen.screens.enumerated() {
                    let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0
                    let cs = screen.colorSpace?.cgColorSpace
                    // CGDisplayCopyColorSpace reads the display ICC profile directly,
                    // bypassing NSScreen — helps diagnose DisplayLink/driver issues.
                    let cgCS = CGDisplayCopyColorSpace(id)
                    lines.append("Screen \(i): \(screen.localizedName) (ID: \(id))")
                    lines.append("  frame: \(screen.frame)")
                    lines.append("  backingScale: \(screen.backingScaleFactor)")
                    lines.append("  NSScreen.colorSpace: \(cs?.name as String? ?? "nil")")
                    lines.append("  CGDisplayCopyColorSpace: \(cgCS.name as String? ?? "nil")")
                    lines.append("  cs model: \(cs?.model.rawValue ?? -1)")
                    lines.append("")
                }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                    lines.append("=== ScreenCaptureKit Capture Info ===")
                    for display in content.displays {
                        let filter = SCContentFilter(display: display, excludingWindows: [])
                        let config = SCStreamConfiguration()
                        config.width = display.width
                        config.height = display.height
                        config.captureResolution = .best
                        config.colorSpaceName = CGColorSpace.sRGB as CFString
                        if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                            lines.append("Display \(display.displayID) (\(display.width)x\(display.height)):")
                            lines.append("  CGImage size: \(img.width)x\(img.height)")
                            lines.append("  bitsPerComponent: \(img.bitsPerComponent)")
                            lines.append("  bitsPerPixel: \(img.bitsPerPixel)")
                            lines.append("  bytesPerRow: \(img.bytesPerRow)")
                            lines.append("  bitmapInfo: \(img.bitmapInfo.rawValue)")
                            lines.append("  alphaInfo: \(img.alphaInfo.rawValue)")
                            lines.append("  colorSpace: \(img.colorSpace?.name as String? ?? "nil")")
                            lines.append("  cs model: \(img.colorSpace?.model.rawValue ?? -1)")
                            lines.append("")
                        }
                    }
                } catch {
                    lines.append("Capture error: \(error.localizedDescription)")
                }
                let result = lines.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result, forType: .string)
                // Flash the button title to confirm
                if let btn = self.window?.contentView?.viewWithTag(9999) as? NSButton {
                    btn.title = L("Copied!")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { btn.title = L("Copy Screen Info") }
                }
            }
        }
    }

    #if !OFFLINE
    private func updateGDriveStatus() {
        if GoogleDriveUploader.shared.isSignedIn {
            gdriveStatusLabel?.stringValue = GoogleDriveUploader.shared.userEmail ?? L("Signed in")
            gdriveStatusLabel?.textColor = .labelColor
        } else {
            gdriveStatusLabel?.stringValue = L("Not signed in")
            gdriveStatusLabel?.textColor = .secondaryLabelColor
        }
    }

    private func updateGDriveButton() {
        if GoogleDriveUploader.shared.isSignedIn {
            gdriveSignInBtn?.title = L("Sign Out")
        } else {
            gdriveSignInBtn?.title = L("Sign In with Google")
        }
    }

    @objc private func uploadProviderChanged(_ sender: NSPopUpButton) {
        let provider: String
        switch sender.indexOfSelectedItem {
        case 1: provider = "gdrive"
        case 2: provider = "s3"
        default: provider = "imgbb"
        }
        UserDefaults.standard.set(provider, forKey: "uploadProvider")
    }

    @objc private func gdriveSignInTapped(_ sender: NSButton) {
        if GoogleDriveUploader.shared.isSignedIn {
            GoogleDriveUploader.shared.signOut()
            updateGDriveStatus()
            updateGDriveButton()
        } else {
            GoogleDriveUploader.shared.signIn(from: window) { [weak self] success in
                guard let self = self, success else {
                    self?.updateGDriveStatus()
                    self?.updateGDriveButton()
                    return
                }
                self.window?.makeKeyAndOrderFront(nil)
                self.updateGDriveButton()
                // Fetch email then update status label
                GoogleDriveUploader.shared.fetchUserEmail { [weak self] in
                    self?.updateGDriveStatus()
                }
            }
        }
    }

    @objc private func gdriveFolderChanged(_ sender: NSTextField) {
        UserDefaults.standard.set(gdriveFolderField.stringValue, forKey: "gdriveFolderName")
    }

    @objc private func s3FieldChanged(_ sender: NSTextField) {
        UserDefaults.standard.set(s3EndpointField.stringValue, forKey: "s3Endpoint")
        UserDefaults.standard.set(s3RegionField.stringValue, forKey: "s3Region")
        UserDefaults.standard.set(s3BucketField.stringValue, forKey: "s3Bucket")
        UserDefaults.standard.set(s3AccessKeyField.stringValue, forKey: "s3AccessKeyID")
        UserDefaults.standard.set(s3SecretKeyField.stringValue, forKey: "s3SecretAccessKey")
        UserDefaults.standard.set(s3PublicURLField.stringValue, forKey: "s3PublicURLBase")
        UserDefaults.standard.set(s3PathPrefixField.stringValue, forKey: "s3PathPrefix")
    }

    @objc private func s3PublicReadChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "s3PublicRead")
    }

    @objc private func s3TestTapped(_ sender: NSButton) {
        // Save current field values first
        s3FieldChanged(s3EndpointField)

        guard S3Uploader.shared.isConfigured else {
            s3StatusLabel.stringValue = L("Fill in endpoint, bucket, and credentials first")
            s3StatusLabel.textColor = .systemOrange
            return
        }

        s3TestBtn.isEnabled = false
        s3StatusLabel.stringValue = L("Testing...")
        s3StatusLabel.textColor = .secondaryLabelColor

        // Upload a tiny test file
        let testData = Data("macshot connection test".utf8)
        let testKey = ".macshot_test_\(UUID().uuidString.prefix(8)).txt"
        S3Uploader.shared.upload(data: testData, filename: testKey, contentType: "text/plain") { [weak self] result in
            guard let self = self else { return }
            self.s3TestBtn.isEnabled = true
            switch result {
            case .success:
                self.s3StatusLabel.stringValue = L("Connection successful!")
                self.s3StatusLabel.textColor = .systemGreen
            case .failure(let error):
                self.s3StatusLabel.stringValue = error.localizedDescription
                self.s3StatusLabel.textColor = .systemRed
            }
        }
    }

    private func reloadUploadsTab() {
        guard let stack = uploadsStack else { return }
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }

        let uploads = ((UserDefaults.standard.array(forKey: "imgbbUploads") as? [[String: String]]) ?? [])
            .reversed() as [[String: String]]

        if uploads.isEmpty {
            let lbl = NSTextField(labelWithString: L("No uploads yet."))
            lbl.font = NSFont.systemFont(ofSize: 13)
            lbl.textColor = .secondaryLabelColor
            lbl.alignment = .center
            lbl.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(lbl)
        } else {
            for (i, upload) in uploads.enumerated() {
                let row = makeUploadRow(index: uploads.count - i,
                                        link: upload["link"] ?? "",
                                        deleteURL: upload["deleteURL"] ?? "")
                stack.addArrangedSubview(row)
            }
        }
    }

    private func makeUploadRow(index: Int, link: String, deleteURL: String) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.5).cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 6
        inner.translatesAutoresizingMaskIntoConstraints = false
        inner.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        box.addSubview(inner)

        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: box.topAnchor),
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])

        inner.addArrangedSubview(urlRow(tag: "URL", value: link, copyKey: "link::\(link)"))
        inner.addArrangedSubview(urlRow(tag: "DEL", value: deleteURL, copyKey: "link::\(deleteURL)"))

        return box
    }

    private func urlRow(tag: String, value: String, copyKey: String) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let tagLbl = NSTextField(labelWithString: tag)
        tagLbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        tagLbl.textColor = .secondaryLabelColor
        tagLbl.translatesAutoresizingMaskIntoConstraints = false

        let field = NSTextField(labelWithString: value)
        field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        field.textColor = tag == "URL" ? .labelColor : .secondaryLabelColor
        field.lineBreakMode = .byTruncatingMiddle
        field.isSelectable = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let btn = NSButton(title: L("Copy"), target: self, action: #selector(copyUploadURL(_:)))
        btn.bezelStyle = .rounded
        btn.font = NSFont.systemFont(ofSize: 11)
        btn.identifier = NSUserInterfaceItemIdentifier(copyKey)
        btn.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(tagLbl)
        row.addSubview(field)
        row.addSubview(btn)

        NSLayoutConstraint.activate([
            tagLbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            tagLbl.widthAnchor.constraint(equalToConstant: 34),
            tagLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            btn.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            btn.widthAnchor.constraint(equalToConstant: 52),
            btn.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            field.leadingAnchor.constraint(equalTo: tagLbl.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: btn.leadingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        return row
    }
    #endif

    // MARK: - Layout helpers

    private func sectionHeader(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text.uppercased())
        lbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    /// Width of the right-aligned label column for `labeledRow`. Wide
    /// enough to fit the longest localized string in practice — Polish's
    /// "Szybkie przechwycenie:" (issue #130) used to get clipped at the
    /// old 140pt column. 180pt covers every shipping locale with a bit
    /// of headroom.
    private static let labelColumnWidth: CGFloat = 180

    /// A horizontal row: right-aligned label on the left, controls on the right.
    private func labeledRow(_ labelText: String, controls: [NSView]) -> NSView {
        let lbl = NSTextField(labelWithString: labelText)
        lbl.font = NSFont.systemFont(ofSize: 13)
        lbl.alignment = .right
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.widthAnchor.constraint(equalToConstant: Self.labelColumnWidth).isActive = true

        let row = NSStackView(views: [lbl] + controls)
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// Indents a view to align with the control column.
    private func indented(_ view: NSView) -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        // Label column + row spacing (8pt).
        spacer.widthAnchor.constraint(equalToConstant: Self.labelColumnWidth + 8).isActive = true

        let row = NSStackView(views: [spacer, view])
        row.orientation = .horizontal
        row.spacing = 0
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// Two-column grid of checkboxes in a rounded box, fills parent width.
    private func makeToggleGrid(items: [(tag: Int, label: String)],
                                 defaultsKey: String,
                                 enabledValues: [Int]?) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.5).cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        // Build rows of 2 columns using horizontal stack views inside a vertical stack
        let vStack = NSStackView()
        vStack.orientation = .vertical
        vStack.spacing = 0
        vStack.alignment = .leading
        vStack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(vStack)

        let pad: CGFloat = 8
        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: box.topAnchor, constant: pad),
            vStack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: pad),
            vStack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -pad),
            vStack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -pad),
        ])

        let cols = 2
        let rows = Int(ceil(Double(items.count) / Double(cols)))

        for row in 0..<rows {
            let hStack = NSStackView()
            hStack.orientation = .horizontal
            hStack.distribution = .fillEqually
            hStack.spacing = 0
            hStack.translatesAutoresizingMaskIntoConstraints = false
            // Row must be AT LEAST 28pt so single-line checkboxes still look
            // consistent, but can grow if a translated label wraps to two
            // lines. Without this relaxation, long locale strings get
            // horizontally clipped (issue #130).
            hStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

            for col in 0..<cols {
                let idx = row * cols + col
                if idx < items.count {
                    let item = items[idx]
                    let isEnabled = enabledValues == nil || enabledValues!.contains(item.tag)
                    let cb = NSButton(checkboxWithTitle: item.label, target: self, action: #selector(toggleItemChanged(_:)))
                    cb.state = isEnabled ? .on : .off
                    cb.tag = item.tag
                    cb.identifier = NSUserInterfaceItemIdentifier(defaultsKey)
                    cb.translatesAutoresizingMaskIntoConstraints = false
                    // Let the title wrap when it doesn't fit the column —
                    // the native NSButton checkbox truncates by default.
                    // Word-wrap is graceful; the cell takes a second line
                    // of text when needed instead of swallowing characters.
                    cb.cell?.wraps = true
                    cb.cell?.isScrollable = false
                    cb.cell?.lineBreakMode = .byWordWrapping
                    if let cell = cb.cell as? NSButtonCell {
                        cell.usesSingleLineMode = false
                    }
                    hStack.addArrangedSubview(cb)
                } else {
                    let filler = NSView()
                    filler.translatesAutoresizingMaskIntoConstraints = false
                    hStack.addArrangedSubview(filler)
                }
            }
            vStack.addArrangedSubview(hStack)
            // Stretch row to fill the vStack's width (must be after addArrangedSubview
            // so both views share a common ancestor)
            hStack.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true
        }

        return box
    }

    // MARK: - Load settings

    func refreshShortcutDisplaysForKeyboardLayout() {
        for slot in HotkeyManager.HotkeySlot.allCases {
            hotkeyFields[slot]?.stringValue = HotkeyManager.displayString(for: slot)
        }
        for action in EditorCommandShortcutManager.Action.allCases {
            commandShortcutFields[action]?.stringValue = EditorCommandShortcutManager.displayString(for: action)
        }
    }

    private func loadSettings() {
        // Load shortcut fields
        refreshShortcutDisplaysForKeyboardLayout()

        savePathField.stringValue = SaveDirectoryAccess.displayPath
        selectSaveAction(SaveActionPreference.current)
        copyPathAfterSaveCheckbox.state = ImageSaveService.copyPathAfterSave ? .on : .off

        // Migrate legacy bool to new int setting
        if UserDefaults.standard.object(forKey: "ocrAction") == nil {
            let legacyAutoCopy = UserDefaults.standard.object(forKey: "autoCopyOCRText") as? Bool ?? true
            UserDefaults.standard.set(legacyAutoCopy ? 0 : 1, forKey: "ocrAction")
        }
        ocrActionPopup.selectItem(at: UserDefaults.standard.integer(forKey: "ocrAction"))
        pinPlacementPopup.selectItem(at: pinPlacementPopup.indexOfItem(withRepresentedObject: PinPlacement.current.rawValue))
        captureMenuOrder = CaptureMenuItemID.orderedItems()
        rebuildCaptureMenuOrderRows()

        let copySound = UserDefaults.standard.object(forKey: "playCopySound") as? Bool ?? true
        copySoundCheckbox.state = copySound ? .on : .off
        soundVolumeSlider.isEnabled = copySound
        soundVolumeSlider.integerValue = Int((CaptureSound.volume * 100).rounded())
        soundVolumeLabel.stringValue = "\(soundVolumeSlider.integerValue)%"

        // rememberSelectionCheckbox removed

        let rememberTool = UserDefaults.standard.object(forKey: "rememberLastTool") as? Bool ?? true
        rememberToolCheckbox.state = rememberTool ? .on : .off
        startCapturesInMoveModeCheckbox.state = OverlayView.startCapturesInMoveModeSetting ? .on : .off

        let thumbnail = UserDefaults.standard.object(forKey: "showFloatingThumbnail") as? Bool ?? true
        thumbnailCheckbox.state = thumbnail ? .on : .off
        thumbnailLetterboxCheckbox.state = UserDefaults.standard.bool(forKey: "thumbnailLetterbox") ? .on : .off

        let autoDismiss = UserDefaults.standard.object(forKey: "thumbnailAutoDismiss") as? Int ?? 5
        thumbnailAutoDismissField.integerValue = autoDismiss
        thumbnailAutoDismissStepper.integerValue = autoDismiss

        let stacking = UserDefaults.standard.object(forKey: "thumbnailStacking") as? Bool ?? true
        thumbnailStackingPopup.selectItem(at: stacking ? 0 : 1)

        let clickAction = ThumbnailClickAction.current.rawValue
        if let item = thumbnailClickActionPopup.itemArray.first(where: { $0.representedObject as? String == clickAction }) {
            thumbnailClickActionPopup.select(item)
        }
        let editBehavior = ThumbnailEditBehavior.current.rawValue
        if let item = thumbnailEditBehaviorPopup.itemArray.first(where: { $0.representedObject as? String == editBehavior }) {
            thumbnailEditBehaviorPopup.select(item)
        }

        let thumbnailCorner = UserDefaults.standard.string(forKey: "thumbnailCorner") ?? "bottomRight"
        switch thumbnailCorner {
        case "bottomLeft": thumbnailCornerPopup.selectItem(at: 1)
        case "topRight": thumbnailCornerPopup.selectItem(at: 2)
        case "topLeft": thumbnailCornerPopup.selectItem(at: 3)
        default: thumbnailCornerPopup.selectItem(at: 0)
        }

        let launchAtLogin = UserDefaults.standard.bool(forKey: "launchAtLogin")
        launchAtLoginCheckbox.state = launchAtLogin ? .on : .off

        hideMenuBarIconCheckbox.state = UserDefaults.standard.bool(forKey: "hideMenuBarIcon") ? .on : .off

        let iconMode = UserDefaults.standard.string(forKey: AppDelegate.statusBarIconModeKey) ?? "default"
        menuBarIconModePopup.selectItem(at: iconMode == "symbol" ? 1 : 0)
        menuBarIconSymbolField.stringValue = UserDefaults.standard.string(forKey: AppDelegate.statusBarIconSymbolNameKey) ?? ""
        updateMenuBarIconControlsEnabled()

        let snapGuides = UserDefaults.standard.object(forKey: "snapGuidesEnabled") as? Bool ?? true
        snapGuidesCheckbox.state = snapGuides ? .on : .off
        let boundarySnap = UserDefaults.standard.object(forKey: "boundarySnapEnabled") as? Bool ?? true
        boundarySnapCheckbox.state = boundarySnap ? .on : .off
        let browserElementSnap = UserDefaults.standard.object(
            forKey: OverlayView.browserElementSnapEnabledKey) as? Bool ?? true
        browserElementSnapCheckbox.state = browserElementSnap ? .on : .off
        showToolShortcutsInTooltipsCheckbox.state = UserDefaults.standard.bool(forKey: "showToolShortcutsInTooltips") ? .on : .off

        captureCursorCheckbox.state = UserDefaults.standard.bool(forKey: "captureCursor") ? .on : .off
        overlayPointerDisplayOnlyCheckbox.state = OverlayDisplayScope.pointerDisplayOnly ? .on : .off
        doubleClickToCopyCheckbox.state = (UserDefaults.standard.object(forKey: "doubleClickToCopy") as? Bool ?? true) ? .on : .off
        hideCaptureInstructionsCheckbox.state = UserDefaults.standard.bool(forKey: "hideCaptureInstructions") ? .on : .off
        disableSelectionShadowCheckbox.state = UserDefaults.standard.bool(forKey: "disableSelectionOutsideShadow") ? .on : .off
        filenameTemplateField.stringValue = UserDefaults.standard.string(forKey: FilenameFormatter.userDefaultsKey) ?? FilenameFormatter.defaultTemplate
        updateFilenamePreview()
        recordingFilenameTemplateField.stringValue = UserDefaults.standard.string(forKey: FilenameFormatter.recordingUserDefaultsKey) ?? FilenameFormatter.defaultRecordingTemplate
        updateRecordingFilenamePreview()

        let autoUpdate = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true
        autoUpdateCheckbox.state = autoUpdate ? .on : .off

        betaUpdateCheckbox.state = UserDefaults.standard.bool(forKey: "betaUpdatesEnabled") ? .on : .off

        accentColorWell.color = ToolbarLayout.accentColor
        iconColorWell.color = ToolbarLayout.storedIconColor
        bgColorWell.color = ToolbarLayout.storedBgColor
        if let index = HUDAppearance.allCases.firstIndex(of: HUDAppearance.current) {
            hudAppearancePopup.selectItem(at: index)
        }
        updateThemeColorWellsEnabled()

        let historySize = UserDefaults.standard.object(forKey: "historySize") as? Int ?? 10
        historySizeField.integerValue = historySize
        historySizeStepper.integerValue = historySize
        historyUnlimitedCheckbox.state = UserDefaults.standard.bool(forKey: "historyUnlimited") ? .on : .off
        updateHistoryControlsEnabled()

        // Migrate old bool setting to new int: 0=save, 1=copy, 2=both
        if let oldBool = UserDefaults.standard.object(forKey: "quickModeCopyToClipboard") as? Bool {
            let mode = oldBool ? 1 : 0
            // If old autoCopy was on + save mode, migrate to "both"
            let hadAutoCopy = UserDefaults.standard.object(forKey: "autoCopyToClipboard") as? Bool ?? true
            let migratedMode = (!oldBool && hadAutoCopy) ? 2 : mode
            UserDefaults.standard.set(migratedMode, forKey: QuickCaptureMode.userDefaultsKey)
            UserDefaults.standard.removeObject(forKey: "quickModeCopyToClipboard")
            UserDefaults.standard.removeObject(forKey: "autoCopyToClipboard")
        }
        let quickMode = QuickCaptureMode.current
        quickModePopup.select(
            quickModePopup.itemArray.first { $0.representedObject as? Int == quickMode.rawValue })
        quickCaptureOpenEditorCheckbox.state = UserDefaults.standard.bool(forKey: "quickCaptureOpenEditor") ? .on : .off
        openEditorAfterSelectionCheckbox.state = UserDefaults.standard.bool(forKey: "openEditorAfterSelection") ? .on : .off
        closeEditorAfterCopyCheckbox.state = UserDefaults.standard.bool(forKey: "closeEditorAfterCopy") ? .on : .off

        selectImageFormat(ImageEncoder.format)
        clipboardFormatCheckbox.state = ImageEncoder.clipboardIncludesImageFormat ? .on : .off

        let quality = Int(ImageEncoder.quality * 100)
        qualitySlider.integerValue = quality
        qualityLabel.stringValue = String(format: L("%d%%"), quality)

        downscaleRetinaCheckbox.state = ImageEncoder.downscaleRetina ? .on : .off
        updateQualityVisibility()

        #if !OFFLINE
        imgbbKeyField.stringValue = UserDefaults.standard.string(forKey: "imgbbAPIKey") ?? ""
        #endif

        // Recording
        let recFPS = UserDefaults.standard.integer(forKey: "recordingFPS")
        let mp4Options = [15, 24, 30, 60, 120]
        let fpsIdx = mp4Options.firstIndex(of: recFPS) ?? 2
        recordingFPSPopup.selectItem(at: fpsIdx)

        let onStop = UserDefaults.standard.string(forKey: "recordingOnStop") ?? "editor"
        switch onStop {
        case "finder": recordingOnStopPopup.selectItem(at: 1)
        case "clipboard": recordingOnStopPopup.selectItem(at: 2)
        case "save": recordingOnStopPopup.selectItem(at: 3)
        default: recordingOnStopPopup.selectItem(at: 0)
        }

        recSavePathField.stringValue = SaveDirectoryAccess.recordingDisplayPath

        // Webcam
        let webcamPos = UserDefaults.standard.string(forKey: "webcamPosition") ?? "bottomRight"
        switch webcamPos {
        case "bottomRight": webcamPositionPopup.selectItem(at: 0)
        case "bottomLeft": webcamPositionPopup.selectItem(at: 1)
        case "topRight": webcamPositionPopup.selectItem(at: 2)
        case "topLeft": webcamPositionPopup.selectItem(at: 3)
        default: webcamPositionPopup.selectItem(at: 0)
        }

        webcamSizeSlider.doubleValue = Double(WebcamSize.savedPoints)
        updateWebcamSizeLabel()

        webcamShapePopup.selectItem(at: (UserDefaults.standard.string(forKey: "webcamShape") ?? "circle") == "roundedRect" ? 1 : 0)
        webcamSnapCheckbox.state = WebcamPlacement.snapsToCorners ? .on : .off

        // Scroll Capture
        let autoScroll = UserDefaults.standard.object(forKey: "scrollAutoScrollEnabled") as? Bool ?? false
        scrollAutoScrollCheckbox.state = autoScroll ? .on : .off
        let speed = UserDefaults.standard.object(forKey: "scrollAutoScrollSpeed") as? Int ?? 3
        scrollSpeedPopup.selectItem(at: max(0, min(3, speed - 1)))
        scrollSpeedPopup.isEnabled = autoScroll
        let maxH = UserDefaults.standard.object(forKey: "scrollMaxHeight") as? Int ?? 30000
        scrollMaxHeightField.integerValue = maxH
        scrollMaxHeightStepper.integerValue = maxH
        let frozenDetect = UserDefaults.standard.object(forKey: "scrollFrozenDetection") as? Bool ?? true
        scrollFrozenDetectionCheckbox.state = frozenDetect ? .on : .off
    }

    private func updateQualityVisibility() {
        let raw = imageFormatPopup.selectedItem?.representedObject as? String
        let hasQuality = raw.flatMap(ImageEncoder.Format.init(rawValue:))?.hasQuality ?? false
        qualitySlider.isEnabled = hasQuality
        qualityLabel.textColor = hasQuality ? .labelColor : .tertiaryLabelColor
        qualityRowLabel.textColor = hasQuality ? .labelColor : .tertiaryLabelColor
        // PNG is already on the clipboard, so the option only matters for other formats.
        clipboardFormatCheckbox.isEnabled = raw.flatMap(ImageEncoder.Format.init(rawValue:)).map { $0 != .png } ?? false
    }

    private func selectImageFormat(_ format: ImageEncoder.Format) {
        for item in imageFormatPopup.itemArray {
            if item.representedObject as? String == format.rawValue {
                imageFormatPopup.select(item)
                return
            }
        }
        imageFormatPopup.selectItem(at: 0)
    }

    private func selectSaveAction(_ action: SaveActionPreference) {
        for item in saveActionPopup.itemArray {
            if item.representedObject as? Int == action.rawValue {
                saveActionPopup.select(item)
                return
            }
        }
        saveActionPopup.selectItem(at: 0)
    }

    // MARK: - Actions

    @objc private func browseSavePath(_ sender: NSButton) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = SaveDirectoryAccess.directoryHint()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            SaveDirectoryAccess.save(url: url)
            self?.savePathField.stringValue = url.path
        }
    }

    @objc private func ocrActionChanged(_ sender: NSPopUpButton) {
        UserDefaults.standard.set(sender.indexOfSelectedItem, forKey: "ocrAction")
    }
    @objc private func saveActionChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? Int,
              let action = SaveActionPreference(rawValue: raw) else { return }
        SaveActionPreference.current = action
    }
    @objc private func pinPlacementChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? Int,
              let placement = PinPlacement(rawValue: raw) else { return }
        PinPlacement.current = placement
    }
    @objc private func copyPathAfterSaveChanged(_ sender: NSButton) {
        ImageSaveService.copyPathAfterSave = sender.state == .on
    }
    @objc private func copySoundChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "playCopySound")
        soundVolumeSlider.isEnabled = sender.state == .on
    }
    @objc private func soundVolumeChanged(_ sender: NSSlider) {
        CaptureSound.volume = Float(sender.integerValue) / 100
        soundVolumeLabel.stringValue = "\(sender.integerValue)%"
    }
    @objc private func startCapturesInMoveModeChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: OverlayView.startCapturesInMoveModeKey)
    }
    @objc private func rememberToolChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: "rememberLastTool")
        if !enabled {
            OverlayView.resetRememberedTool()
        }
    }
    @objc private func thumbnailChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "showFloatingThumbnail")
    }
    @objc private func thumbnailAutoDismissChanged(_ sender: NSStepper) {
        thumbnailAutoDismissField.integerValue = sender.integerValue
        UserDefaults.standard.set(sender.integerValue, forKey: "thumbnailAutoDismiss")
    }
    @objc private func thumbnailScaleChanged(_ sender: NSSlider) {
        UserDefaults.standard.set(sender.doubleValue, forKey: "thumbnailScale")
        thumbnailScaleLabel?.stringValue = scalePercentString(sender.doubleValue)
    }
    @objc private func thumbnailLetterboxChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "thumbnailLetterbox")
    }

    private func scalePercentString(_ scale: Double) -> String {
        "\(Int(round(scale * 100)))%"
    }

    @objc private func thumbnailStackingChanged(_ sender: NSPopUpButton) {
        UserDefaults.standard.set(sender.indexOfSelectedItem == 0, forKey: "thumbnailStacking")
    }
    @objc private func thumbnailClickActionChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              ThumbnailClickAction(rawValue: raw) != nil else { return }
        UserDefaults.standard.set(raw, forKey: ThumbnailClickAction.userDefaultsKey)
    }
    @objc private func thumbnailEditBehaviorChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              ThumbnailEditBehavior(rawValue: raw) != nil else { return }
        UserDefaults.standard.set(raw, forKey: ThumbnailEditBehavior.userDefaultsKey)
    }
    @objc private func thumbnailCornerChanged(_ sender: NSPopUpButton) {
        let values = ["bottomRight", "bottomLeft", "topRight", "topLeft"]
        UserDefaults.standard.set(values[sender.indexOfSelectedItem], forKey: "thumbnailCorner")
    }
    @objc private func quickModeChanged(_ sender: NSPopUpButton) {
        guard let rawValue = sender.selectedItem?.representedObject as? Int,
              QuickCaptureMode(rawValue: rawValue) != nil else { return }
        UserDefaults.standard.set(rawValue, forKey: QuickCaptureMode.userDefaultsKey)
    }
    @objc private func quickCaptureOpenEditorChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "quickCaptureOpenEditor")
    }
    @objc private func openEditorAfterSelectionChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "openEditorAfterSelection")
    }
    @objc private func closeEditorAfterCopyChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "closeEditorAfterCopy")
    }
    @objc private func languageChanged(_ sender: NSPopUpButton) {
        let languages = LanguageManager.availableLanguages
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < languages.count else { return }
        LanguageManager.shared.currentLanguage = languages[idx].code
    }
    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/sw33tLie/macshot") { NSWorkspace.shared.open(url) }
    }
    @objc private func imageFormatChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let format = ImageEncoder.Format(rawValue: raw),
              ImageEncoder.isFormatAvailable(format)
        else { return }
        UserDefaults.standard.set(raw, forKey: "imageFormat")
        updateQualityVisibility()
    }
    @objc private func qualityChanged(_ sender: NSSlider) {
        qualityLabel.stringValue = String(format: L("%d%%"), sender.integerValue)
        UserDefaults.standard.set(Double(sender.integerValue) / 100.0, forKey: "imageQuality")
    }
    @objc private func clipboardFormatChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "clipboardIncludesImageFormat")
    }
    @objc private func downscaleRetinaChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "downscaleRetina")
    }
    #if !OFFLINE
    @objc private func imgbbKeyChanged(_ sender: NSTextField) {
        let key = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { UserDefaults.standard.removeObject(forKey: "imgbbAPIKey") }
        else { UserDefaults.standard.set(key, forKey: "imgbbAPIKey") }
    }
    #endif
    @objc private func historySizeChanged(_ sender: NSStepper) {
        historySizeField.integerValue = sender.integerValue
        UserDefaults.standard.set(sender.integerValue, forKey: "historySize")
        UserDefaults.standard.set(false, forKey: "historyUnlimited")
        historyUnlimitedCheckbox.state = .off
        updateHistoryControlsEnabled()
        ScreenshotHistory.shared.pruneToMax()
    }

    @objc private func historyUnlimitedChanged(_ sender: NSButton) {
        let unlimited = sender.state == .on
        UserDefaults.standard.set(unlimited, forKey: "historyUnlimited")
        updateHistoryControlsEnabled()
    }

    @objc private func historyOrderByLastEditChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "historyOrderByLastEdit")
        // Re-sort existing entries to reflect the new preference immediately and
        // persist the new order so it survives a restart.
        ScreenshotHistory.shared.applyHistoryOrderPreference(persist: true)
    }

    private func updateHistoryControlsEnabled() {
        let unlimited = UserDefaults.standard.bool(forKey: "historyUnlimited")
        historySizeField.alphaValue = unlimited ? 0.35 : 1.0
        historySizeStepper.isEnabled = !unlimited
    }
    @objc private func recordingFPSChanged(_ sender: NSPopUpButton) {
        let fpsOptions = [15, 24, 30, 60, 120]
        let fps = fpsOptions[min(sender.indexOfSelectedItem, fpsOptions.count - 1)]
        UserDefaults.standard.set(fps, forKey: "recordingFPS")
    }
    @objc private func editablePointerChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: AppDelegate.editablePointerDefaultsKey)
    }

    @objc private func recordingOnStopChanged(_ sender: NSPopUpButton) {
        let values = ["editor", "finder", "clipboard", "save"]
        UserDefaults.standard.set(values[sender.indexOfSelectedItem], forKey: "recordingOnStop")
    }
    @objc private func hideRecordingHUDChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "hideRecordingHUD")
    }

    @objc private func webcamPositionChanged(_ sender: NSPopUpButton) {
        let values = ["bottomRight", "bottomLeft", "topRight", "topLeft"]
        if let position = WebcamPosition(rawValue: values[sender.indexOfSelectedItem]) {
            WebcamPlacement.saveCorner(position)
        }
    }

    @objc private func webcamSnapChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: WebcamPlacement.snapKey)
    }

    @objc private func webcamSizeChanged(_ sender: NSSlider) {
        WebcamSize.save(points: CGFloat(sender.doubleValue))
        sender.doubleValue = Double(WebcamSize.savedPoints)
        updateWebcamSizeLabel()
    }

    private func updateWebcamSizeLabel() {
        webcamSizeLabel?.stringValue = "\(Int(WebcamSize.savedPoints)) px"
    }

    @objc private func webcamShapeChanged(_ sender: NSPopUpButton) {
        let values = ["circle", "roundedRect"]
        UserDefaults.standard.set(values[sender.indexOfSelectedItem], forKey: "webcamShape")
    }

    @objc private func browseRecSavePath(_ sender: NSButton) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = SaveDirectoryAccess.recordingDirectoryHint()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            SaveDirectoryAccess.saveRecordingDirectory(url: url)
            self?.recSavePathField.stringValue = url.path
        }
    }
    @objc private func clearRecSavePath(_ sender: NSButton) {
        SaveDirectoryAccess.clearRecordingDirectory()
        recSavePathField.stringValue = SaveDirectoryAccess.recordingDisplayPath
    }
    // MARK: - Scroll Capture actions
    @objc private func scrollAutoScrollChanged(_ sender: NSButton) {
        let on = sender.state == .on
        UserDefaults.standard.set(on, forKey: "scrollAutoScrollEnabled")
        scrollSpeedPopup.isEnabled = on
    }
    @objc private func scrollSpeedChanged(_ sender: NSPopUpButton) {
        // 0=Slow(1), 1=Medium(2), 2=Fast(3), 3=VeryFast(4)
        UserDefaults.standard.set(sender.indexOfSelectedItem + 1, forKey: "scrollAutoScrollSpeed")
    }
    @objc private func scrollMaxHeightChanged(_ sender: NSStepper) {
        scrollMaxHeightField.integerValue = sender.integerValue
        UserDefaults.standard.set(sender.integerValue, forKey: "scrollMaxHeight")
    }
    @objc private func scrollFrozenDetectionChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "scrollFrozenDetection")
    }
    @objc private func toggleItemChanged(_ sender: NSButton) {
        let key = sender.identifier?.rawValue ?? "enabledTools"
        let allTools: [AnnotationTool] = [.select, .pencil, .line, .arrow, .rectangle,
                                          .ellipse, .marker, .text, .number, .pixelate, .highlight, .loupe, .stamp,
                                          .colorSampler, .measure]
        let defaultValues: [Int] = key == "enabledTools" ? allTools.map { $0.rawValue } : ToolbarActionPreferences.defaultEnabledRawValues
        var enabled = UserDefaults.standard.array(forKey: key) as? [Int] ?? defaultValues
        if sender.state == .on { if !enabled.contains(sender.tag) { enabled.append(sender.tag) } }
        else { enabled.removeAll { $0 == sender.tag } }
        UserDefaults.standard.set(enabled, forKey: key)
    }
    @objc private func accentColorChanged(_ sender: NSColorWell) {
        ToolbarLayout.saveAccentColor(sender.color)
        notifyToolbarColorChange()
        updateThemePresetSelection()
    }
    @objc private func iconColorChanged(_ sender: NSColorWell) {
        ToolbarLayout.saveIconColor(sender.color)
        notifyToolbarColorChange()
        updateThemePresetSelection()
    }
    @objc private func bgColorChanged(_ sender: NSColorWell) {
        ToolbarLayout.saveBgColor(sender.color)
        notifyToolbarColorChange()
        updateThemePresetSelection()
    }
    // MARK: - Theme presets

    private struct ThemePreset {
        let name: String
        let accent: NSColor
        let icon: NSColor
        let bg: NSColor

        static let all: [ThemePreset] = [
            ThemePreset(name: "Default",
                        accent: ToolbarLayout.defaultAccentColor,
                        icon:   ToolbarLayout.defaultIconColor,
                        bg:     ToolbarLayout.defaultBgColor),
            ThemePreset(name: "Classic",
                        accent: NSColor(calibratedRed: 0.00, green: 0.48, blue: 1.00, alpha: 1.0),
                        icon:   .white,
                        bg:     NSColor(white: 0.12, alpha: 1.0)),
            ThemePreset(name: "Ocean",
                        accent: NSColor(calibratedRed: 0.20, green: 0.70, blue: 0.75, alpha: 1.0),
                        icon:   .white,
                        bg:     NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.18, alpha: 1.0)),
            ThemePreset(name: "Sunset",
                        accent: NSColor(calibratedRed: 1.00, green: 0.55, blue: 0.20, alpha: 1.0),
                        icon:   .white,
                        bg:     NSColor(calibratedRed: 0.15, green: 0.10, blue: 0.12, alpha: 1.0)),
            ThemePreset(name: "Forest",
                        accent: NSColor(calibratedRed: 0.30, green: 0.75, blue: 0.45, alpha: 1.0),
                        icon:   .white,
                        bg:     NSColor(calibratedRed: 0.08, green: 0.14, blue: 0.10, alpha: 1.0)),
            ThemePreset(name: "Mono",
                        accent: NSColor(white: 0.30, alpha: 1.0),
                        icon:   .white,
                        bg:     NSColor(white: 0.10, alpha: 1.0)),
        ]
    }

    private func makeColorColumn(well: NSColorWell, caption: String) -> NSView {
        let label = NSTextField(labelWithString: caption)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.alignment = .center

        let col = NSStackView(views: [well, label])
        col.orientation = .vertical
        col.alignment = .centerX
        col.spacing = 4
        col.translatesAutoresizingMaskIntoConstraints = false
        return col
    }

    @objc private func hudAppearanceChanged(_ sender: NSPopUpButton) {
        let modes = HUDAppearance.allCases
        let index = sender.indexOfSelectedItem
        guard index >= 0, index < modes.count else { return }
        UserDefaults.standard.set(modes[index].rawValue, forKey: HUDAppearance.defaultsKey)
        updateThemeColorWellsEnabled()
        notifyToolbarColorChange()
    }

    /// The Light appearance uses its own icon and background colors, so the
    /// theme's would seem to do nothing there. Follow System keeps them: they
    /// apply whenever the system is dark.
    private func updateThemeColorWellsEnabled() {
        let usesThemeColors = HUDAppearance.current != .light
        iconColorWell?.isEnabled = usesThemeColors
        bgColorWell?.isEnabled = usesThemeColors
    }

    @objc private func themePresetChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        // indexOfSelectedItem is -1 with no selection, which passes "< count".
        guard idx >= 0, idx < ThemePreset.all.count else { return } // "Custom" — no-op
        applyThemePreset(ThemePreset.all[idx])
    }

    private func applyThemePreset(_ preset: ThemePreset) {
        ToolbarLayout.saveAccentColor(preset.accent)
        ToolbarLayout.saveIconColor(preset.icon)
        ToolbarLayout.saveBgColor(preset.bg)
        accentColorWell.color = preset.accent
        iconColorWell.color = preset.icon
        bgColorWell.color = preset.bg
        notifyToolbarColorChange()
        updateThemePresetSelection()
    }

    private func updateThemePresetSelection() {
        guard let popup = themePresetPopup else { return }
        let current = (ToolbarLayout.accentColor, ToolbarLayout.storedIconColor, ToolbarLayout.storedBgColor)
        for (i, preset) in ThemePreset.all.enumerated() {
            if colorsClose(current.0, preset.accent) &&
               colorsClose(current.1, preset.icon) &&
               colorsClose(current.2, preset.bg) {
                popup.selectItem(at: i)
                return
            }
        }
        // No match — select "Custom" (the last item)
        popup.selectItem(at: ThemePreset.all.count)
    }

    /// Compare two NSColors in sRGB with a small tolerance (color picker rounding).
    private func colorsClose(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
        let tol: CGFloat = 0.01
        return abs(x.redComponent - y.redComponent) < tol
            && abs(x.greenComponent - y.greenComponent) < tol
            && abs(x.blueComponent - y.blueComponent) < tol
            && abs(x.alphaComponent - y.alphaComponent) < tol
    }
    private func notifyToolbarColorChange() {
        NotificationCenter.default.post(name: .toolbarColorsDidChange, object: nil)
    }

    // MARK: - Default colors

    private func makeDefaultColorsGrid() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        presetColorStack = stack
        rebuildPresetColorRows()
        return stack
    }

    private func rebuildPresetColorRows() {
        guard let stack = presetColorStack else { return }
        // Release the shared color panel from a well that is about to go away; otherwise
        // the panel keeps driving a removed well whose tag now names a different swatch.
        deactivatePresetColorWells(in: stack)
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        updatePresetColorAddButton()

        let colors = PresetColorPalette.colors
        guard !colors.isEmpty else {
            let empty = NSTextField(labelWithString: L("No default colors."))
            empty.font = NSFont.systemFont(ofSize: 11)
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
            return
        }

        for start in stride(from: 0, to: colors.count, by: Self.presetColorsPerRow) {
            var cells: [NSView] = []
            for index in start..<min(start + Self.presetColorsPerRow, colors.count) {
                let well = OpaqueColorWell(frame: NSRect(x: 0, y: 0, width: 44, height: 32))
                well.color = colors[index]
                well.tag = index
                well.target = self
                well.action = #selector(presetColorChanged(_:))

                let remove = NSButton(title: "", target: self, action: #selector(removePresetColor(_:)))
                remove.image = NSImage(systemSymbolName: "minus.circle.fill", accessibilityDescription: L("Delete"))
                remove.isBordered = false
                remove.imagePosition = .imageOnly
                remove.contentTintColor = .secondaryLabelColor
                remove.toolTip = L("Delete")
                remove.tag = index
                remove.translatesAutoresizingMaskIntoConstraints = false
                remove.widthAnchor.constraint(equalToConstant: 16).isActive = true
                remove.heightAnchor.constraint(equalToConstant: 16).isActive = true

                let cell = NSStackView(views: [well, remove])
                cell.orientation = .horizontal
                cell.spacing = 0
                cell.alignment = .centerY
                cells.append(cell)
            }

            let row = NSStackView(views: cells)
            row.orientation = .horizontal
            row.spacing = 12
            row.alignment = .centerY
            stack.addArrangedSubview(row)
        }
    }

    /// Kept in step with `ColorPickerView`, so the settings grid folds the same way.
    private static let presetColorsPerRow = 6

    private func updatePresetColorAddButton() {
        presetColorAddButton?.isEnabled = PresetColorPalette.colors.count < PresetColorPalette.maxCount
    }

    private func deactivatePresetColorWells(in view: NSView) {
        for subview in view.subviews {
            if let well = subview as? NSColorWell, well.isActive { well.deactivate() }
            deactivatePresetColorWells(in: subview)
        }
    }

    @objc private func presetColorChanged(_ sender: NSColorWell) {
        var colors = PresetColorPalette.colors
        // Swatches are stored as opaque sRGB hex; a color without an sRGB form (a pattern)
        // can't be stored, so the well goes back to the saved swatch instead.
        guard sender.tag < colors.count, PresetColorPalette.hex(sender.color) != nil else {
            if sender.tag < colors.count { sender.color = colors[sender.tag] }
            return
        }
        colors[sender.tag] = sender.color.withAlphaComponent(1)
        PresetColorPalette.save(colors)
    }

    @objc private func addPresetColor(_ sender: NSButton) {
        var colors = PresetColorPalette.colors
        guard colors.count < PresetColorPalette.maxCount else {
            updatePresetColorAddButton()
            return
        }
        colors.append(colors.last ?? .systemRed)
        PresetColorPalette.save(colors)
        rebuildPresetColorRows()
    }

    @objc private func removePresetColor(_ sender: NSButton) {
        var colors = PresetColorPalette.colors
        guard sender.tag < colors.count else { return }
        colors.remove(at: sender.tag)
        PresetColorPalette.save(colors)
        rebuildPresetColorRows()
    }

    @objc private func resetPresetColorsClicked(_ sender: NSButton) {
        PresetColorPalette.reset()
        rebuildPresetColorRows()
    }

    @objc private func copyUploadURL(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, id.hasPrefix("link::") else { return }
        let url = String(id.dropFirst(6))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        let orig = sender.title
        sender.title = "✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { sender.title = orig }
    }
    @objc private func snapGuidesChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "snapGuidesEnabled")
    }
    @objc private func boundarySnapChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "boundarySnapEnabled")
    }
    @objc private func browserElementSnapChanged(_ sender: NSButton) {
        UserDefaults.standard.set(
            sender.state == .on,
            forKey: OverlayView.browserElementSnapEnabledKey)
    }
    @objc private func captureCursorChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "captureCursor")
    }
    @objc private func overlayPointerDisplayOnlyChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: OverlayDisplayScope.userDefaultsKey)
    }
    @objc private func doubleClickToCopyChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "doubleClickToCopy")
    }
    @objc private func hideBottomToolbarChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: OverlayView.hideBottomToolbarKey)
    }

    @objc private func hideCaptureInstructionsChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "hideCaptureInstructions")
    }
    @objc private func disableSelectionShadowChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "disableSelectionOutsideShadow")
    }
    @objc private func filenameTemplateCommitted(_ sender: NSTextField) {
        let trimmed = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? FilenameFormatter.defaultTemplate : sender.stringValue
        if trimmed.isEmpty {
            sender.stringValue = FilenameFormatter.defaultTemplate
        }
        UserDefaults.standard.set(value, forKey: FilenameFormatter.userDefaultsKey)
        updateFilenamePreview()
    }

    @objc private func filenameTemplateReset(_ sender: NSButton) {
        filenameTemplateField.stringValue = FilenameFormatter.defaultTemplate
        UserDefaults.standard.set(FilenameFormatter.defaultTemplate, forKey: FilenameFormatter.userDefaultsKey)
        updateFilenamePreview()
    }

    fileprivate func updateFilenamePreview() {
        guard let field = filenameTemplateField, let preview = filenameTemplatePreview else { return }
        let raw = field.stringValue
        let template = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? FilenameFormatter.defaultTemplate : raw
        let sampleDate = sampleFilenameDate()
        let sampleWindow = template.contains("{window}") ? "Example Window" : nil
        let sampleIndex = template.contains("{index}") ? 1 : nil
        let base = FilenameFormatter.formatRelativePath(
            template: template, windowTitle: sampleWindow, appName: "Safari", index: sampleIndex, date: sampleDate
        ).joined(separator: "/")
        preview.stringValue = "\(L("Preview:")) \(base).\(ImageEncoder.fileExtension)"
    }

    @objc private func recordingFilenameTemplateCommitted(_ sender: NSTextField) {
        let trimmed = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? FilenameFormatter.defaultRecordingTemplate : sender.stringValue
        if trimmed.isEmpty {
            sender.stringValue = FilenameFormatter.defaultRecordingTemplate
        }
        UserDefaults.standard.set(value, forKey: FilenameFormatter.recordingUserDefaultsKey)
        updateRecordingFilenamePreview()
    }

    @objc private func recordingFilenameTemplateReset(_ sender: NSButton) {
        recordingFilenameTemplateField.stringValue = FilenameFormatter.defaultRecordingTemplate
        UserDefaults.standard.set(FilenameFormatter.defaultRecordingTemplate, forKey: FilenameFormatter.recordingUserDefaultsKey)
        updateRecordingFilenamePreview()
    }

    fileprivate func updateRecordingFilenamePreview() {
        guard let field = recordingFilenameTemplateField, let preview = recordingFilenameTemplatePreview else { return }
        let raw = field.stringValue
        let template = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? FilenameFormatter.defaultRecordingTemplate : raw
        let sampleDate = sampleFilenameDate()
        let sampleIndex = template.contains("{index}") ? 1 : nil
        let base = FilenameFormatter.formatRelativePath(
            template: template, appName: "Safari", index: sampleIndex, date: sampleDate,
            fallback: FilenameFormatter.defaultRecordingTemplate
        ).joined(separator: "/")
        preview.stringValue = "\(L("Preview:")) \(base).mp4"
    }

    private func sampleFilenameDate() -> Date {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 4; comps.day = 17
        comps.hour = 14; comps.minute = 22; comps.second = 5
        return Calendar(identifier: .gregorian).date(from: comps) ?? Date()
    }
    @objc private func launchAtLoginChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        UserDefaults.standard.set(enabled, forKey: "launchAtLogin")
        if #available(macOS 13.0, *) {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                #if DEBUG
                print("Failed to update login item: \(error)")
                #endif
            }
        }
    }

    @objc private func urlSchemeChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "urlSchemeEnabled")
    }

    fileprivate var urlSchemeInfoPopover: NSPopover?
    fileprivate var filenameTemplateInfoPopover: NSPopover?

    fileprivate func showURLSchemeInfoPopover(near sourceView: NSView) {
        if let existing = urlSchemeInfoPopover, existing.isShown { return }

        let commands: [(String, String)] = [
            ("macshot://capture",             L("Start area capture")),
            ("macshot://capture-fullscreen",  L("Capture the full screen")),
            ("macshot://capture-last",        L("Re-capture the last selected area")),
            ("macshot://quick-capture",       L("Quick capture (uses your Enter action)")),
            ("macshot://ocr",                 L("Capture area and read text/QR codes")),
            ("macshot://ocr-translate?target=zh-CN", L("Capture, translate, and overlay the text on the image")),
            ("macshot://record",              L("Start area recording")),
            ("macshot://record-fullscreen",   L("Start full-screen recording")),
            ("macshot://stop-recording",      L("Stop the current recording")),
            ("macshot://scroll-capture",      L("Start scroll capture")),
            ("macshot://history",             L("Open the recent captures overlay")),
            ("macshot://settings",            L("Open this settings window")),
            ("macshot://open?file=/path.png", L("Open an image file in the editor")),
            ("macshot://edit?id=<id>",        L("Open a history entry in the editor (keeps annotations editable)")),
        ]

        let title = NSTextField(labelWithString: L("Supported URL Scheme Commands"))
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = NSTextField(wrappingLabelWithString: L("Trigger macshot from Raycast, Alfred, Shortcuts, or any tool that opens URLs."))
        subtitle.font = NSFont.systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.preferredMaxLayoutWidth = 440
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        // NSGridView for perfect column alignment — each row's cmd column and
        // desc column line up precisely regardless of text width.
        let grid = NSGridView(numberOfColumns: 2, rows: commands.count)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 4
        grid.columnSpacing = 16
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .leading

        for (i, entry) in commands.enumerated() {
            let cmdLabel = NSTextField(labelWithString: entry.0)
            cmdLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            cmdLabel.textColor = .labelColor
            cmdLabel.isSelectable = true

            let descLabel = NSTextField(labelWithString: entry.1)
            descLabel.font = NSFont.systemFont(ofSize: 11)
            descLabel.textColor = .secondaryLabelColor

            grid.cell(atColumnIndex: 0, rowIndex: i).contentView = cmdLabel
            grid.cell(atColumnIndex: 1, rowIndex: i).contentView = descLabel
        }

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(title)
        container.addSubview(subtitle)
        container.addSubview(grid)

        let pad: CGFloat = 14
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor, constant: pad),
            title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            title.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),

            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            subtitle.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),

            grid.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 12),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -pad),
        ])

        let vc = NSViewController()
        vc.view = container

        // Compute fitting size for the popover
        container.layoutSubtreeIfNeeded()
        let fitting = container.fittingSize

        let popover = NSPopover()
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.contentSize = fitting
        popover.show(relativeTo: sourceView.bounds, of: sourceView, preferredEdge: .maxY)
        urlSchemeInfoPopover = popover
    }

    @objc private func hideMenuBarIconChanged(_ sender: NSButton) {
        let hidden = sender.state == .on
        UserDefaults.standard.set(hidden, forKey: "hideMenuBarIcon")
        (NSApp.delegate as? AppDelegate)?.setMenuBarIconVisible(!hidden)
    }

    @objc private func menuBarIconModeChanged(_ sender: NSPopUpButton) {
        let mode = sender.indexOfSelectedItem == 1 ? "symbol" : "default"
        UserDefaults.standard.set(mode, forKey: AppDelegate.statusBarIconModeKey)
        updateMenuBarIconControlsEnabled()
        (NSApp.delegate as? AppDelegate)?.refreshStatusBarIcon()
    }

    @objc private func menuBarIconPresetChanged(_ sender: NSPopUpButton) {
        // Pull-down: index 0 is the "Presets" label; real symbols start at 1.
        guard sender.indexOfSelectedItem >= 1,
              let symbol = sender.titleOfSelectedItem, !symbol.isEmpty else { return }
        menuBarIconSymbolField.stringValue = symbol
        applyMenuBarIconSymbol(symbol)
    }

    @objc private func menuBarIconSymbolChanged(_ sender: NSTextField) {
        applyMenuBarIconSymbol(sender.stringValue)
    }

    private func applyMenuBarIconSymbol(_ rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            UserDefaults.standard.removeObject(forKey: AppDelegate.statusBarIconSymbolNameKey)
        } else {
            UserDefaults.standard.set(name, forKey: AppDelegate.statusBarIconSymbolNameKey)
        }
        (NSApp.delegate as? AppDelegate)?.refreshStatusBarIcon()
    }

    /// Enables the symbol field + preset picker only in "Custom symbol" mode.
    private func updateMenuBarIconControlsEnabled() {
        let custom = menuBarIconModePopup.indexOfSelectedItem == 1
        menuBarIconSymbolField.isEnabled = custom
        menuBarIconPresetPopup.isEnabled = custom
    }

    @objc private func autoUpdateChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "SUEnableAutomaticChecks")
    }

    @objc private func betaUpdateChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "betaUpdatesEnabled")
    }

    private var translationEngine = NSPopUpButton()
    private var translationSource = NSPopUpButton()
    private var translationTarget = NSPopUpButton()
    private var translationModel = NSPopUpButton()
    private var translationKey = NSSecureTextField()
    private var translationAPIOptions = NSStackView()
    private var translationDownload = NSButton()
    private var translationKeyStatus = NSTextField(labelWithString: "")
    private var translationRegion = NSPopUpButton()
    private var translationRegionRow = NSView()
    private var translationNote = NSTextField(wrappingLabelWithString: "")
    private var displayedTranslationStore: TranslationKeychain?

    private func addTranslationSettings(to stack: NSStackView) {
        func popup(_ entries: [(String, String)], action: Selector) -> NSPopUpButton {
            let control = NSPopUpButton()
            for (title, value) in entries {
                control.addItem(withTitle: title)
                control.lastItem?.representedObject = value
            }
            control.target = self
            control.action = action
            return control
        }

        func add(_ view: NSView, spacing: CGFloat = 8) {
            stack.addArrangedSubview(view)
            stack.setCustomSpacing(spacing, after: view)
        }

        add(sectionHeader(L("Translation")), spacing: 10)
        var providers = [(L("Google Translate"), TranslationProvider.google.rawValue),
                         ("DeepSeek", TranslationProvider.deepSeek.rawValue),
                         ("Qwen-MT", TranslationProvider.qwenMT.rawValue)]
        if TranslationService.appleTranslationAvailable {
            providers.insert((L("Apple (on-device)"), TranslationProvider.apple.rawValue), at: 0)
        }
        translationEngine = popup(providers, action: #selector(translationProviderChanged(_:)))
        add(labeledRow(L("Engine:"), controls: [translationEngine]))

        let locale = Locale(identifier: LanguageManager.shared.resolvedLanguage)
        let english = locale.localizedString(forLanguageCode: "en") ?? "English"
        translationSource = popup([(L("Auto"), TranslationSource.auto.rawValue),
                                   (english, TranslationSource.english.rawValue)],
                                  action: #selector(translationSourceChanged(_:)))
        add(labeledRow(translationLabel("Translate from:"), controls: [translationSource]))
        translationTarget = popup(TranslationService.availableLanguages.map { language in
            let id = language.code == "zh-CN" ? "zh-Hans" : language.code == "zh-TW" ? "zh-Hant" : language.code
            return (locale.localizedString(forIdentifier: id) ?? language.name, language.code)
        }, action: #selector(translationTargetChanged(_:)))
        add(labeledRow(L("Translate to:"), controls: [translationTarget]))

        translationModel = popup([], action: #selector(translationModelChanged(_:)))
        translationRegion = popup([(translationLabel("Beijing"), QwenMTRegion.beijing.rawValue),
                                   (translationLabel("Singapore"), QwenMTRegion.singapore.rawValue)],
                                  action: #selector(translationRegionChanged(_:)))
        translationRegionRow = labeledRow(translationLabel("Region:"), controls: [translationRegion])
        translationKey = NSSecureTextField()
        translationKey.placeholderString = translationLabel("Enter or replace key")
        translationKey.widthAnchor.constraint(equalToConstant: 222).isActive = true
        let save = NSButton(title: L("Save"), target: self, action: #selector(saveTranslationKey(_:)))
        translationKeyStatus = NSTextField(wrappingLabelWithString: "")
        translationKeyStatus.font = .systemFont(ofSize: 11)
        translationKeyStatus.widthAnchor.constraint(equalToConstant: 340).isActive = true
        translationKeyStatus.isHidden = true
        translationNote = NSTextField(wrappingLabelWithString: "")
        translationNote.textColor = .secondaryLabelColor
        translationNote.font = .systemFont(ofSize: 11)
        translationNote.widthAnchor.constraint(equalToConstant: 340).isActive = true
        translationAPIOptions = NSStackView(views: [
            labeledRow(translationLabel("Model:"), controls: [translationModel]),
            translationRegionRow,
            labeledRow(L("API key:"), controls: [translationKey, save]),
            indented(translationKeyStatus), indented(translationNote)
        ])
        translationAPIOptions.orientation = .vertical
        translationAPIOptions.alignment = .leading
        translationAPIOptions.spacing = 6
        add(translationAPIOptions)

        translationDownload = NSButton(title: L("Download language packs in System Settings…"),
                                       target: self, action: #selector(openTranslationSettings))
        translationDownload.bezelStyle = .inline
        translationDownload.isBordered = false
        translationDownload.contentTintColor = .linkColor
        translationDownload.font = .systemFont(ofSize: 10)
        add(indented(translationDownload), spacing: 20)
        refreshTranslationSettings()
    }

    private func refreshTranslationSettings() {
        let provider = TranslationService.provider
        translationEngine.selectItem(at: translationEngine.indexOfItem(withRepresentedObject: provider.rawValue))
        let source = provider == .apple ? TranslationSource.auto : TranslationService.sourceLanguage
        translationSource.selectItem(at: translationSource.indexOfItem(withRepresentedObject: source.rawValue))
        translationSource.isEnabled = provider != .apple
        let supported = Set(TranslationService.targetLanguages.map(\.code))
        for item in translationTarget.itemArray {
            item.isHidden = !supported.contains(item.representedObject as? String ?? "")
        }
        translationTarget.selectItem(at: translationTarget.indexOfItem(withRepresentedObject: TranslationService.targetLanguage))
        translationDownload.isHidden = provider != .apple
        let model = TranslationService.model(for: provider)
        if displayedTranslationStore != model?.keychain {
            translationKey.stringValue = ""
            translationKeyStatus.isHidden = true
            displayedTranslationStore = model?.keychain
        }
        translationAPIOptions.isHidden = model == nil
        guard let model else { return }
        let choices: [String]
        let selected: String
        translationRegionRow.isHidden = provider != .qwenMT
        switch model {
        case .deepSeek(let value):
            choices = DeepSeekModel.allCases.map(\.rawValue)
            selected = value.rawValue
            translationNote.stringValue = translationLabel("DeepSeek receives recognized text. API usage may incur charges. Your key is stored in Keychain.")
        case .qwenMT(let value, let region):
            choices = QwenMTModel.allCases.map(\.rawValue)
            selected = value.rawValue
            translationRegion.selectItem(at: translationRegion.indexOfItem(withRepresentedObject: region.rawValue))
            translationNote.stringValue = translationLabel("Use an Alibaba Cloud Model Studio API key for the selected region. Qwen-MT receives recognized text. Charges may apply. Keys are stored separately by region in Keychain.")
        }
        translationModel.removeAllItems()
        translationModel.addItems(withTitles: choices)
        translationModel.selectItem(withTitle: selected)
    }

    @objc private func translationRegionChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let region = QwenMTRegion(rawValue: raw) else { return }
        TranslationService.qwenMTRegion = region
        refreshTranslationSettings()
    }

    @objc private func translationProviderChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let provider = TranslationProvider(rawValue: raw) else { return }
        TranslationService.provider = provider
        refreshTranslationSettings()
    }

    @objc private func translationSourceChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let source = TranslationSource(rawValue: raw) else { return }
        TranslationService.sourceLanguage = source
    }

    @objc private func translationTargetChanged(_ sender: NSPopUpButton) {
        if let code = sender.selectedItem?.representedObject as? String {
            TranslationService.targetLanguage = code
        }
    }

    @objc private func translationModelChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.titleOfSelectedItem else { return }
        if let model = DeepSeekModel(rawValue: raw) {
            TranslationService.deepSeekModel = model
        } else if let model = QwenMTModel(rawValue: raw) {
            TranslationService.qwenMTModel = model
        }
        refreshTranslationSettings()
    }

    @objc private func saveTranslationKey(_ sender: NSButton) {
        guard let store = displayedTranslationStore else { return }
        let key = translationKey.stringValue
        translationKey.stringValue = ""
        sender.isEnabled = false
        translationKeyStatus.isHidden = true
        let operation = Task.detached { try store.save(key) }
        Task { @MainActor [weak self] in
            let outcome = await operation.result
            sender.isEnabled = true
            guard let self, self.displayedTranslationStore == store else { return }
            switch outcome {
            case .success:
                translationKeyStatus.stringValue = translationLabel("Key saved in Keychain.")
                translationKeyStatus.textColor = .secondaryLabelColor
            case .failure(let error):
                translationKeyStatus.stringValue = TranslationService.message(for: error)
                translationKeyStatus.textColor = .systemRed
            }
            translationKeyStatus.isHidden = false
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // The OCR window and the overlay also change the default target language.
        refreshTranslationSettings()
    }

    @objc private func openTranslationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization.Settings.extension?Translation") {
            NSWorkspace.shared.open(url)
        }
    }

    func showWindow() {
        loadSettings()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        translationKey.stringValue = ""
        translationKeyStatus.isHidden = true
        stopShortcutRecording()
        stopCommandShortcutRecording()
        stopToolShortcutRecording()
        (NSApp.delegate as? AppDelegate)?.returnFocusIfNeeded()
    }

    /// Recording a shortcut suspends every global hotkey, and the recorder
    /// only sees key presses while Settings is key. Switching to another app
    /// mid-recording must not leave the hotkeys off until Settings returns.
    func windowDidResignKey(_ notification: Notification) {
        // The key monitor is shared with the tool-shortcut recorder, so only
        // stop the recorders that suspended the hotkeys.
        if recordingSlot != nil { stopShortcutRecording() }
        if recordingCommandAction != nil { stopCommandShortcutRecording() }
    }
}

// MARK: - NSTextFieldDelegate (live filename preview)

extension SettingsWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === filenameTemplateField {
            // Save on every keystroke so closing the window without pressing
            // Enter doesn't silently lose the edit. Empty value resets to
            // the default template at commit time (see controlTextDidEndEditing).
            UserDefaults.standard.set(field.stringValue, forKey: FilenameFormatter.userDefaultsKey)
            updateFilenamePreview()
        } else if field === recordingFilenameTemplateField {
            UserDefaults.standard.set(field.stringValue, forKey: FilenameFormatter.recordingUserDefaultsKey)
            updateRecordingFilenamePreview()
        } else if field === menuBarIconSymbolField {
            applyMenuBarIconSymbol(field.stringValue)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // On commit, replace empty/whitespace-only values with the default so
        // the user never ends up with a blank template saved.
        guard let field = obj.object as? NSTextField else { return }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if field === filenameTemplateField, trimmed.isEmpty {
            field.stringValue = FilenameFormatter.defaultTemplate
            UserDefaults.standard.set(FilenameFormatter.defaultTemplate, forKey: FilenameFormatter.userDefaultsKey)
            updateFilenamePreview()
        } else if field === recordingFilenameTemplateField, trimmed.isEmpty {
            field.stringValue = FilenameFormatter.defaultRecordingTemplate
            UserDefaults.standard.set(FilenameFormatter.defaultRecordingTemplate, forKey: FilenameFormatter.recordingUserDefaultsKey)
            updateRecordingFilenamePreview()
        }
    }
}

// MARK: - Filename template info popover

extension SettingsWindowController {
    fileprivate func showFilenameTemplateInfoPopover(near sourceView: NSView) {
        if let existing = filenameTemplateInfoPopover, existing.isShown { return }

        let tokens: [(String, String)] = [
            ("{date}",      "2026-04-17"),
            ("{time}",      "14-22-05"),
            ("{timestamp}", "2026-04-17_14-22-05"),
            ("{unix}",      "1745592125"),
            ("{window}",    L("Captured window title (screenshots only, blank otherwise)")),
            ("{index}",     L("Counter for multi-screen captures")),
            ("{random}",    L("8-character random string (e.g. k3j7x9q2)")),
            ("{app}",       "Safari"),
            ("{yyyy}/{MM}/{dd}", "2026/04/17"),
            ("{HH}.{mm}.{ss}",   "14.22.05"),
            ("{ms}",        "042"),
        ]

        let title = NSTextField(labelWithString: L("Filename Template Tokens"))
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = NSTextField(wrappingLabelWithString: L("The file extension is appended automatically. Slashes and colons in {window} become dashes."))
        subtitle.font = NSFont.systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.preferredMaxLayoutWidth = 380
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        let grid = NSGridView(numberOfColumns: 2, rows: tokens.count)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 4
        grid.columnSpacing = 16
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .leading

        for (i, entry) in tokens.enumerated() {
            let tok = NSTextField(labelWithString: entry.0)
            tok.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            tok.textColor = .labelColor
            tok.isSelectable = true

            let desc = NSTextField(labelWithString: entry.1)
            desc.font = NSFont.systemFont(ofSize: 11)
            desc.textColor = .secondaryLabelColor

            grid.cell(atColumnIndex: 0, rowIndex: i).contentView = tok
            grid.cell(atColumnIndex: 1, rowIndex: i).contentView = desc
        }

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(title)
        container.addSubview(subtitle)
        container.addSubview(grid)

        let pad: CGFloat = 14
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor, constant: pad),
            title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            title.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),

            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            subtitle.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),

            grid.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 12),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: pad),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -pad),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -pad),
        ])

        let vc = NSViewController()
        vc.view = container
        container.layoutSubtreeIfNeeded()
        vc.preferredContentSize = container.fittingSize

        let popover = NSPopover()
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.show(relativeTo: sourceView.bounds, of: sourceView, preferredEdge: .maxY)
        filenameTemplateInfoPopover = popover
    }
}

/// A color well for the opaque preset swatches: the color panel hides its opacity slider
/// while this well drives it, since the swatches are stored as 6-digit hex.
private final class OpaqueColorWell: NSColorWell {
    private var panelShowedAlpha: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        if #available(macOS 14.0, *) { supportsAlpha = false }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        if #available(macOS 14.0, *) { supportsAlpha = false }
    }

    override func activate(_ exclusive: Bool) {
        super.activate(exclusive)
        if #available(macOS 14.0, *) { return }
        // Before macOS 14 the panel's alpha setting is global; restore it for the
        // toolbar theme wells, which do keep alpha.
        let panel = NSColorPanel.shared
        if panelShowedAlpha == nil { panelShowedAlpha = panel.showsAlpha }
        panel.showsAlpha = false
    }

    override func deactivate() {
        super.deactivate()
        if let showed = panelShowedAlpha {
            NSColorPanel.shared.showsAlpha = showed
            panelShowedAlpha = nil
        }
    }
}
