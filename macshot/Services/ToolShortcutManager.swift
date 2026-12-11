import Cocoa

/// Manages single-key overlay/editor tool shortcuts.
/// Stored in UserDefaults as a dictionary of action ID → key character.
/// An empty string means the shortcut is disabled (None).
enum ToolShortcutManager {

    /// All configurable overlay shortcut actions with their default keys.
    enum Action: String, CaseIterable {
        // First so a user-assigned key on any later action wins a clash.
        case toggleAutoTrim
        case autoTrimPadding
        case exitUnannotatedCapture
        case select
        case pencil
        case arrow
        case line
        case rectangle
        case ellipse
        case marker
        case text
        case number
        case censor       // pixelate/blur tool
        case highlight    // spotlight tool
        case colorSampler
        case stamp
        case measure
        case loupe
        case moveSelection
        case adjustSelection
        case openInEditor
        case pin
        #if !OFFLINE
        case upload
        #endif
        case copy
        case save
        case ocr
        case scrollCapture
        case beautify
        case invertColors
        case removeBackground
        case translate

        var label: String {
            switch self {
            case .toggleAutoTrim: return L("Auto-trim selection on mouse release")
            case .exitUnannotatedCapture: return L("Exit capture without annotations")
            case .autoTrimPadding:
                return L("Auto-trim padding (px):").trimmingCharacters(in: CharacterSet(charactersIn: " :："))
            case .select: return L("Select & Move")
            case .pencil: return L("Pencil")
            case .arrow: return L("Arrow")
            case .line: return L("Line")
            case .rectangle: return L("Rectangle")
            case .ellipse: return L("Ellipse")
            case .marker: return L("Marker")
            case .text: return L("Text")
            case .number: return L("Number")
            case .censor: return L("Censor")
            case .highlight: return L("Highlight")
            case .colorSampler: return L("Color Picker")
            case .stamp: return L("Stamp")
            case .measure: return L("Measure")
            case .loupe: return L("Loupe")
            case .moveSelection: return L("Move Selection")
            case .adjustSelection: return L("Auto-Adjust Selection")
            case .openInEditor: return L("Open in Editor")
            case .pin: return L("Pin")
            #if !OFFLINE
            case .upload: return L("Upload")
            #endif
            case .copy: return L("Copy")
            case .save: return L("Save")
            case .ocr: return L("OCR & QR")
            case .scrollCapture: return L("Scroll Capture")
            case .beautify: return L("Beautify")
            case .invertColors: return L("Invert Colors")
            case .removeBackground: return L("Remove Background")
            case .translate: return L("Translate")
            }
        }

        var defaultKey: String {
            switch self {
            case .toggleAutoTrim: return "x"
            case .autoTrimPadding: return ""
            case .exitUnannotatedCapture: return ToolShortcutManager.escapeKey
            case .select: return "v"
            case .pencil: return "p"
            case .arrow: return "a"
            case .line: return "l"
            case .rectangle: return "r"
            case .ellipse: return "o"
            case .marker: return "m"
            case .text: return "t"
            case .number: return "n"
            case .censor: return "b"
            case .highlight: return "h"
            case .colorSampler: return "i"
            case .stamp: return "g"
            case .measure: return ""
            case .loupe: return ""
            case .moveSelection: return " "
            case .adjustSelection: return "s"
            case .openInEditor: return "e"
            case .pin: return "f"
            #if !OFFLINE
            case .upload: return "u"
            #endif
            case .copy: return ""
            case .save: return ""
            case .ocr: return ""
            case .scrollCapture: return ""
            case .beautify: return ""
            case .invertColors: return ""
            case .removeBackground: return ""
            case .translate: return ""
            }
        }
    }

    private static let defaultsKey = "overlayToolShortcuts"
    static let escapeKey = "\u{1b}"

    static func recordableKey(for action: Action, event: NSEvent) -> String? {
        guard KeyboardShortcutMatcher.modifiers(in: event).isDisjoint(with: [.command, .option, .control]) else { return nil }
        if event.keyCode == 53 { return action == .exitUnannotatedCapture ? escapeKey : nil }
        return KeyboardShortcutMatcher.semanticCharacter(for: event)
    }

    /// Get the key character for an action. Empty string = disabled.
    static func key(for action: Action) -> String {
        if let dict = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String],
           let key = dict[action.rawValue] {
            return key
        }
        return action.defaultKey
    }

    /// Set the key character for an action. Pass empty string to disable.
    static func setKey(_ key: String, for action: Action) {
        var dict = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        dict[action.rawValue] = key
        UserDefaults.standard.set(dict, forKey: defaultsKey)
        reloadBindings()
    }

    /// Before a selection, only the auto-trim controls accept tool shortcuts.
    static func lookupAction(for character: String, hasSelection: Bool = true) -> ToolbarButtonAction? {
        hasSelection ? bindings.selected[character] : bindings.beforeSelection[character]
    }

    static func isAvailableBeforeSelection(_ key: String, allowsAutoTrim: Bool, reservesCaptureExit: Bool) -> Bool {
        (!reservesCaptureExit || bindings.exitKey != key) && (!allowsAutoTrim || bindings.beforeSelection[key] == nil)
    }

    private static var bindings = makeBindings()

    static func reloadBindings() {
        bindings = makeBindings()
    }

    private static func makeBindings() -> (
        selected: [String: ToolbarButtonAction], beforeSelection: [String: ToolbarButtonAction], exitKey: String
    ) {
        let keys = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        var lookup: [String: ToolbarButtonAction] = [:]
        var beforeSelection: [String: ToolbarButtonAction] = [:]
        for action in Action.allCases {
            let k = keys[action.rawValue] ?? action.defaultKey
            guard !k.isEmpty else { continue }
            switch action {
            case .exitUnannotatedCapture: continue // Capture-only, with annotation and text-input guards.
            case .toggleAutoTrim: beforeSelection[k] = .toggleAutoTrim
            case .autoTrimPadding: beforeSelection[k] = .autoTrimPadding
            case .select: lookup[k] = .tool(.select)
            case .pencil: lookup[k] = .tool(.pencil)
            case .arrow: lookup[k] = .tool(.arrow)
            case .line: lookup[k] = .tool(.line)
            case .rectangle: lookup[k] = .tool(.rectangle)
            case .ellipse: lookup[k] = .tool(.ellipse)
            case .marker: lookup[k] = .tool(.marker)
            case .text: lookup[k] = .tool(.text)
            case .number: lookup[k] = .tool(.number)
            case .censor: lookup[k] = .tool(.pixelate)
            case .highlight: lookup[k] = .tool(.highlight)
            case .colorSampler: lookup[k] = .tool(.colorSampler)
            case .stamp: lookup[k] = .tool(.stamp)
            case .measure: lookup[k] = .tool(.measure)
            case .loupe: lookup[k] = .tool(.loupe)
            case .moveSelection: lookup[k] = .moveSelection
            case .adjustSelection: lookup[k] = .adjustSelection
            case .openInEditor: lookup[k] = .detach
            case .pin: lookup[k] = .pin
            #if !OFFLINE
            case .upload: lookup[k] = .upload
            #endif
            case .copy: lookup[k] = .copy
            case .save: lookup[k] = .save
            case .ocr: lookup[k] = .ocr
            case .scrollCapture: lookup[k] = .scrollCapture
            case .beautify: lookup[k] = .beautify
            case .invertColors: lookup[k] = .invertColors
            case .removeBackground: lookup[k] = .removeBackground
            case .translate: lookup[k] = .translate
            }
        }
        // Keep the existing tool priority once the user has a selection.
        let exit = Action.exitUnannotatedCapture
        return (beforeSelection.merging(lookup) { _, tool in tool }, beforeSelection,
                (keys[exit.rawValue] ?? exit.defaultKey).lowercased())
    }

    /// Display string for a key (for UI).
    static func displayString(for action: Action) -> String {
        let k = key(for: action)
        if k == escapeKey { return "Esc" }
        if k == " " { return L("Space") }
        return k.isEmpty ? L("None") : k.uppercased()
    }

    /// Only advertise a shortcut that reaches this button on the selected canvas.
    static func tooltipShortcut(for toolbarAction: ToolbarButtonAction, reservesCaptureExit: Bool = true) -> String? {
        switch toolbarAction {
        case .undo: return EditorCommandShortcutManager.displayString(for: .undo)
        case .redo: return EditorCommandShortcutManager.displayString(for: .redo)
        default: break
        }

        let action: ToolbarButtonAction = toolbarAction == .loupe ? .tool(.loupe) : toolbarAction
        guard let key = bindings.selected.first(where: { $0.value == action })?.key,
              !reservesCaptureExit || key != bindings.exitKey else { return nil }
        return key == " " ? L("Space") : key
    }
}
