import AVFoundation
import Cocoa
import UniformTypeIdentifiers

@MainActor
protocol OverlayViewDelegate: AnyObject {
    func overlayViewDidFinishSelection(_ rect: NSRect)
    func overlayViewSelectionDidChange(_ rect: NSRect)
    func overlayViewDidCancel()
    func overlayViewDidConfirm()
    func overlayViewDidRequestSave()
    func overlayViewDidRequestSaveAs()
    func overlayViewDidRequestPin()
    func overlayViewDidRequestOCR()
    func overlayViewDidRequestQuickSave()
    func overlayViewDidRequestFileSave()
    func overlayViewDidRequestUpload()
    func overlayViewDidRequestShare(anchorView: NSView?)
    @available(macOS 14.0, *)
    func overlayViewDidRequestRemoveBackground()
    func overlayViewDidRequestEnterRecordingMode()
    func overlayViewDidRequestStartRecording(rect: NSRect)
    func overlayViewDidRequestStopRecording()
    func overlayViewDidRequestDetach()
    func overlayViewDidRequestScrollCapture(rect: NSRect)
    func overlayViewDidRequestStopScrollCapture()
    func overlayViewDidRequestCancelScrollCapture()
    func overlayViewDidRequestToggleAutoScroll()
    func overlayViewDidRequestAccessibilityPermission()
    func overlayViewDidRequestInputMonitoringPermission()
    func overlayViewDidBeginSelection()
    func overlayViewRemoteSelectionDidChange(_ rect: NSRect)
    func overlayViewDidChangeSnapMode()
    func overlayViewRemoteSelectionDidFinish(_ rect: NSRect)
    func overlayViewDidRequestAddCapture()
    func overlayViewDidRequestRestoreLastSelection()
}

extension OverlayViewDelegate {
    func overlayViewDidRequestRestoreLastSelection() {}
    /// ⌘C during scroll capture: stop and put the stitched image on the
    /// clipboard whatever the capture mode. Plain Stop by default.
    func overlayViewDidRequestCopyScrollCapture() { overlayViewDidRequestStopScrollCapture() }
}

/// An entry in the undo/redo history.
enum UndoEntry {
    case added(Annotation)  // annotation was added; undo removes it
    case deleted(Annotation, Int)  // annotation was deleted at index; undo re-inserts it
    /// Image transform (crop/flip/canvas growth): stores the previous image and
    /// a snapshot of every annotation the transform moved, so undo puts both
    /// back together. `previousSnappedWindowImage` is non-nil only for
    /// transforms that also changed the separately-captured window image
    /// beautify's window-snap mode draws from.
    case imageTransform(previousImage: NSImage, previousSnappedWindowImage: NSImage?,
                        annotationSnapshots: [(Annotation, Annotation)])
    /// Property change: stores the annotation and a snapshot taken before the edit.
    case propertyChange(annotation: Annotation, snapshot: Annotation)
    /// Measure scale change: the image-wide scale before it, and the measure
    /// lines it relabelled as they were before.
    case measureCalibration(previous: MeasureCalibration?, annotationSnapshots: [(Annotation, Annotation)])
    /// Several annotations changed together (a multi-selection dragged or
    /// nudged): one undo step restores all of their snapshots.
    case annotationsChange(annotationSnapshots: [(Annotation, Annotation)])

    var annotation: Annotation {
        switch self {
        case .added(let a), .deleted(let a, _): return a
        case .propertyChange(let a, _): return a
        case .imageTransform, .measureCalibration, .annotationsChange:
            return Annotation(
                tool: .measure, startPoint: .zero, endPoint: .zero, color: .clear, strokeWidth: 0)  // dummy
        }
    }
}

/// Snapshot of the mutable editor state.
struct OverlayEditorState {
    var screenshotImage: NSImage?
    var selectionRect: NSRect
    var annotations: [Annotation]
    var undoStack: [UndoEntry]
    var redoStack: [UndoEntry]
    var currentTool: AnnotationTool
    var currentColor: NSColor
    var currentStrokeWidth: CGFloat
    var currentMarkerSize: CGFloat
    var currentNumberSize: CGFloat
    var numberCounter: Int
    var beautifyEnabled: Bool
    var beautifyStyleIndex: Int
    var effectsPreset: ImageEffectPreset
    var effectsBrightness: Float
    var effectsContrast: Float
    var effectsSaturation: Float
    var effectsSharpness: Float
}

class OverlayView: NSView {

    // MARK: - Properties

    weak var overlayDelegate: OverlayViewDelegate?
    var timingMark: ((String) -> Void)?

    override var isOpaque: Bool {
        !usesExternalScreenshotPreview && screenshotImage != nil && !isScrollCapturing && !isRecording && !isEditorMode
    }

    /// When true, hides overlay-only toolbar buttons (record, delay, cancel, move, scroll capture).
    /// Override point for subclasses. EditorView returns true.
    var isEditorMode: Bool { false }
    /// When true, NSScrollView handles zoom/pan/centering. Coordinate transforms become identity.
    var isInsideScrollView: Bool { false }
    /// When in scroll view mode, toolbar strips are added to this view (window content) instead of self.
    weak var chromeParentView: NSView?

    var screenshotImage: NSImage? {
        didSet {
            cachedCompositedImage = nil
            cachedEffectsScreenshot = nil
            cachedOpaqueRect = nil
            // Load the custom beautify background at session start. reset() only
            // runs at session teardown, so the FIRST capture of a freshly-created
            // pooled controller would otherwise render with no custom background
            // (and fall through to a gradient) if beautify was left on with the
            // custom-image style. The beautifyConfig getter is now side-effect-free,
            // so this must be done eagerly. Idempotent.
            if screenshotImage != nil { ensureCustomBeautifyBackgroundLoaded() }
            if captureSourceImage != nil {
                captureSourceImage = screenshotImage
            }
            if usesExternalScreenshotPreview {
                let cgImage = screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                externalScreenshotPreviewUpdater?(cgImage)
            }
            needsDisplay = true
            // Screenshot just arrived (async capture) — enable snap queries now.
            if screenshotImage != nil && windowSnapCooldown {
                windowSnapCooldown = false
                if window?.isVisible == true,
                   state == .idle && snapMode != .off && !snapQueryInFlight {
                    querySnapTarget(at: NSEvent.mouseLocation)
                }
            }
            // Build (or invalidate) the boundary-snap edge index off the main thread.
            boundarySnapBuildGeneration += 1
            boundarySnapIndex = nil
            boundarySnapGuideX = nil
            boundarySnapGuideY = nil
            pendingAutoAdjustSelection = false
            if boundarySnapEnabled, !isEditorMode {
                scheduleBoundarySnapIndexBuild()
            }
        }
    }
    var captureSourceImage: NSImage?
    var externalScreenshotPreviewUpdater: ((CGImage?) -> Void)?
    var usesExternalScreenshotPreview = false {
        didSet { needsDisplay = true }
    }

    // State
    enum State {
        case idle
        case selecting
        case selected
    }

    private(set) var state: State = .idle {
        didSet {
            // A capture starts when its selection does: read the move-mode
            // preference then, never during mouse tracking.
            if oldValue == .idle && state != .idle {
                moveModeEnabledForCapture = OverlayView.startCapturesInMoveModeSetting
            }
        }
    }

    // Zoom — the capture overlay no longer zooms (scroll/pinch zoom was
    // removed). These remain fixed at the identity values so the shared
    // coordinate transforms (viewToCanvas / canvasToView / applyZoomTransform)
    // stay pure pass-throughs; the editor zooms via NSScrollView magnification
    // instead, which doesn't touch these.
    var zoomLevel: CGFloat = 1.0
    var zoomAnchorCanvas: NSPoint = .zero
    var zoomAnchorView: NSPoint = .zero

    // Selection
    private(set) var selectionRect: NSRect = .zero
    /// Selection rect from another overlay (in this view's local coords), drawn during cross-screen drag.
    var remoteSelectionRect: NSRect = .zero
    /// The full (unclipped) remote selection in this view's local coords — used for resize anchor calculation.
    var remoteSelectionFullRect: NSRect = .zero
    private var isResizingRemoteSelection: Bool = false
    private var remoteResizeHandle: ResizeHandle = .none
    private var remoteResizeAnchor: NSPoint = .zero  // the fixed corner during remote resize
    private var selectionStart: NSPoint = .zero
    /// Trackpad/mouse QoL: when the user right-clicks in the empty overlay
    /// (state == .idle), we anchor a selection at that point and let the
    /// cursor resize it with no button held. A subsequent left-click
    /// finalizes, ESC cancels. This mirrors the drag flow but removes the
    /// need to keep pressing — big usability win for large selections on
    /// trackpads.
    private var isAnchoredSelecting: Bool = false
    private var isDraggingSelection: Bool = false
    private var isResizingSelection: Bool = false
    private var resizeHandle: ResizeHandle = .none
    private var dragOffset: NSPoint = .zero
    private var lastDragPoint: NSPoint?  // for shift constraint on flagsChanged
    private var spaceRepositioning: Bool = false  // Space held during drag to reposition
    private var spaceRepositionLast: NSPoint = .zero  // last mouse position when space reposition started

    /// Snapshot of `undoStack.count` taken at the start of a fresh click in `selected` state.
    /// Used by the "double-click to copy" feature to rewind annotations that the first click
    /// (and any in-progress second click) added before triggering the confirm path.
    private var doubleClickUndoBaseline: Int?
    /// Short-lived marker for the Text tool case where the first click opens an empty editor.
    private var textToolDoubleClickCopyDeadline: TimeInterval = 0
    /// Second click of a possible double-click-to-copy, decided on mouse-up:
    /// with trackpad tap-to-click, dragging starts with a double tap, so a
    /// drag that begins with clickCount 2 is still a drag (#467).
    private var pendingDoubleClickCopy: (event: NSEvent, point: NSPoint)?
    /// Timestamp of the last mouse-up (selection, annotation or move drag).
    private var lastMouseUpAt: TimeInterval = -.infinity
    /// Some apps post ⌘C right after any mouse drag to "copy the selection".
    /// A person can't release the mouse and press ⌘C this fast (#477).
    static let injectedCopyWindow: TimeInterval = 0.25

    // Annotations
    var annotations: [Annotation] = [] {
        didSet {
            cachedCompositedImage = nil
            cachedEffectsScreenshot = nil
            // Update move button enabled state when annotations change
            if showToolbars { rebuildToolbarLayout() }
        }
    }
    // An undo depth is not a document identity: undo + a different edit can
    // return to the same depth. Keep identities for the current undo/redo
    // branch so returning to a saved state is clean, but replacing it is not.
    private var undoStateIdentities = [UUID()]
    private var isReplayingRedo = false
    var undoStateIdentity: UUID { undoStateIdentities[undoStack.count] }
    var undoStack: [UndoEntry] = [] {
        didSet {
            if undoStack.count > oldValue.count {
                if !isReplayingRedo {
                    undoStateIdentities.removeSubrange((oldValue.count + 1)...)
                }
                while undoStateIdentities.count <= undoStack.count { undoStateIdentities.append(UUID()) }
            } else if undoStack.count == oldValue.count {
                // Whole-stack replacement (for example, restored annotations).
                undoStateIdentities = (0...undoStack.count).map { _ in UUID() }
            }
            onContentChanged?()
        }
    }
    var redoStack: [UndoEntry] = []
    /// Fired when editable content changes (undo stack, or beautify/effects).
    /// The detached editor uses this to reveal "Done" only once there's an edit.
    var onContentChanged: (() -> Void)?
    private var currentAnnotation: Annotation?
    /// Whether the user is actively drawing/dragging a new annotation.
    var isActivelyDrawing: Bool { currentAnnotation != nil }

    // MARK: - Tool handlers
    private lazy var toolHandlers: [AnnotationTool: AnnotationToolHandler] = {
        let handlers: [AnnotationToolHandler] = [
            PencilToolHandler(),
            MarkerToolHandler(),
            LineToolHandler(),
            ArrowToolHandler(),
            RectangleToolHandler(),
            FilledRectangleToolHandler(),
            EllipseToolHandler(),
            PixelateToolHandler(),
            LoupeToolHandler(),
            MeasureToolHandler(),
            NumberToolHandler(),
            StampToolHandler(),
            HighlightToolHandler(),
        ]
        return Dictionary(uniqueKeysWithValues: handlers.map { ($0.tool, $0) })
    }()
    /// Last tool the user explicitly picked — persisted across app launches.
    private static var lastUsedTool: AnnotationTool = {
        if let raw = UserDefaults.standard.object(forKey: "lastUsedTool") as? Int,
           let tool = AnnotationTool(rawValue: raw), tool != .crop {
            return tool
        }
        return .arrow
    }()
    private static var shouldRememberLastTool: Bool {
        UserDefaults.standard.object(forKey: "rememberLastTool") as? Bool ?? true
    }
    private static var initialTool: AnnotationTool {
        shouldRememberLastTool ? lastUsedTool : .arrow
    }
    static func resetRememberedTool() {
        lastUsedTool = .arrow
        UserDefaults.standard.removeObject(forKey: "lastUsedTool")
    }
    /// Opt-in "Start captures in move mode": a capture starts with no
    /// annotation tool armed, so dragging inside the selection moves it until
    /// a tool is chosen. The remembered tool is still used by the standalone
    /// editor and whenever the setting is off (the default).
    static let startCapturesInMoveModeKey = "startCapturesInMoveMode"
    static var startCapturesInMoveModeSetting: Bool {
        UserDefaults.standard.object(forKey: startCapturesInMoveModeKey) as? Bool ?? false
    }
    /// Snapshot of the preference for the current capture (see `state`).
    private var moveModeEnabledForCapture = OverlayView.startCapturesInMoveModeSetting
    private var hasChosenCaptureTool = false
    private var startsInSelectionMoveMode: Bool {
        moveModeEnabledForCapture && !hasChosenCaptureTool
            && !isEditorMode && !isRecording && !isScrollCapturing
    }
    var currentTool: AnnotationTool = {
        OverlayView.initialTool
    }() {
        didSet {
            hasChosenCaptureTool = true
            if currentTool != .measure { isAwaitingMeasureReference = false }
            // Persist drawing tool choices; skip transient/mode tools
            if OverlayView.shouldRememberLastTool && currentTool != .select && currentTool != .loupe && currentTool != .crop {
                OverlayView.lastUsedTool = currentTool
                UserDefaults.standard.set(currentTool.rawValue, forKey: "lastUsedTool")
            }
        }
    }
    var currentColor: NSColor = {
        if let data = UserDefaults.standard.data(forKey: "lastUsedColor"),
           let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
            return color
        }
        return .systemRed
    }() {
        didSet {
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: currentColor, requiringSecureCoding: true) {
                UserDefaults.standard.set(data, forKey: "lastUsedColor")
            }
            updateToolbarColorSwatch()
        }
    }
    /// currentColor with opacity applied — used for all tools except marker, loupe, measure, pixelate, blur
    private var annotationColor: NSColor { currentColor.withAlphaComponent(currentColorOpacity) }
    var currentStrokeWidth: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "currentStrokeWidth") as? Double
        return saved != nil ? CGFloat(saved!) : 3.0
    }()
    var currentNumberSize: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "numberStrokeWidth") as? Double
        return saved != nil ? CGFloat(saved!) : 3.0
    }()
    var currentMarkerSize: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "markerStrokeWidth") as? Double
        return saved != nil ? CGFloat(saved!) : 3.0
    }()
    var numberCounter: Int = 0
    var numberStartAt: Int = {
        UserDefaults.standard.object(forKey: "numberStartAt") as? Int ?? 1
    }()
    /// Next number value, derived from the annotations currently on the canvas
    /// (issue #211): one past the highest existing number, or `numberStartAt`
    /// when no number annotations exist. Deriving from canvas state means the
    /// sequence resets correctly after any delete, multi-delete, or undo —
    /// no separate counter to keep in sync.
    var nextNumberValue: Int {
        let maxExisting = annotations
            .filter { $0.tool == .number }
            .compactMap { $0.number }
            .max()
        if let maxExisting { return maxExisting + 1 }
        return numberStartAt
    }
    var currentNumberFormat: NumberFormat = {
        NumberFormat(rawValue: UserDefaults.standard.integer(forKey: "numberFormat")) ?? .decimal
    }()

    // Select/move mode
    /// All currently selected annotations (supports multi-select via Shift+Click).
    private var selectedAnnotations: [Annotation] = [] {
        didSet {
            let oldSingle = oldValue.first
            let newSingle = selectedAnnotations.first
            if newSingle !== oldSingle || oldValue.count != selectedAnnotations.count {
                toolOptionsRowView?.clearEditingAnnotation()

                if selectedAnnotations.count == 1, let ann = newSingle {
                    // Load text annotation properties into textEditor so toolbar shows correct state
                    if ann.tool == .text {
                        textEditor.restoreState(from: ann)
                    }
                    toolOptionsRowView?.rebuild(forAnnotation: ann)
                    repositionToolbars()
                } else if selectedAnnotations.isEmpty {
                    if let tool = currentTool as AnnotationTool? {
                        toolOptionsRowView?.rebuild(for: tool)
                        repositionToolbars()
                    }
                } else {
                    // Multi-select: revert to tool options (no per-annotation editing)
                    if let tool = currentTool as AnnotationTool? {
                        toolOptionsRowView?.rebuild(for: tool)
                        repositionToolbars()
                    }
                }
            }
        }
    }

    /// Convenience: the single selected annotation (nil if 0 or 2+ selected).
    private var selectedAnnotation: Annotation? {
        get { selectedAnnotations.count == 1 ? selectedAnnotations.first : nil }
        set {
            if let ann = newValue {
                selectedAnnotations = [ann]
            } else {
                selectedAnnotations = []
            }
        }
    }

    /// Whether an annotation is in the current selection.
    private func isSelected(_ annotation: Annotation) -> Bool {
        selectedAnnotations.contains(where: { $0 === annotation })
    }
    private var isDraggingAnnotation: Bool = false
    private var didMoveAnnotation: Bool = false
    /// Pre-move clones of the annotations being dragged, captured on the first
    /// move so the drag can be pushed as an undo entry (and counts as an edit).
    private var preMoveSnapshots: [(annotation: Annotation, snapshot: Annotation)] = []
    private var annotationDragStart: NSPoint = .zero
    /// Two-circle loupe: dragging the small SOURCE circle (re-roots what's
    /// magnified) independently of the lens.
    private var isDraggingLoupeSource: Bool = false
    private var loupeSourceDragStart: NSPoint = .zero
    private var loupeSourceDragOrig: NSRect = .zero
    /// Two-circle loupe: resizing the SOURCE circle (changes the zoom).
    private var isResizingLoupeSource: Bool = false
    /// When ctrl+clicking an already-selected annotation, defer the deselect
    /// to mouseUp so the user can still drag the full multi-selection.
    private weak var shiftClickPendingDeselect: Annotation?
    /// Lasso selection: Ctrl+drag on empty space draws a marquee rectangle.
    private var isLassoSelecting: Bool = false
    private var lassoStart: NSPoint = .zero
    private var lassoRect: NSRect = .zero
    // Long-press-to-select for pencil/marker tools
    private var longPressTimer: Timer?
    private var longPressPoint: NSPoint = .zero
    private var longPressTriggered: Bool = false
    /// Annotation under the cursor when using a non-select drawing tool — enables on-the-fly move without switching tools.
    private var hoveredAnnotation: Annotation?
    /// Delays clearing hoveredAnnotation so the cursor can travel to handles/buttons that sit outside the hit area.
    private var hoveredAnnotationClearTimer: Timer?

    // Text editing — state managed by TextEditingController
    let textEditor = TextEditingController()
    var textEditView: NSTextView? { textEditor.textView }
    /// True for the duration of a single mouseDown that committed an open text
    /// editor, so the text tool dismisses it without placing a new field at the
    /// click point. Reset at the end of mouseDown.
    private var justDismissedTextEditor = false

    // Text box resize state (stays here — tied to mouse drag handling)
    private var isResizingTextBox: Bool = false
    private var textBoxResizeHandle: ResizeHandle = .none
    private var textBoxResizeStart: NSPoint = .zero
    private var textBoxOrigFrame: NSRect = .zero
    // (Text box move handle removed — standard annotation chrome handles movement)

    // Toolbars (drawn inline)
    var bottomButtons: [ToolbarButton] = []
    var rightButtons: [ToolbarButton] = []
    var bottomBarRect: NSRect = .zero
    var rightBarRect: NSRect = .zero
    var showToolbars: Bool = false {
        didSet {
            if showToolbars && !oldValue {
                rebuildToolbarLayout()
            } else if !showToolbars && oldValue {
                bottomStripView?.isHidden = true
                rightStripView?.isHidden = true
                toolOptionsRowView?.isHidden = true
                dismissResolutionBox()
                optionsRowRect = .zero
            }
        }
    }
    /// Settings → Tools → "Hide the bottom toolbar": no tool strip or options
    /// row, so nothing covers the capture; tools are picked with their
    /// keyboard shortcuts instead. The right action strip is unaffected. (#490)
    static let hideBottomToolbarKey = "hideBottomToolbar"
    private var bottomToolbarHiddenBySetting: Bool {
        UserDefaults.standard.bool(forKey: Self.hideBottomToolbarKey)
    }
    private var bottomStripView: ToolbarStripView?
    private var rightStripView: ToolbarStripView?
    private var toolOptionsRowView: ToolOptionsRowView?

    /// Intended overlay-space rect of the options row. .zero when the row is hidden.
    private var optionsRowRect: NSRect = .zero
    // Resolution box (W × H fields + presets). Replaces the old drawn size badge.
    private var resolutionBox: ResolutionBoxView?
    /// Overlay-space frame of the resolution box (for chrome hit-test / cursor /
    /// zoom-badge anchoring). .zero when not shown.
    private var resolutionBoxRect: NSRect = .zero
    private var preSelectionPresetButton: PreSelectionPresetButton?
    private var preSelectionPresetButtonRect: NSRect = .zero

    // Beautify
    var beautifyEnabled: Bool = UserDefaults.standard.bool(forKey: "beautifyEnabled")
    var beautifyStyleIndex: Int = UserDefaults.standard.integer(
        forKey: "beautifyStyleIndex")
    var beautifyMode: BeautifyMode =
        BeautifyMode(rawValue: UserDefaults.standard.integer(forKey: "beautifyMode")) ?? .window
    var beautifyPadding: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "beautifyPadding") as? Double
        return v != nil ? CGFloat(v!) : 48
    }()
    var beautifyCornerRadius: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "beautifyCornerRadius") as? Double
        return v != nil ? CGFloat(v!) : 10
    }()
    var beautifyShadowRadius: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "beautifyShadowRadius") as? Double
        return v != nil ? CGFloat(v!) : 20
    }()
    /// Missing key stays on, so an existing beautify keeps its fill.
    var beautifyBackgroundEnabled: Bool = {
        guard UserDefaults.standard.object(forKey: "beautifyBackgroundEnabled") != nil else { return true }
        return UserDefaults.standard.bool(forKey: "beautifyBackgroundEnabled")
    }()
    private(set) var beautifyBgRadius: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "beautifyBgRadius") as? Double
        return v != nil ? CGFloat(v!) : 8
    }()

    var customBeautifyBackground: NSImage? {
        didSet { cachedBeautifyBgCGImage = nil }
    }
    var beautifyBackgroundBlur: CGFloat = UserDefaults.standard.object(forKey: "beautifyBgBlur") as? CGFloat ?? 0 {
        didSet {
            cachedBeautifyBgCGImage = nil
            prepareBeautifyBackgroundCache()
        }
    }
    private var cachedBeautifyBgCGImage: CGImage?

    func prepareBeautifyBackgroundCache() {
        guard let bg = customBeautifyBackground else { return }
        var cfg = BeautifyConfig(customBackgroundImage: bg, backgroundBlur: beautifyBackgroundBlur)
        cfg.prepareBackgroundCache()
        cachedBeautifyBgCGImage = cfg.cachedBackgroundCGImage
    }

    /// Load the custom beautify background from UserDefaults if the custom style
    /// is selected but the image isn't in memory yet. MUST be called explicitly
    /// (not from the `beautifyConfig` getter) — a getter that mutates state caused
    /// the editor's "Save changes?" prompt to fire on reopen even with no edits,
    /// because the lazy load changed `customBeautifyBackground` after the editor's
    /// clean-state signature was captured. Safe to call repeatedly.
    func ensureCustomBeautifyBackgroundLoaded() {
        guard beautifyStyleIndex == -1, customBeautifyBackground == nil else { return }
        if let data = UserDefaults.standard.data(forKey: "beautifyCustomBgImageData"),
           let img = NSImage(data: data) {
            customBeautifyBackground = img
            prepareBeautifyBackgroundCache()
        }
    }

    var beautifyConfig: BeautifyConfig {
        return BeautifyConfig(
            mode: beautifyMode,
            styleIndex: beautifyStyleIndex,
            padding: beautifyPadding,
            cornerRadius: beautifyCornerRadius,
            shadowRadius: beautifyShadowRadius,
            bgRadius: 0,
            isWindowSnap: selectionIsWindowSnap,
            customBackgroundImage: beautifyStyleIndex == -1 ? customBeautifyBackground : nil,
            backgroundBlur: beautifyBackgroundBlur,
            backgroundEnabled: beautifyBackgroundEnabled,
            cachedBackgroundCGImage: beautifyStyleIndex == -1 ? cachedBeautifyBgCGImage : nil
        )
    }

    var showBeautifyInOptionsRow: Bool = false

    // Image effects
    var effectsPreset: ImageEffectPreset =
        ImageEffectPreset(rawValue: UserDefaults.standard.integer(forKey: "effectsPreset")) ?? .none
    var effectsBrightness: Float = {
        let v = UserDefaults.standard.object(forKey: "effectsBrightness") as? Double
        return v != nil ? Float(v!) : 0
    }()
    var effectsContrast: Float = {
        let v = UserDefaults.standard.object(forKey: "effectsContrast") as? Double
        return v != nil ? Float(v!) : 1.0
    }()
    var effectsSaturation: Float = {
        let v = UserDefaults.standard.object(forKey: "effectsSaturation") as? Double
        return v != nil ? Float(v!) : 1.0
    }()
    var effectsSharpness: Float = {
        let v = UserDefaults.standard.object(forKey: "effectsSharpness") as? Double
        return v != nil ? Float(v!) : 0
    }()

    var effectsConfig: ImageEffectsConfig {
        ImageEffectsConfig(
            preset: effectsPreset,
            brightness: effectsBrightness,
            contrast: effectsContrast,
            saturation: effectsSaturation,
            sharpness: effectsSharpness
        )
    }
    var effectsActive: Bool { !effectsConfig.isIdentity }

    /// Cached effects-processed screenshot for live preview. Invalidated when effects or annotations change.
    var cachedEffectsScreenshot: NSImage?

    // Color picker target
    enum ColorPickerTarget { case drawColor, textBg, textOutline, textGlyphStroke, annotationOutline, loupeOutline }
    private var colorPickerTarget: ColorPickerTarget = .drawColor

    // Beautify toolbar animation
    private var beautifyToolbarAnimProgress: CGFloat = 1.0  // 0..1, 1 = fully settled
    private var beautifyToolbarAnimTimer: Timer?
    private var beautifyToolbarAnimTarget: Bool = false  // target beautify state

    // Tool options row (second row below bottom bar)
    var currentMeasureInPoints: Bool = UserDefaults.standard.bool(forKey: "measureInPoints")
    /// Image-wide real-world scale for the measure tool (nil = px/pt). Change it
    /// through `setMeasureCalibration(_:)` so measure lines and undo follow.
    var measureCalibration: MeasureCalibration?
    /// "Set Scale" without a measure line selected: the next measure line drawn
    /// becomes the reference and opens the scale popover.
    var isAwaitingMeasureReference = false
    // Default ON: measuring outside the capture area is almost always an accident (#212)
    var currentMeasureClampToSelection: Bool = UserDefaults.standard.object(forKey: "measureClampToSelection") as? Bool ?? true
    var currentLineStyle: LineStyle =
        LineStyle(rawValue: UserDefaults.standard.integer(forKey: "currentLineStyle")) ?? .solid
    var currentArrowStyle: ArrowStyle =
        ArrowStyle(rawValue: UserDefaults.standard.integer(forKey: "currentArrowStyle")) ?? .single
    var arrowReversed: Bool =
        UserDefaults.standard.bool(forKey: "arrowReversed")
    var currentRectFillStyle: RectFillStyle =
        RectFillStyle(rawValue: UserDefaults.standard.integer(forKey: "currentRectFillStyle"))
        ?? .stroke
    var currentStampImage: NSImage?  // selected emoji/image for stamp tool
    var currentStampEmoji: String?  // emoji string for highlight tracking
    var currentStampSize: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "stampSize") as? Double
        return v != nil ? CGFloat(v!) : 64
    }()
    private var stampPreviewPoint: NSPoint?  // mouse position for stamp cursor preview
    var currentRectCornerRadius: CGFloat = {
        let v = UserDefaults.standard.object(forKey: "currentRectCornerRadius") as? Double
        return v != nil ? CGFloat(v!) : 0
    }()

    // Stroke width picker popover

    var pencilSmoothMode: Int = {
        // Migrate old bool to new mode: true → 1 (Smooth), false → 0 (None)
        if let old = UserDefaults.standard.object(forKey: "pencilSmoothEnabled") as? Bool {
            UserDefaults.standard.removeObject(forKey: "pencilSmoothEnabled")
            let mode = old ? 1 : 0
            UserDefaults.standard.set(mode, forKey: "pencilSmoothMode")
            return mode
        }
        return UserDefaults.standard.object(forKey: "pencilSmoothMode") as? Int ?? 1
    }()
    var pencilPressureEnabled: Bool =
        UserDefaults.standard.object(forKey: "pencilPressureEnabled") as? Bool ?? false
    var currentPressure: CGFloat = 1.0
    var smartMarkerEnabled: Bool =
        UserDefaults.standard.object(forKey: "smartMarkerEnabled") as? Bool ?? false


    var currentLoupeSize: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "loupeSize") as? Double
        return saved != nil ? CGFloat(saved!) : 120.0
    }()
    var currentLoupeMagnification: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "loupeMagnification") as? Double
        return saved != nil ? CGFloat(saved!) : 2.0
    }()
    var currentLoupeOutlineColor: NSColor = {
        if let data = UserDefaults.standard.data(forKey: "loupeOutlineColor"),
           let c = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
            return c
        }
        return .systemRed
    }()
    var currentLoupeOutlineEnabled: Bool =
        UserDefaults.standard.object(forKey: "loupeOutlineEnabled") as? Bool ?? false
    private var loupeCursorPoint: NSPoint = .zero
    var drawingCursorPoint: NSPoint = .zero
    private var smartMarkerLineHeight: CGFloat?  // detected text line height at cursor (smart marker)
    private var colorSamplerPoint: NSPoint = .zero  // canvas space, for color picker tool
    private var colorSamplerBitmap: NSBitmapImageRep?  // cached bitmap for fast pixel sampling
    // PixPin-style color picker magnifier (Option toggles / always, per settings)
    private var magnifierPanelView: MagnifierPanelView?  // sibling above self, click-through
    private var magnifierKeyMonitor: Any?
    private var magnifierFlagsMonitor: Any?
    private var magnifierShiftWasDown = false
    private var magnifierOptionWasDown = false
    /// Shared across the per-screen overlays: a tap of Option must toggle once
    /// globally, not once per display, and Esc on one display hides it everywhere.
    private static var magnifierToggledOn = false
    /// Identity-keyed rasterization cache: compositedImage() is itself cached,
    /// so the CGImage for it only has to be rendered once per annotation change
    /// instead of on every magnifier frame.
    private var magnifierCachedCGImage: (source: NSImage, cg: CGImage)?
    // Auto-measure preview (live while holding 1 or 2 key)
    private var autoMeasurePreview: Annotation?  // temporary, drawn but not in annotations[]
    private var autoMeasureVertical: Bool = true  // true = "1" key, false = "2" key
    private var autoMeasureKeyHeld: Bool = false  // true while 1 or 2 is held down
    private var autoMeasureBitmapCtx: CGContext?  // cached pixel data for fast scanning
    private var autoMeasureBitmapW: Int = 0
    private var autoMeasureBitmapH: Int = 0
    // Snap/alignment guides
    var snapGuideX: CGFloat? = nil  // vertical guide line X
    var snapGuideY: CGFloat? = nil  // horizontal guide line Y
    private let snapThreshold: CGFloat = 5
    private var snapGuidesEnabled: Bool {
        UserDefaults.standard.object(forKey: "snapGuidesEnabled") as? Bool ?? true
    }
    private var selectionOutsideShadowDisabled: Bool {
        UserDefaults.standard.bool(forKey: "disableSelectionOutsideShadow")
    }
    private var tooltipShortcutDisplayEnabled: Bool {
        UserDefaults.standard.bool(forKey: "showToolShortcutsInTooltips")
    }

    var cachedCompositedImage: NSImage? = nil {  // invalidated when annotations change
        didSet { if !isDraggingAnnotation && !isResizingAnnotation && !isRotatingAnnotation { cachedAnnotationLayer = nil } }
    }
    /// Cached transparent image of committed annotations only (no screenshot).
    /// Drawn with applyCanvasTransform so zoom works correctly. Invalidated alongside cachedCompositedImage.
    private var cachedAnnotationLayer: NSImage? = nil
    /// During drag/resize, this holds a cache of all annotations EXCEPT the ones being manipulated.
    private var cachedAnnotationLayerExcludingSelected: NSImage? = nil
    private var cachedOpaqueRect: NSRect?  // cached opaque content bounds of screenshotImage

    var isTranslating: Bool = false
    var translateEnabled: Bool = false

    /// Set while OCR runs on the selection. Shows a spinner over the selection
    /// and holds every input except Escape, so a click, double-click or Return
    /// can't turn the OCR capture into an ordinary screenshot while Vision works.
    var isRecognizingText: Bool = false {
        didSet {
            guard isRecognizingText != oldValue else { return }
            if isRecognizingText { showToolbars = false }
            updateRecognitionIndicator()
        }
    }
    private var recognitionIndicator: NSView?

    // Crop tool state
    private var isCropDragging: Bool = false
    private var cropDragStart: NSPoint = .zero
    private var cropDragRect: NSRect = .zero

    // Annotation selection/resize controls
    private var isResizingAnnotation: Bool = false
    private var annotationResizeHandle: ResizeHandle = .none
    private var annotationResizeAnchorIndex: Int = -1  // index into anchorPoints for multi-anchor drag
    private var isRotatingAnnotation: Bool = false
    private var rotationStartAngle: CGFloat = 0
    private var rotationOriginal: CGFloat = 0
    private var annotationRotateHandleRect: NSRect = .zero
    private var annotationResizeOrigStart: NSPoint = .zero
    private var annotationResizeOrigEnd: NSPoint = .zero
    private var annotationResizeOrigTextOrigin: NSPoint = .zero
    private var annotationResizeOrigControlPoint: NSPoint = .zero
    private var annotationResizeMouseStart: NSPoint = .zero
    private var annotationDeleteButtonRect: NSRect = .zero
    private var annotationEditButtonRect: NSRect = .zero
    /// Resize handle on a two-circle loupe's SOURCE circle (.zero when none).
    private var loupeSourceHandleRect: NSRect = .zero
    private var annotationResizeHandleRects: [(ResizeHandle, NSRect)] = []
    private var multiSelectDeleteButtonRect: NSRect = .zero  // consolidated delete for multi-selection

    // Overlay error message
    private var overlayErrorMessage: String? = nil
    /// False for guidance ("Draw a measure line..."): drawn in the HUD style, not red.
    private var overlayMessageIsError = true

    // Instant tooltip for hovered toolbar button
    private var hoveredTooltip: String?
    private var hoveredTooltipButtonView: ToolbarButtonView?
    private var isToolbarMoveDragActive = false
    private var isKeyboardMoveSelectionActive = false
    private var keyboardMoveSelectionOffset: NSPoint = .zero
    private var keyboardMoveSelectionShortcut: String = ""

    private var currentCanvasMousePoint: NSPoint? {
        guard let windowPoint = window?.mouseLocationOutsideOfEventStream else { return nil }
        return viewToCanvas(convert(windowPoint, from: nil))
    }
    private var editorTooltipView: NSView?
    private var overlayErrorTimer: Timer? = nil

    // Recording state
    var hasRecordingInputMonitoringPermission: Bool {
        KeystrokeOverlay.hasInputMonitoringPermission
    }

    var isRecording: Bool = false {  // true when recording toolbar is shown (pre-recording setup)
        didSet {
            if isRecording {
                // Clear drawing previews so they don't linger from screenshot mode
                commitTextFieldIfNeeded()
                stampPreviewPoint = nil
                loupeCursorPoint = .zero
                drawingCursorPoint = .zero
                autoMeasurePreview = nil
                hoveredAnnotation = nil
                selectedAnnotation = nil
                needsDisplay = true
                // Unavailable optional overlays stay off. Ask for Input
                // Monitoring only when the user explicitly enables one, not
                // merely on entering recording setup with saved preferences.
                let enabledInputOverlays = ["recordMouseHighlight", "recordKeystroke"].filter {
                    UserDefaults.standard.bool(forKey: $0)
                }
                if !enabledInputOverlays.isEmpty && !hasRecordingInputMonitoringPermission {
                    for key in enabledInputOverlays { UserDefaults.standard.set(false, forKey: key) }
                    rebuildToolbarLayout()
                }

                // Pre-check mic + camera permissions sequentially so dialogs don't overlap
                preCheckRecordingPermissions()
            } else {
                stopMicLevelMonitor()
                dismissWebcamSetupPreview()
            }
        }
    }
    var autoEnterRecordingMode: Bool = false  // set by "Record Screen" menu — enters recording mode after selection
    var autoOCRMode: Bool = false  // set by "Capture OCR & QR" menu — triggers OCR immediately after selection
    var autoTranslateOverlayMode: Bool = false  // set by macshot://ocr-translate — OCR + translate + overlay after selection
    var autoTranslateOverlayLang: String?  // target language for autoTranslateOverlayMode (nil = saved default)
    var autoQuickSaveMode: Bool = false  // set by "Quick Capture" menu — quick-saves immediately after selection
    var autoScrollCaptureMode: Bool = false  // set by "Scroll Capture" menu — triggers scroll capture immediately after selection
    var autoConfirmMode: Bool = false  // set by "Add Capture" — auto-confirms selection (no toolbars, no save)

    // Recording session overrides (popover settings — nil means use UserDefaults default)
    var sessionRecordingFPS: Int?
    var sessionRecordingOnStop: String?
    var sessionRecordingDelay: Int?
    var sessionHideRecordingHUD: Bool?

    // Scroll capture state
    var isScrollCapturing: Bool = false
    var scrollCaptureStripCount: Int = 0
    var scrollCapturePixelSize: CGSize = .zero
    var scrollCaptureMaxHeight: Int = 0
    var scrollCaptureAutoScrolling: Bool = false
    private var scrollCaptureHUDPanel: ScrollCaptureHUDPanel?
    private var scrollCaptureMouseTap: CFMachPort?
    private var scrollCaptureMouseTapSource: CFRunLoopSource?
    private var scrollCaptureKeyMonitor: Any?
    private var scrollCaptureLocalKeyMonitor: Any?
    /// Activate the app visible under the selection rect so the user doesn't need a warmup click.
    private func activateAppUnderSelection() {
        guard selectionRect.width > 0, let win = window else { return }
        // Convert selection center to global screen coords
        let centerLocal = NSPoint(x: selectionRect.midX, y: selectionRect.midY)
        let centerScreen = win.convertToScreen(NSRect(origin: centerLocal, size: .zero)).origin

        guard
            let windowList = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        else { return }

        let overlayWindowNumber = win.windowNumber
        let screenH = NSScreen.screens.first?.frame.height ?? 0

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                let winNum = info[kCGWindowNumber as String] as? Int,
                let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                winNum != overlayWindowNumber
            else { continue }

            let cgX = boundsDict["X"] ?? 0
            let cgY = boundsDict["Y"] ?? 0
            let cgW = boundsDict["Width"] ?? 0
            let cgH = boundsDict["Height"] ?? 0
            let appKitRect = NSRect(x: cgX, y: screenH - cgY - cgH, width: cgW, height: cgH)

            if appKitRect.contains(centerScreen) {
                NSRunningApplication(processIdentifier: pid)?.activate(options: [])
                return
            }
        }
    }

    func startScrollCaptureMode() {
        isScrollCapturing = true
        updateResolutionBox()  // hide the box during scroll capture
        scrollCaptureStripCount = 0
        scrollCapturePixelSize = .zero
        scrollCaptureAutoScrolling = false

        activateAppUnderSelection()
        window?.ignoresMouseEvents = true

        // Suppress mouse-moved events via CGEvent tap so hover effects in the
        // target app don't break stitch detection. Requires Accessibility permission
        // (checked before entering scroll capture mode).
        if AXIsProcessTrusted() {
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(1 << CGEventType.mouseMoved.rawValue),
                callback: { _, _, _, _ in nil },
                userInfo: nil)
            if let tap = tap {
                let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                scrollCaptureMouseTap = tap
                scrollCaptureMouseTapSource = source
            }
        }

        // Key monitors. Global: another app has focus (the page being
        // scrolled), so only Escape, which never means anything else there.
        // Local: macshot has focus; Return and ⌘C finish the capture and are
        // consumed, so ⌘C can't fall through to the overlay's own Copy, which
        // would copy only the first selected frame and leave the HUD up (#437).
        let handleScrollKey: (NSEvent, Bool) -> Bool = { [weak self] event, local in
            guard let self = self, self.isScrollCapturing,
                  let action = Self.scrollCaptureKeyAction(for: event),
                  local || action == .cancel else { return false }
            switch action {
            case .cancel: self.overlayDelegate?.overlayViewDidRequestCancelScrollCapture()
            case .stop: self.overlayDelegate?.overlayViewDidRequestStopScrollCapture()
            case .toggleAutoScroll:
                if !event.isARepeat { self.overlayDelegate?.overlayViewDidRequestToggleAutoScroll() }
            case .stopAndCopy: self.overlayDelegate?.overlayViewDidRequestCopyScrollCapture()
            }
            return true
        }
        scrollCaptureKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            _ = handleScrollKey(event, false)
        }
        scrollCaptureLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleScrollKey(event, true) ? nil : event
        }

        // Show real NSPanel-based HUD (receives clicks independently of overlay window)
        let panel = ScrollCaptureHUDPanel()
        panel.hudView.onStop = { [weak self] in
            self?.overlayDelegate?.overlayViewDidRequestStopScrollCapture()
        }
        panel.hudView.onToggleAutoScroll = { [weak self] in
            self?.overlayDelegate?.overlayViewDidRequestToggleAutoScroll()
        }
        panel.hudView.update(
            stripCount: 0, pixelSize: .zero,
            backingScale: window?.backingScaleFactor ?? 2,
            maxScrollHeight: scrollCaptureMaxHeight,
            autoScrolling: scrollCaptureAutoScrolling)
        if let win = window {
            panel.position(relativeTo: selectionRect, in: win)
        }
        panel.orderFront(nil)
        scrollCaptureHUDPanel = panel

        needsDisplay = true
    }

    enum ScrollCaptureKeyAction: Equatable { case cancel, stop, stopAndCopy, toggleAutoScroll }

    /// What a key does while a scroll capture runs: Escape cancels, Return or
    /// Enter stops like the Stop button, ⌘C stops and copies the stitched
    /// image. Space toggles Auto Scroll while macshot has focus.
    static func scrollCaptureKeyAction(for event: NSEvent) -> ScrollCaptureKeyAction? {
        switch event.keyCode {
        case 53: return .cancel
        case 49: return KeyboardShortcutMatcher.modifiers(in: event).isEmpty ? .toggleAutoScroll : nil
        case 36, 76: return KeyboardShortcutMatcher.modifiers(in: event).isEmpty ? .stop : nil
        default:
            return KeyboardShortcutMatcher.matches(event, character: "c", modifiers: .command) ? .stopAndCopy : nil
        }
    }

    func stopScrollCaptureMode() {
        isScrollCapturing = false
        scrollCaptureStripCount = 0
        scrollCapturePixelSize = .zero
        scrollCaptureAutoScrolling = false

        if let m = scrollCaptureKeyMonitor { NSEvent.removeMonitor(m); scrollCaptureKeyMonitor = nil }
        if let m = scrollCaptureLocalKeyMonitor { NSEvent.removeMonitor(m); scrollCaptureLocalKeyMonitor = nil }
        if let tap = scrollCaptureMouseTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = scrollCaptureMouseTapSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            scrollCaptureMouseTap = nil
            scrollCaptureMouseTapSource = nil
        }
        scrollCaptureHUDPanel?.close()
        scrollCaptureHUDPanel = nil
        window?.ignoresMouseEvents = false

        needsDisplay = true
    }

    /// Update the scroll capture HUD with new strip count and pixel size.
    func updateScrollCaptureHUD() {
        scrollCaptureHUDPanel?.hudView.update(
            stripCount: scrollCaptureStripCount,
            pixelSize: scrollCapturePixelSize,
            backingScale: window?.backingScaleFactor ?? 2,
            maxScrollHeight: scrollCaptureMaxHeight,
            autoScrolling: scrollCaptureAutoScrolling)
        if let win = window {
            scrollCaptureHUDPanel?.position(relativeTo: selectionRect, in: win)
        }
    }

    // Capture-target snapping. Preserve the old Boolean preference as a
    // migration fallback for existing users.
    var snapMode: SnapMode {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: "captureSnapMode") != nil,
               let mode = SnapMode(rawValue: defaults.integer(forKey: "captureSnapMode")) {
                return mode
            }
            return (defaults.object(forKey: "windowSnapEnabled") as? Bool ?? true) ? .window : .off
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "captureSnapMode")
            UserDefaults.standard.set(newValue != .off, forKey: "windowSnapEnabled")
        }
    }

    // Boundary snapping — snap the selection's dragged edges to strong color
    // edges in the captured image (UI lines, window borders, etc.). Off by
    // default. Hold Option while dragging to bypass.
    var boundarySnapEnabled: Bool {
        UserDefaults.standard.object(forKey: "boundarySnapEnabled") as? Bool ?? true
    }
    private var boundarySnapIndex: BoundarySnapIndex?
    private var boundarySnapBuildGeneration = 0
    private var pendingAutoAdjustSelection = false
    /// Snap radius in overlay points.
    private let boundarySnapRadiusPoints: CGFloat = 4
    /// Overlay-space coordinates of the active snapped edge(s), for the guide
    /// line feedback. nil when not snapping that axis.
    private var boundarySnapGuideX: CGFloat?
    private var boundarySnapGuideY: CGFloat?
    var hoveredSnapRect: NSRect? = nil
    var hoveredSnapWindowID: CGWindowID? = nil
    private var windowSnapCooldown: Bool = true  // true until overlay has rendered
    /// True when the current selection was made via window snap (click without drag).
    /// Cleared when the user manually resizes the selection.
    var selectionIsWindowSnap: Bool = false
    /// Locked aspect ratio (width / height) for the selection, or nil for freeform.
    /// When set, drag-resize and the resolution box maintain this ratio.
    var lockedAspect: CGFloat? = nil
    /// When true, the locked aspect ratio persists across captures (and launches).
    /// Stored in UserDefaults so a new selection starts already constrained.
    var keepRatioForNextCaptures: Bool {
        get { UserDefaults.standard.bool(forKey: "keepAspectRatio") }
        set {
            let current = activePreSelectionPreset
            UserDefaults.standard.set(newValue, forKey: "keepAspectRatio")
            // Keep the current capture intact even when persistence is disabled.
            presetSession.preset = newValue ? .freeform : current
            storePreSelectionPreset(newValue ? current : .freeform)
        }
    }
    /// The persisted ratio value. Zero means freeform/no locked ratio.
    private var persistedAspect: CGFloat {
        get { CGFloat(UserDefaults.standard.double(forKey: "keepAspectRatioValue")) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "keepAspectRatioValue") }
    }
    /// Shared only by the displays participating in one capture.
    final class PresetSession {
        var preset: PreSelectionPreset = .freeform
    }
    var presetSession = PresetSession()

    enum PreSelectionPreset: Equatable {
        case freeform
        case ratio(CGFloat)
        case resolution(w: Int, h: Int)
    }
    private enum PreSelectionPresetStorageKind: Int {
        case inherited = 0
        case freeform = 1
        case ratio = 2
        case resolution = 3
    }
    private static let preSelectionPresetKindKey = "preSelectionResolutionPresetKind"
    private static let preSelectionPresetAspectKey = "preSelectionResolutionPresetAspect"
    private static let preSelectionPresetWidthKey = "preSelectionResolutionPresetWidth"
    private static let preSelectionPresetHeightKey = "preSelectionResolutionPresetHeight"
    var snappedWindowID: CGWindowID? = nil
    /// Independently captured window image (with transparent corners) for beautify snap mode.
    var snappedWindowImage: NSImage? = nil
    private var snapQueryInFlight: Bool = false
    private var pendingSnapQueryPoint: NSPoint?
    private var browserAccessibilityRetryWorkItems: [DispatchWorkItem] = []

    /// Find the window or accessibility element under the given AppKit screen point.
    private func querySnapTarget(at screenPoint: NSPoint) {
        let requestedMode = snapMode
        guard state == .idle && requestedMode != .off,
            !(remoteSelectionRect.width >= 1 && remoteSelectionRect.height >= 1),
            let viewWindow = window
        else { return }
        if snapQueryInFlight {
            pendingSnapQueryPoint = screenPoint
            return
        }
        let overlayWindowNumber = viewWindow.windowNumber
        let windowOrigin = viewWindow.frame.origin
        let viewBounds = bounds
        let screenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        let accessibilitySessionToken = requestedMode == .element
            ? Self.currentBrowserAccessibilitySessionToken()
            : 0
        snapQueryInFlight = true
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let windowResult = Self.windowRectOnBackground(
                screenPoint: screenPoint,
                overlayWindowNumber: overlayWindowNumber,
                windowOrigin: windowOrigin,
                viewBounds: viewBounds,
                screenH: screenH
            )
            let result: WindowSnapResult?
            var didPrepareBrowserAccessibility = false
            if requestedMode == .element, let windowResult {
                let elementResult = Self.elementSnapResult(
                    screenPoint: screenPoint,
                    windowResult: windowResult,
                    windowOrigin: windowOrigin,
                    viewBounds: viewBounds,
                    screenH: screenH,
                    accessibilitySessionToken: accessibilitySessionToken)
                result = elementResult.result
                didPrepareBrowserAccessibility = elementResult.didPrepareBrowserAccessibility
            } else {
                result = windowResult
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.snapQueryInFlight = false
                if self.snapMode == requestedMode {
                    let newRect = result?.rect
                    let newWindowID = result?.windowID
                    if newRect != self.hoveredSnapRect || newWindowID != self.hoveredSnapWindowID {
                        self.hoveredSnapRect = newRect
                        self.hoveredSnapWindowID = newWindowID
                        self.needsDisplay = true
                    }
                }
                if didPrepareBrowserAccessibility {
                    self.scheduleBrowserAccessibilityRetry()
                }
                if let pendingPoint = self.pendingSnapQueryPoint {
                    self.pendingSnapQueryPoint = nil
                    self.querySnapTarget(at: pendingPoint)
                } else if self.snapMode != requestedMode {
                    self.querySnapTarget(at: NSEvent.mouseLocation)
                }
            }
        }
    }

    private func scheduleBrowserAccessibilityRetry() {
        for workItem in browserAccessibilityRetryWorkItems {
            workItem.cancel()
        }
        browserAccessibilityRetryWorkItems = [0.1, 0.5, 2.1].map { delay in
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.state == .idle, self.snapMode == .element,
                      self.window?.isVisible == true
                else { return }
                self.querySnapTarget(at: NSEvent.mouseLocation)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    // Mic level monitor (volume meter shown when mic is enabled before recording)
    private var micLevelEngine: AVAudioEngine?
    private var micLevelTimer: Timer?

    private var customColors: [NSColor?] = Array(repeating: nil, count: 7)
    private var selectedColorSlot: Int = 0  // which custom slot is selected for saving colors
    private static var lastUsedOpacity: CGFloat = {
        let saved = UserDefaults.standard.object(forKey: "lastUsedColorOpacity") as? Double
        return saved != nil ? CGFloat(saved!) : 1.0
    }()
    private var currentColorOpacity: CGFloat = OverlayView.lastUsedOpacity

    // Radial color wheel (right-click in drawing mode)
    private let colorWheel = ColorWheelRenderer()

    // Webcam setup preview (shown during recording setup when webcam is enabled)
    private var webcamSetupPreview: WebcamOverlay?

    // Handle
    private let handleSize: CGFloat = 10

    enum ResizeHandle {
        case none
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    // MARK: - Setup

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        installMagnifierMonitors()

        // Don't run the initial snap query here — it fires before the screenshot
        // arrives (async capture). The snap query is triggered when screenshotImage
        // is set (via didSet → needsDisplay → mouseMoved), or we kick it off
        // explicitly in the screenshotImage setter below.
        // Skip cooldown in editor mode — screenshotImage is set before the view
        // moves to the window, so the didSet won't clear it. Window snap is
        // irrelevant in editor anyway.
        if !isEditorMode {
            windowSnapCooldown = true
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleToolbarColorsChanged),
            name: .toolbarColorsDidChange, object: nil)
    }

    @objc private func handleToolbarColorsChanged() {
        // Rebuild toolbars and options row with new colors.
        if let row = toolOptionsRowView {
            row.layer?.backgroundColor = ToolbarLayout.bgColor.cgColor
        }
        toolOptionsRowView?.appearance = ToolbarLayout.appearance
        rebuildToolbarLayout()
        if let tool = toolOptionsRowView?.currentTool {
            toolOptionsRowView?.rebuild(for: tool)
        }
        editorTooltipView?.needsDisplay = true
        needsDisplay = true
    }

    /// Invalidate only the rect around a cursor preview (old + new position) instead of the whole view.
    private func invalidateCursorPreview(oldCanvas: NSPoint, newCanvas: NSPoint, radius: CGFloat) {
        let margin: CGFloat = 4
        // Scale canvas-space radius to view-space pixels (zoom factor)
        let r = (radius + margin) * zoomLevel
        if oldCanvas != .zero {
            let oldView = canvasToView(oldCanvas)
            setNeedsDisplay(NSRect(x: oldView.x - r, y: oldView.y - r, width: r * 2, height: r * 2))
        }
        guard newCanvas != .zero else { return }
        let newView = canvasToView(newCanvas)
        setNeedsDisplay(NSRect(x: newView.x - r, y: newView.y - r, width: r * 2, height: r * 2))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        // The color magnifier follows the mouse in every state, including the
        // modes that early-return below (anchored selection, keyboard move).
        updateMagnifierPanel()

        // Anchored selection (right-click in idle → track cursor without
        // holding a button). Shares all modifier behaviour with drag-based
        // selection via `updateAnchoredSelection` so Shift-constrain and
        // the snap fallback in mouseUp still apply when the user commits.
        if isAnchoredSelecting {
            updateAnchoredSelection(to: point, event: event)
            updateCursorForPoint(point)
            return
        }

        if isKeyboardMoveSelectionActive {
            updateKeyboardMoveSelection(to: point, modifiers: event.modifierFlags)
            updateCursorForPoint(point)
            return
        }

        // Sticky color wheel: track hover with mouse movement
        if colorWheel.isVisible && colorWheel.isSticky {
            colorWheel.updateHover(at: point)
            needsDisplay = true
            return
        }

        if state == .selected && startsInSelectionMoveMode {
            updateCursorForPoint(point)
            return
        }

        // Stamp cursor preview — track in view coords (same as annotations)
        if currentTool == .stamp && currentStampImage != nil && state == .selected && !isRecording
            && !showBeautifyInOptionsRow
        {
            let canvasStampPt = viewToCanvas(point)
            let hoveringStamp = annotations.reversed().contains {
                $0.tool == .stamp && $0.hitTest(point: canvasStampPt)
            }
            let previewPoint: NSPoint? = hoveringStamp || !pointIsInSelection(point) ? nil : canvasStampPt
            let shouldMovePreview: Bool
            if let previewPoint, let stampPreviewPoint {
                shouldMovePreview = hypot(
                    previewPoint.x - stampPreviewPoint.x,
                    previewPoint.y - stampPreviewPoint.y) > 0.5
            } else {
                shouldMovePreview = previewPoint != stampPreviewPoint
            }
            if shouldMovePreview {
                let oldPt = stampPreviewPoint ?? .zero
                stampPreviewPoint = previewPoint
                // Radius must cover the drawn preview (centered, max side = currentStampSize)
                invalidateCursorPreview(
                    oldCanvas: oldPt, newCanvas: previewPoint ?? .zero,
                    radius: max(40, currentStampSize / 2))
            }
        } else if stampPreviewPoint != nil {
            let oldPt = stampPreviewPoint!
            stampPreviewPoint = nil
            invalidateCursorPreview(
                oldCanvas: oldPt, newCanvas: oldPt, radius: max(40, currentStampSize / 2))
        }

        // Track cursor for pencil/marker dot preview (canvas space so it scales with zoom)
        let showDrawingCursor = state == .selected && !isRecording
            && (currentTool == .pencil || currentTool == .marker)
            && pointIsInSelection(point) && !isPointOnChrome(point) && !PopoverHelper.isMouseInsidePopover
        if showDrawingCursor {
            let canvasPoint = viewToCanvas(point)
            if canvasPoint != drawingCursorPoint {
                let oldPt = drawingCursorPoint
                let oldR = drawingCursorRadius
                drawingCursorPoint = canvasPoint
                // Smart marker: query line height at cursor and update preview size
                if currentTool == .marker && smartMarkerEnabled {
                    if let handler = toolHandlers[.marker] as? MarkerToolHandler {
                        handler.ensureOCRCache(canvas: self)
                        smartMarkerLineHeight = handler.textLineHeight(at: canvasPoint, canvas: self)
                    }
                }
                // Invalidate both old and new positions with the larger radius
                let newR = drawingCursorRadius
                let r = max(oldR, newR) + 4
                invalidateCursorPreview(oldCanvas: oldPt, newCanvas: canvasPoint, radius: r)
            }
        } else {
            clearDrawingCursorPreview()
        }

        // Update cursor on every mouse move
        updateCursorForPoint(point)

        // Auto-measure: update preview as cursor moves while key is held
        if autoMeasureKeyHeld {
            updateAutoMeasurePreview()
        }

        // Snap highlight for the hovered window or accessibility element.
        // CGWindowListCopyWindowInfo is expensive — run it on a background thread,
        // skipping new queries while one is already in flight.
        // Delay window snap queries briefly after overlay appears so the overlay
        // renders without competing with CGWindowListCopyWindowInfo for the window server
        if windowSnapCooldown { return }
        if state == .idle && snapMode != .off
            && !(remoteSelectionRect.width >= 1 && remoteSelectionRect.height >= 1)
        {
            guard
                let screenPoint = window.map({
                    NSPoint(x: $0.frame.origin.x + point.x, y: $0.frame.origin.y + point.y)
                })
            else { return }
            querySnapTarget(at: screenPoint)
        }

        // Track cursor for loupe live preview (use canvas space for zoom correctness)
        if state == .selected && currentTool == .loupe && !isRecording && !showBeautifyInOptionsRow {
            let canvasPoint = viewToCanvas(point)
            let hoveringLoupe = annotations.reversed().contains {
                $0.tool == .loupe && $0.hitTest(point: canvasPoint)
            }
            let newPoint = hoveringLoupe ? NSPoint.zero : canvasPoint
            if newPoint != loupeCursorPoint {
                let oldPt = loupeCursorPoint
                loupeCursorPoint = newPoint
                let r = currentLoupeSize / 2 + 4
                invalidateCursorPreview(oldCanvas: oldPt, newCanvas: newPoint, radius: r)
            }
        }

        // Track cursor for color sampler tool (canvas space)
        if state == .selected && currentTool == .colorSampler && !isRecording {
            let canvasPoint = viewToCanvas(point)
            if canvasPoint != colorSamplerPoint {
                let oldPt = colorSamplerPoint
                colorSamplerPoint = canvasPoint
                invalidateCursorPreview(oldCanvas: oldPt, newCanvas: canvasPoint, radius: 200)
            }
        } else if colorSamplerPoint != .zero {
            let oldPt = colorSamplerPoint
            colorSamplerPoint = .zero
            colorSamplerBitmap = nil
            invalidateCursorPreview(oldCanvas: oldPt, newCanvas: oldPt, radius: 200)
        }

        // Toolbar hover handled by ToolbarButtonView (real NSView subviews)
    }

    func clearDrawingCursorPreview() {
        guard drawingCursorPoint != .zero else { return }
        let oldPoint = drawingCursorPoint
        let radius = drawingCursorRadius + 4
        drawingCursorPoint = .zero
        smartMarkerLineHeight = nil
        invalidateCursorPreview(oldCanvas: oldPoint, newCanvas: oldPoint, radius: radius)
    }

    override func mouseExited(with event: NSEvent) {
        // The magnifier must not stay frozen on screen when the mouse leaves
        // for another display — visibility is derived, so just refresh.
        updateMagnifierPanel()
    }

    // Custom cursors
    /// Transparent 1x1 cursor used to hide the system cursor while the drawing dot preview is shown.
    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    // Diagonal resize cursors (macOS doesn't provide these publicly)
    private static let nwseCursor: NSCursor = {
        // Top-left <-> Bottom-right (backslash direction)
        if let cursor = NSCursor.perform(
            NSSelectorFromString("_windowResizeNorthWestSouthEastCursor"))?.takeUnretainedValue()
            as? NSCursor
        {
            return cursor
        }
        return .crosshair
    }()

    private static let neswCursor: NSCursor = {
        // Top-right <-> Bottom-left (slash direction)
        if let cursor = NSCursor.perform(
            NSSelectorFromString("_windowResizeNorthEastSouthWestCursor"))?.takeUnretainedValue()
            as? NSCursor
        {
            return cursor
        }
        return .crosshair
    }()

    override func cursorUpdate(with event: NSEvent) {
        // Intentionally empty — cursor management is handled imperatively in mouseMoved
        // via updateCursorForPoint(). Overriding prevents AppKit's default cursorUpdate
        // from resetting our custom cursors.
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !isEditorMode && !isScrollCapturing && !isRecording && (state == .idle || state == .selecting) {
            addCursorRect(bounds, cursor: .crosshair)
            if preSelectionPresetButton?.isHidden == false && preSelectionPresetButtonRect.width > 1 {
                addCursorRect(preSelectionPresetButtonRect, cursor: .arrow)
            }
        }
    }

    /// Imperative cursor management. Called from mouseMoved and a 30fps timer.
    /// Simplified: arrow for chrome, resize cursors for handles, tool cursor for canvas.
    private func updateCursorForPoint(_ point: NSPoint) {
        // Arrow cursor when mouse is over an open popover
        if PopoverHelper.isMouseInsidePopover {
            NSCursor.arrow.set()
            return
        }

        // Over the resolution box: let its own cursor rects (I-beam over fields,
        // arrow over the presets button) decide — don't override here.
        if resolutionBoxRect != .zero && resolutionBoxRect.contains(point) {
            return
        }
        if preSelectionPresetButton?.isHidden == false && preSelectionPresetButtonRect.contains(point) {
            NSCursor.arrow.set()
            return
        }

        // Non-interactive states — simple cursors
        if textEditView != nil {
            NSCursor.arrow.set()
            return
        }
        if state == .idle || state == .selecting {
            // Recording mode: arrow cursor (no selection interaction)
            if isRecording {
                NSCursor.arrow.set()
                return
            }
            // Show resize cursor for remote selection handles
            if state == .idle && remoteSelectionRect.width >= 1 && remoteSelectionRect.height >= 1 {
                let remoteHandle = hitTestRemoteHandle(at: point)
                if remoteHandle != .none {
                    cursorForHandle(remoteHandle).set()
                    return
                }
            }
            NSCursor.crosshair.set()
            return
        }
        guard state == .selected else { return }

        // Chrome areas — arrow
        if isPointOnChrome(point) {
            NSCursor.arrow.set()
            return
        }

        // Selection resize handles (overlay only, not during scroll capture)
        if !isEditorMode && !isScrollCapturing, let handleCursor = resizeHandleCursor(at: point) {
            handleCursor.set()
            return
        }

        if startsInSelectionMoveMode {
            if pointIsInSelection(point) {
                (isDraggingSelection ? NSCursor.closedHand : NSCursor.openHand).set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }

        // The color sampler always acts on the rendered canvas, including over
        // existing annotations. Do not let annotation hover hit-testing replace
        // its crosshair with manipulation cursors such as the open hand.
        if currentTool == .colorSampler {
            NSCursor.crosshair.set()
            return
        }

        // Annotation control cursors (resize handles, rotation, delete, body)
        if state == .selected && !isDraggingAnnotation && !isResizingAnnotation && !isRotatingAnnotation {
            // Check selected annotation's handles first
            if selectedAnnotation != nil {
                // Unrotate point for handle hit test
                let handlePoint: NSPoint
                if let ann = selectedAnnotation, ann.rotation != 0 && ann.supportsRotation {
                    let center = NSPoint(x: ann.boundingRect.midX, y: ann.boundingRect.midY)
                    let cos_r = cos(-ann.rotation)
                    let sin_r = sin(-ann.rotation)
                    let dx = point.x - center.x
                    let dy = point.y - center.y
                    handlePoint = NSPoint(x: center.x + dx * cos_r - dy * sin_r,
                                          y: center.y + dx * sin_r + dy * cos_r)
                } else {
                    handlePoint = point
                }

                // Resize handles — directional cursors for shapes, open hand for line/arrow points
                let isShapeTool = [AnnotationTool.rectangle, .filledRectangle, .ellipse, .text,
                                   .pixelate, .stamp, .loupe, .highlight].contains(selectedAnnotation?.tool)
                for (_, handleEntry) in annotationResizeHandleRects.enumerated() {
                    let (handle, rect) = handleEntry
                    if rect.insetBy(dx: -4, dy: -4).contains(handlePoint) {
                        if isShapeTool {
                            switch handle {
                            case .topLeft, .bottomRight: Self.nwseCursor.set()
                            case .topRight, .bottomLeft: Self.neswCursor.set()
                            case .top, .bottom: NSCursor.resizeUpDown.set()
                            case .left, .right: NSCursor.resizeLeftRight.set()
                            default: NSCursor.openHand.set()
                            }
                        } else {
                            NSCursor.openHand.set()
                        }
                        return
                    }
                }

                // Rotation handle
                if annotationRotateHandleRect != .zero
                    && annotationRotateHandleRect.insetBy(dx: -6, dy: -6).contains(point) {
                    // Use a rotation-style cursor (crosshair works as a generic grab indicator)
                    NSCursor.openHand.set()
                    return
                }

                // Delete button
                if annotationDeleteButtonRect.contains(point) {
                    NSCursor.arrow.set()
                    return
                }

                // Edit button
                if annotationEditButtonRect != .zero && annotationEditButtonRect.contains(point) {
                    NSCursor.arrow.set()
                    return
                }
            }

            // Multi-select delete button
            if selectedAnnotations.count > 1 && multiSelectDeleteButtonRect.contains(point) {
                NSCursor.arrow.set()
                return
            }

            // Body hover — open hand (skip for pencil/marker where click always
            // draws, except past the canvas edge where a click only selects)
            if (currentTool != .pencil && currentTool != .marker) || !pointIsInSelection(point) {
                let canvasPoint = viewToCanvas(point)
                if let selected = selectedAnnotation, selected.hitTest(point: canvasPoint) {
                    NSCursor.openHand.set()
                    return
                }
                if annotations.reversed().contains(where: { $0.isMovable && $0.hitTest(point: canvasPoint) }) {
                    NSCursor.openHand.set()
                    return
                }
            }
        }

        // Tool cursor — use handler's state-aware cursor if available, else legacy switch
        // Pencil/marker: hide system cursor when dot preview is active (the dot IS the cursor)
        if (currentTool == .pencil || currentTool == .marker)
            && state == .selected && drawingCursorPoint != .zero {
            Self.invisibleCursor.set()
        } else if let handler = toolHandlers[currentTool], let cursor = handler.cursorForCanvas(self) {
            cursor.set()
        } else {
            switch currentTool {
            case .select: NSCursor.arrow.set()
            default: NSCursor.crosshair.set()
            }
        }
    }

    /// Re-evaluate the cursor for the current tool (e.g. after toggling smart marker).
    /// Find the EditorTopBarView in the chrome parent (for updating zoom label from keyboard shortcuts).
    private func findTopBar() -> EditorTopBarView? {
        chromeParentView?.subviews.compactMap { $0 as? EditorTopBarView }.first
    }

    func updateCursorForCurrentTool() {
        guard let win = window else { return }
        let point = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        updateCursorForPoint(point)
    }

    // MARK: - Hit Testing

    override func hitTest(_ point: NSPoint) -> NSView? {
        // While OCR runs, no subview (toolbar, resolution box) takes a click.
        if isRecognizingText {
            return frame.contains(point) ? self : nil
        }
        // Let real NSView subviews (toolbar strips, options row) handle their own events.
        // This prevents our mouseDown override from intercepting slider drags etc.
        // In editor mode the strips live in chromeParentView (a sibling container), not in
        // this view — AppKit's normal hit testing on the container handles them. Routing them
        // here would compare coordinates in different spaces and cause false matches.
        if !isEditorMode {
            let localPoint = convert(point, from: superview)
            if let strip = bottomStripView, !strip.isHidden, strip.frame.contains(localPoint) {
                return strip.hitTest(convert(point, to: strip.superview))
            }
            if let strip = rightStripView, !strip.isHidden, strip.frame.contains(localPoint) {
                return strip.hitTest(convert(point, to: strip.superview))
            }
            if let row = toolOptionsRowView, !row.isHidden, row.frame.contains(localPoint) {
                return row.hitTest(convert(point, to: row.superview))
            }
        }
        if let event = NSApp.currentEvent, shouldRouteTextEditorDoubleClickToCopy(event: event, at: point) {
            return self
        }
        let result = super.hitTest(point)
        if shouldIgnoreInactiveChromeHit(result) {
            return self
        }
        return result
    }

    /// AppKit's default hitTest can still resolve a mouse-down to a hidden or
    /// inactive toolbar/options subview (the chrome views are pooled and reused
    /// across capture sessions, not destroyed). When that happens the event
    /// never reaches OverlayView.mouseDown, so a new selection drag started over
    /// the *previous* position of now-hidden chrome silently fails. Redirect
    /// those hits back to self. Visible chrome is unaffected. (PR #219)
    private func shouldIgnoreInactiveChromeHit(_ view: NSView?) -> Bool {
        guard !isEditorMode, let view, view !== self else { return false }

        var current: NSView? = view
        var hasHiddenAncestor = false
        while let candidate = current, candidate !== self {
            hasHiddenAncestor = hasHiddenAncestor || candidate.isHidden
            if isOverlayChromeRoot(candidate) {
                return !showToolbars || hasHiddenAncestor
            }
            current = candidate.superview
        }
        return false
    }

    private func isOverlayChromeRoot(_ view: NSView) -> Bool {
        if let bottomStripView, view === bottomStripView { return true }
        if let rightStripView, view === rightStripView { return true }
        if let toolOptionsRowView, view === toolOptionsRowView { return true }
        return false
    }

    /// Returns true if the point is over any chrome element (toolbars, options row, popovers, labels).
    func isPointOnChrome(_ point: NSPoint) -> Bool {
        if isEditorMode, let parent = chromeParentView, isDescendant(of: parent) {
            let chromePoint = convert(point, to: parent)
            if showToolbars {
                if let strip = bottomStripView, !strip.isHidden, strip.frame.contains(chromePoint) { return true }
                if let strip = rightStripView, !strip.isHidden, strip.frame.contains(chromePoint) { return true }
                if let row = toolOptionsRowView, !row.isHidden, row.frame.contains(chromePoint) { return true }
            }
            if let bar = findTopBar(), !bar.isHidden, bar.frame.contains(chromePoint) { return true }
        } else if showToolbars && !isEditorMode {
            // Use the shared OVERLAY-space rects, valid in both themes: in normal
            // mode they equal the strip frames; in glass mode the strips live in
            // panels (frame is panel-local), so the rects are the only truth.
            if bottomStripView?.isHidden == false, bottomBarRect.contains(point) { return true }
            if rightStripView?.isHidden == false, rightBarRect.contains(point) { return true }
            if toolOptionsRowView?.isHidden == false, optionsRowRect.width > 1,
               optionsRowRect.contains(point) { return true }
        }
        if updateCursorForChrome(at: point) { return true }
        if resolutionBoxRect != .zero && resolutionBoxRect.contains(point) { return true }
        if preSelectionPresetButton?.isHidden == false && preSelectionPresetButtonRect.contains(point) {
            return true
        }
        return false
    }

    /// Returns the appropriate resize cursor if the point is on a selection handle, nil otherwise.
    private func resizeHandleCursor(at point: NSPoint) -> NSCursor? {
        let r = selectionRect
        let hs = handleSize + 4
        let edgeT: CGFloat = 6
        // Corner handles
        if NSRect(x: r.minX - hs / 2, y: r.maxY - hs / 2, width: hs, height: hs).contains(point)
            || NSRect(x: r.maxX - hs / 2, y: r.minY - hs / 2, width: hs, height: hs).contains(point)
        {
            return Self.nwseCursor
        }
        if NSRect(x: r.maxX - hs / 2, y: r.maxY - hs / 2, width: hs, height: hs).contains(point)
            || NSRect(x: r.minX - hs / 2, y: r.minY - hs / 2, width: hs, height: hs).contains(point)
        {
            return Self.neswCursor
        }
        // Edge handles
        if NSRect(x: r.minX + hs / 2, y: r.maxY - edgeT / 2, width: r.width - hs, height: edgeT)
            .contains(point)
            || NSRect(x: r.minX + hs / 2, y: r.minY - edgeT / 2, width: r.width - hs, height: edgeT)
                .contains(point)
        {
            return .resizeUpDown
        }
        if NSRect(x: r.minX - edgeT / 2, y: r.minY + hs / 2, width: edgeT, height: r.height - hs)
            .contains(point)
            || NSRect(
                x: r.maxX - edgeT / 2, y: r.minY + hs / 2, width: edgeT, height: r.height - hs
            ).contains(point)
        {
            return .resizeLeftRight
        }
        return nil
    }

    private func cursorForHandle(_ handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .topLeft, .bottomRight: return Self.nwseCursor
        case .topRight, .bottomLeft: return Self.neswCursor
        case .top, .bottom: return .resizeUpDown
        case .left, .right: return .resizeLeftRight
        case .none, .move: return .arrow
        }
    }

    // MARK: - Subclass override points

    /// Override to handle cursor for editor chrome (top bar). Base returns false.
    func updateCursorForChrome(at point: NSPoint) -> Bool { return false }

    /// Check if a view-space point is within the image/selection area.
    /// In overlay mode, compares directly. In editor mode, converts to canvas space first.
    /// Empty space around the image in the editor's document view, in canvas
    /// points. Annotation handles, rotation knobs and delete buttons that sit
    /// past the image edge stay visible and clickable there; annotation content
    /// is still clipped to what export renders (see `clipToEditorCanvasContent`).
    static let editorDocumentMargin: CGFloat = 40

    /// Size the editor document view for an image of `imageSize`, keeping canvas
    /// coordinates identical to view coordinates: the image stays at (0, 0) and
    /// the margin lives at negative bounds and past the image's far edges.
    func layoutEditorDocument(forImageSize imageSize: NSSize) {
        guard isInsideScrollView else { return }
        let m = Self.editorDocumentMargin
        setFrameSize(NSSize(width: imageSize.width + 2 * m, height: imageSize.height + 2 * m))
        setBoundsOrigin(NSPoint(x: -m, y: -m))
        // Every canvas size change (crop, growth, undo, redo) goes through
        // here, so the top bar's pixel size can't go stale.
        if let cg = screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let topBar = chromeParentView?.subviews.compactMap({ $0 as? EditorTopBarView }).first {
            topBar.updateSizeLabel(width: cg.width, height: cg.height)
        }
    }

    /// Editor only: clip annotation content to what export renders, the image
    /// plus image stamps (the canvas grows to fit those when a drag ends).
    private func clipToEditorCanvasContent() {
        guard isEditorMode else { return }
        let imageStamps = annotations.filter { $0.tool == .stamp && $0.stampImage != nil }
        // With an image stamp the canvas grows to fit everything once a drag
        // ends, so whatever is being dragged must not look cut off meanwhile.
        if !imageStamps.isEmpty && (isDraggingAnnotation || isResizingAnnotation || isRotatingAnnotation) { return }
        let path = NSBezierPath(rect: selectionRect)
        for ann in imageStamps {
            path.appendRect(ann.boundingRect)
        }
        path.windingRule = .nonZero
        path.addClip()
    }

    /// True when a click at `canvasPoint` would act on an existing annotation:
    /// the selected annotation's handles and buttons, or any movable body.
    /// Clicks that land past the image edge still reach these.
    func pointHitsAnnotationInteraction(_ canvasPoint: NSPoint) -> Bool {
        guard state == .selected, !isRecording else { return false }
        if selectedAnnotations.count > 1 && multiSelectDeleteButtonRect.contains(canvasPoint) { return true }
        if let selected = selectedAnnotation {
            var handlePoint = canvasPoint
            if selected.rotation != 0 && selected.supportsRotation {
                let center = NSPoint(x: selected.boundingRect.midX, y: selected.boundingRect.midY)
                let c = cos(-selected.rotation), sn = sin(-selected.rotation)
                let dx = canvasPoint.x - center.x, dy = canvasPoint.y - center.y
                handlePoint = NSPoint(x: center.x + dx * c - dy * sn, y: center.y + dx * sn + dy * c)
            }
            if annotationResizeHandleRects.contains(where: { $0.1.insetBy(dx: -4, dy: -4).contains(handlePoint) }) {
                return true
            }
            if annotationRotateHandleRect != .zero
                && annotationRotateHandleRect.insetBy(dx: -6, dy: -6).contains(canvasPoint) { return true }
            if annotationDeleteButtonRect.contains(canvasPoint) { return true }
            if annotationEditButtonRect != .zero && annotationEditButtonRect.contains(canvasPoint) { return true }
            if loupeSourceHandleRect != .zero && loupeSourceHandleRect.insetBy(dx: -6, dy: -6).contains(canvasPoint) {
                return true
            }
        }
        return annotations.contains { $0.isMovable && $0.hitTest(point: canvasPoint) }
    }

    func pointIsInSelection(_ viewPoint: NSPoint) -> Bool {
        if isEditorMode {
            let canvasPoint = viewToCanvas(viewPoint)
            return selectionRect.contains(canvasPoint)
        }
        return selectionRect.contains(viewPoint)
    }

    /// Override point for editor background drawing. Base does nothing (overlay has no editor background).
    func drawEditorBackground(context: NSGraphicsContext) {
    }

    /// Override to clip the selection image in overlay mode. Base returns true when not in editor mode.
    func shouldClipSelectionImage() -> Bool { !isEditorMode }

    /// Override to control selection border drawing. Base returns true when not in editor mode.
    func shouldDrawSelectionBorder() -> Bool { !isEditorMode }

    /// Override to control size label drawing. Base returns true when not recording/scrolling/editing.
    /// The resolution box shows whenever there's an adjustable selection — including
    /// recording SETUP (isRecording true). When recording actually starts the
    /// overlay is dismissed, so no separate gate is needed for that.
    func shouldShowResolutionBox() -> Bool {
        state == .selected && !isScrollCapturing && !isEditorMode
            && selectionRect.width > 1 && selectionRect.height > 1
    }

    /// Override to draw top chrome (e.g. editor top bar). Base draws editor top bar when in editor mode.    /// Override to adjust a view-space point for editor canvas offset. Base returns point unchanged.
    func adjustPointForEditor(_ p: NSPoint) -> NSPoint { p }

    /// Override point for editor-specific graphics context transform. Base does nothing.
    func applyEditorTransform(to context: NSGraphicsContext) {}

    /// Override to control whether selection resize handles are active. Base returns true when not in editor mode or scroll capturing.
    func shouldAllowSelectionResize() -> Bool { !isEditorMode && !isScrollCapturing }

    /// Override to control whether a new selection can be started. Base returns true when not recording and not in editor mode.
    func shouldAllowNewSelection() -> Bool { !isRecording && !isEditorMode }

    /// Override to change the rect used when drawing the screenshot in `captureSelectedRegion`. Base returns bounds.
    var captureDrawRect: NSRect { isEditorMode ? selectionRect : bounds }

    /// Bounds the spotlight dim is clipped to: only the screenshot SELECTION
    /// region should dim, never the dark area outside it. In editor mode the
    /// drawn region is the whole document (selectionRect); in overlay mode the
    /// selection is a sub-rect of the full-screen overlay.
    var highlightDimBounds: NSRect { isEditorMode ? captureDrawRect : selectionRect }

    /// Override to position toolbars for editor mode. Base pins bottom bar centered at bottom, right bar at top-right.    /// Override to control whether detach (open in editor) is allowed. Base returns true when not in editor mode.
    func shouldAllowDetach() -> Bool { !isEditorMode }

    /// Override to handle clicks on chrome areas. Base returns false.
    func handleTopChromeClick(at point: NSPoint) -> Bool { false }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        timingMark?("OverlayView.draw begin state=\(state) screenshot=\(screenshotImage != nil) dirty=\(Int(dirtyRect.width))x\(Int(dirtyRect.height)) opaque=\(isOpaque)")
        defer {
            timingMark?("OverlayView.draw end")
        }
        super.draw(dirtyRect)

        guard let context = NSGraphicsContext.current else { return }

        // In editor mode: dark background, draw image centered at natural size (no stretch).
        // selectionRect stays at (0, 0, imgW, imgH) — annotations always use image-relative coords.
        if isEditorMode {
            drawEditorBackground(context: context)
        } else if isScrollCapturing {
            // During scroll capture: make the entire window transparent so the user sees
            // live screen content everywhere (not just inside the selection).
            context.cgContext.clear(bounds)
        } else if !isRecording {
            if let image = screenshotImage {
                // Screenshot ready — draw it with dark overlay
                if !usesExternalScreenshotPreview {
                    image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
                }
                if !selectionOutsideShadowDisabled {
                    NSColor.black.withAlphaComponent(0.45).setFill()
                    NSBezierPath(rect: bounds).fill()
                }
            } else {
                // No screenshot yet — fully transparent. User sees live desktop
                // through the overlay and can start selecting immediately.
                context.cgContext.clear(bounds)
            }
        }

        // Snap-target highlight (drawn before helper text so text appears on top)
        drawSnapHighlight()

        // Helper text (capture instructions). Suppressed when the user has
        // enabled "Hide capture instructions" in Settings (issue #226).
        if UserDefaults.standard.bool(forKey: "hideCaptureInstructions") {
            hidePreSelectionPresetButton()
        } else {
            if state == .idle {
                if screenshotImage != nil {
                    drawIdleHelperText()
                } else {
                    hidePreSelectionPresetButton()
                }
            } else if state == .selecting {
                hidePreSelectionPresetButton()
                drawSelectingHelperText()
            } else {
                hidePreSelectionPresetButton()
            }
        }

        // Draw remote selection region (cross-screen drag from another overlay)
        if remoteSelectionRect.width >= 1 && remoteSelectionRect.height >= 1 {
            if shouldClipSelectionImage() {
                context.saveGraphicsState()
                NSBezierPath(rect: remoteSelectionRect).setClip()
                if usesExternalScreenshotPreview && zoomLevel == 1 {
                    context.cgContext.setBlendMode(.clear)
                    NSBezierPath(rect: remoteSelectionRect).fill()
                } else if let image = screenshotImage {
                    image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
                }
                context.restoreGraphicsState()
            }
            // Purple border for remote selection
            let remoteBorder = NSBezierPath(rect: remoteSelectionRect)
            remoteBorder.lineWidth = 2.0
            ToolbarLayout.accentColor.setStroke()
            remoteBorder.stroke()

            // Resize handles for remote selection
            drawRemoteResizeHandles()
        }

        // Draw clear selection region
        if state != .idle && selectionRect.width >= 1 && selectionRect.height >= 1 {
            // During scroll capture: punch a fully-transparent hole so the live screen
            // content underneath shows through the overlay window.
            if isScrollCapturing {
                context.saveGraphicsState()
                context.cgContext.clear(selectionRect)
                context.restoreGraphicsState()
            }

            // Draw screenshot clipped to selection (image never bleeds outside).
            // In editor mode this is already handled by the detached draw block above.
            if shouldClipSelectionImage() {
                context.saveGraphicsState()
                NSBezierPath(rect: selectionRect).setClip()
                if !isScrollCapturing, !isRecording, usesExternalScreenshotPreview, zoomLevel == 1 {
                    context.cgContext.setBlendMode(.clear)
                    NSBezierPath(rect: selectionRect).fill()
                } else if !isScrollCapturing, !isRecording, let image = screenshotImage {
                    applyZoomTransform(to: context)
                    image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
                }
                context.restoreGraphicsState()
            }

            // Skip annotation drawing if the editor already drew them via the cached composite.
            let editorDrawnFromCache = (self as? EditorView)?.drewFromCompositeCache ?? false
            let drawingHighlightPreview = currentAnnotation?.tool == .highlight

            if !editorDrawnFromCache {
                // Use cached annotation layer whenever possible — even during active
                // drawing. Committed annotations don't change while a new stroke is
                // being drawn, so re-iterating them every frame wastes CPU and causes
                // event coalescing (fewer mouse events → over-smoothed strokes).
                if !annotations.isEmpty && !isEditorMode {
                    if (isDraggingAnnotation || isResizingAnnotation || isRotatingAnnotation),
                       let staticLayer = cachedAnnotationLayerExcludingSelected {
                        // During drag/resize: draw cached static annotations + selected ones live
                        context.saveGraphicsState()
                        applyCanvasTransform(to: context)
                        staticLayer.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
                        // The static layer skipped the highlight dim; draw it live
                        // here over the union of ALL highlights at their current
                        // (possibly mid-drag) positions, before the selected
                        // annotations' borders.
                        Annotation.drawHighlightDim(for: annotations, in: highlightDimBounds)
                        for annotation in selectedAnnotations {
                            annotation.draw(in: context)
                        }
                    } else if drawingHighlightPreview {
                        // Drawing a NEW highlight: draw only pre-dim effects here.
                        // The live union dim and all annotation borders are drawn
                        // below in final render order so existing highlight borders
                        // do not appear thinner while dragging.
                        context.saveGraphicsState()
                        applyCanvasTransform(to: context)
                        for annotation in annotations where annotation.tool == .pixelate {
                            annotation.draw(in: context)
                        }
                    } else {
                        let layer = annotationLayerImage()
                        context.saveGraphicsState()
                        applyCanvasTransform(to: context)
                        layer.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
                    }
                } else if !annotations.isEmpty {
                    // Editor mode: no annotation layer cache, draw individually.
                    // Draw translate overlays clipped to selection (they must stay inside).
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    NSBezierPath(rect: selectionRect).setClip()
                    for annotation in annotations where annotation.tool == .translateOverlay {
                        annotation.draw(in: context)
                    }
                    context.restoreGraphicsState()

                    // Annotations draw past the selection border (the editor clips
                    // them to the export area just below).
                    // Censor annotations (pixelate/blur) render first so other annotations
                    // always appear on top of blurred regions.
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    // Inner state: only the content is clipped, not the
                    // selection controls drawn later in this outer state.
                    context.saveGraphicsState()
                    clipToEditorCanvasContent()
                    for annotation in annotations where annotation.tool != .translateOverlay && annotation.tool == .pixelate {
                        annotation.draw(in: context)
                    }
                    // Skip the committed-highlight dim while a new highlight is
                    // being drawn — it's drawn live below over the full union
                    // (committed + in-progress) so the existing ones don't get
                    // re-dimmed by the preview pass.
                    if !drawingHighlightPreview {
                        Annotation.drawHighlightDim(for: annotations, in: highlightDimBounds)
                        for annotation in annotations where annotation.tool != .translateOverlay && annotation.tool != .pixelate {
                            annotation.draw(in: context)
                        }
                    }
                    context.restoreGraphicsState()
                } else {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                }
            } else {
                // Still need the canvas transform for active drawing and overlays below
                context.saveGraphicsState()
                applyCanvasTransform(to: context)
            }
            // Live spotlight dim preview while a new highlight is being dragged:
            // dim the union of ALL highlights (committed + the in-progress one) so
            // previously-placed highlights stay bright instead of being re-dimmed.
            context.saveGraphicsState()
            clipToEditorCanvasContent()
            if let cur = currentAnnotation, cur.tool == .highlight {
                Annotation.drawHighlightDim(for: annotations, extra: cur, in: highlightDimBounds)
                for annotation in annotations where annotation.tool != .pixelate {
                    if isEditorMode && annotation.tool == .translateOverlay { continue }
                    annotation.draw(in: context)
                }
            }
            currentAnnotation?.draw(in: context)
            autoMeasurePreview?.draw(in: context)
            context.restoreGraphicsState()

            // Crop selection rectangle preview
            if isCropDragging && cropDragRect.width > 1 && cropDragRect.height > 1 {
                drawCropPreview()

                // Crop border
                NSColor.white.setStroke()
                let cropBorder = NSBezierPath(rect: cropDragRect)
                cropBorder.lineWidth = 1.5
                cropBorder.stroke()

                // Rule of thirds grid
                NSColor.white.withAlphaComponent(0.3).setStroke()
                let thirdW = cropDragRect.width / 3
                let thirdH = cropDragRect.height / 3
                for i in 1...2 {
                    let gridLine = NSBezierPath()
                    gridLine.move(
                        to: NSPoint(
                            x: cropDragRect.minX + thirdW * CGFloat(i), y: cropDragRect.minY))
                    gridLine.line(
                        to: NSPoint(
                            x: cropDragRect.minX + thirdW * CGFloat(i), y: cropDragRect.maxY))
                    gridLine.lineWidth = 0.5
                    gridLine.stroke()
                    let hLine = NSBezierPath()
                    hLine.move(
                        to: NSPoint(
                            x: cropDragRect.minX, y: cropDragRect.minY + thirdH * CGFloat(i)))
                    hLine.line(
                        to: NSPoint(
                            x: cropDragRect.maxX, y: cropDragRect.minY + thirdH * CGFloat(i)))
                    hLine.lineWidth = 0.5
                    hLine.stroke()
                }
            }

            // Live loupe preview when loupe tool is active
            if currentTool == .loupe && selectionRect.contains(loupeCursorPoint)
                && loupeCursorPoint != .zero
            {
                drawLoupePreview(at: loupeCursorPoint)
            }
            if currentTool == .colorSampler && colorSamplerPoint != .zero {
                drawColorSamplerPreview(at: colorSamplerPoint)
            }

            // Draw selection highlight for selected annotations
            // Suppressed during recording so annotations are purely visual overlays.
            if !isRecording {
                for selected in selectedAnnotations {
                    // Only draw full controls (handles, buttons) for single selection
                    drawAnnotationControls(for: selected, fullControls: selectedAnnotations.count == 1)
                }
                // Consolidated delete button for multi-selection
                drawMultiSelectDeleteButton()
            }

            // Pencil/marker cursor dot preview inside zoom transform so it scales with zoom
            if (currentTool == .pencil || currentTool == .marker) && drawingCursorPoint != .zero && currentAnnotation == nil && !isDraggingAnnotation && !isResizingAnnotation && !isRotatingAnnotation {
                drawDrawingCursorPreview(at: drawingCursorPoint)
            }

            // Snap alignment guides
            drawSnapGuides()

            // Lasso selection marquee (drawn in canvas space — same as annotations)
            if isLassoSelecting && lassoRect.width > 0 && lassoRect.height > 0 {
                NSColor.systemBlue.withAlphaComponent(0.1).setFill()
                NSBezierPath(rect: lassoRect).fill()
                NSColor.systemBlue.withAlphaComponent(0.6).setStroke()
                let border = NSBezierPath(rect: lassoRect)
                border.lineWidth = 1.0
                let pattern: [CGFloat] = [4, 3]
                border.setLineDash(pattern, count: 2, phase: 0)
                border.stroke()
            }

            context.restoreGraphicsState()

            // (Text move handle removed — standard annotation chrome handles movement)

            // Live beautify preview — draw gradient background, shadow, and rounded image around selection
            let showBeautifyPreview = beautifyEnabled && state == .selected && !isScrollCapturing && !isRecording
            let showEffectsPreview = effectsActive && state == .selected && !isScrollCapturing && !isRecording && !beautifyEnabled

            if showBeautifyPreview {
                context.saveGraphicsState()
                applyCanvasTransform(to: context)
                drawBeautifyPreview(context: context)
                context.restoreGraphicsState()

                // Re-draw in-progress annotation on top of beautify so it stays visible
                if currentAnnotation != nil || autoMeasurePreview != nil {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    currentAnnotation?.draw(in: context)
                    autoMeasurePreview?.draw(in: context)
                    context.restoreGraphicsState()
                }

                // Re-draw annotation controls on top of the beautify preview so they stay visible.
                if !isRecording && !selectedAnnotations.isEmpty {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    for selected in selectedAnnotations {
                        drawAnnotationControls(for: selected, fullControls: selectedAnnotations.count == 1)
                    }
                    drawMultiSelectDeleteButton()
                    context.restoreGraphicsState()
                }

                // Re-draw loupe preview on top of beautify so it stays visible
                if currentTool == .loupe && selectionRect.contains(loupeCursorPoint)
                    && loupeCursorPoint != .zero
                {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawLoupePreview(at: loupeCursorPoint)
                    context.restoreGraphicsState()
                }

                // Re-draw color sampler preview on top of beautify
                if currentTool == .colorSampler && colorSamplerPoint != .zero {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawColorSamplerPreview(at: colorSamplerPoint)
                    context.restoreGraphicsState()
                }

                // Re-draw snap guides on top of beautify
                if snapGuideX != nil || snapGuideY != nil {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawSnapGuides()
                    context.restoreGraphicsState()
                }

                // Re-draw drawing cursor dot preview on top of beautify
                if (currentTool == .pencil || currentTool == .marker) && drawingCursorPoint != .zero && currentAnnotation == nil && !isDraggingAnnotation && !isResizingAnnotation && !isRotatingAnnotation
                {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawDrawingCursorPreview(at: drawingCursorPoint)
                    context.restoreGraphicsState()
                }

                // Re-draw crop preview on top of beautify
                if isCropDragging && cropDragRect.width > 1 && cropDragRect.height > 1 {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawCropPreview()
                    NSColor.white.setStroke()
                    let cropBorder = NSBezierPath(rect: cropDragRect)
                    cropBorder.lineWidth = 1.5
                    cropBorder.stroke()
                    context.restoreGraphicsState()
                }
            }

            // Effects-only preview (no beautify) — draw effects-processed screenshot in selection
            if showEffectsPreview, let screenshot = screenshotImage {
                context.saveGraphicsState()
                applyCanvasTransform(to: context)
                NSBezierPath(rect: selectionRect).setClip()
                let effectsImage = effectsProcessedScreenshot(screenshot)
                effectsImage.draw(in: captureDrawRect, from: .zero, operation: .copy, fraction: 1.0)
                // Re-draw annotations on top (censor first, then everything else)
                for annotation in annotations where annotation.tool == .pixelate { annotation.draw(in: context) }
                Annotation.drawHighlightDim(for: annotations, extra: currentAnnotation, in: highlightDimBounds)
                for annotation in annotations where annotation.tool != .pixelate { annotation.draw(in: context) }
                currentAnnotation?.draw(in: context)
                context.restoreGraphicsState()

                // Re-draw overlays on top of effects preview
                if !selectedAnnotations.isEmpty {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    for selected in selectedAnnotations {
                        drawAnnotationControls(for: selected, fullControls: selectedAnnotations.count == 1)
                    }
                    drawMultiSelectDeleteButton()
                    context.restoreGraphicsState()
                }
                if currentTool == .loupe && selectionRect.contains(loupeCursorPoint) && loupeCursorPoint != .zero {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawLoupePreview(at: loupeCursorPoint)
                    context.restoreGraphicsState()
                }
                if currentTool == .colorSampler && colorSamplerPoint != .zero {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawColorSamplerPreview(at: colorSamplerPoint)
                    context.restoreGraphicsState()
                }
                if (currentTool == .pencil || currentTool == .marker) && drawingCursorPoint != .zero && currentAnnotation == nil && !isDraggingAnnotation && !isResizingAnnotation && !isRotatingAnnotation {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawDrawingCursorPreview(at: drawingCursorPoint)
                    context.restoreGraphicsState()
                }
                if snapGuideX != nil || snapGuideY != nil {
                    context.saveGraphicsState()
                    applyCanvasTransform(to: context)
                    drawSnapGuides()
                    context.restoreGraphicsState()
                }
            }

            // Selection border — hidden in editor mode and when beautify/effects preview is active,
            // red during scroll capture, purple otherwise
            if shouldDrawSelectionBorder()
                && !showBeautifyPreview && !showEffectsPreview
            {
                let borderPath = NSBezierPath(rect: selectionRect)
                borderPath.lineWidth = isScrollCapturing ? 2.5 : 2.0
                (isScrollCapturing ? NSColor.systemRed : ToolbarLayout.accentColor).setStroke()
                borderPath.stroke()
            }

            // Resolution box (real NSView) is managed in updateResolutionBox(),
            // called from layout/selection changes — not drawn here.

            // Resize handles (drawn even in recording setup mode, but not during scroll capture)
            if state == .selected && !isEditorMode && !isScrollCapturing {
                drawResizeHandles()
            }

            // Boundary-snap guide line(s) — while resizing or drawing a new
            // selection with an active snap.
            if isResizingSelection || state == .selecting {
                drawBoundarySnapGuides()
            }

            // Hide the text view when color picker is open for bg/outline (so picker isn't behind it)
            if let sv = textEditor.scrollView {
                let shouldHide = false
                sv.isHidden = shouldHide
            }

            // Live text box (bg/outline + resize handles)
            if let sv = textEditor.scrollView, textEditView != nil {
                let pad: CGFloat = 4
                let pillRect = sv.frame.insetBy(dx: -pad, dy: -pad)
                let cornerR: CGFloat = 4

                // Background fill
                if textEditor.bgEnabled {
                    textEditor.bgColor.setFill()
                    NSBezierPath(roundedRect: pillRect, xRadius: cornerR, yRadius: cornerR).fill()
                }

                // Text outline
                if textEditor.outlineEnabled {
                    textEditor.outlineColor.setStroke()
                    let outlinePath = NSBezierPath(
                        roundedRect: pillRect, xRadius: cornerR, yRadius: cornerR)
                    outlinePath.lineWidth = 2
                    outlinePath.stroke()
                }

                // Draw text content when scroll view is hidden (color picker open)
                if sv.isHidden, let tv = textEditView, let attrStr = tv.textStorage,
                    attrStr.length > 0
                {
                    let inset = tv.textContainerInset
                    let textRect = NSRect(
                        x: sv.frame.minX + inset.width, y: sv.frame.minY + inset.height,
                        width: sv.frame.width - inset.width * 2,
                        height: sv.frame.height - inset.height * 2)
                    context.saveGraphicsState()
                    let flipped = NSAffineTransform()
                    flipped.translateX(by: 0, yBy: sv.frame.maxY + sv.frame.minY)
                    flipped.scaleX(by: 1, yBy: -1)
                    flipped.concat()
                    attrStr.draw(in: textRect)
                    context.restoreGraphicsState()
                }

                // Box border (always visible while editing)
                NSColor.white.withAlphaComponent(0.4).setStroke()
                let borderPath = NSBezierPath(rect: sv.frame)
                borderPath.lineWidth = 1
                let pattern: [CGFloat] = [4, 3]
                borderPath.setLineDash(pattern, count: 2, phase: 0)
                borderPath.stroke()

                // Resize handles on the text box
                let hs: CGFloat = 6
                let handleColor = NSColor.white
                let handleRects = [
                    NSRect(
                        x: sv.frame.minX - hs / 2, y: sv.frame.minY - hs / 2, width: hs, height: hs),  // bottom-left
                    NSRect(
                        x: sv.frame.maxX - hs / 2, y: sv.frame.minY - hs / 2, width: hs, height: hs),  // bottom-right
                    NSRect(
                        x: sv.frame.minX - hs / 2, y: sv.frame.maxY - hs / 2, width: hs, height: hs),  // top-left
                    NSRect(
                        x: sv.frame.maxX - hs / 2, y: sv.frame.maxY - hs / 2, width: hs, height: hs),  // top-right
                    NSRect(
                        x: sv.frame.midX - hs / 2, y: sv.frame.minY - hs / 2, width: hs, height: hs),  // bottom
                    NSRect(
                        x: sv.frame.midX - hs / 2, y: sv.frame.maxY - hs / 2, width: hs, height: hs),  // top
                    NSRect(
                        x: sv.frame.minX - hs / 2, y: sv.frame.midY - hs / 2, width: hs, height: hs),  // left
                    NSRect(
                        x: sv.frame.maxX - hs / 2, y: sv.frame.midY - hs / 2, width: hs, height: hs),  // right
                ]
                for hr in handleRects {
                    handleColor.setFill()
                    NSBezierPath(roundedRect: hr, xRadius: 1, yRadius: 1).fill()
                    NSColor.black.withAlphaComponent(0.3).setStroke()
                    NSBezierPath(roundedRect: hr, xRadius: 1, yRadius: 1).stroke()
                }
            }

            // Stamp cursor preview
            if let previewPt = stampPreviewPoint, let img = currentStampImage,
                currentTool == .stamp, !isRecording
            {
                let stampSize: CGFloat = currentStampSize
                let aspect = img.size.width / max(img.size.height, 1)
                let w = aspect >= 1 ? stampSize : stampSize * aspect
                let h = aspect >= 1 ? stampSize / aspect : stampSize
                let previewRect = NSRect(
                    x: previewPt.x - w / 2, y: previewPt.y - h / 2, width: w, height: h)
                context.saveGraphicsState()
                applyCanvasTransform(to: context)
                img.draw(
                    in: previewRect, from: .zero, operation: .sourceOver, fraction: 0.5,
                    respectFlipped: true, hints: nil)
                context.restoreGraphicsState()
            }

            // Toolbars — reposition only when selection/layout changes (not every draw).
            // In editor mode toolbars have autoresizingMask, so they only need repositioning
            // on explicit layout changes (handled by rebuildToolbarLayout).
            // In overlay mode the selection rect moves, so we must reposition here.
            if showToolbars && state == .selected && !isScrollCapturing {
                if !isEditorMode { repositionToolbars() }
                // Toolbars are real NSView subviews (ToolbarStripView) — no custom drawing needed.
                // Tool options row handled by ToolOptionsRowView (real NSView subview)
                if !toolHasOptionsRow || isRecording {
                    // options row rect managed by ToolOptionsRowView
                }

                // Color picker popover

                // Beautify style picker popover

                // Stroke width picker popover

                // Loupe size picker

                // Upload confirm picker

                // Redact type picker

            }

            // Radial color wheel
            if colorWheel.isVisible {
                colorWheel.draw(currentColor: currentColor)
            }
        }

        // Overlay error message
        if let errorMsg = overlayErrorMessage {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: overlayMessageIsError ? NSColor.white : helperPrimaryColor,
            ]
            let str = errorMsg as NSString
            let strSize = str.size(withAttributes: attrs)
            let padding: CGFloat = 12
            let msgW = strSize.width + padding * 2
            let msgH = strSize.height + padding
            // The editor's document can be larger than its window; keep the
            // message in the part the user is looking at.
            let messageArea = isInsideScrollView ? visibleRect : bounds
            let msgX = messageArea.midX - msgW / 2
            let msgY = messageArea.maxY - msgH - (isInsideScrollView ? 16 : 40)
            let msgRect = NSRect(x: msgX, y: msgY, width: msgW, height: msgH)
            (overlayMessageIsError ? NSColor(red: 0.8, green: 0.2, blue: 0.2, alpha: 0.9) : helperPillColor).setFill()
            NSBezierPath(roundedRect: msgRect, xRadius: 8, yRadius: 8).fill()
            str.draw(
                at: NSPoint(x: msgRect.minX + padding, y: msgRect.minY + padding / 2),
                withAttributes: attrs)
        }

        // Instant tooltip for hovered toolbar button
        drawHoveredTooltip()

        // The magnifier renders in its own click-through view above everything
        // (toolbar strips are subviews of the overlay and would cover anything
        // drawn here). Refreshing from draw() keeps its pixels honest when the
        // image changes under a stationary cursor — undo/redo, effect toggles.
        updateMagnifierPanel()

    }
    private static let helperFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let helperSmallFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    private static let helperSmallBoldFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    // The capture hint pills keep their translucent black look in the dark
    // palette and switch to the light toolbar palette only when it is active.
    private var helperPrimaryColor: NSColor {
        ToolbarLayout.usesLightPalette ? ToolbarLayout.iconColor : .white
    }
    private var helperDimColor: NSColor { helperPrimaryColor.withAlphaComponent(0.7) }
    private var helperPillColor: NSColor {
        ToolbarLayout.usesLightPalette
            ? ToolbarLayout.bgColor.withAlphaComponent(0.92)
            : NSColor.black.withAlphaComponent(0.65)
    }

    private func drawIdleHelperText() {
        var line1: String
        let line3state: String
        switch snapMode {
        case .window:
            line1 = L("Click a window  ·  Drag for custom area  ·  F for full screen")
            line3state = L("WINDOW")
        case .element:
            line1 = L("Click an element  ·  Drag for custom area  ·  F for full screen")
            line3state = L("ELEMENT")
        case .off:
            line1 = L("Drag to select  ·  Click for full screen")
            line3state = L("OFF")
        }
        if MagnifierMode.current == .optionToggle {
            line1 += L("  ·  ⌥ color picker")
        }
        let line3prefix = L("Snap mode: ")
        let line3suffix = L("  (Tab to switch)")

        let snapColor = snapMode == .off ? NSColor.systemOrange : NSColor.systemGreen

        let attrs1: [NSAttributedString.Key: Any] = [.font: Self.helperFont, .foregroundColor: helperPrimaryColor]
        let attrs2prefix: [NSAttributedString.Key: Any] = [
            .font: Self.helperSmallFont, .foregroundColor: helperDimColor,
        ]
        let attrs2state: [NSAttributedString.Key: Any] = [
            .font: Self.helperSmallBoldFont, .foregroundColor: snapColor,
        ]
        let attrs2suffix: [NSAttributedString.Key: Any] = [
            .font: Self.helperSmallFont, .foregroundColor: helperDimColor,
        ]

        let size1 = (line1 as NSString).size(withAttributes: attrs1)
        let size2pre = (line3prefix as NSString).size(withAttributes: attrs2prefix)
        let size2state = (line3state as NSString).size(withAttributes: attrs2state)
        let size2suf = (line3suffix as NSString).size(withAttributes: attrs2suffix)
        let size2total = CGSize(
            width: size2pre.width + size2state.width + size2suf.width,
            height: max(size2pre.height, size2state.height, size2suf.height))

        let lineSpacing: CGFloat = 6
        let padding: CGFloat = 14
        let buttonSize = NSSize(width: 34, height: 28)
        let buttonGap: CGFloat = 10
        let showPresetButton = shouldShowPreSelectionPresetButton
        let buttonBlockHeight = showPresetButton ? buttonSize.height + buttonGap : 0
        let totalTextHeight = size1.height + lineSpacing + size2total.height + buttonBlockHeight
        let bgWidth = max(size1.width, size2total.width, showPresetButton ? buttonSize.width : 0) + padding * 2
        let bgHeight = totalTextHeight + padding * 2

        let bgX = bounds.midX - bgWidth / 2
        let bgY = bounds.midY - bgHeight / 2
        let bgRect = NSRect(x: bgX, y: bgY, width: bgWidth, height: bgHeight)

        helperPillColor.setFill()
        NSBezierPath(roundedRect: bgRect, xRadius: 8, yRadius: 8).fill()

        if showPresetButton {
            let buttonFrame = NSRect(
                x: bounds.midX - buttonSize.width / 2,
                y: bgY + padding,
                width: buttonSize.width,
                height: buttonSize.height)
            showPreSelectionPresetButton(frame: buttonFrame)
        } else {
            hidePreSelectionPresetButton()
        }

        let textY2 = bgY + padding + buttonBlockHeight
        let textY1 = textY2 + size2total.height + lineSpacing

        (line1 as NSString).draw(
            at: NSPoint(x: bounds.midX - size1.width / 2, y: textY1), withAttributes: attrs1)

        // Draw snap line as three segments with different colors
        let line2startX = bounds.midX - size2total.width / 2
        let line2Y = textY2 + (size2total.height - size2pre.height) / 2
        (line3prefix as NSString).draw(
            at: NSPoint(x: line2startX, y: line2Y), withAttributes: attrs2prefix)
        (line3state as NSString).draw(
            at: NSPoint(x: line2startX + size2pre.width, y: line2Y), withAttributes: attrs2state)
        (line3suffix as NSString).draw(
            at: NSPoint(x: line2startX + size2pre.width + size2state.width, y: line2Y),
            withAttributes: attrs2suffix)
    }

    private func drawSelectingHelperText() {
        guard selectionRect.width >= 1, selectionRect.height >= 1 else { return }

        let text = autoQuickSaveMode
            ? L("Hold Space to move. Release to finish")
            : L("Hold Space to move. Release to annotate and edit")
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: helperPrimaryColor,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let padding: CGFloat = 10
        let bgWidth = size.width + padding * 2
        let bgHeight = size.height + padding

        // Position below the selection, centered
        var labelX = selectionRect.midX - bgWidth / 2
        var labelY = selectionRect.minY - bgHeight - 8

        // If below screen, put above
        if labelY < bounds.minY + 4 {
            labelY = selectionRect.maxY + 8
        }
        // Clamp horizontal
        labelX = max(bounds.minX + 4, min(labelX, bounds.maxX - bgWidth - 4))

        let bgRect = NSRect(x: labelX, y: labelY, width: bgWidth, height: bgHeight)
        helperPillColor.setFill()
        NSBezierPath(roundedRect: bgRect, xRadius: 6, yRadius: 6).fill()

        (text as NSString).draw(
            at: NSPoint(x: bgRect.minX + padding, y: bgRect.minY + padding / 2),
            withAttributes: attrs)
    }

    private static let sizeLabelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

    /// Compute where the resolution box sits relative to the selection. Aligns
    /// the box's W↔H midpoint (the "×") with the selection's horizontal center,
    /// so the dimensions read as centered on the selection — the trailing presets
    /// button just overhangs to the right (not counted in the centering).
    private func resolutionBoxFrame(size: NSSize, dimsCenterX: CGFloat) -> NSRect {
        let x = selectionRect.midX - dimsCenterX
        let clampedX = max(bounds.minX + 2, min(x, bounds.maxX - size.width - 2))
        let edgeGap = handleSize / 2 + 3
        let above = selectionRect.maxY + edgeGap
        let below = selectionRect.minY - size.height - edgeGap
        let minY = bounds.minY + 2
        let maxY = bounds.maxY - 2

        func rect(at y: CGFloat) -> NSRect {
            NSRect(x: clampedX, y: y, width: size.width, height: size.height)
        }
        func fits(_ rect: NSRect) -> Bool {
            rect.minY >= minY && rect.maxY <= maxY
        }
        let toolbarAvoidanceRects = resolutionBoxAvoidanceRects().map { $0.insetBy(dx: -4, dy: -4) }
        let topObstructionRects = screenTopObstructionRects().map { $0.insetBy(dx: -4, dy: -2) }
        let avoidanceRects = toolbarAvoidanceRects + topObstructionRects
        func loweredBelowTopObstructions(_ rect: NSRect) -> NSRect {
            var adjusted = rect
            for obstruction in topObstructionRects where adjusted.intersects(obstruction) {
                adjusted.origin.y = min(adjusted.origin.y, obstruction.minY - adjusted.height - 2)
            }
            return adjusted
        }
        func overlapArea(_ rect: NSRect) -> CGFloat {
            avoidanceRects.reduce(CGFloat(0)) { total, occupied in
                let hit = rect.intersection(occupied)
                guard !hit.isNull else { return total }
                return total + max(0, hit.width) * max(0, hit.height)
            }
        }

        let aboveRect = loweredBelowTopObstructions(rect(at: above))
        let belowRect = loweredBelowTopObstructions(rect(at: below))
        let outsideCandidates = [aboveRect, belowRect]
        if let clear = outsideCandidates.first(where: { fits($0) && overlapArea($0) == 0 }) {
            return clear
        }

        let insideTop = loweredBelowTopObstructions(rect(at: selectionRect.maxY - size.height - edgeGap))
        let insideBottom = loweredBelowTopObstructions(rect(at: selectionRect.minY + edgeGap))
        func fitsInsideSelection(_ rect: NSRect) -> Bool {
            rect.minY >= selectionRect.minY + 2 && rect.maxY <= selectionRect.maxY - 2
        }
        let insideCandidates: [NSRect]
        if !fits(aboveRect) && fits(belowRect) {
            insideCandidates = [insideTop, insideBottom]
        } else if !fits(belowRect) && fits(aboveRect) {
            insideCandidates = [insideBottom, insideTop]
        } else {
            insideCandidates = [insideTop, insideBottom]
        }
        let clearInsideCandidates = insideCandidates.filter { fits($0) && fitsInsideSelection($0) }
        if let clearInside = clearInsideCandidates.first(where: { overlapArea($0) == 0 }) {
            return clearInside
        }

        let candidates = outsideCandidates + clearInsideCandidates
        if let leastBlocked = candidates.filter(fits).min(by: { overlapArea($0) < overlapArea($1) }) {
            return leastBlocked
        }
        let clampedY = max(minY, min(above, maxY - size.height))
        let clampedRect = loweredBelowTopObstructions(rect(at: clampedY))
        return fits(clampedRect) ? clampedRect : rect(at: clampedY)
    }

    /// Notched displays expose the unobscured top-left/right menu-bar areas via
    /// NSScreen. The remaining top band is the camera housing area; keep small
    /// floating chrome out of that rect while still allowing it in the safe side
    /// areas on MacBooks with a notch.
    private func screenTopObstructionRects() -> [NSRect] {
        guard #available(macOS 12.0, *),
              let screen = window?.screen,
              screen.safeAreaInsets.top > 0 else { return [] }

        let topBandScreen = NSRect(
            x: screen.frame.minX,
            y: screen.frame.maxY - screen.safeAreaInsets.top,
            width: screen.frame.width,
            height: screen.safeAreaInsets.top)

        let topBand = overlayRect(fromScreenRect: topBandScreen)
        guard topBand.width > 1, topBand.height > 1 else { return [] }

        let unobscuredTopAreas = [screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea].compactMap { $0 }
            .map { overlayRect(fromScreenRect: $0).intersection(topBand) }
            .filter { !$0.isNull && $0.width > 1 && $0.height > 1 }

        return unobscuredTopAreas.reduce([topBand]) { blockedRects, unobscured in
            blockedRects.flatMap { subtract(unobscured, from: $0) }
        }.filter { $0.width > 1 && $0.height > 1 }
    }

    private func overlayRect(fromScreenRect rect: NSRect) -> NSRect {
        guard rect.width > 0, rect.height > 0 else { return .zero }
        if let win = window {
            return convert(win.convertFromScreen(rect), from: nil)
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
            return rect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        }
        return rect
    }

    private func subtract(_ cut: NSRect, from source: NSRect) -> [NSRect] {
        let hit = source.intersection(cut)
        guard !hit.isNull, hit.width > 0, hit.height > 0 else { return [source] }

        var pieces: [NSRect] = []
        if hit.maxY < source.maxY {
            pieces.append(NSRect(x: source.minX, y: hit.maxY, width: source.width, height: source.maxY - hit.maxY))
        }
        if hit.minY > source.minY {
            pieces.append(NSRect(x: source.minX, y: source.minY, width: source.width, height: hit.minY - source.minY))
        }
        if hit.minX > source.minX {
            pieces.append(NSRect(x: source.minX, y: hit.minY, width: hit.minX - source.minX, height: hit.height))
        }
        if hit.maxX < source.maxX {
            pieces.append(NSRect(x: hit.maxX, y: hit.minY, width: source.maxX - hit.maxX, height: hit.height))
        }
        return pieces
    }

    private func resolutionBoxAvoidanceRects() -> [NSRect] {
        guard showToolbars && !isEditorMode && state == .selected && !isScrollCapturing else { return [] }

        var rects: [NSRect] = []
        if bottomStripView?.isHidden == false {
            rects.append(bottomBarRect)
        }
        if toolOptionsRowView?.isHidden == false, optionsRowRect.width > 1, optionsRowRect.height > 1 {
            rects.append(optionsRowRect)
        }
        if rightStripView?.isHidden == false {
            rects.append(rightBarRect)
        }
        return rects.filter { $0.width > 1 && $0.height > 1 }
    }

    /// Create/position/update or remove the resolution box for the current state.
    /// In the Liquid Glass theme the box is hosted in a glass chrome panel (like
    /// the toolbars); otherwise it's a solid-bg overlay subview.
    func updateResolutionBox() {
        guard shouldShowResolutionBox() else {
            dismissResolutionBox()
            return
        }
        // While a W/H field is being edited, leave the box exactly where it is.
        // Re-laying-out mid-edit disturbs the field editor / first responder,
        // which makes typing beep. The selection isn't changing during editing,
        // so there's nothing to update.
        if let editing = resolutionBox, editing.isActivelyEditing { return }

        let box: ResolutionBoxView
        if let existing = resolutionBox {
            box = existing
        } else {
            box = ResolutionBoxView()
            box.onCommit = { [weak self] w, h, edited in
                guard let self else { return }
                if self.applyDisplaySize(w: w, h: h, edited: edited) {
                    self.clearStaleExactPreSelectionPresetIfNeeded()
                }
            }
            box.onFinishEditing = { [weak self] in
                guard let self else { return }
                self.window?.makeKey()
                self.window?.makeFirstResponder(self)
                self.updateResolutionBox()
            }
            box.onPresets = { [weak self] anchor in self?.showResolutionPresets(from: anchor) }
            resolutionBox = box
        }
        let frame = resolutionBoxFrame(size: box.preferredSize, dimsCenterX: box.dimensionsCenterX)
        resolutionBoxRect = frame  // overlay-space rect (for chrome/cursor/zoom anchor)
        let px = selectionDisplaySize
        box.setDimensions(w: px.w, h: px.h)
        box.setActivePresetLabel(preSelectionPresetDisplayLabel)

        // Inline: a solid-bg overlay subview at the overlay-space frame.
        if box.superview !== self { box.removeFromSuperview(); addSubview(box) }
        box.frame = frame
    }

    private func refreshResolutionAndToolbarLayout() {
        updateResolutionBox()
        repositionToolbars()
        updateResolutionBox()
    }

    /// Human label of the currently locked aspect ratio, if any.
    private var activeRatioLabel: String? {
        guard let a = lockedAspect else { return nil }
        return ResolutionPresetCatalog.ratios.first {
            if case .ratio(_, let v) = $0 { return abs(v - a) < 0.001 }
            return false
        }?.label
    }

    /// True if a non-nil locked aspect doesn't match any named ratio preset —
    /// i.e. it's a custom ratio (e.g. locked from a typed W×H).
    private var lockedAspectIsCustom: Bool {
        guard let a = lockedAspect, a > 0 else { return false }
        return !ResolutionPresetCatalog.ratios.contains {
            if case .ratio(_, let v) = $0 { return abs(v - a) < 0.001 }
            return false
        }
    }

    /// A compact aspect-ratio label that always fits the popover column. Uses a
    /// small reduced "W : H" only when it reduces cleanly to short numbers
    /// (e.g. 16 : 9, 3 : 1); otherwise a short decimal like "1.62 : 1". Never
    /// shows raw multi-digit pixel dims (which overflowed the column).
    private func ratioLabel(for aspect: CGFloat) -> String {
        guard aspect > 0 else { return "-" }
        let px = selectionPixelSize
        if px.w > 0, px.h > 0, abs(CGFloat(px.w) / CGFloat(px.h) - aspect) < 0.01 {
            let g = Self.gcd(px.w, px.h)
            let rw = px.w / g, rh = px.h / g
            if rw <= 32 && rh <= 32 { return "\(rw) : \(rh)" }
        }
        // Decimal fallback — compact and bounded width.
        if abs(aspect.rounded() - aspect) < 0.001 { return "\(Int(aspect.rounded())) : 1" }
        return String(format: "%.2f : 1", aspect)
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var a = abs(a), b = abs(b)
        while b != 0 { (a, b) = (b, a % b) }
        return max(a, 1)
    }

    /// The current selection's aspect ratio (w/h) in pixel space, or nil when
    /// there's no usable selection.
    private var currentSelectionAspect: CGFloat? {
        let px = selectionPixelSize
        guard px.w > 0, px.h > 0 else { return nil }
        return CGFloat(px.w) / CGFloat(px.h)
    }

    /// Toggle the presets popover (aspect ratios + common resolutions) from `anchor`.
    private func showResolutionPresets(from anchor: NSView) {
        // Clicking the button while the popover is open should close it.
        if PopoverHelper.toggleClosedIfOpen() { return }
        let activePreset = activePreSelectionPreset
        let view = ResolutionPresetsView()

        let customLocked = lockedAspectIsCustom
        var ratioRows = ResolutionPresetCatalog.ratios.map { preset -> ResolutionPresetsView.Row in
            // When a custom ratio is locked, no named preset (including Freeform)
            // is the active one — the Custom row owns the checkmark.
            let selected = !customLocked && preSelectionPreset(activePreset, selects: preset)
            return ResolutionPresetsView.Row(title: preset.label, isSelected: selected) { [weak self] in
                PopoverHelper.dismiss()
                guard let self else { return }
                self.setPreSelectionPreset(preset.aspectValue.map(PreSelectionPreset.ratio) ?? .freeform)
                self.applyLockedAspect(preset.aspectValue)
                self.persistRatioIfNeeded()
            }
        }

        // "Custom" row: lock the CURRENT selection's aspect ratio (e.g. one you
        // just set by typing W and H). Shows the live ratio and is checked when a
        // non-preset ratio is locked. Lets you resize while keeping that ratio.
        if let curAspect = currentSelectionAspect {
            let customSelected = customLocked
            let customTitle = customSelected
                ? String(format: L("Custom · %@"), ratioLabel(for: lockedAspect ?? curAspect))
                : String(format: L("Custom · %@"), ratioLabel(for: curAspect))
            let customRow = ResolutionPresetsView.Row(title: customTitle, isSelected: customSelected) { [weak self] in
                PopoverHelper.dismiss()
                guard let self else { return }
                let aspect = self.currentSelectionAspect ?? curAspect
                self.setPreSelectionPreset(.ratio(aspect))
                self.applyLockedAspect(aspect)
                self.persistRatioIfNeeded()
            }
            // Place Custom right after Freeform (index 0) so it sits at the top
            // of the real ratios.
            ratioRows.insert(customRow, at: 1)
        }
        view.ratioRows = ratioRows
        view.resolutionRows = ResolutionPresetCatalog.resolutions.map { preset in
            guard case .resolution(_, let w, let h) = preset else {
                return ResolutionPresetsView.Row(title: preset.label, isSelected: false, action: {})
            }
            return ResolutionPresetsView.Row(title: preset.label, isSelected: preSelectionPreset(activePreset, selects: preset)) { [weak self] in
                PopoverHelper.dismiss()
                guard let self else { return }
                self.setPreSelectionPreset(.resolution(w: w, h: h))
                self.applyLockedAspect(nil)
                self.applyPixelSize(w: w, h: h)
                self.persistRatioIfNeeded()
            }
        }
        view.keepRatioOn = keepRatioForNextCaptures
        view.onToggleKeepRatio = { [weak self] on in
            guard let self else { return }
            self.keepRatioForNextCaptures = on
            self.persistRatioIfNeeded()
            self.refreshResolutionAndToolbarLayout()  // refresh the enforced-icon tint
        }
        view.unitIndex = resolutionUnitIsPoints ? 1 : 0
        view.onPickUnit = { [weak self] idx in
            self?.resolutionUnitIsPoints = (idx == 1)
            self?.refreshResolutionAndToolbarLayout()  // re-display W/H in the new unit
        }
        view.showsAutoAdjustButton = !isEditorMode
        view.autoAdjustShortcut = ToolShortcutManager.tooltipShortcut(for: .adjustSelection)
        view.onAutoAdjust = { [weak self] in
            PopoverHelper.dismiss()
            self?.autoAdjustSelection()
        }
        view.build()
        PopoverHelper.show(view, size: view.preferredSize,
                           relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private var preSelectionPresetStorageKind: PreSelectionPresetStorageKind {
        get {
            PreSelectionPresetStorageKind(
                rawValue: UserDefaults.standard.integer(forKey: Self.preSelectionPresetKindKey))
                ?? .inherited
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.preSelectionPresetKindKey) }
    }

    var activePreSelectionPreset: PreSelectionPreset {
        guard keepRatioForNextCaptures else { return presetSession.preset }
        switch preSelectionPresetStorageKind {
        case .freeform:
            return .freeform
        case .ratio:
            let aspect = CGFloat(UserDefaults.standard.double(forKey: Self.preSelectionPresetAspectKey))
            return aspect > 0 ? .ratio(aspect) : .freeform
        case .resolution:
            let w = UserDefaults.standard.integer(forKey: Self.preSelectionPresetWidthKey)
            let h = UserDefaults.standard.integer(forKey: Self.preSelectionPresetHeightKey)
            return w > 0 && h > 0 ? .resolution(w: w, h: h) : .freeform
        case .inherited:
            return persistedAspect > 0 ? .ratio(persistedAspect) : .freeform
        }
    }

    private var activePreSelectionRatio: CGFloat? {
        if case .ratio(let aspect) = activePreSelectionPreset, aspect > 0 { return aspect }
        return nil
    }

    private var preSelectionPresetDisplayLabel: String? {
        switch activePreSelectionPreset {
        case .freeform:
            // A custom ratio can be locked for the current selection even when
            // it isn't persisted for the next capture (keep-ratio off). Surface
            // it so the box/button still shows the active lock.
            if lockedAspectIsCustom, let a = lockedAspect {
                return ratioLabel(for: a)
            }
            return nil
        case .ratio(let aspect):
            return ResolutionPresetCatalog.ratios.first {
                if case .ratio(_, let value) = $0 { return abs(value - aspect) < 0.001 }
                return false
            }?.label ?? ratioLabel(for: aspect)
        case .resolution(let w, let h):
            return ResolutionPresetCatalog.resolutions.first {
                if case .resolution(_, let presetW, let presetH) = $0 {
                    return presetW == w && presetH == h
                }
                return false
            }?.label ?? "\(w) × \(h)"
        }
    }

    private func preSelectionPreset(_ activePreset: PreSelectionPreset, selects preset: ResolutionPreset) -> Bool {
        switch (activePreset, preset) {
        case (.freeform, .freeform):
            return true
        case (.ratio(let active), .ratio(_, let value)):
            return abs(active - value) < 0.001
        case (.resolution(let activeW, let activeH), .resolution(_, let w, let h)):
            return activeW == w && activeH == h
        default:
            return false
        }
    }

    private func clearStaleExactPreSelectionPresetIfNeeded() {
        guard case .resolution(let presetW, let presetH) = activePreSelectionPreset else { return }
        let px = selectionPixelSize
        if px.w != presetW || px.h != presetH {
            setPreSelectionPreset(.freeform)
        }
    }

    private var shouldShowPreSelectionPresetButton: Bool {
        state == .idle
            && screenshotImage != nil
            && !isEditorMode
            && !isRecording
            && !autoOCRMode
            && remoteSelectionRect.width < 1
            && remoteSelectionRect.height < 1
    }

    private func showPreSelectionPresetButton(frame: NSRect) {
        let button: PreSelectionPresetButton
        if let existing = preSelectionPresetButton {
            button = existing
        } else {
            button = PreSelectionPresetButton()
            button.target = self
            button.action = #selector(preSelectionPresetButtonClicked(_:))
            preSelectionPresetButton = button
        }

        if button.superview !== self {
            button.removeFromSuperview()
            addSubview(button)
        }

        preSelectionPresetButtonRect = frame
        button.frame = frame
        let label = preSelectionPresetDisplayLabel
        let title = L("Aspect ratio & resolution presets")
        button.update(active: label != nil, tooltip: label.map { "\(title): \($0)" } ?? title)
        button.isHidden = false
    }

    private func hidePreSelectionPresetButton() {
        preSelectionPresetButton?.isHidden = true
        preSelectionPresetButtonRect = .zero
    }

    @objc private func preSelectionPresetButtonClicked(_ sender: NSButton) {
        showPreSelectionResolutionPresets(from: sender)
    }

    private func storePreSelectionPreset(_ preset: PreSelectionPreset) {
        switch preset {
        case .freeform:
            preSelectionPresetStorageKind = .freeform
            persistedAspect = 0
        case .ratio(let aspect):
            preSelectionPresetStorageKind = .ratio
            UserDefaults.standard.set(Double(aspect), forKey: Self.preSelectionPresetAspectKey)
            persistedAspect = aspect
        case .resolution(let w, let h):
            preSelectionPresetStorageKind = .resolution
            UserDefaults.standard.set(w, forKey: Self.preSelectionPresetWidthKey)
            UserDefaults.standard.set(h, forKey: Self.preSelectionPresetHeightKey)
            persistedAspect = 0
        }
    }

    func setPreSelectionPreset(_ preset: PreSelectionPreset) {
        if keepRatioForNextCaptures {
            storePreSelectionPreset(preset)
        } else {
            presetSession.preset = preset
        }
        lockedAspect = activePreSelectionRatio
        if state == .selected {
            refreshResolutionAndToolbarLayout()
        }
        preSelectionPresetButton?.update(
            active: preSelectionPresetDisplayLabel != nil,
            tooltip: preSelectionPresetDisplayLabel.map {
                "\(L("Aspect ratio & resolution presets")): \($0)"
            } ?? L("Aspect ratio & resolution presets"))
        needsDisplay = true
    }

    private func showPreSelectionResolutionPresets(from anchor: NSView) {
        if PopoverHelper.toggleClosedIfOpen() { return }

        let activePreset = activePreSelectionPreset
        let view = ResolutionPresetsView()
        view.showsKeepRatioToggle = true
        view.showsUnitSelector = false
        view.ratioRows = ResolutionPresetCatalog.ratios.map { preset in
            let selected = preSelectionPreset(activePreset, selects: preset)
            return ResolutionPresetsView.Row(title: preset.label, isSelected: selected) { [weak self] in
                PopoverHelper.dismiss()
                guard let self else { return }
                switch preset {
                case .freeform:
                    self.setPreSelectionPreset(.freeform)
                case .ratio(_, let value):
                    self.setPreSelectionPreset(.ratio(value))
                default:
                    break
                }
            }
        }
        view.resolutionRows = ResolutionPresetCatalog.resolutions.map { preset in
            guard case .resolution(_, let w, let h) = preset else {
                return ResolutionPresetsView.Row(title: preset.label, isSelected: false, action: {})
            }
            let selected = preSelectionPreset(activePreset, selects: preset)
            return ResolutionPresetsView.Row(title: preset.label, isSelected: selected) { [weak self] in
                PopoverHelper.dismiss()
                self?.setPreSelectionPreset(.resolution(w: w, h: h))
            }
        }
        view.keepRatioOn = keepRatioForNextCaptures
        view.onToggleKeepRatio = { [weak self] on in
            guard let self else { return }
            self.keepRatioForNextCaptures = on
            self.refreshResolutionAndToolbarLayout()
        }
        view.build()
        PopoverHelper.show(view, size: view.preferredSize,
                           relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    /// Persist (or clear) the current locked ratio for future captures, per the
    /// "keep ratio" toggle.
    private func persistRatioIfNeeded() {
        guard keepRatioForNextCaptures else { return }
        persistedAspect = lockedAspect ?? 0
    }

    /// Apply the persisted aspect ratio to a freshly started selection, if the
    /// "keep ratio for next captures" toggle is on. Call when a new capture
    /// overlay/selection begins.
    func applyPersistedRatioIfNeeded() {
        guard keepRatioForNextCaptures, persistedAspect > 0 else { return }
        lockedAspect = persistedAspect
    }

    /// Current selection size in device pixels (rounded, not truncated).
    var selectionPixelSize: (w: Int, h: Int) {
        let scale = window?.backingScaleFactor ?? 2.0
        return (Int((selectionRect.width * scale).rounded()),
                Int((selectionRect.height * scale).rounded()))
    }

    /// Whether the resolution box shows/accepts points (true) or device pixels.
    var resolutionUnitIsPoints: Bool {
        get { UserDefaults.standard.bool(forKey: "resolutionUnitIsPoints") }
        set { UserDefaults.standard.set(newValue, forKey: "resolutionUnitIsPoints") }
    }

    /// Selection size in the user's chosen display unit (px or pt).
    var selectionDisplaySize: (w: Int, h: Int) {
        if resolutionUnitIsPoints {
            return (Int(selectionRect.width.rounded()), Int(selectionRect.height.rounded()))
        }
        return selectionPixelSize
    }

    /// Resize from values typed in the current display unit.
    @discardableResult
    func applyDisplaySize(
        w inputW: Int,
        h inputH: Int,
        edited: ResolutionBoxView.EditedDimension = .both
    ) -> Bool {
        var w = inputW
        var h = inputH
        if let aspect = lockedAspect, aspect > 0 {
            switch edited {
            case .width:
                h = max(1, Int((CGFloat(w) / aspect).rounded()))
            case .height:
                w = max(1, Int((CGFloat(h) * aspect).rounded()))
            case .both:
                break
            }
        }
        if resolutionUnitIsPoints {
            let scale = window?.backingScaleFactor ?? 2.0
            return applyPixelSize(w: Int((CGFloat(w) * scale).rounded()),
                                  h: Int((CGFloat(h) * scale).rounded()))
        }
        return applyPixelSize(w: w, h: h)
    }

    /// Resize the selection to an exact pixel size (W×H in device pixels),
    /// center-anchored and clamped to the screen. Used by the resolution box
    /// fields and resolution presets. Returns true if it fit exactly (no clamp).
    @discardableResult
    func applyPixelSize(w pxW: Int, h pxH: Int) -> Bool {
        guard pxW > 0, pxH > 0 else { return false }
        let scale = window?.backingScaleFactor ?? 2.0
        var newW = CGFloat(pxW) / scale
        var newH = CGFloat(pxH) / scale

        // Clamp to the overlay bounds, preserving aspect so presets don't distort.
        let maxW = bounds.width
        let maxH = bounds.height
        var fits = true
        if newW > maxW || newH > maxH {
            fits = false
            let s = min(maxW / newW, maxH / newH)
            newW *= s
            newH *= s
        }

        // Center on the current selection (or screen center if no selection yet),
        // then shift fully on-screen.
        let cx = selectionRect.width > 0 ? selectionRect.midX : bounds.midX
        let cy = selectionRect.height > 0 ? selectionRect.midY : bounds.midY
        var rect = NSRect(x: cx - newW / 2, y: cy - newH / 2, width: newW, height: newH)
        rect.origin.x = max(bounds.minX, min(rect.origin.x, bounds.maxX - newW))
        rect.origin.y = max(bounds.minY, min(rect.origin.y, bounds.maxY - newH))

        selectionIsWindowSnap = false
        selectionRect = rect
        refreshResolutionAndToolbarLayout()
        refreshCursorAfterSelectionChange()
        needsDisplay = true
        return fits
    }

    /// After a programmatic selection-rect change (typed size, ratio lock,
    /// preset) the cursor is managed imperatively, so re-evaluate it for the
    /// current mouse position — otherwise the resize cursor over a handle isn't
    /// updated until the user moves the mouse.
    private func refreshCursorAfterSelectionChange() {
        guard let win = window else { return }
        let p = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        updateCursorForPoint(p)
    }

    /// Lock (or clear, when nil) the selection's aspect ratio and immediately
    /// reshape the current selection to match (center-anchored, clamped).
    func applyLockedAspect(_ aspect: CGFloat?) {
        lockedAspect = aspect
        selectionIsWindowSnap = false
        guard let aspect, aspect > 0, selectionRect.width > 1 else {
            refreshResolutionAndToolbarLayout()
            needsDisplay = true
            return
        }
        // Reshape to the locked ratio, keeping area roughly similar, centered.
        let cur = selectionRect
        var w = cur.width
        var h = w / aspect
        if h > bounds.height || w > bounds.width {
            let s = min(bounds.width / w, bounds.height / h)
            w *= s; h *= s
        }
        var rect = NSRect(x: cur.midX - w / 2, y: cur.midY - h / 2, width: w, height: h)
        rect.origin.x = max(bounds.minX, min(rect.origin.x, bounds.maxX - w))
        rect.origin.y = max(bounds.minY, min(rect.origin.y, bounds.maxY - h))
        selectionRect = rect
        refreshResolutionAndToolbarLayout()
        refreshCursorAfterSelectionChange()
        needsDisplay = true
    }

    private func drawResizeHandles() {
        for (_, rect) in allHandleRects() {
            ToolbarLayout.handleColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
        }
    }
    /// Compare two colors by RGB components (ignoring minor floating point differences)    /// Convert NSColor to hex string like "FF3B30"
    private func colorToHexString(_ color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return "000000" }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "%02X%02X%02X", r, g, b)
    }


    // MARK: - Custom Color Persistence
    private func saveCustomColors() {
        let hexArray = customColors.map { color -> String in
            guard let c = color else { return "" }
            return colorToHexString(c)
        }
        UserDefaults.standard.set(hexArray, forKey: "customColors")
    }
    /// The expanded rect including beautify padding (for live preview).


    private func drawBeautifyPreview(context: NSGraphicsContext) {
        let config = beautifyConfig
        let pad = config.padding
        let cornerRadius = config.isWindowSnap ? 10 : config.cornerRadius  // native macOS corner radius for snapped windows
        let shadowRadius = config.shadowRadius
        let shadowOffset = BeautifyRenderer.shadowOffset(for: shadowRadius)

        // Compute the expanded frame around the selection.
        // Shadow extends downward (negative Y in AppKit), so expand the origin down.
        let shadowBleed = shadowRadius + shadowOffset
        let expandedRect: NSRect
        if config.mode == .window && !config.isWindowSnap {
            let titleBarH: CGFloat = 28
            expandedRect = NSRect(
                x: selectionRect.minX - pad - shadowBleed,
                y: selectionRect.minY - pad - shadowBleed,
                width: selectionRect.width + pad * 2 + shadowBleed * 2,
                height: selectionRect.height + titleBarH + pad * 2 + shadowBleed * 2
            )
        } else {
            expandedRect = NSRect(
                x: selectionRect.minX - pad - shadowBleed,
                y: selectionRect.minY - pad - shadowBleed,
                width: selectionRect.width + pad * 2 + shadowBleed * 2,
                height: selectionRect.height + pad * 2 + shadowBleed * 2
            )
        }

        // Clear the dark overlay for the expanded area to make the preview visible.
        // With no background, the saved image is only the padding box, so the
        // preview must not grow with the shadow radius.
        context.saveGraphicsState()
        if !isEditorMode && config.backgroundEnabled {
            // Overlay: re-draw the screenshot in the expanded area to erase the dark overlay,
            // then draw the dark overlay back so we have a clean base for the gradient.
            context.cgContext.saveGState()
            NSBezierPath(rect: expandedRect).addClip()
            if let image = screenshotImage {
                image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
            }
            NSColor.black.withAlphaComponent(0.45).setFill()
            NSBezierPath(rect: expandedRect).fill()
            context.cgContext.restoreGState()
        }

        // Position the image/window centered within the expanded rect (not affected by shadow bleed)
        let innerX = selectionRect.minX - pad
        let innerY = selectionRect.minY - pad

        // Draw gradient background (inner rect without shadow bleed)
        let bgRect: NSRect
        if config.mode == .window && !config.isWindowSnap {
            let titleBarH: CGFloat = 28
            bgRect = NSRect(
                x: innerX, y: innerY, width: selectionRect.width + pad * 2,
                height: selectionRect.height + titleBarH + pad * 2)
        } else {
            bgRect = NSRect(
                x: innerX, y: innerY, width: selectionRect.width + pad * 2,
                height: selectionRect.height + pad * 2)
        }
        if config.backgroundEnabled {
            context.cgContext.saveGState()
            let bgPath = NSBezierPath(
                roundedRect: bgRect, xRadius: config.bgRadius, yRadius: config.bgRadius)
            bgPath.addClip()
            BeautifyRenderer.drawGradientBackground(
                in: bgRect, config: config, context: context.cgContext)
            context.cgContext.restoreGState()
        } else {
            if !isEditorMode, let image = screenshotImage {
                context.cgContext.saveGState()
                NSBezierPath(rect: bgRect).addClip()
                image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
                context.cgContext.restoreGState()
            }
            // The shadow stays inside the padding, matching the saved image.
            NSBezierPath(rect: bgRect).addClip()
        }

        // Compute the image rect inside the expanded frame
        let imageRect: NSRect
        let windowRect: NSRect

        if config.mode == .window && !config.isWindowSnap {
            let titleBarH: CGFloat = 28
            let windowW = selectionRect.width
            let windowH = selectionRect.height + titleBarH
            windowRect = NSRect(
                x: innerX + pad,
                y: innerY + pad,
                width: windowW,
                height: windowH
            )
            imageRect = NSRect(
                x: windowRect.minX,
                y: windowRect.minY,
                width: windowW,
                height: windowH - titleBarH
            )
        } else {
            imageRect = NSRect(
                x: innerX + pad,
                y: innerY + pad,
                width: selectionRect.width,
                height: selectionRect.height
            )
            windowRect = imageRect
        }

        // Drop shadow (not for snapped windows — handled via transparency layer below)
        if shadowRadius > 0 && !config.isWindowSnap {
            let shadowPath = NSBezierPath(
                roundedRect: windowRect, xRadius: cornerRadius, yRadius: cornerRadius)
            BeautifyRenderer.drawShadowedPath(shadowPath, radius: shadowRadius)
        }

        if config.isWindowSnap {
            // Snapped window: use independently captured window image (has real transparent corners).
            // Draw it directly on top of the gradient — transparent corners reveal the gradient.
            let drawWindowImage: NSImage?
            if let windowImage = snappedWindowImage {
                drawWindowImage = effectsActive ? ImageEffects.apply(to: windowImage, config: effectsConfig) : windowImage
            } else { drawWindowImage = nil }
            context.cgContext.saveGState()

            // Drop shadow from the window shape
            if shadowRadius > 0 {
                context.cgContext.saveGState()
                context.cgContext.setShadow(
                    offset: CGSize(
                        width: 0,
                        height: -BeautifyRenderer.contactShadowOffset(for: shadowRadius)),
                    blur: BeautifyRenderer.contactShadowBlur(for: shadowRadius),
                    color: NSColor.black.withAlphaComponent(
                        BeautifyRenderer.contactShadowAlpha(for: shadowRadius)).cgColor)
                if let windowImg = drawWindowImage {
                    windowImg.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                } else if let image = screenshotImage {
                    let drawImage = effectsActive ? effectsProcessedScreenshot(image) : image
                    drawImage.draw(
                        in: imageRect, from: selectionRect, operation: .sourceOver, fraction: 1.0)
                }
                context.cgContext.restoreGState()

                context.cgContext.saveGState()
                context.cgContext.setShadow(
                    offset: CGSize(width: 0, height: -shadowOffset),
                    blur: shadowRadius,
                    color: NSColor.black.withAlphaComponent(
                        BeautifyRenderer.shadowAlpha(for: shadowRadius)).cgColor)
                if let windowImg = drawWindowImage {
                    windowImg.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                } else if let image = screenshotImage {
                    let drawImage = effectsActive ? effectsProcessedScreenshot(image) : image
                    drawImage.draw(
                        in: imageRect, from: selectionRect, operation: .sourceOver, fraction: 1.0)
                }
                context.cgContext.restoreGState()
            }

            if let windowImg = drawWindowImage {
                windowImg.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else if let image = screenshotImage {
                // Fallback: crop from screenshot (before window capture completes)
                let drawImage = effectsActive ? effectsProcessedScreenshot(image) : image
                drawImage.draw(
                    in: imageRect, from: selectionRect, operation: .sourceOver, fraction: 1.0)
            }

            // Draw annotations shifted to the preview position
            let dx = imageRect.minX - selectionRect.minX
            let dy = imageRect.minY - selectionRect.minY
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: dx, y: dy)
            }
            for annotation in annotations where annotation.tool == .pixelate {
                annotation.draw(in: context)
            }
            Annotation.drawHighlightDim(for: annotations, extra: currentAnnotation, in: selectionRect)
            for annotation in annotations where annotation.tool != .pixelate {
                annotation.draw(in: context)
            }
            currentAnnotation?.draw(in: context)
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: -dx, y: -dy)
            }

            context.cgContext.restoreGState()
        } else if config.mode == .window {
            // Draw window chrome
            let titleBarH: CGFloat = 28

            context.cgContext.saveGState()
            NSBezierPath(roundedRect: windowRect, xRadius: cornerRadius, yRadius: cornerRadius)
                .addClip()

            // Window background
            NSColor(white: 0.97, alpha: 1.0).setFill()
            NSBezierPath(rect: windowRect).fill()

            // Title bar
            let titleBarRect = NSRect(
                x: windowRect.minX, y: windowRect.maxY - titleBarH, width: windowRect.width,
                height: titleBarH)
            NSColor(white: 0.94, alpha: 1.0).setFill()
            NSBezierPath(rect: titleBarRect).fill()

            // Separator
            NSColor(white: 0.82, alpha: 1.0).setFill()
            NSBezierPath(
                rect: NSRect(
                    x: windowRect.minX, y: titleBarRect.minY - 0.5, width: windowRect.width,
                    height: 0.5)
            ).fill()

            // Traffic lights
            let buttonY = titleBarRect.midY
            let buttonRadius: CGFloat = 6
            let buttonStartX = windowRect.minX + 14
            let buttonSpacing: CGFloat = 20
            let trafficLights: [(NSColor, NSColor)] = [
                (
                    NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.35, alpha: 1.0),
                    NSColor(calibratedRed: 0.85, green: 0.25, blue: 0.22, alpha: 1.0)
                ),
                (
                    NSColor(calibratedRed: 1.0, green: 0.75, blue: 0.25, alpha: 1.0),
                    NSColor(calibratedRed: 0.85, green: 0.60, blue: 0.15, alpha: 1.0)
                ),
                (
                    NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.35, alpha: 1.0),
                    NSColor(calibratedRed: 0.20, green: 0.65, blue: 0.25, alpha: 1.0)
                ),
            ]
            for (i, (fill, ring)) in trafficLights.enumerated() {
                let cx = buttonStartX + CGFloat(i) * buttonSpacing
                let circleRect = NSRect(
                    x: cx - buttonRadius, y: buttonY - buttonRadius, width: buttonRadius * 2,
                    height: buttonRadius * 2)
                fill.setFill()
                NSBezierPath(ovalIn: circleRect).fill()
                ring.setStroke()
                let border = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 0.5
                border.stroke()
            }

            // Draw screenshot in content area (clipped to window shape), with effects if active
            if let image = screenshotImage {
                let drawImage = effectsActive ? effectsProcessedScreenshot(image) : image
                drawImage.draw(
                    in: imageRect, from: selectionRect, operation: .sourceOver, fraction: 1.0)
            }

            // Draw annotations shifted to the preview position (including current live annotation)
            let dx = imageRect.minX - selectionRect.minX
            let dy = imageRect.minY - selectionRect.minY
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: dx, y: dy)
            }
            for annotation in annotations where annotation.tool == .pixelate {
                annotation.draw(in: context)
            }
            Annotation.drawHighlightDim(for: annotations, extra: currentAnnotation, in: selectionRect)
            for annotation in annotations where annotation.tool != .pixelate {
                annotation.draw(in: context)
            }
            currentAnnotation?.draw(in: context)
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: -dx, y: -dy)
            }

            context.cgContext.restoreGState()
        } else {
            // Rounded mode — just rounded corners on the image
            context.cgContext.saveGState()
            NSBezierPath(roundedRect: imageRect, xRadius: cornerRadius, yRadius: cornerRadius)
                .addClip()

            if let image = screenshotImage {
                let drawImage = effectsActive ? effectsProcessedScreenshot(image) : image
                drawImage.draw(in: imageRect, from: selectionRect, operation: .copy, fraction: 1.0)
            }

            // Draw annotations shifted to preview position (including current live annotation)
            let dx = imageRect.minX - selectionRect.minX
            let dy = imageRect.minY - selectionRect.minY
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: dx, y: dy)
            }
            for annotation in annotations where annotation.tool == .pixelate {
                annotation.draw(in: context)
            }
            Annotation.drawHighlightDim(for: annotations, extra: currentAnnotation, in: selectionRect)
            for annotation in annotations where annotation.tool != .pixelate {
                annotation.draw(in: context)
            }
            currentAnnotation?.draw(in: context)
            if dx != 0 || dy != 0 {
                context.cgContext.translateBy(x: -dx, y: -dy)
            }

            context.cgContext.restoreGState()
        }

        context.restoreGraphicsState()
    }

    /// Whether the current tool should show the options row
    var toolHasOptionsRow: Bool {
        if startsInSelectionMoveMode && !showBeautifyInOptionsRow { return false }
        // Show options row for a selected annotation's tool even when currentTool is .select
        if selectedAnnotation != nil && toolOptionsRowView?.editingAnnotation != nil {
            return true
        }
        switch currentTool {
        case .pencil, .line, .arrow, .rectangle, .ellipse, .marker, .number, .loupe, .measure,
            .pixelate, .stamp, .highlight:
            return true
        case .text:
            return true
        default:
            return showBeautifyInOptionsRow
        }
    }

    private func startBeautifyToolbarAnimation() {
        beautifyToolbarAnimProgress = 0
        beautifyToolbarAnimTarget = beautifyEnabled
        beautifyToolbarAnimTimer?.invalidate()
        beautifyToolbarAnimTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true)
        { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            self.beautifyToolbarAnimProgress += 0.08  // ~12 frames = 0.2s
            if self.beautifyToolbarAnimProgress >= 1.0 {
                self.beautifyToolbarAnimProgress = 1.0
                timer.invalidate()
                self.beautifyToolbarAnimTimer = nil
            }
            self.needsDisplay = true
        }
    }

    /// Apply the Beautify enabled state consistently regardless of which UI control changed it.
    func setBeautifyEnabled(_ enabled: Bool) {
        guard beautifyEnabled != enabled else { return }
        beautifyEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "beautifyEnabled")
        cachedCompositedImage = nil
        startBeautifyToolbarAnimation()
        needsDisplay = true
        onContentChanged?()
    }

    // MARK: - Color Sampler Preview

    /// Sample the visible canvas color at `canvasPoint` and draw a live preview.
    private func drawColorSamplerPreview(at canvasPoint: NSPoint) {
        guard let result = sampleCanvasColor(at: canvasPoint) else { return }
        let sampledColor = result.color
        let hexStr = result.hex

        guard let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()

        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let copyFont = NSFont.systemFont(ofSize: 10, weight: .regular)
        let hexAttrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.white,
        ]
        let copyAttrs: [NSAttributedString.Key: Any] = [
            .font: copyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.5),
        ]

        let hexSize = (hexStr as NSString).size(withAttributes: hexAttrs)
        let copyText = L("Right-click to copy")
        let copySize = (copyText as NSString).size(withAttributes: copyAttrs)

        let swatchSize: CGFloat = 16
        let padding: CGFloat = 8
        let gap: CGFloat = 6
        let labelW = padding + swatchSize + gap + max(hexSize.width, copySize.width) + padding
        let labelH = padding + hexSize.height + 2 + copySize.height + padding

        let labelX = canvasPoint.x + 16
        let labelY = canvasPoint.y - labelH - 8
        let labelRect = NSRect(x: labelX, y: labelY, width: labelW, height: labelH)

        // Background pill
        NSColor.black.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: 6, yRadius: 6).fill()

        // Color swatch
        let swatchRect = NSRect(
            x: labelRect.minX + padding,
            y: labelRect.midY - swatchSize / 2,
            width: swatchSize, height: swatchSize)
        sampledColor.setFill()
        NSBezierPath(roundedRect: swatchRect, xRadius: 3, yRadius: 3).fill()
        NSColor.white.withAlphaComponent(0.4).setStroke()
        let swatchBorder = NSBezierPath(roundedRect: swatchRect, xRadius: 3, yRadius: 3)
        swatchBorder.lineWidth = 0.5
        swatchBorder.stroke()

        // Hex text + copy hint
        let textX = swatchRect.maxX + gap
        (hexStr as NSString).draw(
            at: NSPoint(x: textX, y: labelRect.maxY - padding - hexSize.height),
            withAttributes: hexAttrs)
        (copyText as NSString).draw(
            at: NSPoint(x: textX, y: labelRect.minY + padding), withAttributes: copyAttrs)

        context.restoreGraphicsState()
    }

    /// Sample the rendered canvas without transient UI chrome. Committed annotations
    /// are included, while selection handles, toolbars, and this preview are not.
    private func sampleCanvasColor(at canvasPoint: NSPoint) -> (
        color: NSColor, hex: String
    )? {
        guard let image = compositedImage() ?? screenshotImage else { return nil }
        return sampleColor(from: image, at: canvasPoint)
    }

    /// Sample a pixel color from an image at the given canvas-space point.
    /// Returns (NSColor for display, hex string with raw sRGB values matching what other tools report).
    private func sampleColor(from image: NSImage, at canvasPoint: NSPoint) -> (
        color: NSColor, hex: String
    )? {
        guard let sample = sampleColorComponents(from: image, at: canvasPoint) else { return nil }
        let hex = String(format: "#%02X%02X%02X", sample.r, sample.g, sample.b)
        return (sample.color, hex)
    }

    /// RGB components of the pixel at a canvas-space point, using the identity-cached
    /// CGImage so repeated samples don't re-rasterize the composited image.
    private func sampleColorComponents(from image: NSImage, at canvasPoint: NSPoint) -> (
        r: Int, g: Int, b: Int, color: NSColor
    )? {
        guard let location = cgPixelLocation(in: image, at: canvasPoint),
              let sample = samplePixel(in: location.cgImage, x: location.x, y: location.y) else {
            return nil
        }
        return sample
    }

    /// CGImage for an NSImage, cached by image identity. compositedImage() returns a
    /// stable object across mouse tracking, so the rasterization cost is paid once per
    /// annotation change rather than once per frame.
    private func cachedCGImage(for image: NSImage) -> CGImage? {
        if let cached = magnifierCachedCGImage, cached.source === image { return cached.cg }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        magnifierCachedCGImage = (image, cg)
        return cg
    }

    /// Map a canvas-space point to integer pixel coordinates in the image's CGImage
    /// pixel space (top-left origin). Returns nil outside the image.
    private func cgPixelLocation(in image: NSImage, at canvasPoint: NSPoint) -> (
        cgImage: CGImage, x: Int, y: Int
    )? {
        guard let cgImage = cachedCGImage(for: image) else { return nil }
        let imgSize = image.size
        let drawRect = captureDrawRect
        guard drawRect.width > 0, drawRect.height > 0, imgSize.width > 0, imgSize.height > 0 else {
            return nil
        }

        let px = (canvasPoint.x - drawRect.origin.x) * imgSize.width / drawRect.width
        let py = (canvasPoint.y - drawRect.origin.y) * imgSize.height / drawRect.height
        guard px >= 0, py >= 0, px < imgSize.width, py < imgSize.height else { return nil }

        // Map to CGImage pixel coordinates.
        let scaleX = CGFloat(cgImage.width) / imgSize.width
        let scaleY = CGFloat(cgImage.height) / imgSize.height
        let cgX = Int(px * scaleX)
        let cgY = Int(CGFloat(cgImage.height) - 1 - py * scaleY)  // flip Y for CGImage (top-left origin)
        guard cgX >= 0, cgX < cgImage.width, cgY >= 0, cgY < cgImage.height else { return nil }
        return (cgImage, cgX, cgY)
    }

    /// Render a single pixel into a known-format 1×1 sRGB bitmap to get correct raw values.
    private func samplePixel(in cgImage: CGImage, x cgX: Int, y cgY: Int) -> (
        r: Int, g: Int, b: Int, color: NSColor
    )? {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard
            let ctx = CGContext(
                data: nil, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(
            cgImage,
            in: CGRect(
                x: -CGFloat(cgX), y: -(CGFloat(cgImage.height) - 1 - CGFloat(cgY)),
                width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
        guard let data = ctx.data else { return nil }
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let a = CGFloat(ptr[3]) / 255
        guard a > 0 else { return nil }
        // Undo premultiplication
        let r = Int(min(255, CGFloat(ptr[0]) / a))
        let g = Int(min(255, CGFloat(ptr[1]) / a))
        let b = Int(min(255, CGFloat(ptr[2]) / a))
        let color = NSColor(
            srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        return (r, g, b, color)
    }

    // MARK: - Color picker magnifier

    /// Tools whose annotations draw with `currentColor`; picking with the magnifier
    /// while one is active applies the color to the tool (PixPin's annotate-pick flow).
    private static let magnifierColorTools: Set<AnnotationTool> = [
        .pencil, .marker, .line, .arrow, .rectangle, .filledRectangle, .ellipse,
        .text, .number, .measure,
    ]

    /// The unified censor tool only uses the current color in Solid mode.
    static func magnifierAppliesPickedColor(to tool: AnnotationTool, censorMode: CensorMode) -> Bool {
        if tool == .pixelate { return censorMode == .solid }
        return magnifierColorTools.contains(tool)
    }

    private var magnifierAppliesPickedColor: Bool {
        let mode: CensorMode
        if currentTool == .pixelate, let annotation = selectedAnnotation, annotation.tool == .pixelate {
            mode = annotation.censorMode
        } else {
            mode = CensorMode(rawValue: UserDefaults.standard.integer(forKey: "censorMode")) ?? .pixelate
        }
        return Self.magnifierAppliesPickedColor(to: currentTool, censorMode: mode)
    }

    /// Whether the magnifier panel should be on screen right now. Fully derived —
    /// draw/tracking read it fresh every time, so state changes (text editing,
    /// recording, mouse leaving) never leave a stale panel behind.
    private var magnifierIsVisible: Bool {
        guard !isEditorMode, !isScrollCapturing, !isRecording, !isRecognizingText,
              screenshotImage != nil, textEditView == nil,
              let window, window.isVisible, window.frame.contains(NSEvent.mouseLocation)
        else { return false }
        switch MagnifierMode.current {
        case .off: return false
        case .always: return true
        case .optionToggle: return Self.magnifierToggledOn
        }
    }

    /// Mouse position in view coordinates, read live rather than from an event.
    private func liveMouseViewPoint() -> NSPoint? {
        guard let window else { return nil }
        return convert(window.mouseLocationOutsideOfEventStream, from: nil)
    }

    /// Re-derive the magnifier content and hand it to the click-through panel
    /// view. Called from mouse events, flags changes and draw(). Because the
    /// panel is a sibling above the overlay rather than ink inside it, moving
    /// the magnifier costs no overlay redraw at all.
    private func updateMagnifierPanel() {
        guard let panel = magnifierPanelView else { return }
        guard magnifierIsVisible,
              let live = liveMouseViewPoint(),
              let image = compositedImage() ?? screenshotImage,
              let location = cgPixelLocation(in: image, at: viewToCanvas(live)),
              let sample = samplePixel(in: location.cgImage, x: location.x, y: location.y)
        else {
            panel.content = nil
            return
        }
        panel.content = MagnifierPanelView.Content(
            cgImage: location.cgImage,
            centerPixelX: location.x,
            centerPixelY: location.y,
            cursorView: live,
            colorText: MagnifierColorFormat.current.format(r: sample.r, g: sample.g, b: sample.b),
            coordText: magnifierCoordinateText(at: live),
            copyHint: L("C copy"),
            formatHint: L("⇧ format"),
            closeHint: MagnifierMode.current == .optionToggle ? L("⌥ close") : nil)
    }

    /// Key events for the magnifier arrive through local monitors rather than
    /// keyDown/flagsChanged: those only reach the key window, while the mouse —
    /// and therefore the magnifier — can be on another display's overlay.
    private func installMagnifierMonitors() {
        guard !isEditorMode, magnifierKeyMonitor == nil else { return }
        // Fresh capture session: overlays are created per capture, so this is
        // the point where a leftover toggle must not leak into the new session.
        Self.magnifierToggledOn = false
        // The panel lives as a sibling above the overlay: the toolbar strips are
        // subviews of the overlay itself, so anything the overlay draws would
        // composite underneath them no matter what.
        if magnifierPanelView == nil, let parent = superview {
            let panel = MagnifierPanelView(frame: frame)
            panel.autoresizingMask = [.width, .height]
            panel.isHidden = true
            parent.addSubview(panel, positioned: .above, relativeTo: self)
            magnifierPanelView = panel
        }
        magnifierKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleMagnifierKeyDown(event) else { return event }
            return nil
        }
        magnifierFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleMagnifierFlagsChanged(event)
            return event
        }
    }

    /// Returns true when the event was consumed.
    private func handleMagnifierKeyDown(_ event: NSEvent) -> Bool {
        guard magnifierIsVisible else { return false }
        // Typing in a popover's text field (hex entry, emoji search) must win
        // even though the popover floats inside the overlay frame.
        if ForeignTextEditing.isActive(outside: window) || PopoverHelper.isVisible { return false }

        // Esc closes a toggled-on magnifier instead of cancelling the capture:
        // the visible panel reads as a mode the user is inside, and modes are
        // what Esc conventionally backs out of. A second Esc still cancels.
        if event.keyCode == 53, MagnifierMode.current == .optionToggle, Self.magnifierToggledOn {
            Self.magnifierToggledOn = false
            updateMagnifierPanel()
            return true
        }

        // Arrow keys nudge the cursor one image pixel for precision aiming.
        // PixPin's WASD is not an option here — macshot's tool shortcuts occupy
        // a/s — and the overlay's own uses of arrows win: a selected annotation
        // keeps its nudge, and mid-drag the cursor must stay glued to the drag.
        if (123...126).contains(event.keyCode) {
            if !magnifierDragInProgress, selectedAnnotations.isEmpty {
                warpCursorForMagnifier(keyCode: event.keyCode)
                return true
            }
            return false
        }

        let mods = KeyboardShortcutMatcher.modifiers(in: event)
        guard !mods.contains(.command), !mods.contains(.control) else { return false }
        guard KeyboardShortcutMatcher.semanticCharacter(for: event) == "c" else { return false }
        copyMagnifierColor()
        return true
    }

    private func handleMagnifierFlagsChanged(_ event: NSEvent) {
        // A tap of Option toggles the magnifier. Only the overlay the mouse is on
        // evaluates the tap: every overlay sees every flagsChanged, so without
        // that gate one tap would flip the shared state once per display. Mid-drag
        // taps are ignored — Option is a drag modifier there (resize-from-center
        // and friends), not a color picking gesture.
        let optionDown = event.modifierFlags.contains(.option)
        if optionDown, !magnifierOptionWasDown, MagnifierMode.current == .optionToggle,
           !magnifierDragInProgress, window?.frame.contains(NSEvent.mouseLocation) == true {
            Self.magnifierToggledOn.toggle()
        }
        magnifierOptionWasDown = optionDown

        // Toggling doesn't move the mouse, so the panel needs an explicit refresh.
        updateMagnifierPanel()

        // Shift press cycles the color format, except mid-drag where Shift means
        // constrain — dropping the cycle there costs nothing since the format is
        // persistent and can be cycled back once the drag ends.
        let shiftDown = event.modifierFlags.contains(.shift)
        if shiftDown, !magnifierShiftWasDown, magnifierIsVisible, !magnifierDragInProgress {
            MagnifierColorFormat.current = MagnifierColorFormat.current.next
            updateMagnifierPanel()
        }
        magnifierShiftWasDown = shiftDown
    }

    private var magnifierDragInProgress: Bool {
        state == .selecting || isAnchoredSelecting || currentAnnotation != nil
            || isResizingSelection || isDraggingAnnotation || isResizingAnnotation || isRotatingAnnotation
    }

    /// Copy the color under the magnifier in the active format. With a color-using
    /// drawing tool active the pick also becomes the tool color; in idle state the
    /// copy finishes the capture (nothing is lost — no selection exists yet).
    private func copyMagnifierColor() {
        guard let live = liveMouseViewPoint(),
              let image = compositedImage() ?? screenshotImage,
              let sample = sampleColorComponents(from: image, at: viewToCanvas(live)) else { return }
        let text = MagnifierColorFormat.current.format(r: sample.r, g: sample.g, b: sample.b)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)

        if state == .selected, magnifierAppliesPickedColor {
            currentColor = sample.color
            currentColorOpacity = 1.0
            OverlayView.lastUsedOpacity = 1.0
            UserDefaults.standard.set(1.0, forKey: "lastUsedColorOpacity")
        }

        // The confirmation floats in its own panel: in the copy-and-exit flow
        // the overlay is gone a beat later, and in every other state the toast
        // next to the cursor beats a banner at the far end of the screen.
        ColorCopyToastController.show(color: sample.color, text: text)
        if state == .idle {
            overlayDelegate?.overlayViewDidCancel()
        } else if MagnifierMode.current == .optionToggle {
            // Copying concludes the picking intent — in the tool-apply flow the
            // user is about to draw, and everywhere else the panel is just noise
            // once the color is out. Always-on mode is exempt: there is no
            // picking session to end when the user asked for permanent display.
            Self.magnifierToggledOn = false
            updateMagnifierPanel()
        }
    }

    /// Move the cursor one point in the arrow direction, then refresh the panel
    /// explicitly — warping generates no mouse events. Everything happens in
    /// Quartz global display space (top-left origin), read and written in the
    /// same space, so no conversion is needed, and no permissions are required.
    ///
    /// The window server quantizes warped positions to whole points (verified
    /// empirically: a +0.5 warp lands back on the same integer, so half-point
    /// steps can never move the cursor right/down — sub-point positioning is
    /// impossible). The targets below therefore snap to the next integer
    /// boundary in the direction of travel, which keeps every keypress within
    /// (0, 1] pt even from a fractional physical-mouse position instead of up
    /// to 2 pt. One point is two image pixels on 2x Retina — finer aiming is
    /// still possible with the physical mouse, whose positions are fractional.
    private func warpCursorForMagnifier(keyCode: UInt16) {
        guard let current = CGEvent(source: nil)?.location else { return }
        var target = current
        switch keyCode {
        case 123: target.x = ceil(current.x) - 1      // left
        case 124: target.x = floor(current.x) + 1     // right
        case 125: target.y = floor(current.y) + 1     // down — Quartz y grows downward
        case 126: target.y = ceil(current.y) - 1      // up
        default: return
        }
        CGWarpMouseCursorPosition(target)
        updateMagnifierPanel()
    }

    /// Cursor position in screen-local points, top-left origin — what designers
    /// measuring a layout expect to read off the magnifier.
    private func magnifierCoordinateText(at viewPoint: NSPoint) -> String {
        let x = Int(viewPoint.x)
        let y = Int(bounds.height - viewPoint.y)
        return "\(x), \(y)"
    }

    // MARK: - Editor Image Transforms

    func flipImageHorizontally() {
        guard let original = screenshotImage,
            let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        // Save state for undo
        let prevImage = original.copy() as! NSImage
        undoStack.append(.imageTransform(previousImage: prevImage, previousSnappedWindowImage: nil,
                                         annotationSnapshots: annotations.map { ($0, $0.clone()) }))
        redoStack.removeAll()

        let w = cgImage.width
        let h = cgImage.height
        // Preserve the source image's color space so colors stay correct.
        let cs = cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0, space: cs,
                bitmapInfo: bitmapInfo)
        else { return }
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let flipped = ctx.makeImage() else { return }

        screenshotImage = NSImage(cgImage: flipped, size: original.size)

        // Mirror annotation X coordinates around the image center
        let imgW = original.size.width
        for ann in annotations {
            ann.startPoint.x = selectionRect.minX + (selectionRect.maxX - ann.startPoint.x)
            ann.endPoint.x = selectionRect.minX + (selectionRect.maxX - ann.endPoint.x)
            if let cp = ann.controlPoint {
                ann.controlPoint = NSPoint(
                    x: selectionRect.minX + (selectionRect.maxX - cp.x), y: cp.y)
            }
            // Mirror freeform points
            if let pts = ann.points {
                ann.points = pts.map {
                    NSPoint(x: selectionRect.minX + (selectionRect.maxX - $0.x), y: $0.y)
                }
            }
            if let source = ann.loupeSourceRect {
                ann.loupeSourceRect = NSRect(x: selectionRect.minX + (selectionRect.maxX - source.maxX),
                                             y: source.minY, width: source.width, height: source.height)
            }
        }
        rebindEffectSourcesToCanvas()

        cachedCompositedImage = nil
        needsDisplay = true
    }

    func flipImageVertically() {
        guard let original = screenshotImage,
            let cgImage = original.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        let prevImage = original.copy() as! NSImage
        undoStack.append(.imageTransform(previousImage: prevImage, previousSnappedWindowImage: nil,
                                         annotationSnapshots: annotations.map { ($0, $0.clone()) }))
        redoStack.removeAll()

        let w = cgImage.width
        let h = cgImage.height
        let cs = cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0, space: cs,
                bitmapInfo: bitmapInfo)
        else { return }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let flipped = ctx.makeImage() else { return }

        screenshotImage = NSImage(cgImage: flipped, size: original.size)

        // Mirror annotation Y coordinates around the image center
        for ann in annotations {
            ann.startPoint.y = selectionRect.minY + (selectionRect.maxY - ann.startPoint.y)
            ann.endPoint.y = selectionRect.minY + (selectionRect.maxY - ann.endPoint.y)
            if let cp = ann.controlPoint {
                ann.controlPoint = NSPoint(
                    x: cp.x, y: selectionRect.minY + (selectionRect.maxY - cp.y))
            }
            if let pts = ann.points {
                ann.points = pts.map {
                    NSPoint(x: $0.x, y: selectionRect.minY + (selectionRect.maxY - $0.y))
                }
            }
            if let source = ann.loupeSourceRect {
                ann.loupeSourceRect = NSRect(x: source.minX, y: selectionRect.minY + (selectionRect.maxY - source.maxY),
                                             width: source.width, height: source.height)
            }
        }
        rebindEffectSourcesToCanvas()

        cachedCompositedImage = nil
        needsDisplay = true
    }

    /// Add a captured image as a draggable stamp annotation, placed below the current canvas.
    /// The canvas auto-expands to fit. Used by "Add Capture" in the editor.
    func addCaptureImage(_ newImage: NSImage) {
        let imgW = newImage.size.width
        let imgH = newImage.size.height

        // Place below the current canvas, left-aligned
        let placeY = -imgH  // just below origin (canvas will expand)

        let ann = Annotation(
            tool: .stamp,
            startPoint: NSPoint(x: 0, y: placeY),
            endPoint: NSPoint(x: imgW, y: placeY + imgH),
            color: NSColor.white.withAlphaComponent(0),
            strokeWidth: 0)
        ann.stampImage = newImage
        ann.isCaptureStamp = true

        annotations.append(ann)
        undoStack.append(.added(ann))
        redoStack.removeAll()

        // Auto-select so user can move/resize immediately
        currentTool = .select
        selectedAnnotation = ann
        cachedCompositedImage = nil

        // Expand the canvas to fit the new annotation
        expandCanvasToFitAnnotations()
        rebuildToolbarLayout()

        // Keep the editor top-bar size label in sync (the canvas may have grown).
        if let cg = screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let topBar = chromeParentView?.subviews.compactMap({ $0 as? EditorTopBarView }).first {
            topBar.updateSizeLabel(width: cg.width, height: cg.height)
        }

        needsDisplay = true
    }

    /// Resizes the canvas to tightly fit the original image content plus all annotations.
    /// Grows or shrinks as needed. Shifts everything so origin stays at (0,0).
    /// Only runs the expensive pixel scan when add-capture stamps are present.
    func expandCanvasToFitAnnotations() {
        guard isEditorMode, let original = screenshotImage,
              let oldCG = original.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        // Only resize canvas when there are add-capture image stamps that might be outside bounds.
        // Normal annotations (arrows, text, etc.) don't need canvas resizing.
        let hasImageStamps = annotations.contains { $0.tool == .stamp && $0.stampImage != nil }
        guard hasImageStamps else { return }

        let scale = CGFloat(oldCG.width) / original.size.width

        // Detect the non-transparent bounding box of the original image.
        let opaqueRect: NSRect
        if let cached = cachedOpaqueRect {
            opaqueRect = cached
        } else {
            opaqueRect = opaqueContentRect(of: oldCG, scale: scale)
            cachedOpaqueRect = opaqueRect
        }

        // Compute bounding box of opaque image content + all annotations
        var minX: CGFloat = opaqueRect.minX
        var minY: CGFloat = opaqueRect.minY
        var maxX: CGFloat = opaqueRect.maxX
        var maxY: CGFloat = opaqueRect.maxY

        for ann in annotations {
            let r = ann.boundingRect
            guard r.width > 0, r.height > 0 else { continue }
            minX = min(minX, r.minX)
            minY = min(minY, r.minY)
            maxX = max(maxX, r.maxX)
            maxY = max(maxY, r.maxY)
        }

        let targetRect = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

        // If canvas already matches, nothing to do
        if abs(minX) < 1 && abs(minY) < 1
            && abs(maxX - selectionRect.width) < 1 && abs(maxY - selectionRect.height) < 1 {
            return
        }

        let newPtW = targetRect.width
        let newPtH = targetRect.height
        let newPxW = max(1, Int(newPtW * scale))
        let newPxH = max(1, Int(newPtH * scale))

        let cs = oldCG.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: newPxW, height: newPxH,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // Draw old image offset so that targetRect.origin maps to (0,0)
        let drawX = -targetRect.origin.x * scale
        let drawY = -targetRect.origin.y * scale
        ctx.draw(oldCG, in: CGRect(x: drawX, y: drawY, width: CGFloat(oldCG.width), height: CGFloat(oldCG.height)))

        guard let newCG = ctx.makeImage() else { return }
        let prevImage = original.copy() as! NSImage
        let shiftDx = -targetRect.origin.x
        let shiftDy = -targetRect.origin.y
        undoStack.append(.imageTransform(previousImage: prevImage, previousSnappedWindowImage: nil,
                                         annotationSnapshots: annotations.map { ($0, $0.clone()) }))

        screenshotImage = NSImage(cgImage: newCG, size: NSSize(width: newPtW, height: newPtH))
        cachedOpaqueRect = nil  // invalidate — image content changed

        // Shift all annotations so they align with the new origin
        if shiftDx != 0 || shiftDy != 0 {
            translateAnnotationsWithCanvas(dx: shiftDx, dy: shiftDy)
        }

        selectionRect = NSRect(origin: .zero, size: NSSize(width: newPtW, height: newPtH))
        rebindEffectSourcesToCanvas()
        layoutEditorDocument(forImageSize: NSSize(width: newPtW, height: newPtH))
        cachedCompositedImage = nil
    }

    /// Shift every annotation with the canvas (crop, canvas growth). The pixels
    /// under them move too, so censor and loupe bakes stay valid (re-baking
    /// would need a source image restored censors don't have) and a loupe's
    /// source circle follows its lens.
    private func translateAnnotationsWithCanvas(dx: CGFloat, dy: CGFloat) {
        for ann in annotations {
            let bake = ann.bakedBlurNSImage
            ann.move(dx: dx, dy: dy)
            if ann.tool == .loupe, let source = ann.loupeSourceRect {
                ann.loupeSourceRect = source.offsetBy(dx: dx, dy: dy)
            }
            // Loupes always keep a source and are re-baked by
            // `rebindEffectSourcesToCanvas`, so a crop can't leave one showing
            // pixels that were cut away.
            if ann.tool == .pixelate || ann.tool == .blur {
                ann.bakedBlurNSImage = bake
            }
        }
    }

    /// After the canvas image changes size, later re-bakes (moving a censor or
    /// loupe) must read the current image in the current coordinates.
    private func rebindEffectSourcesToCanvas() {
        guard let image = screenshotImage else { return }
        for ann in annotations where ann.sourceImage != nil {
            ann.sourceImage = image
            ann.sourceImageBounds = captureDrawRect
            if ann.tool == .loupe {
                ann.bakedBlurNSImage = nil
                ann.bakeLoupe()
            }
        }
    }

    /// Returns the bounding rect (in point coords) of non-transparent pixels in the image.
    /// Uses fast row/column scanning on the raw pixel data.
    private func opaqueContentRect(of cgImage: CGImage, scale: CGFloat) -> NSRect {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0,
              let data = cgImage.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return NSRect(x: 0, y: 0, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        }

        let bytesPerRow = cgImage.bytesPerRow
        let bytesPerPixel = cgImage.bitsPerPixel / 8
        guard bytesPerPixel >= 4 else {
            return NSRect(x: 0, y: 0, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        }

        // Alpha channel offset depends on bitmap info
        let alphaInfo = CGImageAlphaInfo(rawValue: cgImage.bitmapInfo.rawValue & CGBitmapInfo.alphaInfoMask.rawValue)
        let alphaOffset: Int
        switch alphaInfo {
        case .premultipliedFirst, .first, .noneSkipFirst: alphaOffset = 0
        case .premultipliedLast, .last, .noneSkipLast: alphaOffset = 3
        default: alphaOffset = 3
        }

        var minRow = h, maxRow = 0, minCol = w, maxCol = 0

        // Bound the scan by the buffer's real length rather than by the
        // geometry: a provider whose data is shorter than bytesPerRow * h
        // would otherwise be read past the end.
        let byteCount = CFDataGetLength(data)
        // Nothing sensible to report from a truncated buffer; treat the whole
        // image as opaque rather than reading past the end.
        guard byteCount >= bytesPerRow * h else {
            return NSRect(x: 0, y: 0, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        }

        for row in 0..<h {
            let rowBase = row * bytesPerRow
            for col in 0..<w {
                let offset = rowBase + col * bytesPerPixel + alphaOffset
                guard offset < byteCount else { continue }
                let alpha = ptr[offset]
                if alpha > 0 {
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                }
            }
        }

        if minRow > maxRow {
            // Fully transparent — return full rect
            return NSRect(x: 0, y: 0, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        }

        // CGImage rows are top-to-bottom, convert to AppKit bottom-left origin
        let ptMinX = CGFloat(minCol) / scale
        let ptMinY = CGFloat(h - 1 - maxRow) / scale
        let ptMaxX = CGFloat(maxCol + 1) / scale
        let ptMaxY = CGFloat(h - minRow) / scale
        return NSRect(x: ptMinX, y: ptMinY, width: ptMaxX - ptMinX, height: ptMaxY - ptMinY)
    }

    private func invertImageColors() {
        guard let original = screenshotImage,
              let invertedScreenshot = Self.invertedCopy(of: original)
        else { return }

        // A selection snapped to a window draws — and exports — from
        // snappedWindowImage, a separately captured image. Inverting only the
        // screenshot left the capture itself in its original colours while
        // everything around it flipped (#88).
        let previousSnapped = snappedWindowImage
        let invertedSnapped = snappedWindowImage.flatMap { Self.invertedCopy(of: $0) }

        undoStack.append(.imageTransform(
            previousImage: original.copy() as? NSImage ?? original,
            previousSnappedWindowImage: previousSnapped,
            annotationSnapshots: []))
        redoStack.removeAll()

        screenshotImage = invertedScreenshot
        if invertedSnapped != nil { snappedWindowImage = invertedSnapped }
        rebindEffectSourcesToCanvas()
        cachedCompositedImage = nil
        cachedEffectsScreenshot = nil
        needsDisplay = true
    }

    /// Colour-inverted copy of an image, or nil when it can't be read.
    static func invertedCopy(of image: NSImage) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let filter = CIFilter(name: "CIColorInvert") else { return nil }
        filter.setValue(CIImage(cgImage: cgImage), forKey: kCIInputImageKey)
        guard let output = filter.outputImage,
              let inverted = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: inverted, size: image.size)
    }

    // MARK: - Snap/Alignment Guides

    /// Collect all snap target X and Y values from the selection rect and existing annotations.
    private func collectSnapTargets(excluding: Annotation? = nil) -> (xs: [CGFloat], ys: [CGFloat])
    {
        var xs: [CGFloat] = []
        var ys: [CGFloat] = []

        // Selection rect edges and center
        xs += [selectionRect.minX, selectionRect.midX, selectionRect.maxX]
        ys += [selectionRect.minY, selectionRect.midY, selectionRect.maxY]

        // Existing annotation bounding rects
        for ann in annotations where ann !== excluding {
            let r = ann.boundingRect
            guard r.width > 0 || r.height > 0 else { continue }
            xs += [r.minX, r.midX, r.maxX]
            ys += [r.minY, r.midY, r.maxY]
        }

        return (xs, ys)
    }

    /// Snap a point's X and Y to the nearest target within threshold. Returns snapped point and sets guide lines.
    func snapPoint(_ point: NSPoint, excluding: Annotation? = nil) -> NSPoint {
        guard snapGuidesEnabled else {
            snapGuideX = nil
            snapGuideY = nil
            return point
        }

        let (xs, ys) = collectSnapTargets(excluding: excluding)
        var result = point
        snapGuideX = nil
        snapGuideY = nil

        // Snap X
        var bestDx: CGFloat = snapThreshold + 1
        for tx in xs {
            let d = abs(point.x - tx)
            if d < bestDx {
                bestDx = d
                result.x = tx
                snapGuideX = tx
            }
        }
        if bestDx > snapThreshold {
            snapGuideX = nil
            result.x = point.x
        }

        // Snap Y
        var bestDy: CGFloat = snapThreshold + 1
        for ty in ys {
            let d = abs(point.y - ty)
            if d < bestDy {
                bestDy = d
                result.y = ty
                snapGuideY = ty
            }
        }
        if bestDy > snapThreshold {
            snapGuideY = nil
            result.y = point.y
        }

        return result
    }

    /// Snap a rect (for move operations) — checks all edges and center against targets.
    /// Returns the delta adjustment needed.
    private func snapRectDelta(rect: NSRect, excluding: Annotation? = nil) -> (
        dx: CGFloat, dy: CGFloat
    ) {
        guard snapGuidesEnabled else {
            snapGuideX = nil
            snapGuideY = nil
            return (0, 0)
        }

        let (xs, ys) = collectSnapTargets(excluding: excluding)
        let edgesX = [rect.minX, rect.midX, rect.maxX]
        let edgesY = [rect.minY, rect.midY, rect.maxY]

        snapGuideX = nil
        snapGuideY = nil
        var bestDx: CGFloat = snapThreshold + 1
        var snapDx: CGFloat = 0
        var bestDy: CGFloat = snapThreshold + 1
        var snapDy: CGFloat = 0

        for ex in edgesX {
            for tx in xs {
                let d = abs(ex - tx)
                if d < bestDx {
                    bestDx = d
                    snapDx = tx - ex
                    snapGuideX = tx
                }
            }
        }
        if bestDx > snapThreshold {
            snapGuideX = nil
            snapDx = 0
        }

        for ey in edgesY {
            for ty in ys {
                let d = abs(ey - ty)
                if d < bestDy {
                    bestDy = d
                    snapDy = ty - ey
                    snapGuideY = ty
                }
            }
        }
        if bestDy > snapThreshold {
            snapGuideY = nil
            snapDy = 0
        }

        return (snapDx, snapDy)
    }

    /// Draw snap guide lines (called from draw after annotations, before toolbars).
    private func drawSnapGuides() {
        guard snapGuidesEnabled else { return }

        let guideColor = NSColor.systemCyan.withAlphaComponent(0.6)
        guideColor.setStroke()

        if let gx = snapGuideX {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: gx, y: selectionRect.minY))
            line.line(to: NSPoint(x: gx, y: selectionRect.maxY))
            line.lineWidth = 0.5
            let pattern: [CGFloat] = [4, 3]
            line.setLineDash(pattern, count: 2, phase: 0)
            line.stroke()
        }

        if let gy = snapGuideY {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: selectionRect.minX, y: gy))
            line.line(to: NSPoint(x: selectionRect.maxX, y: gy))
            line.lineWidth = 0.5
            let pattern: [CGFloat] = [4, 3]
            line.setLineDash(pattern, count: 2, phase: 0)
            line.stroke()
        }
    }

    /// Solid accent guide line(s) on the image edge the selection just snapped
    /// to (boundary snap). Spans the full overlay so the snapped image line is
    /// obvious. Drawn only while resizing with an active snap.
    private func drawBoundarySnapGuides() {
        guard boundarySnapGuideX != nil || boundarySnapGuideY != nil else { return }
        ToolbarLayout.accentColor.withAlphaComponent(0.9).setStroke()
        if let gx = boundarySnapGuideX {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: gx, y: bounds.minY))
            line.line(to: NSPoint(x: gx, y: bounds.maxY))
            line.lineWidth = 1
            line.stroke()
        }
        if let gy = boundarySnapGuideY {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: bounds.minX, y: gy))
            line.line(to: NSPoint(x: bounds.maxX, y: gy))
            line.lineWidth = 1
            line.stroke()
        }
    }

    // MARK: - Auto Measure

    /// Update the auto-measure live preview based on cursor position.
    /// Called on keyDown repeat and mouseMoved while key is held.
    private func updateAutoMeasurePreview() {
        let vertical = autoMeasureVertical
        autoMeasurePreview = computeAutoMeasure(vertical: vertical)
        needsDisplay = true
    }

    /// Compute an auto-measure annotation from the cursor position along a vertical or horizontal axis
    /// by scanning outward until the pixel color changes significantly.
    private func computeAutoMeasure(vertical: Bool) -> Annotation? {
        guard let screenshot = screenshotImage,
            let cgImage = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }

        guard let window = window else { return nil }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let viewPoint = convert(windowPoint, from: nil)
        let canvasPoint = viewToCanvas(viewPoint)

        let drawRect = captureDrawRect
        let normX = (canvasPoint.x - drawRect.minX) / drawRect.width
        let normY = (canvasPoint.y - drawRect.minY) / drawRect.height

        let w = cgImage.width
        let h = cgImage.height

        let pixelX = Int(normX * CGFloat(w))
        let pixelY = Int((1.0 - normY) * CGFloat(h))

        guard pixelX >= 0, pixelX < w, pixelY >= 0, pixelY < h else {
            return nil
        }

        // Cache the bitmap context — only recreate if the image dimensions changed
        if autoMeasureBitmapCtx == nil || autoMeasureBitmapW != w || autoMeasureBitmapH != h {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            autoMeasureBitmapCtx = ctx
            autoMeasureBitmapW = w
            autoMeasureBitmapH = h
        }

        guard let data = autoMeasureBitmapCtx?.data else { return nil }
        let ptr = data.assumingMemoryBound(to: UInt8.self)

        func pixelAt(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let offset = (y * w + x) * 4
            return (ptr[offset], ptr[offset + 1], ptr[offset + 2])
        }

        func colorDiff(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8)) -> Int {
            abs(Int(a.0) - Int(b.0)) + abs(Int(a.1) - Int(b.1)) + abs(Int(a.2) - Int(b.2))
        }

        let refColor = pixelAt(pixelX, pixelY)
        let threshold = 30

        func toCanvas(px: Int, py: Int) -> NSPoint {
            let nx = CGFloat(px) / CGFloat(w)
            let ny = 1.0 - CGFloat(py) / CGFloat(h)
            return NSPoint(
                x: drawRect.minX + nx * drawRect.width,
                y: drawRect.minY + ny * drawRect.height)
        }

        var startPx: Int
        var endPx: Int

        if vertical {
            startPx = pixelY
            for py in stride(from: pixelY - 1, through: 0, by: -1) {
                if colorDiff(refColor, pixelAt(pixelX, py)) > threshold { break }
                startPx = py
            }
            endPx = pixelY
            for py in (pixelY + 1)..<h {
                if colorDiff(refColor, pixelAt(pixelX, py)) > threshold { break }
                endPx = py
            }
            var p1 = toCanvas(px: pixelX, py: startPx)
            var p2 = toCanvas(px: pixelX, py: endPx)
            // Auto-measure scans the whole screenshot; when clamping is on and the
            // cursor is inside the selection, stop the ruler at the selection edges.
            if currentMeasureClampToSelection && selectionRect.contains(canvasPoint) {
                p1.y = min(max(p1.y, selectionRect.minY), selectionRect.maxY)
                p2.y = min(max(p2.y, selectionRect.minY), selectionRect.maxY)
            }
            let ann = Annotation(
                tool: .measure, startPoint: p1, endPoint: p2,
                color: annotationColor, strokeWidth: currentStrokeWidth)
            ann.measureInPoints = currentMeasureInPoints
            ann.measureCalibration = measureCalibration
            return ann
        } else {
            startPx = pixelX
            for px in stride(from: pixelX - 1, through: 0, by: -1) {
                if colorDiff(refColor, pixelAt(px, pixelY)) > threshold { break }
                startPx = px
            }
            endPx = pixelX
            for px in (pixelX + 1)..<w {
                if colorDiff(refColor, pixelAt(px, pixelY)) > threshold { break }
                endPx = px
            }
            var p1 = toCanvas(px: startPx, py: pixelY)
            var p2 = toCanvas(px: endPx, py: pixelY)
            if currentMeasureClampToSelection && selectionRect.contains(canvasPoint) {
                p1.x = min(max(p1.x, selectionRect.minX), selectionRect.maxX)
                p2.x = min(max(p2.x, selectionRect.minX), selectionRect.maxX)
            }
            let ann = Annotation(
                tool: .measure, startPoint: p1, endPoint: p2,
                color: annotationColor, strokeWidth: currentStrokeWidth)
            ann.measureInPoints = currentMeasureInPoints
            ann.measureCalibration = measureCalibration
            return ann
        }
    }

    // MARK: - Keyboard nudge

    /// Select exactly these annotations (those still on the canvas).
    func selectAnnotations(_ selection: [Annotation]) {
        selectedAnnotations = selection.filter { ann in annotations.contains { $0 === ann } }
        needsDisplay = true
    }

    /// A run of nudges on the same selection is one undo step.
    private var nudgeSession: (ids: [ObjectIdentifier], undoDepth: Int, time: TimeInterval)?
    private var nudgeCanvasTimer: Timer?

    /// Move the selected annotations by `delta` canvas points (arrow keys).
    func nudgeSelectedAnnotations(by delta: NSPoint) {
        let targets = selectedAnnotations.filter { $0.isMovable }
        guard !targets.isEmpty else { return }
        let ids = targets.map { ObjectIdentifier($0) }
        let now = ProcessInfo.processInfo.systemUptime
        let continuing = nudgeSession.map {
            $0.ids == ids && $0.undoDepth == undoStack.count && now - $0.time < 1.5
        } ?? false
        if !continuing {
            undoStack.append(targets.count == 1
                ? .propertyChange(annotation: targets[0], snapshot: targets[0].clone())
                : .annotationsChange(annotationSnapshots: targets.map { ($0, $0.clone()) }))
            redoStack.removeAll()
        } else {
            // The run stays one undo step, but the document did change: a save
            // taken mid-run must not look current afterwards.
            undoStateIdentities[undoStack.count] = UUID()
            onContentChanged?()
        }
        for ann in targets {
            ann.move(dx: delta.x, dy: delta.y)
            // A moved censor or loupe shows what is under its new position
            // (`move` leaves legacy blur's bake in place, so clear it here).
            if ann.tool == .pixelate || ann.tool == .blur {
                if ann.sourceImage != nil { ann.bakedBlurNSImage = nil }
                ann.bakePixelate()
            }
            if ann.tool == .loupe { ann.bakeLoupe() }
        }
        nudgeSession = (ids, undoStack.count, now)
        cachedCompositedImage = nil
        needsDisplay = true

        // Like a drag, a pasted image nudged past the edge grows the canvas,
        // once the nudging stops rather than on every key press.
        guard isEditorMode else { return }
        scheduleCanvasGrowthAfterNudge()
    }

    private func scheduleCanvasGrowthAfterNudge() {
        nudgeCanvasTimer?.invalidate()
        nudgeCanvasTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Growing the canvas shifts every annotation; never under a
                // gesture or an open text box. Try again once it ends.
                if self.isDraggingAnnotation || self.isResizingAnnotation || self.isRotatingAnnotation
                    || self.textEditView != nil || self.currentAnnotation != nil {
                    self.scheduleCanvasGrowthAfterNudge()
                    return
                }
                self.nudgeCanvasTimer = nil
                self.expandCanvasToFitAnnotations()
                self.needsDisplay = true
            }
        }
    }

    // MARK: - Measure scale (real-world units)

    /// The selected measure line, the reference a new scale is set from.
    var selectedMeasureAnnotation: Annotation? {
        guard let ann = selectedAnnotation, ann.tool == .measure else { return nil }
        return ann
    }

    /// Image pixels per canvas point, for the "1 mm = N px" summary.
    var imagePixelsPerPoint: CGFloat {
        guard let image = screenshotImage, image.size.width > 0,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return window?.backingScaleFactor ?? 2
        }
        return CGFloat(cg.width) / image.size.width
    }

    /// Set (or, with nil, remove) the image-wide scale. Every measure line is
    /// relabelled, new ones use it, and the whole change is one undo step.
    func setMeasureCalibration(_ calibration: MeasureCalibration?) {
        let valid = calibration.flatMap { $0.isValid ? $0 : nil }
        let relabelled = annotations.filter { $0.tool == .measure && $0.measureCalibration != valid }
        guard valid != measureCalibration || !relabelled.isEmpty else { return }
        let snapshots = relabelled.map { ($0, $0.clone()) }
        let previous = measureCalibration
        measureCalibration = valid
        for ann in relabelled { ann.measureCalibration = valid }
        undoStack.append(.measureCalibration(previous: previous, annotationSnapshots: snapshots))
        redoStack.removeAll()
        cachedCompositedImage = nil
        refreshToolOptionsAfterMeasureScaleChange()
        needsDisplay = true
    }

    /// Restored captures keep the scale in their edit state; captures saved
    /// before that (or annotations moved without it) still carry it per line.
    func adoptMeasureCalibrationFromAnnotationsIfNeeded() {
        guard measureCalibration == nil else { return }
        measureCalibration = annotations.lazy
            .filter { $0.tool == .measure }
            .compactMap { $0.measureCalibration }
            .first
    }

    func refreshToolOptionsAfterMeasureScaleChange() {
        guard let row = toolOptionsRowView, row.currentTool == .measure else { return }
        if let ann = row.editingAnnotation {
            row.clearEditingAnnotation()
            row.rebuild(forAnnotation: ann)
        } else {
            row.rebuild(for: .measure)
        }
        repositionToolbars()
    }

    /// "Set Scale" in the measure options.
    func beginMeasureScale(anchorView: NSView?) {
        if PopoverHelper.toggleClosedIfOpen() { return }
        showMeasureScalePopover(reference: selectedMeasureAnnotation, anchorView: anchorView)
    }

    /// The next measure line drawn becomes the scale reference.
    func startDrawingMeasureReference() {
        commitTextFieldIfNeeded()
        if currentTool != .measure {
            currentTool = .measure
            rebuildToolbarLayout()
        }
        isAwaitingMeasureReference = true
        selectedAnnotations = []
        showOverlayError(L("Draw a measure line along something whose length you know"), isError: false)
        updateCursorForCurrentTool()
        needsDisplay = true
    }

    func measureLineCommitted(_ annotation: Annotation) {
        guard isAwaitingMeasureReference else { return }
        isAwaitingMeasureReference = false
        // The "draw a reference line" hint has done its job.
        overlayErrorTimer?.invalidate()
        overlayErrorMessage = nil
        selectedAnnotation = annotation
        needsDisplay = true
        // After mouse-up settles, so the popover's outside-click monitor
        // doesn't see the click that finished the line.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.annotations.contains(where: { $0 === annotation }) else { return }
            self.showMeasureScalePopover(reference: annotation, anchorView: self.measureScaleAnchorView())
        }
    }

    private func measureScaleAnchorView() -> NSView? {
        guard let row = toolOptionsRowView, !row.isHidden, row.window != nil else { return nil }
        return row.viewWithTag(ToolOptionsRowView.measureScaleButtonTag)
    }

    func showMeasureScalePopover(reference: Annotation?, anchorView: NSView?) {
        let referencePoints = reference.map {
            Double(hypot($0.endPoint.x - $0.startPoint.x, $0.endPoint.y - $0.startPoint.y))
        }
        let content = MeasureScalePopoverView(
            referencePoints: referencePoints,
            pixelsPerPoint: Double(imagePixelsPerPoint),
            current: measureCalibration)
        content.onApply = { [weak self] calibration in
            PopoverHelper.dismiss()
            self?.setMeasureCalibration(calibration)
        }
        content.onRemove = { [weak self] in
            PopoverHelper.dismiss()
            self?.setMeasureCalibration(nil)
        }
        content.onChangeUnit = { [weak self] unit in
            PopoverHelper.dismiss()
            guard let self, let current = self.measureCalibration, current.unit != unit else { return }
            self.setMeasureCalibration(current.converted(to: unit))
        }
        content.onDrawReference = { [weak self] in
            PopoverHelper.dismiss()
            self?.startDrawingMeasureReference()
        }
        let size = content.fittingSize
        if let anchor = anchorView, anchor.window != nil {
            PopoverHelper.show(content, size: size, relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let reference {
            let mid = canvasToView(NSPoint(x: (reference.startPoint.x + reference.endPoint.x) / 2,
                                           y: (reference.startPoint.y + reference.endPoint.y) / 2))
            PopoverHelper.showAtPoint(content, size: size, at: mid, in: self, preferredEdge: .minY)
        } else {
            PopoverHelper.showAtPoint(content, size: size, at: NSPoint(x: selectionRect.midX, y: selectionRect.midY),
                                      in: self, preferredEdge: .minY)
        }
    }

    // MARK: - Marker Cursor Preview

    private func drawCropPreview() {
        let dimColor = NSColor.black.withAlphaComponent(0.4)
        dimColor.setFill()
        NSBezierPath(
            rect: NSRect(
                x: selectionRect.minX, y: cropDragRect.maxY,
                width: selectionRect.width, height: selectionRect.maxY - cropDragRect.maxY)
        ).fill()
        NSBezierPath(
            rect: NSRect(
                x: selectionRect.minX, y: selectionRect.minY,
                width: selectionRect.width, height: cropDragRect.minY - selectionRect.minY)
        ).fill()
        NSBezierPath(
            rect: NSRect(
                x: selectionRect.minX, y: cropDragRect.minY,
                width: cropDragRect.minX - selectionRect.minX, height: cropDragRect.height)
        ).fill()
        NSBezierPath(
            rect: NSRect(
                x: cropDragRect.maxX, y: cropDragRect.minY,
                width: selectionRect.maxX - cropDragRect.maxX, height: cropDragRect.height)
        ).fill()
    }

    /// Half-extent of the drawing cursor preview (used for dirty rect invalidation).
    private var drawingCursorRadius: CGFloat {
        if currentTool == .marker {
            if smartMarkerEnabled {
                // Smart marker pill: height is the dominant dimension
                let h = smartMarkerLineHeight ?? (currentMarkerSize * 6)
                return h / 2
            }
            return (currentMarkerSize * 6) / 2
        } else {
            return max(currentStrokeWidth / 2, 2)
        }
    }

    private func drawDrawingCursorPreview(at center: NSPoint) {
        if currentTool == .marker && smartMarkerEnabled {
            // Smart marker: vertical pill that scales to text line height
            let h = smartMarkerLineHeight ?? (currentMarkerSize * 6)
            let w: CGFloat = min(h * 0.55, 14)
            let pillRect = NSRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
            let pill = NSBezierPath(roundedRect: pillRect, xRadius: w / 2, yRadius: w / 2)
            currentColor.withAlphaComponent(0.45).setFill()
            pill.fill()
            currentColor.withAlphaComponent(0.8).setStroke()
            pill.lineWidth = 1.0
            pill.stroke()
        } else if currentTool == .marker {
            // Normal marker: circle at marker stroke size
            let radius = drawingCursorRadius
            let circleRect = NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let path = NSBezierPath(ovalIn: circleRect)
            currentColor.withAlphaComponent(0.35).setFill()
            path.fill()
            currentColor.withAlphaComponent(0.7).setStroke()
            path.lineWidth = 1.0
            path.stroke()
        } else {
            // Pencil: solid dot at stroke width (fixed size — don't scale by pressure
            // to avoid distracting size ripple while moving the cursor)
            let radius = max(drawingCursorRadius, 0.5)
            let circleRect = NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let path = NSBezierPath(ovalIn: circleRect)
            annotationColor.setFill()
            path.fill()
            let border = NSBezierPath(ovalIn: circleRect.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1.0
            NSColor.white.withAlphaComponent(0.6).setStroke()
            border.stroke()
            let inner = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.5, dy: 0.5))
            inner.lineWidth = 0.5
            NSColor.black.withAlphaComponent(0.3).setStroke()
            inner.stroke()
        }
    }

    // MARK: - Loupe Preview

    private func drawLoupePreview(at center: NSPoint) {
        guard let screenshot = screenshotImage, let context = NSGraphicsContext.current else {
            return
        }
        // Build a throwaway loupe annotation with the SAME settings used on commit
        // and render it through the real drawLoupe path, so the cursor-follow
        // preview matches the placed loupe exactly (outline color + thickness).
        let size = currentLoupeSize
        let preview = Annotation(
            tool: .loupe,
            startPoint: NSPoint(x: center.x - size / 2, y: center.y - size / 2),
            endPoint: NSPoint(x: center.x + size / 2, y: center.y + size / 2),
            color: currentColor,
            strokeWidth: size)
        preview.loupeMagnification = currentLoupeMagnification
        preview.outlineColor = currentLoupeOutlineColor
        preview.loupeOutlineEnabled = currentLoupeOutlineEnabled
        preview.sourceImage = screenshot
        preview.sourceImageBounds = captureDrawRect
        preview.bakeLoupe()

        context.saveGraphicsState()
        context.cgContext.setAlpha(0.75)
        preview.draw(in: context)
        context.restoreGraphicsState()
    }

    // MARK: - Zoom helpers

    /// Convert a canvas-space point to view-space (reverse of viewToCanvas).
    func canvasToView(_ p: NSPoint) -> NSPoint {
        if isInsideScrollView { return p }
        var q = p
        // Apply zoom
        if zoomLevel != 1.0 || zoomAnchorCanvas != .zero || zoomAnchorView != .zero {
            q = NSPoint(
                x: zoomAnchorView.x + (p.x - zoomAnchorCanvas.x) * zoomLevel,
                y: zoomAnchorView.y + (p.y - zoomAnchorCanvas.y) * zoomLevel
            )
        }

        return q
    }

    /// Convert a point in view space to canvas (annotation) space by reversing the zoom transform.
    func viewToCanvas(_ p: NSPoint) -> NSPoint {
        if isInsideScrollView { return p }
        var q = adjustPointForEditor(p)
        if zoomLevel == 1.0 && zoomAnchorCanvas == .zero && zoomAnchorView == .zero { return q }
        guard zoomAnchorCanvas != .zero || zoomAnchorView != .zero else { return q }
        return NSPoint(
            x: zoomAnchorCanvas.x + (q.x - zoomAnchorView.x) / zoomLevel,
            y: zoomAnchorCanvas.y + (q.y - zoomAnchorView.y) / zoomLevel
        )
    }

    func applyZoomTransform(to context: NSGraphicsContext) {
        if isInsideScrollView { return }
        if zoomLevel == 1.0 && zoomAnchorCanvas == .zero && zoomAnchorView == .zero { return }
        guard zoomAnchorCanvas != .zero || zoomAnchorView != .zero else { return }
        let cgCtx = context.cgContext
        // screen = anchorView + (canvas - anchorCanvas) * zoom
        cgCtx.translateBy(
            x: zoomAnchorView.x - zoomAnchorCanvas.x * zoomLevel,
            y: zoomAnchorView.y - zoomAnchorCanvas.y * zoomLevel)
        cgCtx.scaleBy(x: zoomLevel, y: zoomLevel)
    }

    /// Apply editor canvas offset + zoom transform. Use this for all canvas-space drawing.
    private func applyCanvasTransform(to context: NSGraphicsContext) {
        applyEditorTransform(to: context)
        applyZoomTransform(to: context)
    }

    /// Set zoom level, pinning the given view-space cursor point in place.
    /// Reset zoom to 1× (no transform). Retained because crop/undo/redo call it;
    /// the overlay no longer zooms, so this just affirms the identity state.
    private func resetZoom() {
        zoomLevel = 1.0
        zoomAnchorCanvas = .zero
        zoomAnchorView = .zero
    }

    /// Crop the screenshot to `viewRect` (view-space, within selectionRect),
    /// translate all annotations accordingly, and reset zoom.
    private func commitCrop(viewRect: NSRect) {
        guard let originalImage = screenshotImage,
            let cgOriginal = originalImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        // viewRect is already in canvas space (cropDragRect uses canvas coords).
        let canvasRect = viewRect

        // Map canvas rect → CGImage pixel rect.
        // CGImage uses top-left origin; canvas uses bottom-left.
        let pointsW = originalImage.size.width
        let pointsH = originalImage.size.height
        let pixScale = CGFloat(cgOriginal.width) / pointsW

        let normX = (canvasRect.minX - selectionRect.minX) / selectionRect.width
        let normY = (canvasRect.minY - selectionRect.minY) / selectionRect.height
        let normW = canvasRect.width / selectionRect.width
        let normH = canvasRect.height / selectionRect.height

        let cgW = CGFloat(cgOriginal.width)
        let cgH = CGFloat(cgOriginal.height)
        let cgPixelRect = CGRect(
            x: max(0, normX * cgW),
            y: max(0, (1.0 - normY - normH) * cgH),  // flip Y for CGImage top-left origin
            width: min(normW * cgW, cgW - max(0, normX * cgW)),
            height: min(normH * cgH, cgH - max(0, (1.0 - normY - normH) * cgH))
        )

        guard cgPixelRect.width > 0, cgPixelRect.height > 0,
            let croppedCG = cgOriginal.cropping(to: cgPixelRect)
        else { return }

        // Save state for undo before modifying
        let prevImage = originalImage.copy() as! NSImage
        undoStack.append(.imageTransform(previousImage: prevImage, previousSnappedWindowImage: nil,
                                         annotationSnapshots: annotations.map { ($0, $0.clone()) }))
        redoStack.removeAll()

        let dx = selectionRect.minX - canvasRect.minX
        let dy = selectionRect.minY - canvasRect.minY
        translateAnnotationsWithCanvas(dx: dx, dy: dy)

        // Set NSImage size in points (not pixels) to preserve Retina scale
        let croppedPointSize = NSSize(
            width: CGFloat(croppedCG.width) / pixScale,
            height: CGFloat(croppedCG.height) / pixScale)
        screenshotImage = NSImage(cgImage: croppedCG, size: croppedPointSize)

        // Update selectionRect to match new image size
        selectionRect = NSRect(origin: .zero, size: croppedPointSize)
        rebindEffectSourcesToCanvas()

        cachedCompositedImage = nil

        // Resize view frame to match new image size (scroll view re-centers automatically)
        if isInsideScrollView {
            layoutEditorDocument(forImageSize: croppedPointSize)
            enclosingScrollView?.magnification = 1.0
            // Update top bar size label
            if let topBar = chromeParentView?.subviews.compactMap({ $0 as? EditorTopBarView }).first
            {
                topBar.updateSizeLabel(width: croppedCG.width, height: croppedCG.height)
                topBar.updateZoom(1.0)
            }
        } else {
            resetZoom()
        }
        currentTool = .arrow
        rebuildToolbarLayout()
        needsDisplay = true
    }

    // MARK: - Annotation Controls

    private func drawAnnotationControls(for annotation: Annotation, fullControls: Bool = true) {
        // Arrow, line, and measure: show only 2 endpoint handles, no bounding box
        if annotation.tool == .arrow || annotation.tool == .line || annotation.tool == .measure {
            if !fullControls {
                drawAnnotationOutlineGlow(annotation)
                return
            }

            let pts = annotation.waypoints
            let s: CGFloat = 10
            let sm: CGFloat = 8

            annotationResizeHandleRects = []

            // Draw guide path through all waypoints
            if pts.count > 2 {
                let guidePath = NSBezierPath()
                guidePath.lineWidth = 1
                guidePath.setLineDash([3, 4], count: 2, phase: 0)
                NSColor.white.withAlphaComponent(0.35).setStroke()
                guidePath.move(to: pts[0])
                for i in 1..<pts.count { guidePath.line(to: pts[i]) }
                guidePath.stroke()
            } else if annotation.controlPoint != nil {
                let midPt = annotation.controlPoint!
                let guidePath = NSBezierPath()
                guidePath.lineWidth = 1
                guidePath.setLineDash([3, 4], count: 2, phase: 0)
                NSColor.white.withAlphaComponent(0.35).setStroke()
                guidePath.move(to: annotation.startPoint)
                guidePath.line(to: midPt)
                guidePath.line(to: annotation.endPoint)
                guidePath.stroke()
            }

            // Endpoint handles (start = .bottomLeft, end = .topRight)
            let startRect = NSRect(
                x: pts.first!.x - s / 2, y: pts.first!.y - s / 2, width: s, height: s)
            let endRect = NSRect(
                x: pts.last!.x - s / 2, y: pts.last!.y - s / 2, width: s, height: s)
            annotationResizeHandleRects.append((.bottomLeft, startRect))
            annotationResizeHandleRects.append((.topRight, endRect))

            for rect in [startRect, endRect] {
                ToolbarLayout.accentColor.setFill()
                NSBezierPath(ovalIn: rect).fill()
                NSColor.white.withAlphaComponent(0.9).setStroke()
                let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 1.5
                border.stroke()
            }

            // Intermediate anchor handles — use .none as handle ID since we identify
            // them by array index (annotationResizeAnchorIndex), not by ResizeHandle enum.
            if pts.count > 2 {
                for i in 1..<(pts.count - 1) {
                    let handleID: ResizeHandle = .none
                    let midRect = NSRect(
                        x: pts[i].x - sm / 2, y: pts[i].y - sm / 2, width: sm, height: sm)
                    annotationResizeHandleRects.append((handleID, midRect))
                    NSColor.white.withAlphaComponent(0.9).setFill()
                    NSBezierPath(ovalIn: midRect).fill()
                    ToolbarLayout.accentColor.setStroke()
                    let midBorder = NSBezierPath(ovalIn: midRect.insetBy(dx: 0.5, dy: 0.5))
                    midBorder.lineWidth = 1.5
                    midBorder.stroke()
                }
            } else {
                // Legacy single bend handle (or visual midpoint)
                let midPt =
                    annotation.controlPoint
                    ?? NSPoint(
                        x: (annotation.startPoint.x + annotation.endPoint.x) / 2,
                        y: (annotation.startPoint.y + annotation.endPoint.y) / 2
                    )
                let midRect = NSRect(
                    x: midPt.x - sm / 2, y: midPt.y - sm / 2, width: sm, height: sm)
                annotationResizeHandleRects.append((.top, midRect))
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSBezierPath(ovalIn: midRect).fill()
                ToolbarLayout.accentColor.setStroke()
                let midBorder = NSBezierPath(ovalIn: midRect.insetBy(dx: 0.5, dy: 0.5))
                midBorder.lineWidth = 1.5
                midBorder.stroke()
            }

            // Delete button near endPoint
            let btnSize: CGFloat = 22
            let deleteRect = NSRect(
                x: annotation.endPoint.x + 8, y: annotation.endPoint.y + 2, width: btnSize,
                height: btnSize)
            annotationDeleteButtonRect = deleteRect
            drawDeleteCircle(in: deleteRect)
            annotationEditButtonRect = .zero
            return
        }

        if annotation.tool == .number {
            drawNumberAnnotationControls(for: annotation, fullControls: fullControls)
            return
        }

        let baseRect: NSRect
        switch annotation.tool {
        case .pencil, .marker:
            guard let points = annotation.points, !points.isEmpty else { return }
            var minX = CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            for p in points {
                minX = min(minX, p.x)
                minY = min(minY, p.y)
                maxX = max(maxX, p.x)
                maxY = max(maxY, p.y)
            }
            // Expand by the actual painted stroke radius so the box matches the visible stroke
            let strokeRadius =
                (annotation.tool == .marker ? annotation.strokeWidth * 6 : annotation.strokeWidth)
                / 2
            baseRect = NSRect(
                x: minX - strokeRadius, y: minY - strokeRadius,
                width: maxX - minX + strokeRadius * 2, height: maxY - minY + strokeRadius * 2)
        case .text:
            // startPoint = top-left, endPoint = bottom-right (set at commit time)
            if annotation.endPoint != annotation.startPoint {
                baseRect = annotation.boundingRect
            } else {
                // Legacy: recompute from attributed string size
                let text =
                    annotation.attributedText
                    ?? annotation.text.map {
                        NSAttributedString(
                            string: $0,
                            attributes: [.font: NSFont.systemFont(ofSize: annotation.fontSize)])
                    }
                let size = text?.size() ?? NSSize(width: 50, height: 20)
                baseRect = NSRect(origin: annotation.startPoint, size: size)
            }
        case .loupe:
            baseRect = annotation.boundingRect
        default:
            let strokePad = annotation.strokeWidth / 2
            baseRect = annotation.boundingRect.insetBy(dx: -strokePad, dy: -strokePad)
        }

        let padded = baseRect.insetBy(dx: -4, dy: -4)

        // Text: a glyph-tracing glow looks noisy. Show a plain solid selection
        // rectangle connecting the handles instead. Other annotations keep the
        // shape-following outline glow.
        if annotation.tool == .text {
            let rotated = annotation.rotation != 0 && annotation.supportsRotation
            if rotated {
                // Draw the rect rotated about the box center to match the text.
                NSGraphicsContext.current?.cgContext.saveGState()
                let center = NSPoint(x: baseRect.midX, y: baseRect.midY)
                let xform = NSAffineTransform()
                xform.translateX(by: center.x, yBy: center.y)
                xform.rotate(byRadians: annotation.rotation)
                xform.translateX(by: -center.x, yBy: -center.y)
                xform.concat()
            }
            let border = NSBezierPath(rect: padded)
            border.lineWidth = 1.5
            ToolbarLayout.accentColor.setStroke()
            border.stroke()
            if rotated {
                NSGraphicsContext.current?.cgContext.restoreGState()
            }
        } else {
            // Generic outline glow — works for all annotation types, single and multi-select
            drawAnnotationOutlineGlow(annotation)
        }

        // Multi-select: no handles, rotate, or delete buttons
        guard fullControls else { return }

        // Apply annotation rotation to controls (handles, delete button)
        if annotation.rotation != 0 && annotation.supportsRotation {
            let center = NSPoint(x: baseRect.midX, y: baseRect.midY)
            let xform = NSAffineTransform()
            xform.translateX(by: center.x, yBy: center.y)
            xform.rotate(byRadians: annotation.rotation)
            xform.translateX(by: -center.x, yBy: -center.y)
            NSGraphicsContext.current?.cgContext.saveGState()
            xform.concat()
        }

        // Draw resize handles (8 positions) — pencil/marker don't support rectangular resize.
        if annotation.tool != .pencil && annotation.tool != .marker {
            let handles = annotationAllHandleRects(for: padded)
            annotationResizeHandleRects = handles
            for (_, rect) in handles {
                NSColor.white.setFill()
                NSBezierPath(ovalIn: rect).fill()
                ToolbarLayout.accentColor.setStroke()
                let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 1.5
                border.stroke()
            }
        } else {
            annotationResizeHandleRects = []
        }

        // Restore rotation transform before drawing rotation handle (in screen space)
        if annotation.rotation != 0 && annotation.supportsRotation {
            NSGraphicsContext.current?.cgContext.restoreGState()
        }

        // Rotation handle (above top-center) — matches delete/edit button style
        annotationRotateHandleRect = .zero
        if annotation.supportsRotation {
            let center = NSPoint(x: padded.midX, y: padded.midY)
            let hs: CGFloat = 22
            let handleDist: CGFloat = padded.height / 2 + 20
            // Rotate the handle position by the annotation's current rotation
            let handleX = center.x - handleDist * sin(annotation.rotation)
            let handleY = center.y + handleDist * cos(annotation.rotation)
            let rotRect = NSRect(x: handleX - hs / 2, y: handleY - hs / 2, width: hs, height: hs)
            annotationRotateHandleRect = rotRect

            // Connecting line from top-center of box to handle
            let topCenterX = center.x - (padded.height / 2 + 2) * sin(annotation.rotation)
            let topCenterY = center.y + (padded.height / 2 + 2) * cos(annotation.rotation)
            let connPath = NSBezierPath()
            connPath.lineWidth = 1
            connPath.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.white.withAlphaComponent(0.5).setStroke()
            connPath.move(to: NSPoint(x: topCenterX, y: topCenterY))
            connPath.line(to: NSPoint(x: handleX, y: handleY))
            connPath.stroke()

            // Dark fill (same as delete/edit)
            NSColor(white: 0.12, alpha: 0.94).setFill()
            NSBezierPath(ovalIn: rotRect).fill()
            // Accent border
            ToolbarLayout.accentColor.withAlphaComponent(0.9).setStroke()
            let rotBorder = NSBezierPath(ovalIn: rotRect.insetBy(dx: 0.75, dy: 0.75))
            rotBorder.lineWidth = 1.5
            rotBorder.stroke()

            // White rotate icon
            let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
            if let img = NSImage(
                systemSymbolName: "arrow.triangle.2.circlepath",
                accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            {
                let tinted = NSImage(size: img.size, flipped: false) { rect in
                    img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                    NSColor.white.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(
                    x: rotRect.midX - img.size.width / 2 + 0.5, y: rotRect.midY - img.size.height / 2,
                    width: img.size.width, height: img.size.height))
            }
        }

        // Delete button (X) at top-right outside the box
        let btnSize: CGFloat = 22
        let deleteRect = NSRect(
            x: padded.maxX + 4, y: padded.maxY - btnSize, width: btnSize, height: btnSize)
        annotationDeleteButtonRect = deleteRect
        drawDeleteCircle(in: deleteRect)

        // Two-circle loupe: resize handle on the SOURCE circle (drag to change
        // zoom — the source frames exactly what the lens shows).
        loupeSourceHandleRect = .zero
        if annotation.tool == .loupe, let src = annotation.loupeSourceRect, src.width > 4 {
            let r = min(src.width, src.height) / 2
            // Place on the source circle's outer edge, away from the lens.
            let lensCenter = NSPoint(x: annotation.loupeLensSquareRect.midX,
                                     y: annotation.loupeLensSquareRect.midY)
            let srcCenter = NSPoint(x: src.midX, y: src.midY)
            var ux = srcCenter.x - lensCenter.x, uy = srcCenter.y - lensCenter.y
            let d = hypot(ux, uy)
            if d > 0.001 { ux /= d; uy /= d } else { ux = 0; uy = -1 }
            let hp = NSPoint(x: srcCenter.x + ux * r, y: srcCenter.y + uy * r)
            let hs: CGFloat = 12
            let hrect = NSRect(x: hp.x - hs / 2, y: hp.y - hs / 2, width: hs, height: hs)
            loupeSourceHandleRect = hrect
            NSColor.white.setFill()
            NSBezierPath(ovalIn: hrect).fill()
            ToolbarLayout.accentColor.setStroke()
            let hb = NSBezierPath(ovalIn: hrect.insetBy(dx: 0.5, dy: 0.5))
            hb.lineWidth = 1.5
            hb.stroke()
        }

        // Edit button (pencil) for text annotations — matches delete button style
        if annotation.tool == .text {
            let editRect = NSRect(
                x: padded.maxX + 4, y: padded.maxY - btnSize * 2 - 4, width: btnSize,
                height: btnSize)
            annotationEditButtonRect = editRect
            // Dark fill (same as delete)
            NSColor(white: 0.12, alpha: 0.94).setFill()
            NSBezierPath(ovalIn: editRect).fill()
            // Accent border
            ToolbarLayout.accentColor.withAlphaComponent(0.9).setStroke()
            let editBorder = NSBezierPath(ovalIn: editRect.insetBy(dx: 0.75, dy: 0.75))
            editBorder.lineWidth = 1.5
            editBorder.stroke()
            // White pencil icon
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
            if let img = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig)
            {
                let tinted = NSImage(size: img.size, flipped: false) { rect in
                    img.draw(in: rect)
                    NSColor.white.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                let imgRect = NSRect(
                    x: editRect.midX - img.size.width / 2, y: editRect.midY - img.size.height / 2,
                    width: img.size.width, height: img.size.height)
                tinted.draw(in: imgRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
        } else {
            annotationEditButtonRect = .zero
        }
    }

    private func drawNumberAnnotationControls(for annotation: Annotation, fullControls: Bool) {
        drawAnnotationOutlineGlow(annotation)

        annotationRotateHandleRect = .zero
        annotationEditButtonRect = .zero
        annotationResizeHandleRects = []

        guard fullControls else { return }

        let center = annotation.startPoint
        let tip = displayNumberTipHandlePoint(for: annotation)
        let guidePath = NSBezierPath()
        guidePath.lineWidth = 1
        guidePath.setLineDash([3, 4], count: 2, phase: 0)
        NSColor.white.withAlphaComponent(0.35).setStroke()
        guidePath.move(to: center)
        guidePath.line(to: tip)
        guidePath.stroke()

        let handleSize: CGFloat = 10
        let centerRect = NSRect(
            x: center.x - handleSize / 2, y: center.y - handleSize / 2,
            width: handleSize, height: handleSize)
        let tipRect = NSRect(
            x: tip.x - handleSize / 2, y: tip.y - handleSize / 2,
            width: handleSize, height: handleSize)
        // Keep both as draggable handles (center moves the circle, tip moves the
        // pointer), but only DRAW the tip dot. The center dot sat on top of the
        // digit and made the number hard to read while selected — the whole
        // circle body is draggable anyway.
        annotationResizeHandleRects = [(.bottomLeft, centerRect), (.topRight, tipRect)]

        ToolbarLayout.accentColor.setFill()
        NSBezierPath(ovalIn: tipRect).fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let tipBorder = NSBezierPath(ovalIn: tipRect.insetBy(dx: 0.5, dy: 0.5))
        tipBorder.lineWidth = 1.5
        tipBorder.stroke()

        let buttonAnchor = annotation.boundingRect
        let btnSize: CGFloat = 22
        let deleteRect = NSRect(
            x: buttonAnchor.maxX + 6, y: buttonAnchor.maxY - btnSize,
            width: btnSize, height: btnSize)
        annotationDeleteButtonRect = deleteRect
        drawDeleteCircle(in: deleteRect)
    }

    private func displayNumberTipHandlePoint(for annotation: Annotation) -> NSPoint {
        let dx = annotation.endPoint.x - annotation.startPoint.x
        let dy = annotation.endPoint.y - annotation.startPoint.y
        if hypot(dx, dy) > 4 {
            return annotation.endPoint
        }
        let radius = 8 + annotation.strokeWidth * 3
        return NSPoint(x: annotation.startPoint.x + radius + 16, y: annotation.startPoint.y)
    }

    /// Shared CIContext for outline glow rendering — reused across frames.
    private static let outlineGlowCIContext = CIContext()

    /// Draw a generic outline glow around any annotation by rendering it offscreen,
    /// dilating the alpha mask, then compositing the outline back. Cached on the annotation.
    private func drawAnnotationOutlineGlow(_ annotation: Annotation) {
        // Skip expensive glow during resize — bounding box changes every frame,
        // invalidating the CIFilter cache. A simple stroke rect is drawn instead.
        if isResizingAnnotation && isSelected(annotation) {
            if annotation.tool == .number { return }
            let rect = annotation.boundingRect.insetBy(dx: -2, dy: -2)
            ToolbarLayout.accentColor.withAlphaComponent(0.5).setStroke()
            let path = annotation.tool == .loupe
                ? NSBezierPath(ovalIn: rect)
                : NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            path.lineWidth = 2
            path.stroke()
            return
        }
        let outlineWidth: CGFloat = 3
        // Generous padding — accounts for stroke width, line caps, Chaikin smoothing overshoot,
        // arrowheads, and the dilation radius. Bitmap is cached so size doesn't matter per-frame.
        let effectiveStroke: CGFloat
        switch annotation.tool {
        case .marker:
            effectiveStroke = annotation.strokeWidth * 6
        case .loupe:
            effectiveStroke = 4
        default:
            effectiveStroke = annotation.strokeWidth
        }
        let padding = effectiveStroke + outlineWidth + 20

        // Compute actual bounding box — for pencil/marker, use the points array
        // since boundingRect only considers startPoint/endPoint.
        let baseBBox: NSRect
        if let pts = annotation.points, !pts.isEmpty,
           (annotation.tool == .pencil || annotation.tool == .marker) {
            var minX = CGFloat.greatestFiniteMagnitude, minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
            for p in pts {
                minX = min(minX, p.x); minY = min(minY, p.y)
                maxX = max(maxX, p.x); maxY = max(maxY, p.y)
            }
            baseBBox = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            baseBBox = annotation.boundingRect
        }

        // For the glow cache, always use the unrotated bbox. We'll apply rotation at draw time.
        // This avoids regenerating the expensive CIFilter pipeline on every rotation change.
        let unrotatedBBox = baseBBox.insetBy(dx: -padding, dy: -padding)
        guard unrotatedBBox.width > 0, unrotatedBBox.height > 0 else { return }

        // Expand to rotated bounding box for the draw rect so the image covers the full rotated shape
        let drawBBox: NSRect
        if annotation.rotation != 0 && annotation.supportsRotation {
            let cx = unrotatedBBox.midX, cy = unrotatedBBox.midY
            let cos_r = abs(cos(annotation.rotation)), sin_r = abs(sin(annotation.rotation))
            let w = unrotatedBBox.width, h = unrotatedBBox.height
            let rotW = w * cos_r + h * sin_r
            let rotH = w * sin_r + h * cos_r
            drawBBox = NSRect(x: cx - rotW / 2, y: cy - rotH / 2, width: rotW, height: rotH)
        } else {
            drawBBox = unrotatedBBox
        }

        // Use cached glow if available and unrotated position hasn't changed.
        // Rotation is handled at draw time via transform, not by regenerating the glow.
        if let cached = annotation.outlineGlowImage, annotation.outlineGlowRect == unrotatedBBox {
            guard let context = NSGraphicsContext.current else { return }
            context.cgContext.saveGState()
            context.cgContext.setAlpha(0.55)
            if annotation.rotation != 0 && annotation.supportsRotation {
                let cx = unrotatedBBox.midX, cy = unrotatedBBox.midY
                context.cgContext.translateBy(x: cx, y: cy)
                context.cgContext.rotate(by: annotation.rotation)
                context.cgContext.translateBy(x: -cx, y: -cy)
            }
            cached.draw(in: unrotatedBBox, from: .zero, operation: .sourceOver, fraction: 1.0)
            context.cgContext.restoreGState()
            return
        }

        let scale: CGFloat = window?.backingScaleFactor ?? 2.0
        let pxW = Int(ceil(unrotatedBBox.width * scale))
        let pxH = Int(ceil(unrotatedBBox.height * scale))
        guard pxW > 0, pxH > 0, pxW < 8000, pxH < 8000 else { return }

        // Render the annotation at rotation=0 into an offscreen bitmap.
        // We temporarily zero out rotation so the glow is cached unrotated.
        let savedRotation = annotation.rotation
        annotation.rotation = 0
        let offscreen = NSImage(size: NSSize(width: unrotatedBBox.width * scale, height: unrotatedBBox.height * scale))
        offscreen.lockFocus()
        guard let offNSCtx = NSGraphicsContext.current else { annotation.rotation = savedRotation; offscreen.unlockFocus(); return }
        offNSCtx.cgContext.scaleBy(x: scale, y: scale)
        offNSCtx.cgContext.translateBy(x: -unrotatedBBox.origin.x, y: -unrotatedBBox.origin.y)
        if annotation.tool == .loupe {
            // Glow only the lens circle. Drawing the full loupe would trace the
            // connecting line + source ring too, and since the glow bitmap is
            // clipped to the lens bounding box, the line produced a broken stray
            // segment. A filled lens circle gives a clean ring glow.
            NSColor.black.setFill()
            NSBezierPath(ovalIn: annotation.loupeLensSquareRect).fill()
        } else {
            annotation.draw(in: offNSCtx)
        }
        offscreen.unlockFocus()
        annotation.rotation = savedRotation

        guard let cgOrig = offscreen.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

        let ciOrig = CIImage(cgImage: cgOrig)
        guard let dilateFilter = CIFilter(name: "CIMorphologyMaximum") else { return }
        dilateFilter.setValue(ciOrig, forKey: kCIInputImageKey)
        dilateFilter.setValue(outlineWidth * scale, forKey: kCIInputRadiusKey)
        guard let dilated = dilateFilter.outputImage else { return }

        guard let colorFilter = CIFilter(name: "CIFalseColor") else { return }
        let accentCI = CIColor(color: ToolbarLayout.accentColor) ?? CIColor.blue
        colorFilter.setValue(dilated, forKey: kCIInputImageKey)
        colorFilter.setValue(accentCI, forKey: "inputColor0")
        colorFilter.setValue(accentCI, forKey: "inputColor1")
        guard let colored = colorFilter.outputImage else { return }

        guard let subtractFilter = CIFilter(name: "CISourceOutCompositing") else { return }
        subtractFilter.setValue(colored, forKey: kCIInputImageKey)
        subtractFilter.setValue(ciOrig, forKey: kCIInputBackgroundImageKey)
        guard let outline = subtractFilter.outputImage else { return }

        guard let outlineCG = Self.outlineGlowCIContext.createCGImage(outline, from: ciOrig.extent) else { return }

        let outlineImage = NSImage(cgImage: outlineCG, size: unrotatedBBox.size)
        annotation.outlineGlowImage = outlineImage
        annotation.outlineGlowRect = unrotatedBBox

        guard let context = NSGraphicsContext.current else { return }
        context.cgContext.saveGState()
        context.cgContext.setAlpha(0.55)
        if annotation.rotation != 0 && annotation.supportsRotation {
            let cx = unrotatedBBox.midX, cy = unrotatedBBox.midY
            context.cgContext.translateBy(x: cx, y: cy)
            context.cgContext.rotate(by: annotation.rotation)
            context.cgContext.translateBy(x: -cx, y: -cy)
        }
        outlineImage.draw(in: unrotatedBBox, from: .zero, operation: .sourceOver, fraction: 1.0)
        context.cgContext.restoreGState()
    }

    /// Draw a single-annotation delete circle — dark fill, red border, red xmark icon.
    private func drawDeleteCircle(in rect: NSRect) {
        // Dark fill
        NSColor(white: 0.12, alpha: 0.94).setFill()
        NSBezierPath(ovalIn: rect).fill()
        // Red border
        let borderColor = NSColor(red: 0.9, green: 0.3, blue: 0.3, alpha: 0.9)
        borderColor.setStroke()
        let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
        border.lineWidth = 1.5
        border.stroke()
        // Red xmark icon
        let iconCfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        if let xImg = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconCfg) {
            let tinted = NSImage(size: xImg.size, flipped: false) { r in
                xImg.draw(in: r)
                NSColor(red: 1.0, green: 0.4, blue: 0.4, alpha: 1.0).setFill()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: rect.midX - xImg.size.width / 2,
                                    y: rect.midY - xImg.size.height / 2,
                                    width: xImg.size.width, height: xImg.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1.0)
        }
    }

    /// Draw a pill-shaped "Delete N" button below the multi-selection bounding box.
    private func drawMultiSelectDeleteButton() {
        guard selectedAnnotations.count > 1 else {
            multiSelectDeleteButtonRect = .zero
            return
        }

        // Compute union bounding rect of all selected annotations
        var unionRect = selectedAnnotations[0].boundingRect
        for ann in selectedAnnotations.dropFirst() {
            unionRect = unionRect.union(ann.boundingRect)
        }

        // Build label
        let count = selectedAnnotations.count
        let label = L("Delete") + " \(count)"
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let labelSize = (label as NSString).size(withAttributes: labelAttrs)

        // Pill dimensions
        let iconSize: CGFloat = 13
        let hPad: CGFloat = 12
        let gap: CGFloat = 5
        let pillW = hPad + iconSize + gap + labelSize.width + hPad
        let pillH: CGFloat = 28
        let pillX = unionRect.midX - pillW / 2
        let pillY = unionRect.minY - pillH - 8

        let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        multiSelectDeleteButtonRect = pillRect

        // Dark background pill
        NSColor(white: 0.12, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2).fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        let borderPath = NSBezierPath(roundedRect: pillRect.insetBy(dx: 0.5, dy: 0.5),
                                       xRadius: pillH / 2, yRadius: pillH / 2)
        borderPath.lineWidth = 0.5
        borderPath.stroke()

        // Trash icon
        let iconCfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
        if let trashImg = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconCfg) {
            let tinted = NSImage(size: trashImg.size, flipped: false) { rect in
                trashImg.draw(in: rect)
                NSColor(red: 1.0, green: 0.4, blue: 0.4, alpha: 1.0).setFill()
                rect.fill(using: .sourceAtop)
                return true
            }
            let iconY = pillRect.midY - trashImg.size.height / 2
            tinted.draw(in: NSRect(x: pillX + hPad, y: iconY,
                                    width: trashImg.size.width, height: trashImg.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        // Label
        let labelX = pillX + hPad + iconSize + gap
        let labelY = pillRect.midY - labelSize.height / 2
        (label as NSString).draw(at: NSPoint(x: labelX, y: labelY), withAttributes: labelAttrs)
    }

    private func annotationAllHandleRects(for rect: NSRect) -> [(ResizeHandle, NSRect)] {
        let s: CGFloat = 8
        let r = rect
        return [
            (.topLeft, NSRect(x: r.minX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.topRight, NSRect(x: r.maxX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottomLeft, NSRect(x: r.minX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.bottomRight, NSRect(x: r.maxX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.top, NSRect(x: r.midX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottom, NSRect(x: r.midX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.left, NSRect(x: r.minX - s / 2, y: r.midY - s / 2, width: s, height: s)),
            (.right, NSRect(x: r.maxX - s / 2, y: r.midY - s / 2, width: s, height: s)),
        ]
    }

    // MARK: - Overlay Error

    func showOverlayError(_ message: String, isError: Bool = true) {
        overlayErrorTimer?.invalidate()
        overlayMessageIsError = isError
        overlayErrorMessage = message
        needsDisplay = true
        overlayErrorTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) {
            [weak self] _ in
            self?.overlayErrorMessage = nil
            self?.needsDisplay = true
        }
    }

    // MARK: - Toolbar Layout

    /// Rebuild toolbar button content. Call when tool, color, or state changes — NOT on every draw.
    func rebuildToolbarLayout() {
        // Clear tooltip before rebuilding — old button views are about to be destroyed
        hoveredTooltip = nil
        hoveredTooltipButtonView = nil

        let movableAnnotations = annotations.contains { $0.isMovable }
        bottomButtons = ToolbarLayout.bottomButtons(
            selectedTool: startsInSelectionMoveMode ? nil : currentTool, selectedColor: currentColor,
            beautifyEnabled: beautifyEnabled, beautifyStyleIndex: beautifyStyleIndex,
            hasAnnotations: movableAnnotations, isRecording: isRecording,
            effectsActive: effectsActive
        )
        if showBeautifyInOptionsRow {
            for i in bottomButtons.indices {
                if case .tool = bottomButtons[i].action {
                    bottomButtons[i].isSelected = false
                } else if case .beautify = bottomButtons[i].action {
                    bottomButtons[i].isSelected = true
                }
            }
        }
        rightButtons = ToolbarLayout.rightButtons(
            beautifyEnabled: beautifyEnabled, beautifyStyleIndex: beautifyStyleIndex,
            hasAnnotations: movableAnnotations, translateEnabled: translateEnabled,
            isRecording: isRecording,
            isEditorMode: isEditorMode)
        if startsInSelectionMoveMode {
            for i in rightButtons.indices {
                if case .moveSelection = rightButtons[i].action {
                    rightButtons[i].isSelected = true
                }
            }
        }

        // Create strip views if needed — add to chrome parent (window content) when in scroll view
        let parent = chromeParentView ?? self
        if bottomStripView == nil {
            let strip = ToolbarStripView(orientation: .horizontal)
            parent.addSubview(strip)
            bottomStripView = strip
        }
        if rightStripView == nil {
            let strip = ToolbarStripView(orientation: .vertical)
            parent.addSubview(strip)
            rightStripView = strip
        }

        // Update existing buttons if count matches, rebuild only if structure changed
        if bottomStripView?.buttonViews.count == bottomButtons.count && bottomStripView?.buttonViews.count ?? 0 > 0 {
            bottomStripView?.updateState(from: bottomButtons)
        } else {
            bottomStripView?.setButtons(bottomButtons)
            bottomStripView?.onClick = { [weak self] action in self?.handleToolbarAction(action) }
            bottomStripView?.onRightClick = { [weak self] action, view in
                self?.handleToolbarButtonRightClick(action, anchorView: view)
            }
            bottomStripView?.onHover = { [weak self] action, hovered in
                self?.handleToolbarButtonHover(action, hovered: hovered, strip: self?.bottomStripView)
            }
        }
        if rightStripView?.buttonViews.count == rightButtons.count && rightStripView?.buttonViews.count ?? 0 > 0 {
            rightStripView?.updateState(from: rightButtons)
        } else {
            rightStripView?.setButtons(rightButtons)
            rightStripView?.onClick = { [weak self] action in self?.handleToolbarAction(action) }
            rightStripView?.onRightClick = { [weak self] action, view in
                self?.handleToolbarButtonRightClick(action, anchorView: view)
            }
            rightStripView?.onHover = { [weak self] action, hovered in
                self?.handleToolbarButtonHover(action, hovered: hovered, strip: self?.rightStripView)
            }
        }
        // Move button needs onMouseDown for press-and-drag (synchronous tracking loop)
        for bv in rightStripView?.buttonViews ?? [] {
            if case .moveSelection = bv.action, bv.onMouseDown == nil {
                bv.onMouseDown = { [weak self] _ in self?.handleToolbarAction(.moveSelection) }
            }
        }

        // Rebuild options row content
        if toolHasOptionsRow {
            if toolOptionsRowView == nil {
                let row = ToolOptionsRowView()
                row.overlayView = self
                parent.addSubview(row)
                toolOptionsRowView = row
            }
            // Don't overwrite annotation-specific options when editing a selected annotation
            if let ann = selectedAnnotation, toolOptionsRowView?.editingAnnotation === ann {
                // Already showing this annotation's options — skip rebuild
            } else {
                toolOptionsRowView?.rebuild(for: currentTool)
            }
        }

        repositionToolbars()
        updateResolutionBox()
    }

    /// Reposition toolbar strips based on current selection/bounds. Cheap — safe to call from draw().
    private func repositionToolbars() {
        guard let bottomStrip = bottomStripView, let rightStrip = rightStripView else { return }

        // In editor mode, let toolbar gap clicks pass through to the image beneath
        bottomStrip.passesThrough = isEditorMode
        rightStrip.passesThrough = isEditorMode

        let visible = showToolbars && state == .selected && !isScrollCapturing
        let bottomHasButtons = bottomStrip.buttonViews.count > 0 && !bottomToolbarHiddenBySetting
        bottomStrip.isHidden = !visible || !bottomHasButtons
        let rightHasButtons = rightStrip.buttonViews.count > 0
        rightStrip.isHidden = !visible || !rightHasButtons
        toolOptionsRowView?.isHidden = !visible || !toolHasOptionsRow || !bottomHasButtons
        guard visible else {
            // Toolbars hidden (deselected / scroll capture): dismiss the
            // resolution box and clear the chrome rects so isPointOnChrome
            // doesn't see stale areas.
            dismissResolutionBox()
            optionsRowRect = .zero
            return
        }

        // Anchor rect: beautify-expanded when active, selection otherwise
        let config = beautifyConfig
        let bPad = config.padding
        let titleBarH: CGFloat = config.mode == .window ? 28 : 0
        let expandedAnchor = NSRect(
            x: selectionRect.minX - bPad, y: selectionRect.minY - bPad,
            width: selectionRect.width + bPad * 2,
            height: selectionRect.height + titleBarH + bPad * 2)
        let anchorRect: NSRect
        if beautifyToolbarAnimProgress < 1.0 {
            let t = beautifyToolbarAnimProgress
            let eased = 1.0 - (1.0 - t) * (1.0 - t)
            let fromRect = beautifyToolbarAnimTarget ? selectionRect : expandedAnchor
            let toRect = beautifyToolbarAnimTarget ? expandedAnchor : selectionRect
            anchorRect = NSRect(
                x: fromRect.minX + (toRect.minX - fromRect.minX) * eased,
                y: fromRect.minY + (toRect.minY - fromRect.minY) * eased,
                width: fromRect.width + (toRect.width - fromRect.width) * eased,
                height: fromRect.height + (toRect.height - fromRect.height) * eased
            )
        } else if beautifyEnabled && !isScrollCapturing && !isRecording {
            anchorRect = expandedAnchor
        } else {
            anchorRect = selectionRect
        }

        let rightSize = rightStrip.frame.size

        // A hidden bottom bar must not push the right bar out of its way.
        let bottomSize = bottomHasButtons ? bottomStrip.frame.size : .zero

        if isEditorMode {
            let cb = chromeParentView?.bounds ?? bounds
            bottomStrip.frame.origin = NSPoint(x: cb.midX - bottomSize.width / 2, y: 20)
            bottomStrip.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
            rightStrip.frame.origin = NSPoint(
                x: cb.maxX - rightSize.width - 20, y: cb.maxY - rightSize.height - 36)
            rightStrip.autoresizingMask = [.minXMargin, .minYMargin]
        } else {
            let optRowH: CGFloat = 38  // options row height + gap

            // ── 1. Position right bar (anchored to selection edge) ──
            let rightMargin: CGFloat = 50
            let rightFitsRight = anchorRect.maxX < bounds.maxX - rightMargin
            let rightFitsLeft = anchorRect.minX > bounds.minX + rightMargin

            // For very narrow selections, put the right bar below instead of to the side
            let selectionTooNarrow = !rightFitsRight && !rightFitsLeft
                && anchorRect.width < bounds.width * 0.5

            var rx: CGFloat
            var ry: CGFloat

            if selectionTooNarrow {
                // Place right bar below the selection, right-aligned
                rx = anchorRect.maxX - rightSize.width
                rx = max(bounds.minX + 4, min(rx, bounds.maxX - rightSize.width - 4))
                ry = anchorRect.minY - rightSize.height - 6
                ry = max(bounds.minY + 4, min(ry, bounds.maxY - rightSize.height - 4))
            } else {
                if rightFitsRight {
                    rx = anchorRect.maxX + 6
                } else if rightFitsLeft {
                    rx = anchorRect.minX - rightSize.width - 6
                } else {
                    rx = selectionRect.maxX - rightSize.width - 6
                }
                rx = max(bounds.minX + 4, min(rx, bounds.maxX - rightSize.width - 4))

                ry = anchorRect.maxY - rightSize.height
                ry = max(bounds.minY + 4, min(ry, bounds.maxY - rightSize.height - 4))
            }

            // ── 2. Choose bottom bar Y, preferring positions that don't overlap right bar ──
            let belowY = anchorRect.minY - bottomSize.height - 6
            let belowFits = (belowY - optRowH) >= bounds.minY + 4
            let aboveY = anchorRect.maxY + optRowH + 6
            let aboveFits = (aboveY + bottomSize.height) <= bounds.maxY - 4

            // Helper: does a bottom bar at candidate Y (centered) overlap the right bar?
            let centeredBx = anchorRect.midX - bottomSize.width / 2
            let clampedCenteredBx = max(bounds.minX + 4, min(centeredBx, bounds.maxX - bottomSize.width - 4))
            func wouldOverlapRight(candidateY: CGFloat) -> Bool {
                let bMinY = candidateY - optRowH
                let bMaxY = candidateY + bottomSize.height
                guard bMaxY > ry && bMinY < ry + rightSize.height else { return false }
                let bMaxX = clampedCenteredBx + bottomSize.width
                let bMinX = clampedCenteredBx
                return bMaxX > rx && bMinX < rx + rightSize.width
            }

            var by: CGFloat
            if belowFits && !wouldOverlapRight(candidateY: belowY) {
                by = belowY
            } else if aboveFits && !wouldOverlapRight(candidateY: aboveY) {
                by = aboveY
            } else if belowFits {
                by = belowY  // overlaps but at least fits vertically
            } else if aboveFits {
                by = aboveY
            } else {
                by = selectionRect.minY + optRowH + 6
                by = max(bounds.minY + optRowH + 4, min(by, bounds.maxY - bottomSize.height - 4))
            }

            // ── 3. Position bottom bar X, avoiding right bar if they overlap vertically ──
            var bx = clampedCenteredBx
            let bottomMinY = by - optRowH
            let bottomMaxY = by + bottomSize.height
            let overlapsVertically = bottomMaxY > ry && bottomMinY < ry + rightSize.height

            if overlapsVertically {
                // Check if centered bottom bar already clears the right bar horizontally
                if bx + bottomSize.width <= rx - 4 || bx >= rx + rightSize.width + 4 {
                    // No overlap — keep both as-is
                } else {
                    // Overlap: move the RIGHT bar out of the way, keep bottom bar centered.
                    // Try pushing right bar further right (past bottom bar's right edge).
                    let pushRight = bx + bottomSize.width + 4
                    // Try pushing right bar to the left (before bottom bar's left edge).
                    let pushLeft = bx - rightSize.width - 4

                    if pushRight + rightSize.width <= bounds.maxX - 4 {
                        rx = pushRight
                    } else if pushLeft >= bounds.minX + 4 {
                        rx = pushLeft
                    } else {
                        // Right bar can't dodge horizontally — push it vertically.
                        // Try below the bottom bar + options row zone.
                        let rightPushDown = by - optRowH - rightSize.height - 4
                        if rightPushDown >= bounds.minY + 4 {
                            ry = rightPushDown
                        } else {
                            // Try above the bottom bar
                            let rightPushUp = by + bottomSize.height + 4
                            if rightPushUp + rightSize.height <= bounds.maxY - 4 {
                                ry = rightPushUp
                            }
                            // else: truly no room, accept overlap
                        }
                    }
                }
            }

            // The resolution box is positioned independently from the toolbar
            // strips. During live selection/annotation resizing it can already
            // be visible when this method runs, so make the side toolbar treat
            // it as an obstacle too. Prefer moving the side toolbar farther to
            // the right; that preserves the user's mental model of "actions sit
            // beside the selection" when there is still room on that side.
            if shouldShowResolutionBox(), resolutionBoxRect.width > 1, resolutionBoxRect.height > 1 {
                let gap: CGFloat = 6
                let avoidRect = resolutionBoxRect.insetBy(dx: -gap, dy: -gap)
                let candidate = NSRect(x: rx, y: ry, width: rightSize.width, height: rightSize.height)
                if candidate.intersects(avoidRect) {
                    let pushRight = avoidRect.maxX + gap
                    let pushLeft = avoidRect.minX - rightSize.width - gap
                    let pushUp = avoidRect.maxY + gap
                    let pushDown = avoidRect.minY - rightSize.height - gap

                    if pushRight + rightSize.width <= bounds.maxX - 4 {
                        rx = pushRight
                    } else if pushLeft >= bounds.minX + 4 {
                        rx = pushLeft
                    } else if pushUp + rightSize.height <= bounds.maxY - 4 {
                        ry = pushUp
                    } else if pushDown >= bounds.minY + 4 {
                        ry = pushDown
                    }
                }
            }

            bx = max(bounds.minX + 4, min(bx, bounds.maxX - bottomSize.width - 4))
            rx = max(bounds.minX + 4, min(rx, bounds.maxX - rightSize.width - 4))
            ry = max(bounds.minY + 4, min(ry, bounds.maxY - rightSize.height - 4))

            // Keep the right bar clear of the notch / camera housing. The
            // resolution box already does this (loweredBelowTopObstructions); the
            // right strip had no such limit, so its top button could land under
            // the notch. Push it down so its top edge sits below any top
            // obstruction it would overlap (using the final rx so the horizontal
            // overlap test matches the placed strip).
            let topObstructions = screenTopObstructionRects().map { $0.insetBy(dx: -4, dy: -2) }
            for obstruction in topObstructions {
                let rightFrame = NSRect(x: rx, y: ry, width: rightSize.width, height: rightSize.height)
                guard rightFrame.intersects(obstruction) else { continue }
                ry = min(ry, obstruction.minY - rightSize.height - 2)
            }
            ry = max(bounds.minY + 4, ry)

            // On narrow displays neither strip can dodge the other alone.
            // Move both as a pair, keeping room for the options row and notch.
            let rowHeight = toolHasOptionsRow ? optRowH : 0
            let tools = NSRect(x: bx, y: by - rowHeight, width: bottomSize.width,
                               height: bottomSize.height + rowHeight)
            let side = NSRect(origin: NSPoint(x: rx, y: ry), size: rightSize)
            if bottomHasButtons && rightHasButtons && tools.intersects(side) {
                let gap: CGFloat = 4
                let safe = bounds.insetBy(dx: gap, dy: gap)
                let top = topObstructions.filter { $0.maxX > rx && $0.minX < side.maxX }
                    .reduce(safe.maxY) { min($0, $1.minY - 2) }
                let lowBar = min(by, top - rightSize.height - gap - bottomSize.height)
                let highBar = max(by, safe.minY + rightSize.height + gap + rowHeight)
                let fitsLow = lowBar - rowHeight >= safe.minY
                let fitsHigh = highBar + bottomSize.height <= safe.maxY &&
                    !topObstructions.contains { $0.intersects(tools.offsetBy(dx: 0, dy: highBar - by)) }
                if fitsLow && (!fitsHigh || by - lowBar <= highBar - by) {
                    by = lowBar
                    ry = by + bottomSize.height + gap
                } else if fitsHigh {
                    by = highBar
                    ry = by - rowHeight - gap - rightSize.height
                }
            }

            bottomStrip.frame.origin = NSPoint(x: bx, y: by)
            rightStrip.frame.origin = NSPoint(x: rx, y: ry)
        }

        // bottomBarRect is the intended OVERLAY-space rect. Build it from the
        // strip's size + the origin we just set (rather than reading back the
        // live frame, which is panel-local when the strip is glass-panel-hosted).
        bottomBarRect = NSRect(origin: bottomStrip.frame.origin, size: bottomStrip.frame.size)
        rightBarRect = rightStrip.frame

        // Position options row — above bottom bar in editor, below in overlay
        if let row = toolOptionsRowView, !row.isHidden {
            // Use the wider of the bottom bar and the row's natural content width
            let rowW = max(bottomBarRect.width, row.contentWidth)
            row.frame.size.width = rowW
            let rowY: CGFloat
            if isEditorMode {
                // In editor mode, center the options row the same way as the bottom bar
                let cb = chromeParentView?.bounds ?? bounds
                let rowX = max(4, cb.midX - rowW / 2)
                row.frame.origin = NSPoint(x: rowX, y: bottomBarRect.maxY + 2)
                row.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
            } else {
                // Center the options row relative to the bottom bar, clamped to view bounds
                var rowX = bottomBarRect.midX - rowW / 2
                rowX = max(4, min(rowX, bounds.maxX - rowW - 4))
                rowY = bottomBarRect.minY - row.frame.height - 2
                row.frame.origin = NSPoint(x: rowX, y: rowY)
            }
            optionsRowRect = NSRect(origin: row.frame.origin, size: row.frame.size)
        } else {
            optionsRowRect = .zero
        }
    }

    /// Liquid Glass: lift each toolbar surface (bottom strip, right strip, tool
    /// options row) into a floating child panel above the overlay window,
    /// positioned at its screen rect, so its glass refracts the overlay
    /// (screenshot + dim) beneath. `repositionToolbars` has just set the intended
    /// OVERLAY-space frames; we use those (not the live panel-local frames).
    /// Dismiss the resolution box. It is recreated on demand by
    /// updateResolutionBox(), so it's fully disposed (not just hidden) on
    /// deselect to avoid leaving a stray box behind.
    private func dismissResolutionBox() {
        resolutionBox?.removeFromSuperview()
        resolutionBox = nil
        resolutionBoxRect = .zero
    }

    // MARK: - Handle hit testing

    private func allHandleRects() -> [(ResizeHandle, NSRect)] {
        let r = selectionRect
        let s = handleSize
        return [
            (.topLeft, NSRect(x: r.minX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.topRight, NSRect(x: r.maxX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottomLeft, NSRect(x: r.minX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.bottomRight, NSRect(x: r.maxX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.top, NSRect(x: r.midX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottom, NSRect(x: r.midX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.left, NSRect(x: r.minX - s / 2, y: r.midY - s / 2, width: s, height: s)),
            (.right, NSRect(x: r.maxX - s / 2, y: r.midY - s / 2, width: s, height: s)),
        ]
    }

    private func hitTestHandle(at point: NSPoint) -> ResizeHandle {
        // Use the same hit area as resizeHandleCursor so cursor and click zones match
        let hitPad: CGFloat = 2  // handle rect is already handleSize; expand by 2 to match cursor zone
        // Check corner handles first (they take priority over edges)
        for (handle, rect) in allHandleRects() {
            switch handle {
            case .topLeft, .topRight, .bottomLeft, .bottomRight:
                if rect.insetBy(dx: -hitPad, dy: -hitPad).contains(point) {
                    return handle
                }
            default:
                break
            }
        }

        // Check full edges/borders (not just the handle dots)
        let edgeThickness: CGFloat = 6  // match resizeHandleCursor's edgeT
        let r = selectionRect
        // Top edge
        if NSRect(x: r.minX, y: r.maxY - edgeThickness / 2, width: r.width, height: edgeThickness)
            .contains(point)
        {
            return .top
        }
        // Bottom edge
        if NSRect(x: r.minX, y: r.minY - edgeThickness / 2, width: r.width, height: edgeThickness)
            .contains(point)
        {
            return .bottom
        }
        // Left edge
        if NSRect(x: r.minX - edgeThickness / 2, y: r.minY, width: edgeThickness, height: r.height)
            .contains(point)
        {
            return .left
        }
        // Right edge
        if NSRect(x: r.maxX - edgeThickness / 2, y: r.minY, width: edgeThickness, height: r.height)
            .contains(point)
        {
            return .right
        }

        return .none
    }

    private func handleRectsForRect(_ r: NSRect) -> [(ResizeHandle, NSRect)] {
        let s = handleSize
        return [
            (.topLeft, NSRect(x: r.minX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.topRight, NSRect(x: r.maxX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottomLeft, NSRect(x: r.minX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.bottomRight, NSRect(x: r.maxX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.top, NSRect(x: r.midX - s / 2, y: r.maxY - s / 2, width: s, height: s)),
            (.bottom, NSRect(x: r.midX - s / 2, y: r.minY - s / 2, width: s, height: s)),
            (.left, NSRect(x: r.minX - s / 2, y: r.midY - s / 2, width: s, height: s)),
            (.right, NSRect(x: r.maxX - s / 2, y: r.midY - s / 2, width: s, height: s)),
        ]
    }

    private func hitTestRemoteHandle(at point: NSPoint) -> ResizeHandle {
        let r = remoteSelectionRect
        guard r.width >= 1, r.height >= 1 else { return .none }
        let hitPad: CGFloat = 2
        for (handle, rect) in handleRectsForRect(r) {
            switch handle {
            case .topLeft, .topRight, .bottomLeft, .bottomRight:
                if rect.insetBy(dx: -hitPad, dy: -hitPad).contains(point) { return handle }
            default: break
            }
        }
        let edgeThickness: CGFloat = 6
        if NSRect(x: r.minX, y: r.maxY - edgeThickness / 2, width: r.width, height: edgeThickness).contains(point) { return .top }
        if NSRect(x: r.minX, y: r.minY - edgeThickness / 2, width: r.width, height: edgeThickness).contains(point) { return .bottom }
        if NSRect(x: r.minX - edgeThickness / 2, y: r.minY, width: edgeThickness, height: r.height).contains(point) { return .left }
        if NSRect(x: r.maxX - edgeThickness / 2, y: r.minY, width: edgeThickness, height: r.height).contains(point) { return .right }
        return .none
    }

    private func drawRemoteResizeHandles() {
        for (_, rect) in handleRectsForRect(remoteSelectionRect) {
            ToolbarLayout.handleColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
        }
    }

    /// Returns the anchor point (fixed corner) for a given resize handle on a rect.
    private func anchorForHandle(_ handle: ResizeHandle, in r: NSRect) -> NSPoint {
        switch handle {
        case .topLeft:     return NSPoint(x: r.maxX, y: r.minY)
        case .topRight:    return NSPoint(x: r.minX, y: r.minY)
        case .bottomLeft:  return NSPoint(x: r.maxX, y: r.maxY)
        case .bottomRight: return NSPoint(x: r.minX, y: r.maxY)
        case .top:         return NSPoint(x: r.midX, y: r.minY)
        case .bottom:      return NSPoint(x: r.midX, y: r.maxY)
        case .left:        return NSPoint(x: r.maxX, y: r.midY)
        case .right:       return NSPoint(x: r.minX, y: r.midY)
        case .none, .move:  return .zero
        }
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        if isRecognizingText { return }
        // A second click whose mouse-up never arrived (window ordered out
        // mid-press) must not turn the next press into a copy.
        pendingDoubleClickCopy = nil
        let point = convert(event.locationInWindow, from: nil)
        justDismissedTextEditor = false  // reset per click; set below if we commit one

        // Anchored selection commit: a left-click while the right-click-
        // anchored tracker is live finalizes the selection and returns to
        // the standard flow. Do this BEFORE any other mouseDown handling so
        // we don't accidentally restart the selection from the click point.
        if isAnchoredSelecting {
            updateSelectionRect(to: point, shiftHeld: event.modifierFlags.contains(.shift), modifiers: event.modifierFlags)
            commitAnchoredSelection()
            return
        }

        // Update pressure for tablet/Sidecar (0.0 for non-tablet events → treat as 1.0)
        let p = event.pressure
        #if PRESSURE_EMULATION
        // Debug: simulate pressure from mouse speed. Slow = heavy (1.0), fast = light (0.2).
        // Uses deltaX/deltaY from the event to compute instantaneous speed.
        let speed = hypot(event.deltaX, event.deltaY)
        let simulated = max(0.2, min(1.0, 1.0 - speed / 40.0))
        currentPressure = simulated
        #else
        currentPressure = p > 0 ? CGFloat(p) : 1.0
        #endif

        // Auto-measure: click to commit the preview annotation
        if autoMeasureKeyHeld, let preview = autoMeasurePreview {
            annotations.append(preview)
            undoStack.append(.added(preview))
            redoStack.removeAll()
            autoMeasurePreview = nil
            cachedCompositedImage = nil
            if isAwaitingMeasureReference {
                // The scale popover takes the keyboard, so the key-up that
                // normally ends auto-measure would never arrive here.
                autoMeasureKeyHeld = false
                autoMeasureBitmapCtx = nil
                measureLineCommitted(preview)
                return
            }
            // Recompute a new preview at the current position
            updateAutoMeasurePreview()
            return
        }

        // Note: toolbar strips and options row are routed by hitTest() — they never reach here
        if preSelectionPresetButton?.isHidden == false && preSelectionPresetButtonRect.contains(point) {
            return
        }

        // Control-click = right-click for color sampler (supports BetterTouchTool and other tools
        // that simulate right-click via control-click instead of rightMouseDown)
        if event.modifierFlags.contains(.control) && state == .selected
            && currentTool == .colorSampler && !startsInSelectionMoveMode
        {
            if let result = sampleCanvasColor(at: viewToCanvas(point)) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.hex, forType: .string)
                ColorCopyToastController.show(color: result.color, text: result.hex)
            }
            return
        }

        // Control-click on line/arrow: add anchor point (same as right-click)
        if event.modifierFlags.contains(.control) && state == .selected {
            if let ann = selectedAnnotation,
                ann.tool == .arrow || ann.tool == .line || ann.tool == .measure
            {
                let canvasPoint = viewToCanvas(point)
                if ann.hitTest(point: canvasPoint) {
                    addAnchorPoint(to: ann, at: canvasPoint)
                    cachedCompositedImage = nil
                    needsDisplay = true
                    return
                }
            }
        }

        // Editor top bar button clicks
        if handleTopChromeClick(at: point) {
            return
        }

        if state == .selected
            && isDoubleClickToCopyEnabled
            && textEditor.isEditing
            && handleDoubleClickToCopy(event: event, at: point)
        {
            return
        }

        let isTextEditing = textEditView != nil

        // Check text box resize handles when editing
        if isTextEditing && showToolbars {
            // Check text box resize handles
            if let sv = textEditor.scrollView {
                let hs: CGFloat = 10  // hit area
                let f = sv.frame
                let handles: [(ResizeHandle, NSRect)] = [
                    (
                        .bottomLeft,
                        NSRect(x: f.minX - hs / 2, y: f.minY - hs / 2, width: hs, height: hs)
                    ),
                    (
                        .bottomRight,
                        NSRect(x: f.maxX - hs / 2, y: f.minY - hs / 2, width: hs, height: hs)
                    ),
                    (
                        .topLeft,
                        NSRect(x: f.minX - hs / 2, y: f.maxY - hs / 2, width: hs, height: hs)
                    ),
                    (
                        .topRight,
                        NSRect(x: f.maxX - hs / 2, y: f.maxY - hs / 2, width: hs, height: hs)
                    ),
                    (
                        .bottom,
                        NSRect(x: f.midX - hs / 2, y: f.minY - hs / 2, width: hs, height: hs)
                    ),
                    (.top, NSRect(x: f.midX - hs / 2, y: f.maxY - hs / 2, width: hs, height: hs)),
                    (.left, NSRect(x: f.minX - hs / 2, y: f.midY - hs / 2, width: hs, height: hs)),
                    (.right, NSRect(x: f.maxX - hs / 2, y: f.midY - hs / 2, width: hs, height: hs)),
                ]
                for (handle, rect) in handles {
                    if rect.contains(point) {
                        isResizingTextBox = true
                        textBoxResizeHandle = handle
                        textBoxResizeStart = point
                        textBoxOrigFrame = f
                        return
                    }
                }
            }
            // Clicking on the text editor itself — don't commit
            if let sv = textEditor.scrollView, sv.frame.contains(point) {
                return
            }
        }

        // Don't commit text if clicking on text formatting controls in the options row
        let isTextFormattingClick =
            textEditView != nil && currentTool == .text
            && ((toolOptionsRowView?.frame.contains(point) ?? false))
        // A click that dismisses an open text editor should NOT also place a new
        // text box where it landed — remember that we just committed one so the
        // text-tool dispatch (startAnnotation) skips creating a new field.
        justDismissedTextEditor = textEditor.isEditing && !isTextFormattingClick
        if !isTextFormattingClick {
            commitTextFieldIfNeeded()
        }

        // Double-click to copy: when the setting is on, two fast clicks inside the
        // selection confirm the capture. Annotations the first click added (and any
        // in-progress second-click annotation) are rewound first via the undo stack
        // so the copied image looks like nothing was drawn during the double-click.
        if state == .selected
            && isDoubleClickToCopyEnabled
            && handleDoubleClickToCopy(event: event, at: point)
        {
            return
        }

        switch state {
        case .idle:
            // Check remote selection handles for cross-screen resize
            if remoteSelectionRect.width >= 1 && remoteSelectionRect.height >= 1 {
                let remoteHandle = hitTestRemoteHandle(at: point)
                if remoteHandle != .none {
                    isResizingRemoteSelection = true
                    remoteResizeHandle = remoteHandle
                    remoteResizeAnchor = anchorForHandle(remoteHandle, in: remoteSelectionFullRect)
                    return
                }
                return
            }
            // Always start a drag — snap is resolved in mouseUp if no real drag occurred
            selectionStart = point
            selectionRect = NSRect(origin: point, size: .zero)
            state = .selecting
            overlayDelegate?.overlayViewDidBeginSelection()
            needsDisplay = true

        case .selected:
            // Sticky color wheel: click to pick a color
            if colorWheel.isVisible && colorWheel.isSticky {
                colorWheel.updateHover(at: point)
                if colorWheel.hoveredColor != nil {
                    currentColor = colorWheel.hoveredColor!
                    applyColorToTextIfEditing()
                    applyColorToSelectedAnnotation()
                    rebuildToolbarLayout()
                }
                colorWheel.dismiss()
                needsDisplay = true
                return
            }

            // Resolution box is a real interactive subview — clicks inside it are
            // handled by the view itself (don't intercept here).
            if resolutionBoxRect != .zero && resolutionBoxRect.contains(point) {
                return
            }

            // Check handles (disabled in editor)
            if shouldAllowSelectionResize() {
                let handle = hitTestHandle(at: point)
                if handle != .none {
                    isResizingSelection = true
                    selectionIsWindowSnap = false
                    snappedWindowID = nil
                    snappedWindowImage = nil
                    resizeHandle = handle
                    return
                }
            }

            // Until a tool is explicitly chosen, dragging inside a fresh
            // capture moves its bounds instead of creating an annotation, and
            // no tool (e.g. a remembered color sampler) acts on any click.
            if startsInSelectionMoveMode {
                if pointIsInSelection(point) {
                    isDraggingSelection = true
                    dragOffset = NSPoint(x: point.x - selectionRect.minX, y: point.y - selectionRect.minY)
                    NSCursor.closedHand.set()
                }
                return
            }

            // Crop tool drag (use canvas coords so it aligns with the image)
            if currentTool == .crop && pointIsInSelection(point) {
                isCropDragging = true
                cropDragStart = viewToCanvas(point)
                cropDragRect = .zero
                needsDisplay = true
                return
            }

            // Color sampler works anywhere on the screenshot, not just inside selection
            if currentTool == .colorSampler {
                let canvasPoint = viewToCanvas(point)
                startAnnotation(at: canvasPoint)
                return
            }

            // Start annotation (convert to canvas space for zoom).
            // Require the click to be inside the selection rectangle.
            if currentTool != .crop && pointIsInSelection(point) {
                let canvasPoint = viewToCanvas(point)
                startAnnotation(at: canvasPoint)
                return
            }

            // Past the image edge, only interaction with existing annotations
            // (their handles, buttons and bodies) gets through. Without this, a
            // pasted image at the edge of the canvas could not be resized,
            // rotated or deleted from the controls that stick out.
            if currentTool != .crop && !NSEvent.modifierFlags.contains(.option)
                && pointHitsAnnotationInteraction(viewToCanvas(point)) {
                startAnnotation(at: viewToCanvas(point))
                return
            }

            // Outside the selection — historically this reset everything to
            // start a new selection, but accidental clicks outside an
            // established selection were destroying in-progress annotation
            // work (#154). Treat outside clicks as a no-op once we have a
            // committed selection; ESC still cancels deliberately.
            return

        case .selecting:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if isRecognizingText { return }
        let point = convert(event.locationInWindow, from: nil)
        // Mid-drag is exactly when pixel precision matters, so the magnifier
        // tracks drags too (selection edges, annotation endpoints).
        updateMagnifierPanel()
        if let pending = pendingDoubleClickCopy {
            guard hypot(point.x - pending.point.x, point.y - pending.point.y) > 3 else { return }
            convertPendingDoubleClickToDrag(pending)
        }

        // Cancel long-press timer if the user moved more than 3px (they're drawing, not selecting)
        if longPressTimer != nil {
            let dx = point.x - longPressPoint.x
            let dy = point.y - longPressPoint.y
            if dx * dx + dy * dy > 9 {
                longPressTimer?.invalidate()
                longPressTimer = nil
            }
        }

        // If long-press already triggered selection, handle as annotation drag
        if longPressTriggered && isDraggingAnnotation {
            // Fall through to the annotation drag handling below
        }

        // Remote selection resize (cross-screen)
        if isResizingRemoteSelection {
            let anchor = remoteResizeAnchor
            let fullRect = remoteSelectionFullRect
            var newRect = NSRect(
                x: min(anchor.x, point.x), y: min(anchor.y, point.y),
                width: abs(point.x - anchor.x), height: abs(point.y - anchor.y))
            // For edge handles, preserve the dimension that shouldn't change
            switch remoteResizeHandle {
            case .top, .bottom:
                newRect.origin.x = fullRect.origin.x
                newRect.size.width = fullRect.width
            case .left, .right:
                newRect.origin.y = fullRect.origin.y
                newRect.size.height = fullRect.height
            default: break
            }
            // Update full rect and clip for local display
            remoteSelectionFullRect = newRect
            let screenBounds = NSRect(origin: .zero, size: bounds.size)
            let clipped = newRect.intersection(screenBounds)
            remoteSelectionRect = clipped.isEmpty ? .zero : clipped
            // Update primary + other screens
            overlayDelegate?.overlayViewRemoteSelectionDidChange(newRect)
            needsDisplay = true
            return
        }

        // Crop drag update (in canvas coords)
        if isCropDragging {
            let canvasPt = viewToCanvas(point)
            let clampedPoint = NSPoint(
                x: max(selectionRect.minX, min(canvasPt.x, selectionRect.maxX)),
                y: max(selectionRect.minY, min(canvasPt.y, selectionRect.maxY))
            )
            let origin = NSPoint(
                x: min(cropDragStart.x, clampedPoint.x), y: min(cropDragStart.y, clampedPoint.y))
            cropDragRect = NSRect(
                origin: origin,
                size: NSSize(
                    width: abs(clampedPoint.x - cropDragStart.x),
                    height: abs(clampedPoint.y - cropDragStart.y)))
            needsDisplay = true
            return
        }

        // Handle text box resize
        if isResizingTextBox, let sv = textEditor.scrollView, let tv = textEditView {
            let dx = point.x - textBoxResizeStart.x
            let dy = point.y - textBoxResizeStart.y
            let orig = textBoxOrigFrame
            var newFrame = orig
            let minW: CGFloat = 60
            let minH: CGFloat = max(28, textEditor.fontSize + 12)

            switch textBoxResizeHandle {
            case .right: newFrame.size.width = max(minW, orig.width + dx)
            case .left:
                newFrame.origin.x = min(orig.maxX - minW, orig.minX + dx)
                newFrame.size.width = orig.maxX - newFrame.minX
            case .top: newFrame.size.height = max(minH, orig.height + dy)
            case .bottom:
                let newMinY = min(orig.maxY - minH, orig.minY + dy)
                newFrame.origin.y = newMinY
                newFrame.size.height = orig.maxY - newMinY
            case .topRight:
                newFrame.size.width = max(minW, orig.width + dx)
                newFrame.size.height = max(minH, orig.height + dy)
            case .topLeft:
                newFrame.origin.x = min(orig.maxX - minW, orig.minX + dx)
                newFrame.size.width = orig.maxX - newFrame.minX
                newFrame.size.height = max(minH, orig.height + dy)
            case .bottomRight:
                newFrame.size.width = max(minW, orig.width + dx)
                let newMinY = min(orig.maxY - minH, orig.minY + dy)
                newFrame.origin.y = newMinY
                newFrame.size.height = orig.maxY - newMinY
            case .bottomLeft:
                newFrame.origin.x = min(orig.maxX - minW, orig.minX + dx)
                newFrame.size.width = orig.maxX - newFrame.minX
                let newMinY = min(orig.maxY - minH, orig.minY + dy)
                newFrame.origin.y = newMinY
                newFrame.size.height = orig.maxY - newMinY
            default: break
            }

            sv.frame = newFrame
            tv.frame.size = newFrame.size
            tv.textContainer?.containerSize = NSSize(
                width: newFrame.width - tv.textContainerInset.width * 2,
                height: CGFloat.greatestFiniteMagnitude)
            needsDisplay = true
            return
        }

        switch state {
        case .selecting:
            updateSelectionRect(to: point, shiftHeld: event.modifierFlags.contains(.shift), modifiers: event.modifierFlags)

        case .selected:
            // Convert to canvas space for annotation interactions (accounts for zoom)
            let canvasPoint = viewToCanvas(point)
            if isRotatingAnnotation, let annotation = selectedAnnotation {
                let center = NSPoint(
                    x: annotation.boundingRect.midX, y: annotation.boundingRect.midY)
                let currentAngle = atan2(canvasPoint.x - center.x, canvasPoint.y - center.y)
                var newRotation = rotationOriginal - (currentAngle - rotationStartAngle)
                // Shift: snap to 45° steps
                if NSEvent.modifierFlags.contains(.shift) {
                    let step = CGFloat.pi / 4
                    newRotation = (newRotation / step).rounded() * step
                }
                annotation.rotation = newRotation
                needsDisplay = true
                return
            }
            if isResizingAnnotation, let annotation = selectedAnnotation {
                if spaceRepositioning {
                    let dx = canvasPoint.x - spaceRepositionLast.x
                    let dy = canvasPoint.y - spaceRepositionLast.y
                    annotation.move(dx: dx, dy: dy)
                    annotationResizeOrigStart.x += dx
                    annotationResizeOrigStart.y += dy
                    annotationResizeOrigEnd.x += dx
                    annotationResizeOrigEnd.y += dy
                    annotationResizeOrigTextOrigin.x += dx
                    annotationResizeOrigTextOrigin.y += dy
                    annotationResizeOrigControlPoint.x += dx
                    annotationResizeOrigControlPoint.y += dy
                    annotationResizeMouseStart.x += dx
                    annotationResizeMouseStart.y += dy
                    spaceRepositionLast = canvasPoint
                    if annotation.tool == .loupe {
                        annotation.bakedBlurNSImage = nil
                        annotation.bakeLoupe()
                    }
                    if annotation.tool == .pixelate { annotation.bakedBlurNSImage = nil }
                    cachedCompositedImage = nil
                    needsDisplay = true
                    return
                }

                let dx = canvasPoint.x - annotationResizeMouseStart.x
                let dy = canvasPoint.y - annotationResizeMouseStart.y
                let origStart = annotationResizeOrigStart
                let origEnd = annotationResizeOrigEnd

                // Text annotations: resize the text box and re-render textImage
                if annotation.tool == .text {
                    let origRect = NSRect(origin: origStart,
                        size: NSSize(width: origEnd.x - origStart.x, height: origEnd.y - origStart.y))
                    var newRect = origRect
                    let minW: CGFloat = 40
                    // Minimum height must fit the actual rendered line height
                    // (ascent+descent+leading ≈ 1.2–1.3× font size), not just the
                    // point size, or the text clips at the bottom and floats with
                    // a gap at the top. Measure it from the string when available.
                    let textInset: CGFloat = 4
                    let lineHeight: CGFloat
                    if let attrStr = annotation.attributedText, attrStr.length > 0 {
                        lineHeight = ceil(attrStr.boundingRect(
                            with: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                         height: CGFloat.greatestFiniteMagnitude),
                            options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
                    } else {
                        lineHeight = ceil(annotation.fontSize * 1.3)
                    }
                    let minH: CGFloat = max(20, lineHeight + textInset * 2)

                    switch annotationResizeHandle {
                    case .right: newRect.size.width = max(minW, origRect.width + dx)
                    case .left:
                        newRect.origin.x = min(origRect.maxX - minW, origRect.minX + dx)
                        newRect.size.width = origRect.maxX - newRect.minX
                    case .top:
                        newRect.size.height = max(minH, origRect.height + dy)
                    case .bottom:
                        let newMinY = min(origRect.maxY - minH, origRect.minY + dy)
                        newRect.origin.y = newMinY
                        newRect.size.height = origRect.maxY - newMinY
                    case .topRight:
                        newRect.size.width = max(minW, origRect.width + dx)
                        newRect.size.height = max(minH, origRect.height + dy)
                    case .topLeft:
                        newRect.origin.x = min(origRect.maxX - minW, origRect.minX + dx)
                        newRect.size.width = origRect.maxX - newRect.minX
                        newRect.size.height = max(minH, origRect.height + dy)
                    case .bottomRight:
                        newRect.size.width = max(minW, origRect.width + dx)
                        let newMinY = min(origRect.maxY - minH, origRect.minY + dy)
                        newRect.origin.y = newMinY
                        newRect.size.height = origRect.maxY - newMinY
                    case .bottomLeft:
                        newRect.origin.x = min(origRect.maxX - minW, origRect.minX + dx)
                        newRect.size.width = origRect.maxX - newRect.minX
                        let newMinY = min(origRect.maxY - minH, origRect.minY + dy)
                        newRect.origin.y = newMinY
                        newRect.size.height = origRect.maxY - newMinY
                    default: break
                    }

                    annotation.startPoint = newRect.origin
                    annotation.endPoint = NSPoint(x: newRect.maxX, y: newRect.maxY)
                    annotation.textDrawRect = newRect
                    // Re-render textImage at new size through the outline layout
                    // manager so a per-glyph outline stays outside the fill (#257).
                    if let attrStr = annotation.attributedText {
                        annotation.textImage = OutlineTextRenderer.renderImage(
                            attrStr, size: newRect.size, inset: 4)
                    }
                    cachedCompositedImage = nil
                    needsDisplay = true
                    break
                }

                let shiftHeld = event.modifierFlags.contains(.shift)

                if annotation.tool == .number {
                    switch annotationResizeHandle {
                    case .bottomLeft:
                        let pointerWasCollapsed =
                            hypot(origEnd.x - origStart.x, origEnd.y - origStart.y) <= 4
                        annotation.startPoint = canvasPoint
                        if pointerWasCollapsed {
                            annotation.endPoint = canvasPoint
                        }
                    case .topRight:
                        var newTip = canvasPoint
                        if shiftHeld {
                            let dx = canvasPoint.x - annotation.startPoint.x
                            let dy = canvasPoint.y - annotation.startPoint.y
                            let angle = atan2(dy, dx)
                            let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                            let distance = hypot(dx, dy)
                            newTip = NSPoint(
                                x: annotation.startPoint.x + distance * cos(snapped),
                                y: annotation.startPoint.y + distance * sin(snapped))
                        }
                        annotation.endPoint = newTip
                    default:
                        break
                    }
                    cachedCompositedImage = nil
                    needsDisplay = true
                    return
                }

                // Arrow/line/measure: .bottomLeft = startPoint, .topRight = endPoint, others = anchor points
                if annotation.tool == .arrow || annotation.tool == .line
                    || annotation.tool == .measure
                {
                    let newPt = NSPoint(
                        x: annotationResizeOrigControlPoint.x + dx,
                        y: annotationResizeOrigControlPoint.y + dy)
                    switch annotationResizeHandle {
                    case .bottomLeft:
                        var newStart = NSPoint(x: origStart.x + dx, y: origStart.y + dy)
                        if shiftHeld {
                            let anchor = annotation.endPoint
                            let ddx = newStart.x - anchor.x
                            let ddy = newStart.y - anchor.y
                            let angle = atan2(ddy, ddx)
                            let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                            let dist = hypot(ddx, ddy)
                            newStart = NSPoint(
                                x: anchor.x + dist * cos(snapped), y: anchor.y + dist * sin(snapped)
                            )
                        }
                        if annotation.tool == .measure && currentMeasureClampToSelection {
                            newStart = shiftHeld
                                ? newStart.clampedAlongRay(from: annotation.endPoint, in: selectionRect)
                                : newStart.clampedToRect(selectionRect)
                        }
                        annotation.startPoint = newStart
                        if var anchors = annotation.anchorPoints, !anchors.isEmpty {
                            anchors[0] = newStart
                            annotation.anchorPoints = anchors
                        }
                    case .topRight:
                        var newEnd = NSPoint(x: origEnd.x + dx, y: origEnd.y + dy)
                        if shiftHeld {
                            let anchor = annotation.startPoint
                            let ddx = newEnd.x - anchor.x
                            let ddy = newEnd.y - anchor.y
                            let angle = atan2(ddy, ddx)
                            let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                            let dist = hypot(ddx, ddy)
                            newEnd = NSPoint(
                                x: anchor.x + dist * cos(snapped), y: anchor.y + dist * sin(snapped)
                            )
                        }
                        if annotation.tool == .measure && currentMeasureClampToSelection {
                            newEnd = shiftHeld
                                ? newEnd.clampedAlongRay(from: annotation.startPoint, in: selectionRect)
                                : newEnd.clampedToRect(selectionRect)
                        }
                        annotation.endPoint = newEnd
                        if var anchors = annotation.anchorPoints, anchors.count >= 2 {
                            anchors[anchors.count - 1] = newEnd
                            annotation.anchorPoints = anchors
                        }
                    default:
                        // Dragging an anchor point (multi-anchor or legacy controlPoint)
                        if annotationResizeAnchorIndex >= 0, var anchors = annotation.anchorPoints {
                            if annotationResizeAnchorIndex < anchors.count {
                                anchors[annotationResizeAnchorIndex] = newPt
                                annotation.anchorPoints = anchors
                                // Keep start/end in sync
                                annotation.startPoint = anchors.first!
                                annotation.endPoint = anchors.last!
                            }
                        } else {
                            // Legacy single controlPoint
                            annotation.controlPoint = newPt
                        }
                    }
                } else {
                    // Work in bounding-rect space so resize is correct regardless of draw direction
                    let origMinX = min(origStart.x, origEnd.x)
                    let origMaxX = max(origStart.x, origEnd.x)
                    let origMinY = min(origStart.y, origEnd.y)
                    let origMaxY = max(origStart.y, origEnd.y)
                    var newMinX = origMinX
                    var newMaxX = origMaxX
                    var newMinY = origMinY
                    var newMaxY = origMaxY

                    switch annotationResizeHandle {
                    case .topLeft:
                        newMinX = min(origMinX + dx, origMaxX - 10)
                        newMaxY = max(origMaxY + dy, origMinY + 10)
                    case .topRight:
                        newMaxX = max(origMaxX + dx, origMinX + 10)
                        newMaxY = max(origMaxY + dy, origMinY + 10)
                    case .bottomLeft:
                        newMinX = min(origMinX + dx, origMaxX - 10)
                        newMinY = min(origMinY + dy, origMaxY - 10)
                    case .bottomRight:
                        newMaxX = max(origMaxX + dx, origMinX + 10)
                        newMinY = min(origMinY + dy, origMaxY - 10)
                    case .top:
                        newMaxY = max(origMaxY + dy, origMinY + 10)
                    case .bottom:
                        newMinY = min(origMinY + dy, origMaxY - 10)
                    case .left:
                        newMinX = min(origMinX + dx, origMaxX - 10)
                    case .right:
                        newMaxX = max(origMaxX + dx, origMinX + 10)
                    default:
                        break
                    }

                    // Loupe is always circular; shift forces square/circle for other shape corner handles.
                    if annotation.tool == .loupe {
                        let w = newMaxX - newMinX
                        let h = newMaxY - newMinY
                        let side: CGFloat
                        switch annotationResizeHandle {
                        case .left, .right:
                            side = max(40, w)
                        case .top, .bottom:
                            side = max(40, h)
                        default:
                            side = max(40, max(w, h))
                        }
                        let centerX = (origMinX + origMaxX) / 2
                        let centerY = (origMinY + origMaxY) / 2
                        switch annotationResizeHandle {
                        case .topLeft:
                            newMinX = origMaxX - side
                            newMaxX = origMaxX
                            newMinY = origMinY
                            newMaxY = origMinY + side
                        case .topRight:
                            newMinX = origMinX
                            newMaxX = origMinX + side
                            newMinY = origMinY
                            newMaxY = origMinY + side
                        case .bottomLeft:
                            newMinX = origMaxX - side
                            newMaxX = origMaxX
                            newMinY = origMaxY - side
                            newMaxY = origMaxY
                        case .bottomRight:
                            newMinX = origMinX
                            newMaxX = origMinX + side
                            newMinY = origMaxY - side
                            newMaxY = origMaxY
                        case .top:
                            newMinX = centerX - side / 2
                            newMaxX = centerX + side / 2
                            newMinY = origMinY
                            newMaxY = origMinY + side
                        case .bottom:
                            newMinX = centerX - side / 2
                            newMaxX = centerX + side / 2
                            newMinY = origMaxY - side
                            newMaxY = origMaxY
                        case .left:
                            newMinX = origMaxX - side
                            newMaxX = origMaxX
                            newMinY = centerY - side / 2
                            newMaxY = centerY + side / 2
                        case .right:
                            newMinX = origMinX
                            newMaxX = origMinX + side
                            newMinY = centerY - side / 2
                            newMaxY = centerY + side / 2
                        default:
                            break
                        }
                        annotation.strokeWidth = side
                    } else if annotation.tool == .stamp {
                        // Stamps always keep their aspect ratio, whichever handle is dragged.
                        let origW = max(origMaxX - origMinX, 1)
                        let origH = max(origMaxY - origMinY, 1)
                        var scale: CGFloat
                        switch annotationResizeHandle {
                        case .left, .right:
                            scale = (newMaxX - newMinX) / origW
                        case .top, .bottom:
                            scale = (newMaxY - newMinY) / origH
                        default:
                            scale = max((newMaxX - newMinX) / origW, (newMaxY - newMinY) / origH)
                        }
                        scale = max(scale, 10 / min(origW, origH))
                        let w = origW * scale
                        let h = origH * scale
                        let centerX = (origMinX + origMaxX) / 2
                        let centerY = (origMinY + origMaxY) / 2
                        switch annotationResizeHandle {
                        case .topLeft:
                            newMinX = origMaxX - w
                            newMaxX = origMaxX
                            newMinY = origMinY
                            newMaxY = origMinY + h
                        case .topRight:
                            newMinX = origMinX
                            newMaxX = origMinX + w
                            newMinY = origMinY
                            newMaxY = origMinY + h
                        case .bottomLeft:
                            newMinX = origMaxX - w
                            newMaxX = origMaxX
                            newMinY = origMaxY - h
                            newMaxY = origMaxY
                        case .bottomRight:
                            newMinX = origMinX
                            newMaxX = origMinX + w
                            newMinY = origMaxY - h
                            newMaxY = origMaxY
                        case .top:
                            newMinX = centerX - w / 2
                            newMaxX = centerX + w / 2
                            newMinY = origMinY
                            newMaxY = origMinY + h
                        case .bottom:
                            newMinX = centerX - w / 2
                            newMaxX = centerX + w / 2
                            newMinY = origMaxY - h
                            newMaxY = origMaxY
                        case .left:
                            newMinX = origMaxX - w
                            newMaxX = origMaxX
                            newMinY = centerY - h / 2
                            newMaxY = centerY + h / 2
                        case .right:
                            newMinX = origMinX
                            newMaxX = origMinX + w
                            newMinY = centerY - h / 2
                            newMaxY = centerY + h / 2
                        default:
                            break
                        }
                    } else if shiftHeld {
                        let w = newMaxX - newMinX
                        let h = newMaxY - newMinY
                        let side = max(w, h)
                        switch annotationResizeHandle {
                        case .topLeft:
                            newMinX = newMaxX - side
                            newMaxY = newMinY + side
                        case .topRight:
                            newMaxX = newMinX + side
                            newMaxY = newMinY + side
                        case .bottomLeft:
                            newMinX = newMaxX - side
                            newMinY = newMaxY - side
                        case .bottomRight:
                            newMaxX = newMinX + side
                            newMinY = newMaxY - side
                        default: break
                        }
                    }

                    annotation.startPoint = NSPoint(x: newMinX, y: newMinY)
                    annotation.endPoint = NSPoint(x: newMaxX, y: newMaxY)
                    if annotation.tool == .loupe {
                        // Two-circle loupe: resizing the lens keeps the zoom
                        // (magnification) fixed and re-frames the source so it
                        // still outlines exactly what the lens shows.
                        annotation.syncLoupeSourceToMagnification()
                        annotation.bakedBlurNSImage = nil
                        annotation.bakeLoupe()
                    }
                }
                if annotation.tool == .pixelate { annotation.bakedBlurNSImage = nil }
                cachedCompositedImage = nil
                needsDisplay = true
            } else if isLassoSelecting {
                // Update lasso marquee rectangle
                let x = min(lassoStart.x, canvasPoint.x)
                let y = min(lassoStart.y, canvasPoint.y)
                let w = abs(canvasPoint.x - lassoStart.x)
                let h = abs(canvasPoint.y - lassoStart.y)
                lassoRect = NSRect(x: x, y: y, width: w, height: h)
                needsDisplay = true
            } else if isResizingLoupeSource, let loupe = selectedAnnotation, loupe.tool == .loupe {
                // Resize the source circle by dragging its handle → changes zoom.
                // magnification = lensSize / sourceSize; the source is re-framed to
                // match via syncLoupeSourceToMagnification on the next draw/bake.
                let cx = loupeSourceDragOrig.midX, cy = loupeSourceDragOrig.midY
                let newR = max(6, hypot(canvasPoint.x - cx, canvasPoint.y - cy))
                let lensSize = loupe.loupeLensSquareRect.width
                let mag = max(1.1, min(12, lensSize / (newR * 2)))
                loupe.loupeMagnification = mag
                let newSize = lensSize / mag
                loupe.loupeSourceRect = NSRect(x: cx - newSize / 2, y: cy - newSize / 2,
                                               width: newSize, height: newSize)
                loupe.bakedBlurNSImage = nil
                loupe.bakeLoupe()
                didMoveAnnotation = true
                cachedCompositedImage = nil
                needsDisplay = true
            } else if isDraggingLoupeSource, let loupe = selectedAnnotation, loupe.tool == .loupe {
                // Move the rooted source circle independently; the lens stays put
                // and the connecting line re-adjusts. Magnification is kept, so
                // the source size is unchanged.
                let dx = canvasPoint.x - loupeSourceDragStart.x
                let dy = canvasPoint.y - loupeSourceDragStart.y
                loupe.loupeSourceRect = loupeSourceDragOrig.offsetBy(dx: dx, dy: dy)
                loupe.bakedBlurNSImage = nil
                loupe.bakeLoupe()
                didMoveAnnotation = true
                cachedCompositedImage = nil
                needsDisplay = true
            } else if isDraggingAnnotation, !selectedAnnotations.isEmpty {
                // Snapshot the pre-move state once, on the first actual move, so
                // the drag can be recorded as an undo entry on mouseUp (which also
                // makes "move existing shape" register as an edit).
                if !didMoveAnnotation {
                    preMoveSnapshots = selectedAnnotations.map { ($0, $0.clone()) }
                }
                let rawDx = canvasPoint.x - annotationDragStart.x
                let rawDy = canvasPoint.y - annotationDragStart.y
                // For single selection, apply snap; for multi, just move raw
                let finalDx: CGFloat
                let finalDy: CGFloat
                if selectedAnnotations.count == 1, let annotation = selectedAnnotations.first {
                    let movedRect = annotation.boundingRect.offsetBy(dx: rawDx, dy: rawDy)
                    let snap = snapRectDelta(rect: movedRect, excluding: annotation)
                    finalDx = rawDx + snap.dx
                    finalDy = rawDy + snap.dy
                    annotationDragStart = NSPoint(
                        x: canvasPoint.x + snap.dx, y: canvasPoint.y + snap.dy)
                } else {
                    finalDx = rawDx
                    finalDy = rawDy
                    annotationDragStart = canvasPoint
                }
                for annotation in selectedAnnotations {
                    annotation.move(dx: finalDx, dy: finalDy)
                    if annotation.tool == .loupe {
                        annotation.bakedBlurNSImage = nil
                        annotation.bakeLoupe()
                    }
                }
                didMoveAnnotation = true
                cachedCompositedImage = nil
                needsDisplay = true
            } else if isDraggingSelection {
                let previousRect = selectionRect
                var moved = selectionRect
                moved.origin = NSPoint(x: point.x - dragOffset.x, y: point.y - dragOffset.y)
                selectionRect = boundarySnappedMovedRect(moved, modifiers: event.modifierFlags)
                if selectionIsWindowSnap && selectionRect != previousRect {
                    selectionIsWindowSnap = false
                    snappedWindowID = nil
                    snappedWindowImage = nil
                    rebuildToolbarLayout()
                }
                overlayDelegate?.overlayViewSelectionDidChange(selectionRect)
                updateResolutionBox()
                needsDisplay = true
            } else if isResizingSelection {
                if spaceRepositioning {
                    let dx = point.x - spaceRepositionLast.x
                    let dy = point.y - spaceRepositionLast.y
                    var moved = selectionRect
                    moved.origin.x += dx
                    moved.origin.y += dy
                    selectionRect = boundarySnappedMovedRect(moved, modifiers: event.modifierFlags)
                    spaceRepositionLast = point
                } else {
                    resizeSelection(to: point, modifiers: event.modifierFlags)
                }
                overlayDelegate?.overlayViewSelectionDidChange(selectionRect)
                updateResolutionBox()
                needsDisplay = true
            } else if currentAnnotation != nil {
                if spaceRepositioning {
                    // Space held: reposition the whole shape
                    let dx = canvasPoint.x - spaceRepositionLast.x
                    let dy = canvasPoint.y - spaceRepositionLast.y
                    currentAnnotation!.startPoint.x += dx
                    currentAnnotation!.startPoint.y += dy
                    currentAnnotation!.endPoint.x += dx
                    currentAnnotation!.endPoint.y += dy
                    if let points = currentAnnotation!.points {
                        currentAnnotation!.points = points.map {
                            NSPoint(x: $0.x + dx, y: $0.y + dy)
                        }
                    }
                    spaceRepositionLast = canvasPoint
                } else {
                    let p = event.pressure
                    #if PRESSURE_EMULATION
                    let speed = hypot(event.deltaX, event.deltaY)
                    currentPressure = max(0.2, min(1.0, 1.0 - speed / 40.0))
                    #else
                    currentPressure = p > 0 ? CGFloat(p) : 1.0
                    #endif
                    updateAnnotation(
                        at: canvasPoint, shiftHeld: event.modifierFlags.contains(.shift))
                }
                lastDragPoint = canvasPoint
                needsDisplay = true
            }

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isRecognizingText { return }
        lastMouseUpAt = event.timestamp
        if pendingDoubleClickCopy != nil {
            pendingDoubleClickCopy = nil
            completeDoubleClickCopy()
            return
        }
        spaceRepositioning = false

        // Any drag that used boundary snap is ending — clear its guide lines.
        boundarySnapGuideX = nil
        boundarySnapGuideY = nil

        // Clean up long-press timer
        longPressTimer?.invalidate()
        longPressTimer = nil
        longPressTriggered = false

        // Finish remote selection resize — final sync + transfer focus to the primary
        if isResizingRemoteSelection {
            isResizingRemoteSelection = false
            remoteResizeHandle = .none
            overlayDelegate?.overlayViewRemoteSelectionDidFinish(remoteSelectionFullRect)
            return
        }

        // Crop commit
        if isCropDragging {
            isCropDragging = false
            let rect = cropDragRect
            cropDragRect = .zero
            if rect.width > 4 && rect.height > 4 {
                commitCrop(viewRect: rect)
            }
            needsDisplay = true
            return
        }

        if isResizingTextBox {
            isResizingTextBox = false
            return
        }
        if isRotatingAnnotation {
            isRotatingAnnotation = false
            commitAnnotationManipulationUndo()
            cachedAnnotationLayerExcludingSelected = nil
            cachedAnnotationLayer = nil
            NSCursor.openHand.set()
            needsDisplay = true
            return
        }
        if isDraggingLoupeSource || isResizingLoupeSource {
            let wasResize = isResizingLoupeSource
            isDraggingLoupeSource = false
            isResizingLoupeSource = false
            commitAnnotationManipulationUndo()
            cachedAnnotationLayerExcludingSelected = nil
            cachedAnnotationLayer = nil
            if let ann = selectedAnnotation, ann.tool == .loupe {
                ann.bakedBlurNSImage = nil
                ann.bakeLoupe()
                if wasResize {
                    // Reflect the new zoom in the options row slider/label.
                    toolOptionsRowView?.rebuild(forAnnotation: ann)
                }
            }
            cachedCompositedImage = nil
            NSCursor.openHand.set()
            needsDisplay = true
            return
        }
        if isResizingAnnotation {
            isResizingAnnotation = false
            commitAnnotationManipulationUndo()
            cachedAnnotationLayerExcludingSelected = nil
            cachedAnnotationLayer = nil
            annotationResizeHandle = .none
            if let ann = selectedAnnotation {
                if ann.tool == .loupe { ann.bakeLoupe() }
                if ann.tool == .pixelate { ann.bakedBlurNSImage = nil; ann.bakePixelate() }
                if ann.tool == .stamp && !ann.isCaptureStamp {
                    // Remember the size so the next stamp is placed to match.
                    setActiveStampSize(max(ann.boundingRect.width, ann.boundingRect.height))
                }
                toolOptionsRowView?.rebuild(forAnnotation: ann)
            }
            NSCursor.openHand.set()
            needsDisplay = true
            return
        }
        lastDragPoint = nil
        switch state {
        case .selecting:
            finishSelection()

        case .selected:
            if isLassoSelecting {
                isLassoSelecting = false
                // Select all annotations whose bounding rect intersects the lasso
                if lassoRect.width > 2 && lassoRect.height > 2 {
                    let selected = annotations.filter { $0.isMovable && $0.boundingRect.intersects(lassoRect) }
                    if !selected.isEmpty {
                        selectedAnnotations = selected
                    }
                }
                lassoRect = .zero
                needsDisplay = true
            } else if isDraggingAnnotation {
                // Deferred ctrl+click deselect: only remove the annotation if
                // the user didn't drag (i.e. it was a click, not a move).
                if let pending = shiftClickPendingDeselect {
                    shiftClickPendingDeselect = nil
                    if !didMoveAnnotation {
                        if let idx = selectedAnnotations.firstIndex(where: { $0 === pending }) {
                            selectedAnnotations.remove(at: idx)
                        }
                    }
                }
                // Record the move as an undo entry (and an edit) if anything
                // actually moved. Each dragged annotation gets its own entry.
                commitAnnotationManipulationUndo()
                isDraggingAnnotation = false
                didMoveAnnotation = false
                cachedAnnotationLayerExcludingSelected = nil
                cachedAnnotationLayer = nil
                snapGuideX = nil
                snapGuideY = nil
                NSCursor.openHand.set()
                for ann in selectedAnnotations {
                    if ann.tool == .loupe { ann.bakeLoupe() }
                    if ann.tool == .pixelate { ann.bakedBlurNSImage = nil; ann.bakePixelate() }
                }
                // Auto-expand canvas if annotation was dragged outside bounds (editor mode)
                expandCanvasToFitAnnotations()
                needsDisplay = true
            } else if isDraggingSelection {
                isDraggingSelection = false
                updateCursorForPoint(convert(event.locationInWindow, from: nil))
                needsDisplay = true
            } else if isResizingSelection {
                isResizingSelection = false
                resizeHandle = .none
                boundarySnapGuideX = nil
                boundarySnapGuideY = nil
                if let win = window {
                    updateCursorForPoint(convert(win.mouseLocationOutsideOfEventStream, from: nil))
                }
                needsDisplay = true
            } else if let annotation = currentAnnotation {
                finishAnnotation(annotation)
            }

        default:
            break
        }
    }

    /// Handle the "double-click to copy" feature. Called from `mouseDown` when the setting
    /// is enabled and `state == .selected`. Returns true when the event was consumed.
    ///
    /// On the first click we snapshot the undo-stack depth. On the second click (clickCount >= 2)
    /// inside the selection we rewind the stack to that snapshot — removing any annotation the
    /// first click finished — cancel any in-progress drawing, then trigger confirm.
    private func handleDoubleClickToCopy(event: NSEvent, at point: NSPoint) -> Bool {
        // A double-click landing on an existing text annotation should never
        // "copy" — it means "edit that text" (issue #287). Return false so the
        // downstream edit paths (text-tool inline / select-tool handler) run.
        // For tools that don't route into text editing (e.g. crop, colorSampler)
        // this simply suppresses the accidental copy, which is the safe outcome.
        //
        // Only while NOT already editing: when a text field is open, the
        // in-editor double-click-to-copy path (deadline logic below) owns this
        // gesture, and another committed text box happening to sit under the
        // click must not hijack it.
        if !textEditor.isEditing {
            let hitText = annotations.reversed().contains(where: {
                $0.tool == .text && $0.hitTest(point: point)
            }) || (selectedAnnotation?.tool == .text && selectedAnnotation?.hitTest(point: point) == true)
            if hitText {
                textToolDoubleClickCopyDeadline = 0
                return false
            }
        }

        if textEditor.isEditing {
            guard hasPendingTextToolDoubleClickCopy(for: event) else { return false }
        }

        if event.clickCount >= 2 {
            if textEditor.isEditing {
                commitTextFieldIfNeeded()
                doubleClickUndoBaseline = undoStack.count
            }
            guard pointIsInSelection(point) else {
                // Outside selection: no drawing occurred — just confirm.
                doubleClickUndoBaseline = nil
                textToolDoubleClickCopyDeadline = 0
                overlayDelegate?.overlayViewDidConfirm()
                return true
            }
            // Cancel any in-progress annotation from this second click, and
            // copy on mouse-up unless the pointer moves first (a drag).
            currentAnnotation = nil
            pendingDoubleClickCopy = (event, point)
            return true
        }

        // clickCount == 1: record the baseline so the next click (if it doubles up)
        // knows how far to rewind. Only record when the click could plausibly create
        // an annotation (inside selection, drawing tool). Otherwise leave it nil so
        // a double-click outside still works without an unrelated baseline.
        if pointIsInSelection(point) {
            doubleClickUndoBaseline = undoStack.count
            let hitText = annotations.reversed().contains(where: {
                $0.tool == .text && $0.hitTest(point: point)
            })
            textToolDoubleClickCopyDeadline =
                currentTool == .text && !hitText
                ? event.timestamp + NSEvent.doubleClickInterval + 0.05
                : 0
        } else {
            doubleClickUndoBaseline = nil
            textToolDoubleClickCopyDeadline = 0
        }
        return false
    }

    /// The second click ended without moving: rewind what the first click
    /// drew and copy.
    private func completeDoubleClickCopy() {
        // Rewind the undo stack to the baseline captured on the first click,
        // popping the annotation(s) the first click finished.
        if let baseline = doubleClickUndoBaseline {
            while undoStack.count > baseline { undo() }
        }
        doubleClickUndoBaseline = nil
        textToolDoubleClickCopyDeadline = 0
        // Clear caches so the confirm renders without the popped annotations.
        cachedCompositedImage = nil
        cachedAnnotationLayer = nil
        overlayDelegate?.overlayViewDidConfirm()
    }

    /// The second click moved: replay it as an ordinary single click so the
    /// current tool starts drawing at the press point.
    private func convertPendingDoubleClickToDrag(_ pending: (event: NSEvent, point: NSPoint)) {
        pendingDoubleClickCopy = nil
        textToolDoubleClickCopyDeadline = 0
        let down = pending.event
        guard let single = NSEvent.mouseEvent(
            with: .leftMouseDown, location: down.locationInWindow, modifierFlags: down.modifierFlags,
            timestamp: down.timestamp, windowNumber: down.windowNumber, context: nil,
            eventNumber: down.eventNumber, clickCount: 1, pressure: down.pressure) else { return }
        mouseDown(with: single)
    }

    private var isDoubleClickToCopyEnabled: Bool {
        UserDefaults.standard.object(forKey: "doubleClickToCopy") as? Bool ?? true
    }

    private func hasPendingTextToolDoubleClickCopy(for event: NSEvent) -> Bool {
        event.type == .leftMouseDown
            && event.clickCount >= 2
            && event.timestamp <= textToolDoubleClickCopyDeadline
    }

    private func shouldRouteTextEditorDoubleClickToCopy(event: NSEvent, at point: NSPoint) -> Bool {
        guard state == .selected,
              isDoubleClickToCopyEnabled,
              hasPendingTextToolDoubleClickCopy(for: event),
              let sv = textEditor.scrollView,
              sv.frame.contains(point)
        else { return false }
        return true
    }

    private func finishSelection() {
        let opensEditor = UserDefaults.standard.bool(forKey: "openEditorAfterSelection")
            && !autoEnterRecordingMode && !autoOCRMode && !autoTranslateOverlayMode
            && !autoQuickSaveMode && !autoScrollCaptureMode && !autoConfirmMode
        if selectionRect.width > 5 || selectionRect.height > 5 {
            // Real drag — use drawn rect as-is
            state = .selected
            applyPreSelectionLockAfterSelection()
            if !hasPendingSelectionAction && !opensEditor { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        } else if snapMode != .off, let snapRect = hoveredSnapRect, !snapRect.isEmpty {
            // Click (no drag) with snap on — select the hovered target.
            selectionRect = snapRect
            selectionIsWindowSnap = snapMode == .window
            snappedWindowID = selectionIsWindowSnap ? hoveredSnapWindowID : nil
            // Only whole-window snaps use the independent capture that preserves
            // transparent corners. Element snaps are ordinary screen crops.
            if selectionIsWindowSnap, let wid = hoveredSnapWindowID, let screen = window?.screen {
                Task {
                    if let cgImage = await ScreenCaptureManager.captureWindow(windowID: wid, screen: screen) {
                        self.snappedWindowImage = NSImage(cgImage: cgImage,
                            size: NSSize(width: CGFloat(cgImage.width) / screen.backingScaleFactor,
                                         height: CGFloat(cgImage.height) / screen.backingScaleFactor))
                        self.needsDisplay = true
                    }
                }
            }
            state = .selected
            if !hasPendingSelectionAction && !opensEditor { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        } else {
            // Click (no drag), snap off — expand to full screen
            selectionRect = bounds
            state = .selected
            if !hasPendingSelectionAction && !opensEditor { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        }
        hoveredSnapRect = nil
        // Update cursor to match the selected tool (replaces resize cursor from dragging)
        if let win = window {
            let point = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            updateCursorForPoint(point)
        }
        runPendingSelectionActions()
        if opensEditor {
            overlayDelegate?.overlayViewDidRequestDetach()
        }
        needsDisplay = true
    }

    /// True while the capture entry point (OCR, Quick Capture, Scroll Capture,
    /// Add Capture) will act on the selection itself, so the toolbars stay hidden.
    private var hasPendingSelectionAction: Bool {
        autoOCRMode || autoQuickSaveMode || autoScrollCaptureMode || autoConfirmMode
    }

    /// Run the one-shot action the capture entry point asked for. Every way of
    /// completing a selection (drag, click, right-click anchor, F, R) must call
    /// this, or e.g. Capture OCR leaves a selection with no toolbar and no OCR.
    private func runPendingSelectionActions() {
        // Auto-enter recording mode if triggered from "Record Screen"
        if autoEnterRecordingMode {
            autoEnterRecordingMode = false
            overlayDelegate?.overlayViewDidRequestEnterRecordingMode()
        }
        // Auto-trigger OCR if triggered from "Capture OCR & QR"
        if autoOCRMode {
            autoOCRMode = false
            overlayDelegate?.overlayViewDidRequestOCR()
        }
        // Auto-trigger OCR + translate + in-place overlay (macshot://ocr-translate).
        // Unlike OCR, this keeps the overlay open so the translated result can be
        // reviewed/edited before saving. Toolbars stay visible (not suppressed above).
        if autoTranslateOverlayMode {
            autoTranslateOverlayMode = false
            let lang = autoTranslateOverlayLang ?? TranslationService.targetLanguage
            autoTranslateOverlayLang = nil
            // Mirror the interactive Translate tool's state so the toolbar button
            // shows as active and the language picker re-translates on change.
            translateEnabled = true
            performTranslate(targetLang: lang)
        }
        // Auto-trigger quick save if triggered from "Quick Capture"
        if autoQuickSaveMode {
            autoQuickSaveMode = false
            overlayDelegate?.overlayViewDidRequestQuickSave()
        }
        // Auto-trigger scroll capture if triggered from "Scroll Capture"
        if autoScrollCaptureMode {
            autoScrollCaptureMode = false
            overlayDelegate?.overlayViewDidRequestScrollCapture(rect: selectionRect)
        }
        // Auto-confirm for "Add Capture" — just confirm selection, no save/copy
        if autoConfirmMode {
            autoConfirmMode = false
            overlayDelegate?.overlayViewDidConfirm()
        }
    }

    /// Spinner centered on the selection while `isRecognizingText` is set.
    private func updateRecognitionIndicator() {
        guard isRecognizingText else {
            recognitionIndicator?.removeFromSuperview()
            recognitionIndicator = nil
            return
        }
        let side: CGFloat = 56
        let container = recognitionIndicator ?? {
            let view = NSView(frame: NSRect(x: 0, y: 0, width: side, height: side))
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.85).cgColor
            view.layer?.cornerRadius = 12
            view.appearance = NSAppearance(named: .darkAqua)
            let spinner = NSProgressIndicator(frame: NSRect(x: 12, y: 12, width: 32, height: 32))
            spinner.style = .spinning
            spinner.controlSize = .regular
            spinner.isIndeterminate = true
            spinner.startAnimation(nil)
            view.addSubview(spinner)
            addSubview(view)
            recognitionIndicator = view
            return view
        }()
        let area = selectionRect.width >= side && selectionRect.height >= side ? selectionRect : bounds
        container.setFrameOrigin(NSPoint(x: (area.midX - side / 2).rounded(),
                                         y: (area.midY - side / 2).rounded()))
    }

    private func applyPreSelectionLockAfterSelection() {
        switch activePreSelectionPreset {
        case .ratio(let aspect):
            lockedAspect = aspect > 0 ? aspect : nil
        case .freeform, .resolution:
            lockedAspect = nil
        }
    }

    /// Update `selectionRect` from the anchor at `selectionStart` to the
    /// current cursor point. Honors Shift (constrain to square) and Space
    /// (reposition anchor). Shared between drag-to-select (mouseDragged)
    /// and right-click-anchored select (mouseMoved) so both flows produce
    /// identical geometry.
    private func updateSelectionRect(to point: NSPoint, shiftHeld: Bool,
                                     modifiers: NSEvent.ModifierFlags = []) {
        var point = point
        if spaceRepositioning {
            let dx = point.x - spaceRepositionLast.x
            let dy = point.y - spaceRepositionLast.y
            selectionStart.x += dx
            selectionStart.y += dy
            spaceRepositionLast = point
        }

        if case .resolution(let pxW, let pxH) = activePreSelectionPreset {
            selectionRect = fixedPreSelectionRect(centeredAt: point, pxW: pxW, pxH: pxH)
            overlayDelegate?.overlayViewSelectionDidChange(selectionRect)
            needsDisplay = true
            return
        }

        // Boundary snap the MOVING corner (the cursor) to nearby image edges.
        // Skipped for freeform-constrained drags (aspect/shift) so the constraint
        // stays exact, and bypassed with Option. The anchor edge stays put.
        // While repositioning with Space the whole rect translates rigidly, so we
        // snap the WHOLE moved rect below instead of just the cursor corner.
        if !spaceRepositioning, boundarySnapEnabled, !modifiers.contains(.option), let index = boundarySnapIndex,
           activePreSelectionRatio == nil, !shiftHeld {
            point = snapMovingPoint(point, anchor: selectionStart, index: index)
        } else if !spaceRepositioning, boundarySnapGuideX != nil || boundarySnapGuideY != nil {
            boundarySnapGuideX = nil
            boundarySnapGuideY = nil
        }

        let rawW = abs(point.x - selectionStart.x)
        let rawH = abs(point.y - selectionStart.y)
        var w = max(1, rawW)
        var h = max(1, rawH)
        if let aspect = activePreSelectionRatio, aspect > 0 {
            if rawW / max(rawH, 1) > aspect {
                w = max(1, rawH * aspect)
                h = max(1, rawH)
            } else {
                w = max(1, rawW)
                h = max(1, rawW / aspect)
            }
        } else if shiftHeld {
            let side = max(1, min(rawW, rawH))
            w = side
            h = side
        }

        let x = selectionStart.x < point.x ? selectionStart.x : selectionStart.x - w
        let y = selectionStart.y < point.y ? selectionStart.y : selectionStart.y - h
        var rect = NSRect(x: x, y: y, width: w, height: h)
        // Space reposition: the rect is moving rigidly, so snap the whole rect to
        // nearby image edges. The snap is applied only to the displayed rect, NOT
        // baked back into selectionStart — the logical anchor stays unsnapped so
        // the rect releases cleanly once the cursor moves past the snap radius.
        if spaceRepositioning {
            rect = boundarySnappedMovedRect(rect, modifiers: modifiers)
        }
        selectionRect = rect
        overlayDelegate?.overlayViewSelectionDidChange(selectionRect)
        needsDisplay = true
    }

    private func fixedPreSelectionRect(centeredAt point: NSPoint, pxW: Int, pxH: Int) -> NSRect {
        let scale = window?.backingScaleFactor ?? 2.0
        var w = CGFloat(max(1, pxW)) / scale
        var h = CGFloat(max(1, pxH)) / scale

        if w > bounds.width || h > bounds.height {
            let s = min(bounds.width / w, bounds.height / h)
            w *= s
            h *= s
        }

        var x = point.x - w / 2
        var y = point.y - h / 2
        x = max(bounds.minX, min(x, bounds.maxX - w))
        y = max(bounds.minY, min(y, bounds.maxY - h))
        return NSRect(x: x, y: y, width: w, height: h)
    }

    /// mouseMoved entry point when the right-click-anchored mode is active.
    /// Kept separate from the drag path so cross-screen tracking and other
    /// mouseDragged-only features don't get accidentally invoked.
    private func updateAnchoredSelection(to point: NSPoint, event: NSEvent) {
        updateSelectionRect(to: point, shiftHeld: event.modifierFlags.contains(.shift), modifiers: event.modifierFlags)
    }

    /// Commit an anchored selection — matches the branch in mouseUp that
    /// fires after a drag-to-select, so the same snap-to-window /
    /// fallback-to-fullscreen logic applies when the user confirms with a
    /// tiny (no-move) rectangle.
    private func commitAnchoredSelection() {
        isAnchoredSelecting = false
        if selectionRect.width > 5 || selectionRect.height > 5 {
            state = .selected
            applyPreSelectionLockAfterSelection()
            if !hasPendingSelectionAction { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        } else if snapMode != .off, let snapRect = hoveredSnapRect, !snapRect.isEmpty {
            selectionRect = snapRect
            selectionIsWindowSnap = snapMode == .window
            snappedWindowID = selectionIsWindowSnap ? hoveredSnapWindowID : nil
            if selectionIsWindowSnap, let wid = hoveredSnapWindowID, let screen = window?.screen {
                Task {
                    if let cgImage = await ScreenCaptureManager.captureWindow(windowID: wid, screen: screen) {
                        self.snappedWindowImage = NSImage(
                            cgImage: cgImage,
                            size: NSSize(
                                width: CGFloat(cgImage.width) / screen.backingScaleFactor,
                                height: CGFloat(cgImage.height) / screen.backingScaleFactor))
                        self.needsDisplay = true
                    }
                }
            }
            state = .selected
            if !hasPendingSelectionAction { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        } else {
            selectionRect = bounds
            state = .selected
            if !hasPendingSelectionAction { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        }
        hoveredSnapRect = nil
        if let win = window {
            updateCursorForPoint(convert(win.mouseLocationOutsideOfEventStream, from: nil))
        }
        runPendingSelectionActions()
        needsDisplay = true
    }

    /// Cancel anchored-selection mode (ESC). Resets back to idle without
    /// leaving a tiny selection behind.
    private func cancelAnchoredSelection() {
        guard isAnchoredSelecting else { return }
        isAnchoredSelecting = false
        selectionRect = .zero
        state = .idle
        overlayDelegate?.overlayViewSelectionDidChange(.zero)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        if isRecognizingText { return }
        let point = convert(event.locationInWindow, from: nil)

        // Text Fill/Outline color picking handled by ToolOptionsRowView

        // Toolbar right-clicks handled by ToolbarButtonView.onRightClick → handleToolbarButtonRightClick

        // Anchored selection toggle: right-click in idle starts no-hold
        // tracking from that point; a second right-click while tracking
        // commits. Left-click during tracking also commits (handled in
        // mouseDown). ESC cancels. Locked during recording and editor mode.
        if isAnchoredSelecting {
            updateSelectionRect(to: point, shiftHeld: event.modifierFlags.contains(.shift), modifiers: event.modifierFlags)
            commitAnchoredSelection()
            return
        }
        if state == .idle && shouldAllowNewSelection() {
            selectionStart = point
            selectionRect = NSRect(origin: point, size: .zero)
            state = .selecting
            isAnchoredSelecting = true
            overlayDelegate?.overlayViewDidBeginSelection()
            needsDisplay = true
            return
        }

        // Right-click on a line/arrow/measure: add anchor point.
        // Auto-selects the annotation if it isn't selected yet.
        if state == .selected {
            let canvasPoint = viewToCanvas(point)
            // Check already-selected annotation first
            if let ann = selectedAnnotation,
                (ann.tool == .arrow || ann.tool == .line || ann.tool == .measure),
                ann.hitTest(point: canvasPoint)
            {
                addAnchorPoint(to: ann, at: canvasPoint)
                cachedCompositedImage = nil
                needsDisplay = true
                return
            }
            // Check any unselected line/arrow/measure under the cursor
            if let ann = annotations.reversed().first(where: {
                ($0.tool == .arrow || $0.tool == .line || $0.tool == .measure)
                && $0.hitTest(point: canvasPoint)
            }) {
                selectedAnnotation = ann
                addAnchorPoint(to: ann, at: canvasPoint)
                cachedCompositedImage = nil
                needsDisplay = true
                return
            }
        }

        if state == .selected && currentTool == .colorSampler && !startsInSelectionMoveMode {
            // Right-click with color sampler: copy hex to clipboard
            if let result = sampleCanvasColor(at: viewToCanvas(point)) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.hex, forType: .string)
                ColorCopyToastController.show(color: result.color, text: result.hex)
            }
            return
        }

        if state == .selected && pointIsInSelection(point) {
            // Show radial color wheel
            colorWheel.show(at: point)

            colorWheel.hoveredIndex = -1
            needsDisplay = true
            return
        }
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isRecognizingText { return }
        if colorWheel.isVisible {
            let point = convert(event.locationInWindow, from: nil)
            colorWheel.updateHover(at: point)
            needsDisplay = true
            return
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        if isRecognizingText { return }
        if colorWheel.isVisible && !colorWheel.isSticky {
            if colorWheel.hoveredColor != nil {
                // User dragged to a color — pick it and dismiss
                currentColor = colorWheel.hoveredColor!
                applyColorToTextIfEditing()
                applyColorToSelectedAnnotation()
                rebuildToolbarLayout()
                colorWheel.dismiss()
            } else {
                // User released without dragging — enter sticky mode
                // so they can click a color (iPad/Sidecar/accessibility)
                colorWheel.isSticky = true
            }
            needsDisplay = true
            return
        }
    }

    // MARK: - Zoom (scroll wheel + trackpad pinch)

    private var editorZoomRedrawTimer: Timer?

    /// Perform cursor-centered zoom on the enclosing scroll view.
    /// Uses NSScrollView's own setMagnification(_:centeredAt:) which handles all the
    /// coordinate math correctly, but we disable allowsMagnification so it doesn't
    /// apply its own elastic physics on top.
    // Animated zoom state for smooth mouse wheel zooming
    private var editorZoomTarget: CGFloat = 1.0
    private var editorZoomAnimTimer: Timer?
    private var editorZoomCursorDoc: NSPoint = .zero

    func editorZoom(by factor: CGFloat, cursorInWindow: NSPoint, animated: Bool = false) {
        guard let sv = enclosingScrollView else { return }

        if animated {
            // Accumulate target and animate toward it
            if editorZoomAnimTimer == nil {
                editorZoomTarget = sv.magnification
            }
            editorZoomTarget = max(sv.minMagnification, min(sv.maxMagnification, editorZoomTarget * factor))
            editorZoomCursorDoc = convert(cursorInWindow, from: nil)

            if editorZoomAnimTimer == nil {
                editorZoomAnimTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                    guard let self = self, let sv = self.enclosingScrollView else {
                        timer.invalidate()
                        return
                    }
                    let current = sv.magnification
                    let target = self.editorZoomTarget
                    let diff = target - current
                    if abs(diff) < 0.001 {
                        sv.setMagnification(target, centeredAt: self.editorZoomCursorDoc)
                        timer.invalidate()
                        self.editorZoomAnimTimer = nil
                        self.needsDisplay = true
                        if let topBar = sv.superview?.subviews.compactMap({ $0 as? EditorTopBarView }).first {
                            topBar.updateZoom(target)
                        }
                        return
                    }
                    // Ease toward target: move 25% of remaining distance per frame
                    let next = current + diff * 0.25
                    sv.setMagnification(next, centeredAt: self.editorZoomCursorDoc)
                    if let topBar = sv.superview?.subviews.compactMap({ $0 as? EditorTopBarView }).first {
                        topBar.updateZoom(next)
                    }
                }
            }
            return
        }

        let oldMag = sv.magnification
        let newMag = max(sv.minMagnification, min(sv.maxMagnification, oldMag * factor))
        guard newMag != oldMag else { return }

        // Convert cursor from window coords to document view (unscaled) coords
        let cursorInDoc = convert(cursorInWindow, from: nil)
        sv.setMagnification(newMag, centeredAt: cursorInDoc)

        // During active zooming, let the GPU-scaled layer handle the visual — it's instant.
        // Debounce the full-resolution redraw to when zooming stops (150ms idle).
        editorZoomRedrawTimer?.invalidate()
        editorZoomRedrawTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            self?.needsDisplay = true
        }

        if let topBar = sv.superview?.subviews.compactMap({ $0 as? EditorTopBarView }).first {
            topBar.updateZoom(newMag)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // Editor mode: all scroll handling is done by CenteringClipView.
        // The capture overlay no longer zooms/pans on scroll.
        if isInsideScrollView {
            enclosingScrollView?.scrollWheel(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        // Editor mode pinch-zooms via the scroll view; the capture overlay
        // does not respond to pinch.
        if isInsideScrollView {
            editorZoom(by: 1.0 + event.magnification, cursorInWindow: event.locationInWindow)
        }
    }

    // MARK: - Middle Mouse (toggle move mode)

    override func otherMouseDown(with event: NSEvent) {
        // Middle mouse: no action (previously toggled select tool)
    }

    // MARK: - Selection Resizing

    private func resizeSelection(to point: NSPoint, modifiers: NSEvent.ModifierFlags = []) {
        let minSize: CGFloat = 10
        let r = selectionRect
        var newRect = r

        switch resizeHandle {
        case .topLeft:
            let newX = min(point.x, r.maxX - minSize)
            let newMaxY = max(point.y, r.minY + minSize)
            newRect = NSRect(x: newX, y: r.minY, width: r.maxX - newX, height: newMaxY - r.minY)
        case .topRight:
            let newMaxX = max(point.x, r.minX + minSize)
            let newMaxY = max(point.y, r.minY + minSize)
            newRect = NSRect(
                x: r.minX, y: r.minY, width: newMaxX - r.minX, height: newMaxY - r.minY)
        case .bottomLeft:
            let newX = min(point.x, r.maxX - minSize)
            let newY = min(point.y, r.maxY - minSize)
            newRect = NSRect(x: newX, y: newY, width: r.maxX - newX, height: r.maxY - newY)
        case .bottomRight:
            let newMaxX = max(point.x, r.minX + minSize)
            let newY = min(point.y, r.maxY - minSize)
            newRect = NSRect(x: r.minX, y: newY, width: newMaxX - r.minX, height: r.maxY - newY)
        case .top:
            let newMaxY = max(point.y, r.minY + minSize)
            newRect = NSRect(x: r.minX, y: r.minY, width: r.width, height: newMaxY - r.minY)
        case .bottom:
            let newY = min(point.y, r.maxY - minSize)
            newRect = NSRect(x: r.minX, y: newY, width: r.width, height: r.maxY - newY)
        case .left:
            let newX = min(point.x, r.maxX - minSize)
            newRect = NSRect(x: newX, y: r.minY, width: r.maxX - newX, height: r.height)
        case .right:
            let newMaxX = max(point.x, r.minX + minSize)
            newRect = NSRect(x: r.minX, y: r.minY, width: newMaxX - r.minX, height: r.height)
        default:
            break
        }

        // Boundary snap (before aspect, so the locked ratio is preserved): snap
        // the dragged edge(s) to nearby strong image edges. Option bypasses.
        if boundarySnapEnabled, !modifiers.contains(.option), let index = boundarySnapIndex {
            newRect = applyBoundarySnap(to: newRect, handle: resizeHandle, minSize: minSize, index: index)
        } else if boundarySnapGuideX != nil || boundarySnapGuideY != nil {
            boundarySnapGuideX = nil
            boundarySnapGuideY = nil
        }

        if let aspect = lockedAspect, aspect > 0 {
            newRect = constrainToAspect(newRect, aspect: aspect, handle: resizeHandle, minSize: minSize)
        }

        selectionRect = newRect
    }

    /// Snap the dragged edge(s) of `rect` to nearby strong image boundaries.
    /// Each handle drives one or two edges; only those are snapped. Updates the
    /// snap-guide feedback coordinates.
    private func applyBoundarySnap(to rect: NSRect, handle: ResizeHandle, minSize: CGFloat,
                                   index: BoundarySnapIndex) -> NSRect {
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        var guideX: CGFloat?
        var guideY: CGFloat?
        let radius = boundarySnapRadiusPoints

        // Which edges does this handle move?
        let movesLeft = handle == .left || handle == .topLeft || handle == .bottomLeft
        let movesRight = handle == .right || handle == .topRight || handle == .bottomRight
        let movesTop = handle == .top || handle == .topLeft || handle == .topRight
        let movesBottom = handle == .bottom || handle == .bottomLeft || handle == .bottomRight

        if movesLeft, let hit = index.nearestVertical(toViewX: minX, yMinView: minY, yMaxView: maxY, radiusPoints: radius) {
            if hit.viewPosition <= maxX - minSize { minX = hit.viewPosition; guideX = hit.viewPosition }
        }
        if movesRight, let hit = index.nearestVertical(toViewX: maxX, yMinView: minY, yMaxView: maxY, radiusPoints: radius) {
            if hit.viewPosition >= minX + minSize { maxX = hit.viewPosition; guideX = hit.viewPosition }
        }
        if movesBottom, let hit = index.nearestHorizontal(toViewY: minY, xMinView: minX, xMaxView: maxX, radiusPoints: radius) {
            if hit.viewPosition <= maxY - minSize { minY = hit.viewPosition; guideY = hit.viewPosition }
        }
        if movesTop, let hit = index.nearestHorizontal(toViewY: maxY, xMinView: minX, xMaxView: maxX, radiusPoints: radius) {
            if hit.viewPosition >= minY + minSize { maxY = hit.viewPosition; guideY = hit.viewPosition }
        }

        boundarySnapGuideX = guideX
        boundarySnapGuideY = guideY
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Snap a whole rect being MOVED (not resized) to nearby image edges. Unlike
    /// resize snapping, the rect size is fixed: we translate it so an edge lands
    /// on a boundary. Both left/right edges are candidates on X (and top/bottom on
    /// Y); the nearer snap wins per axis. Returns the translated rect and updates
    /// the snap-guide feedback. Returns the rect unchanged when snapping is off /
    /// Option is held / no index is built.
    func boundarySnappedMovedRect(_ rect: NSRect, modifiers: NSEvent.ModifierFlags) -> NSRect {
        guard boundarySnapEnabled, !modifiers.contains(.option), let index = boundarySnapIndex else {
            if boundarySnapGuideX != nil || boundarySnapGuideY != nil {
                boundarySnapGuideX = nil
                boundarySnapGuideY = nil
            }
            return rect
        }
        let radius = boundarySnapRadiusPoints
        var dx: CGFloat = 0
        var guideX: CGFloat?
        // X axis: try snapping the left edge and the right edge; take the smaller
        // shift so the closer boundary wins.
        var bestX: CGFloat = .greatestFiniteMagnitude
        if let hit = index.nearestVertical(toViewX: rect.minX, yMinView: rect.minY, yMaxView: rect.maxY, radiusPoints: radius) {
            let shift = hit.viewPosition - rect.minX
            if abs(shift) < abs(bestX) { bestX = shift; guideX = hit.viewPosition }
        }
        if let hit = index.nearestVertical(toViewX: rect.maxX, yMinView: rect.minY, yMaxView: rect.maxY, radiusPoints: radius) {
            let shift = hit.viewPosition - rect.maxX
            if abs(shift) < abs(bestX) { bestX = shift; guideX = hit.viewPosition }
        }
        if bestX != .greatestFiniteMagnitude { dx = bestX }

        var dy: CGFloat = 0
        var guideY: CGFloat?
        var bestY: CGFloat = .greatestFiniteMagnitude
        if let hit = index.nearestHorizontal(toViewY: rect.minY, xMinView: rect.minX, xMaxView: rect.maxX, radiusPoints: radius) {
            let shift = hit.viewPosition - rect.minY
            if abs(shift) < abs(bestY) { bestY = shift; guideY = hit.viewPosition }
        }
        if let hit = index.nearestHorizontal(toViewY: rect.maxY, xMinView: rect.minX, xMaxView: rect.maxX, radiusPoints: radius) {
            let shift = hit.viewPosition - rect.maxY
            if abs(shift) < abs(bestY) { bestY = shift; guideY = hit.viewPosition }
        }
        if bestY != .greatestFiniteMagnitude { dy = bestY }

        boundarySnapGuideX = guideX
        boundarySnapGuideY = guideY
        return rect.offsetBy(dx: dx, dy: dy)
    }

    /// Snap the moving corner of an in-progress rubber-band selection to nearby
    /// image edges (the anchor corner stays fixed). Returns the adjusted point
    /// and updates the snap-guide feedback.
    private func snapMovingPoint(_ point: NSPoint, anchor: NSPoint,
                                 index: BoundarySnapIndex) -> NSPoint {
        var p = point
        var guideX: CGFloat?
        var guideY: CGFloat?
        let radius = boundarySnapRadiusPoints
        let yMin = min(anchor.y, point.y), yMax = max(anchor.y, point.y)
        let xMin = min(anchor.x, point.x), xMax = max(anchor.x, point.x)
        if let hit = index.nearestVertical(toViewX: point.x, yMinView: yMin, yMaxView: yMax, radiusPoints: radius) {
            p.x = hit.viewPosition
            guideX = hit.viewPosition
        }
        if let hit = index.nearestHorizontal(toViewY: point.y, xMinView: xMin, xMaxView: xMax, radiusPoints: radius) {
            p.y = hit.viewPosition
            guideY = hit.viewPosition
        }
        boundarySnapGuideX = guideX
        boundarySnapGuideY = guideY
        return p
    }

    /// Refine all four edges of an existing selection in one explicit action.
    /// This deliberately does not consult `boundarySnapEnabled` and does not
    /// alter the drag-time snap radius or behavior.
    private func autoAdjustSelection() {
        guard state == .selected, !isEditorMode, selectionRect.width >= 4,
              selectionRect.height >= 4 else { return }

        guard let index = boundarySnapIndex else {
            guard screenshotImage?.cgImage(
                forProposedRect: nil, context: nil, hints: nil) != nil else {
                showOverlayError(L("Could not analyze selection edges"))
                return
            }
            if !pendingAutoAdjustSelection {
                pendingAutoAdjustSelection = true
                scheduleBoundarySnapIndexBuild()
            }
            showOverlayError(L("Detecting nearby edges…"))
            return
        }

        pendingAutoAdjustSelection = false
        let original = selectionRect.standardized
        let minimumSize: CGFloat = 4
        // Wider than the normal four-point drag snap: a rough selection can
        // intentionally leave substantial padding around the target. Score
        // against the central span so rounded corners and uneven outer padding
        // do not disqualify otherwise continuous element edges.
        let horizontalSearch = min(160, max(48, original.width * 0.30))
        let verticalSearch = min(160, max(48, original.height * 0.30))
        let verticalSpanInset = original.height * 0.15
        let horizontalSpanInset = original.width * 0.15
        let verticalSpanMin = original.minY + verticalSpanInset
        let verticalSpanMax = original.maxY - verticalSpanInset
        let horizontalSpanMin = original.minX + horizontalSpanInset
        let horizontalSpanMax = original.maxX - horizontalSpanInset

        let left = index.nearestVertical(
            toViewX: original.minX,
            yMinView: verticalSpanMin,
            yMaxView: verticalSpanMax,
            radiusPoints: horizontalSearch)
        let right = index.nearestVertical(
            toViewX: original.maxX,
            yMinView: verticalSpanMin,
            yMaxView: verticalSpanMax,
            radiusPoints: horizontalSearch)
        let bottom = index.nearestHorizontal(
            toViewY: original.minY,
            xMinView: horizontalSpanMin,
            xMaxView: horizontalSpanMax,
            radiusPoints: verticalSearch)
        let top = index.nearestHorizontal(
            toViewY: original.maxY,
            xMinView: horizontalSpanMin,
            xMaxView: horizontalSpanMax,
            radiusPoints: verticalSearch)

        let candidateMinX = left?.viewPosition ?? original.minX
        let candidateMaxX = right?.viewPosition ?? original.maxX
        let candidateMinY = bottom?.viewPosition ?? original.minY
        let candidateMaxY = top?.viewPosition ?? original.maxY

        var adjusted = original
        if candidateMaxX - candidateMinX >= minimumSize {
            adjusted.origin.x = candidateMinX
            adjusted.size.width = candidateMaxX - candidateMinX
        }
        if candidateMaxY - candidateMinY >= minimumSize {
            adjusted.origin.y = candidateMinY
            adjusted.size.height = candidateMaxY - candidateMinY
        }

        let changed = abs(adjusted.minX - original.minX) > 0.25
            || abs(adjusted.maxX - original.maxX) > 0.25
            || abs(adjusted.minY - original.minY) > 0.25
            || abs(adjusted.maxY - original.maxY) > 0.25
        guard changed else {
            let foundEdge = left != nil || right != nil || bottom != nil || top != nil
            showOverlayError(foundEdge ? L("Selection is already aligned") : L("No nearby edges found"))
            return
        }

        selectionRect = adjusted
        lockedAspect = nil
        boundarySnapGuideX = nil
        boundarySnapGuideY = nil
        if selectionIsWindowSnap {
            selectionIsWindowSnap = false
            snappedWindowID = nil
            snappedWindowImage = nil
            rebuildToolbarLayout()
        }
        overlayDelegate?.overlayViewSelectionDidChange(selectionRect)
        if webcamSetupPreview != nil { repositionWebcamSetupPreview() }
        refreshResolutionAndToolbarLayout()
        updateCursorForCurrentTool()
        showOverlayError(L("Selection adjusted"))
        needsDisplay = true
    }

    /// Build the boundary-snap edge index for the current screenshot off the
    /// main thread, discarding the result if a newer screenshot arrived.
    private func scheduleBoundarySnapIndexBuild() {
        guard let image = screenshotImage,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }
        let generation = boundarySnapBuildGeneration
        let drawRect = captureDrawRect
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let index = BoundarySnapIndex.build(from: cgImage, drawRect: drawRect)
            DispatchQueue.main.async {
                guard let self, self.boundarySnapBuildGeneration == generation else { return }
                self.boundarySnapIndex = index
                if self.pendingAutoAdjustSelection {
                    self.pendingAutoAdjustSelection = false
                    if index != nil {
                        self.autoAdjustSelection()
                    } else {
                        self.showOverlayError(L("Could not analyze selection edges"))
                    }
                }
            }
        }
    }

    /// Adjust `rect` to the locked `aspect` (w/h), keeping the handle's anchor fixed.
    /// Corner handles keep the opposite corner fixed and drive from the dominant
    /// dimension; edge handles drive the dragged axis and center the other.
    private func constrainToAspect(_ rect: NSRect, aspect: CGFloat, handle: ResizeHandle, minSize: CGFloat) -> NSRect {
        var w = rect.width
        var h = rect.height

        // Derive the dependent dimension from the driven one.
        switch handle {
        case .top, .bottom:           w = h * aspect        // height driven
        case .left, .right:           h = w / aspect        // width driven
        default:                                            // corner: dominant axis
            if w / aspect >= h { h = w / aspect } else { w = h * aspect }
        }

        // Enforce min size as a RATIO-PRESERVING pair (scale both up together).
        if w < minSize || h < minSize {
            let s = max(minSize / w, minSize / h)
            w *= s; h *= s
        }
        // Shrink (ratio-preserved) if larger than the screen.
        if w > bounds.width || h > bounds.height {
            let s = min(bounds.width / w, bounds.height / h)
            w *= s; h *= s
        }

        // Anchor: corner handles keep the OPPOSITE corner fixed; edge handles keep
        // the opposite edge fixed and center the derived dimension.
        var x = rect.minX
        var y = rect.minY
        switch handle {
        case .topLeft:      x = rect.maxX - w; y = rect.minY
        case .topRight:     x = rect.minX;     y = rect.minY
        case .bottomLeft:   x = rect.maxX - w; y = rect.maxY - h
        case .bottomRight:  x = rect.minX;     y = rect.maxY - h
        case .top:          x = rect.midX - w / 2; y = rect.minY
        case .bottom:       x = rect.midX - w / 2; y = rect.maxY - h
        case .left:         x = rect.maxX - w; y = rect.midY - h / 2
        case .right:        x = rect.minX;     y = rect.midY - h / 2
        default: break
        }
        // Clamp POSITION into bounds (size already fits) without distorting ratio.
        x = max(bounds.minX, min(x, bounds.maxX - w))
        y = max(bounds.minY, min(y, bounds.maxY - h))
        return NSRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - Toolbar Actions

    /// Handle right-click on a toolbar button (context menus, popovers).
    private func handleToolbarButtonHover(_ action: ToolbarButtonAction, hovered: Bool, strip: ToolbarStripView?) {
        if isToolbarMoveDragActive { return }
        if hovered {
            let btn = strip?.buttonViews.first { bv in
                // Compare by identity — find the button that triggered the hover
                if case .tool(let t1) = bv.action, case .tool(let t2) = action { return t1 == t2 }
                // For non-tool actions, compare string representation
                return "\(bv.action)" == "\(action)"
            }
            hoveredTooltip = toolbarTooltipText(for: action, base: btn?.tooltipText)
            hoveredTooltipButtonView = btn
        } else {
            hoveredTooltip = nil
            hoveredTooltipButtonView = nil
        }
        needsDisplay = true
    }

    private func toolbarTooltipText(for action: ToolbarButtonAction, base: String?) -> String? {
        guard let base, !base.isEmpty else { return base }
        guard tooltipShortcutDisplayEnabled,
              let shortcut = ToolShortcutManager.tooltipShortcut(for: action)
        else { return base }
        return "\(base) (\(shortcut))"
    }

    private func clearToolbarHoverState(
        suppressUntilMouseMoved: Bool = false,
        clearTooltip: Bool = true,
        clearPressed: Bool = true
    ) {
        if clearTooltip {
            hoveredTooltip = nil
            hoveredTooltipButtonView = nil
        }
        bottomStripView?.clearInteractionState(
            suppressHoverUntilMouseMoved: suppressUntilMouseMoved,
            clearPressed: clearPressed)
        rightStripView?.clearInteractionState(
            suppressHoverUntilMouseMoved: suppressUntilMouseMoved,
            clearPressed: clearPressed)
        needsDisplay = true
    }

    private func showMoveDragTooltip(anchor moveButton: ToolbarButtonView?) {
        hoveredTooltip = L("Release to finish")
        hoveredTooltipButtonView = moveButton
        needsDisplay = true
    }

    private func moveSelectionButtonView() -> ToolbarButtonView? {
        rightStripView?.buttonViews.first {
            if case .moveSelection = $0.action { return true }
            return false
        }
    }

    private func eventMatchesToolShortcut(_ event: NSEvent, action: ToolShortcutManager.Action) -> Bool {
        let modifiers = KeyboardShortcutMatcher.modifiers(in: event)
        guard !modifiers.contains(.command),
              !modifiers.contains(.option),
              !modifiers.contains(.control) else { return false }
        let shortcut = ToolShortcutManager.key(for: action).lowercased()
        return !shortcut.isEmpty && KeyboardShortcutMatcher.toolCharacters(for: event).contains(shortcut)
    }

    private func eventEndsKeyboardMoveSelection(_ event: NSEvent) -> Bool {
        if keyboardMoveSelectionShortcut == " " {
            return event.keyCode == 49
        }
        return !keyboardMoveSelectionShortcut.isEmpty
            && KeyboardShortcutMatcher.toolCharacters(for: event).contains(keyboardMoveSelectionShortcut)
    }

    func canStartKeyboardMoveSelection() -> Bool {
        state == .selected
            && !isEditorMode
            && textEditView == nil
            && !isScrollCapturing
            && !isAnchoredSelecting
            && !isResizingSelection
            && !isDraggingSelection
            && currentAnnotation == nil
            && !isDraggingAnnotation
            && !isResizingAnnotation
            && !isRotatingAnnotation
            && !isCropDragging
            && !isResizingTextBox
            && !PopoverHelper.isVisible
    }

    @discardableResult
    func startKeyboardMoveSelection() -> Bool {
        guard canStartKeyboardMoveSelection(), let win = window else { return false }
        var moveButton = moveSelectionButtonView()

        isKeyboardMoveSelectionActive = true
        isToolbarMoveDragActive = true
        keyboardMoveSelectionShortcut = ToolShortcutManager.key(for: .moveSelection).lowercased()
        setToolbarHoverSuppressed(true)
        clearToolbarHoverState(suppressUntilMouseMoved: true, clearPressed: false)

        if selectionIsWindowSnap {
            selectionIsWindowSnap = false
            snappedWindowID = nil
            snappedWindowImage = nil
            rebuildToolbarLayout()
            setToolbarHoverSuppressed(true)
            moveButton = moveSelectionButtonView()
        }

        let point = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        keyboardMoveSelectionOffset = NSPoint(
            x: point.x - selectionRect.origin.x,
            y: point.y - selectionRect.origin.y)

        moveButton?.isPressed = true
        moveButton?.needsDisplay = true
        moveButton?.displayIfNeeded()
        showMoveDragTooltip(anchor: moveButton)
        needsDisplay = true
        return true
    }

    private func updateKeyboardMoveSelection(to point: NSPoint, modifiers: NSEvent.ModifierFlags) {
        guard isKeyboardMoveSelectionActive else { return }
        var moved = selectionRect
        moved.origin = NSPoint(
            x: point.x - keyboardMoveSelectionOffset.x,
            y: point.y - keyboardMoveSelectionOffset.y)
        selectionRect = boundarySnappedMovedRect(moved, modifiers: modifiers)
        if webcamSetupPreview != nil { repositionWebcamSetupPreview() }
        updateResolutionBox()
        repositionToolbars()
        showMoveDragTooltip(anchor: moveSelectionButtonView())
        needsDisplay = true
    }

    private func endKeyboardMoveSelection() {
        guard isKeyboardMoveSelectionActive else { return }
        isKeyboardMoveSelectionActive = false
        keyboardMoveSelectionShortcut = ""
        boundarySnapGuideX = nil
        boundarySnapGuideY = nil
        let moveButton = moveSelectionButtonView()
        moveButton?.isPressed = false
        moveButton?.needsDisplay = true
        moveButton?.displayIfNeeded()
        clearToolbarHoverState(suppressUntilMouseMoved: true)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.clearToolbarHoverState(suppressUntilMouseMoved: true)
            self.setToolbarHoverSuppressed(false)
            self.isToolbarMoveDragActive = false
        }
    }

    private func setToolbarHoverSuppressed(_ suppressed: Bool) {
        bottomStripView?.suppressesHover = suppressed
        rightStripView?.suppressesHover = suppressed
    }

    /// True if `btn` belongs to `strip` (direct subview or via the strip's view
    /// tree — covers both in-overlay and glass-chrome-panel hosting).
    private func isButton(_ btn: NSView, inStrip strip: ToolbarStripView?) -> Bool {
        guard let strip else { return false }
        var v: NSView? = btn
        while let cur = v {
            if cur === strip { return true }
            v = cur.superview
        }
        return strip.buttonViews.contains { $0 === btn }
    }

    private func drawHoveredTooltip() {
        // In editor mode, tooltips are drawn via a floating NSView in the chrome parent
        if isEditorMode {
            updateEditorTooltipView()
            return
        }

        guard let tooltip = hoveredTooltip, !tooltip.isEmpty,
              let btn = hoveredTooltipButtonView,
              !PopoverHelper.isVisible else { return }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: ToolbarLayout.iconColor,
        ]
        let str = tooltip as NSString
        let textSize = str.size(withAttributes: attrs)
        let pad: CGFloat = 6
        let tipW = textSize.width + pad * 2
        let tipH = textSize.height + pad

        // Convert the button's rect to OverlayView coordinates. The button may
        // live in a separate glass chrome panel (different window), so go through
        // screen coordinates rather than a same-window convert (which would
        // misplace the tooltip far off, e.g. screen-left).
        let btnFrame: NSRect
        if let btnWindow = btn.window, let selfWindow = window, btnWindow !== selfWindow {
            let inBtnWindow = btn.convert(btn.bounds, to: nil)
            let screenRect = btnWindow.convertToScreen(inBtnWindow)
            let inSelfWindow = selfWindow.convertFromScreen(screenRect)
            btnFrame = convert(inSelfWindow, from: nil)
        } else {
            btnFrame = btn.convert(btn.bounds, to: self)
        }
        // The button is hosted in a strip; find which strip via the panel chain.
        let isBottomBar = isButton(btn, inStrip: bottomStripView)
        let tipRect: NSRect

        if isBottomBar {
            // Above bottom bar, or below if no room
            var tipY = bottomBarRect.maxY + 4
            if tipY + tipH > bounds.maxY - 2 { tipY = bottomBarRect.minY - tipH - 4 }
            tipRect = NSRect(x: btnFrame.midX - tipW / 2, y: tipY, width: tipW, height: tipH)
        } else {
            // Left of right bar
            tipRect = NSRect(x: btnFrame.minX - tipW - 6, y: btnFrame.midY - tipH / 2, width: tipW, height: tipH)
        }

        // Clamp to bounds
        let clamped = NSRect(
            x: max(bounds.minX + 2, min(tipRect.minX, bounds.maxX - tipW - 2)),
            y: max(bounds.minY + 2, min(tipRect.minY, bounds.maxY - tipH - 2)),
            width: tipW, height: tipH)

        ToolbarLayout.bgColor.setFill()
        NSBezierPath(roundedRect: clamped, xRadius: 4, yRadius: 4).fill()
        str.draw(at: NSPoint(x: clamped.minX + pad, y: clamped.minY + pad / 2), withAttributes: attrs)
    }

    /// In editor mode, show tooltip as a floating NSView in the chrome parent (container),
    /// since EditorView's draw() can only paint within the image bounds.
    private func updateEditorTooltipView() {
        guard let parent = chromeParentView else {
            editorTooltipView?.removeFromSuperview()
            editorTooltipView = nil
            return
        }

        guard let tooltip = hoveredTooltip, !tooltip.isEmpty,
              let btn = hoveredTooltipButtonView,
              !PopoverHelper.isVisible else {
            editorTooltipView?.removeFromSuperview()
            editorTooltipView = nil
            return
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let str = tooltip as NSString
        let textSize = str.size(withAttributes: attrs)
        let pad: CGFloat = 6
        let tipW = textSize.width + pad * 2
        let tipH = textSize.height + pad

        let btnFrame = btn.convert(btn.bounds, to: parent)
        let isBottomBar = btn.superview === bottomStripView
        let tipRect: NSRect

        if isBottomBar {
            let stripFrame = bottomStripView?.frame ?? .zero
            var tipY = stripFrame.maxY + 4
            if tipY + tipH > parent.bounds.maxY - 2 { tipY = stripFrame.minY - tipH - 4 }
            tipRect = NSRect(x: btnFrame.midX - tipW / 2, y: tipY, width: tipW, height: tipH)
        } else {
            tipRect = NSRect(x: btnFrame.minX - tipW - 6, y: btnFrame.midY - tipH / 2, width: tipW, height: tipH)
        }

        let clamped = NSRect(
            x: max(parent.bounds.minX + 2, min(tipRect.minX, parent.bounds.maxX - tipW - 2)),
            y: max(parent.bounds.minY + 2, min(tipRect.minY, parent.bounds.maxY - tipH - 2)),
            width: tipW, height: tipH)

        let tip: TooltipBackgroundView
        if let existing = editorTooltipView as? TooltipBackgroundView {
            tip = existing
        } else {
            editorTooltipView?.removeFromSuperview()
            tip = TooltipBackgroundView(frame: clamped)
            parent.addSubview(tip)
            editorTooltipView = tip
        }
        tip.frame = clamped
        tip.text = tooltip
        tip.needsDisplay = true
    }

    private func handleToolbarButtonRightClick(_ action: ToolbarButtonAction, anchorView: NSView) {
        switch action {
        case .autoRedact:
            showRedactTypePopover(
                anchorRect: anchorView.convert(anchorView.bounds, to: self), anchorView: anchorView)
        case .save:
            let menu = NSMenu()
            switch SaveActionPreference.current {
            case .saveToFolder:
                let saveAsItem = NSMenuItem(
                    title: L("Save As..."), action: #selector(saveAsMenuAction), keyEquivalent: "")
                saveAsItem.target = self
                menu.addItem(saveAsItem)
            case .askWhereToSave:
                let folderName = URL(fileURLWithPath: SaveDirectoryAccess.displayPath).lastPathComponent
                let saveToFolderItem = NSMenuItem(
                    title: "\(L("Save to")) \(folderName)",
                    action: #selector(saveToFolderMenuAction),
                    keyEquivalent: "")
                saveToFolderItem.target = self
                menu.addItem(saveToFolderItem)
            }
            menu.popUp(
                positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height), in: anchorView)
        case .upload:
            #if !OFFLINE
            showUploadConfirmPopover(
                anchorRect: anchorView.convert(anchorView.bounds, to: self), anchorView: anchorView)
            #endif
        case .translate:
            showTranslatePopover(
                anchorRect: anchorView.convert(anchorView.bounds, to: self), anchorView: anchorView)
        case .micAudio:
            showMicDeviceMenu(anchorView: anchorView)
        case .showKeystrokes:
            showKeystrokeModeMenu(anchorView: anchorView)
        case .webcam:
            showWebcamDeviceMenu(anchorView: anchorView)
        default:
            break
        }
    }

    private func showKeystrokeModeMenu(anchorView: NSView) {
        let menu = NSMenu()
        let allKeys = UserDefaults.standard.bool(forKey: "keystrokeShowAll")

        let shortcutsItem = NSMenuItem(title: L("Shortcuts Only"), action: #selector(keystrokeModeShortcuts), keyEquivalent: "")
        shortcutsItem.target = self
        if !allKeys { shortcutsItem.state = .on }
        menu.addItem(shortcutsItem)

        let allItem = NSMenuItem(title: L("All Keystrokes"), action: #selector(keystrokeModeAll), keyEquivalent: "")
        allItem.target = self
        if allKeys { allItem.state = .on }
        menu.addItem(allItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height), in: anchorView)
    }

    @objc private func keystrokeModeShortcuts() {
        UserDefaults.standard.set(false, forKey: "keystrokeShowAll")
    }

    @objc private func keystrokeModeAll() {
        UserDefaults.standard.set(true, forKey: "keystrokeShowAll")
    }

    private func showMicDeviceMenu(anchorView: NSView) {
        let menu = NSMenu()
        let savedUID = MicrophoneDeviceSelection.persistentDeviceID(UserDefaults.standard.string(forKey: "selectedMicDeviceUID"))
        let micOn = UserDefaults.standard.bool(forKey: "recordMicAudio")

        // "None" option — turns off mic recording
        let noneItem = NSMenuItem(title: L("None"), action: #selector(micMenuNone), keyEquivalent: "")
        noneItem.target = self
        if !micOn { noneItem.state = .on }
        menu.addItem(noneItem)
        menu.addItem(NSMenuItem.separator())

        // List available audio input devices (filter out virtual aggregate devices)
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone, .externalUnknown],
            mediaType: .audio, position: .unspecified).devices
            .filter { !MicrophoneDeviceSelection.isTemporaryDefaultDevice($0.uniqueID) }
        for device in devices {
            let item = NSMenuItem(title: device.localizedName, action: #selector(micMenuSelectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            if micOn && (savedUID == device.uniqueID || (savedUID == nil && device == AVCaptureDevice.default(for: .audio))) {
                item.state = .on
            }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height), in: anchorView)
    }

    @objc private func micMenuNone() {
        UserDefaults.standard.set(false, forKey: "recordMicAudio")
        stopMicLevelMonitor()
        rebuildToolbarLayout()
    }

    @objc private func micMenuSelectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        UserDefaults.standard.set(uid, forKey: "selectedMicDeviceUID")
        UserDefaults.standard.set(true, forKey: "recordMicAudio")
        rebuildToolbarLayout()
        startMicLevelMonitor()
    }

    // MARK: - Recording Permission Pre-checks

    /// Sequentially request mic and camera permissions so system dialogs don't overlap behind the overlay.
    private func preCheckRecordingPermissions() {
        checkMicPermission { [weak self] in
            self?.checkCameraPermission()
        }
    }

    private func checkMicPermission(then next: @escaping () -> Void) {
        guard UserDefaults.standard.bool(forKey: "recordMicAudio") else { next(); return }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized {
            startMicLevelMonitor()
            next()
        } else if status == .notDetermined {
            let savedLevel = window?.level
            window?.level = .normal
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    if let saved = savedLevel { self?.window?.level = saved }
                    if granted {
                        self?.startMicLevelMonitor()
                    } else {
                        UserDefaults.standard.set(false, forKey: "recordMicAudio")
                        self?.rebuildToolbarLayout()
                    }
                    next()
                }
            }
        } else {
            UserDefaults.standard.set(false, forKey: "recordMicAudio")
            rebuildToolbarLayout()
            showMicPermissionAlert()
            next()
        }
    }

    private func checkCameraPermission() {
        guard UserDefaults.standard.bool(forKey: "recordWebcam") else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized {
            showWebcamSetupPreview()
        } else if status == .notDetermined {
            let savedLevel = window?.level
            window?.level = .normal
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if let saved = savedLevel { self?.window?.level = saved }
                    if granted {
                        self?.showWebcamSetupPreview()
                    } else {
                        UserDefaults.standard.set(false, forKey: "recordWebcam")
                        self?.rebuildToolbarLayout()
                    }
                }
            }
        } else {
            UserDefaults.standard.set(false, forKey: "recordWebcam")
            rebuildToolbarLayout()
        }
    }

    // MARK: - Webcam Toggle & Device Menu

    private func toggleWebcamOverlay() {
        let current = UserDefaults.standard.bool(forKey: "recordWebcam")
        if current {
            UserDefaults.standard.set(false, forKey: "recordWebcam")
            dismissWebcamSetupPreview()
            rebuildToolbarLayout()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            UserDefaults.standard.set(true, forKey: "recordWebcam")
            rebuildToolbarLayout()
            showWebcamSetupPreview()
        case .notDetermined:
            let savedLevel = window?.level
            window?.level = .normal
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if let saved = savedLevel { self?.window?.level = saved }
                    if granted {
                        UserDefaults.standard.set(true, forKey: "recordWebcam")
                        self?.showWebcamSetupPreview()
                    }
                    self?.rebuildToolbarLayout()
                }
            }
        case .denied, .restricted:
            showCameraPermissionAlert()
        @unknown default:
            break
        }
    }

    private func showWebcamSetupPreview() {
        guard webcamSetupPreview == nil else { return }
        guard let screen = window?.screen ?? NSScreen.main else { return }

        let overlay = WebcamOverlay(screen: screen)
        configureWebcamSetupPreview(overlay, on: screen)
        overlay.startPreview(deviceUID: UserDefaults.standard.string(forKey: "selectedCameraDeviceUID"))
        overlay.setDraggable(true)
        overlay.orderFront(nil)
        webcamSetupPreview = overlay
    }

    private func dismissWebcamSetupPreview() {
        webcamSetupPreview?.stopPreview()
        webcamSetupPreview?.close()
        webcamSetupPreview = nil
    }

    /// Detach the setup preview so it can be reused during recording (avoids camera restart).
    func detachWebcamSetupPreview() -> WebcamOverlay? {
        let overlay = webcamSetupPreview
        webcamSetupPreview = nil
        return overlay
    }

    func updateWebcamSetupPreview() {
        guard let overlay = webcamSetupPreview,
              let screen = window?.screen ?? NSScreen.main else { return }
        configureWebcamSetupPreview(overlay, on: screen)
    }

    /// Reposition the webcam preview to follow the current selection without restarting the camera.
    private func repositionWebcamSetupPreview() {
        guard let overlay = webcamSetupPreview,
              let screen = window?.screen ?? NSScreen.main else { return }
        configureWebcamSetupPreview(overlay, on: screen)
    }

    private func configureWebcamSetupPreview(_ overlay: WebcamOverlay, on screen: NSScreen) {
        let shape = WebcamShape(rawValue: UserDefaults.standard.string(forKey: "webcamShape") ?? "circle") ?? .circle
        let screenOrigin = screen.frame.origin
        let screenRect = NSRect(
            x: selectionRect.origin.x + screenOrigin.x,
            y: selectionRect.origin.y + screenOrigin.y,
            width: selectionRect.width,
            height: selectionRect.height)
        overlay.configure(
            position: WebcamPlacement.savedPosition, size: WebcamSize.savedPoints,
            shape: shape, recordingRect: screenRect, freeCenter: WebcamPlacement.savedFreeCenter)
    }

    private func showCameraPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = L("Camera Access Required")
        alert.informativeText = L("macshot needs camera permission for the webcam overlay. Open System Settings to grant access.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Open Settings"))
        alert.addButton(withTitle: L("Cancel"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func showWebcamDeviceMenu(anchorView: NSView) {
        let menu = NSMenu()
        let savedUID = UserDefaults.standard.string(forKey: "selectedCameraDeviceUID")
        let webcamOn = UserDefaults.standard.bool(forKey: "recordWebcam")

        let noneItem = NSMenuItem(title: L("None"), action: #selector(webcamMenuNone), keyEquivalent: "")
        noneItem.target = self
        if !webcamOn { noneItem.state = .on }
        menu.addItem(noneItem)
        menu.addItem(NSMenuItem.separator())

        let devices = WebcamOverlay.availableCameras
        for device in devices {
            let item = NSMenuItem(title: device.localizedName, action: #selector(webcamMenuSelectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            if webcamOn && (savedUID == device.uniqueID || (savedUID == nil && device == AVCaptureDevice.default(for: .video))) {
                item.state = .on
            }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height), in: anchorView)
    }

    @objc private func webcamMenuNone() {
        UserDefaults.standard.set(false, forKey: "recordWebcam")
        dismissWebcamSetupPreview()
        rebuildToolbarLayout()
    }

    @objc private func webcamMenuSelectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        UserDefaults.standard.set(uid, forKey: "selectedCameraDeviceUID")
        UserDefaults.standard.set(true, forKey: "recordWebcam")
        rebuildToolbarLayout()
        updateWebcamSetupPreview()
    }

    /// Update the color swatch on the main toolbar's color button without a full rebuild.
    private func updateToolbarColorSwatch() {
        if let idx = bottomButtons.firstIndex(where: { if case .color = $0.action { return true } else { return false } }) {
            bottomButtons[idx].bgColor = currentColor
            bottomStripView?.updateState(from: bottomButtons)
            // Schedule button redraw on next run loop iteration so it happens after
            // the overlay's own draw pass (which can paint over button subviews).
            if idx < (bottomStripView?.buttonViews.count ?? 0) {
                let buttonView = bottomStripView?.buttonViews[idx]
                DispatchQueue.main.async {
                    buttonView?.needsDisplay = true
                }
            }
        }
    }

    func handleToolbarAction(_ action: ToolbarButtonAction, mousePoint: NSPoint = .zero) {
        switch action {
        case .tool(.crop):
            guard isEditorMode else { return }
            commitTextFieldIfNeeded()
            currentTool = currentTool == .crop ? .arrow : .crop
            rebuildToolbarLayout()
            needsDisplay = true
        case .tool(let tool):
            commitTextFieldIfNeeded()
            showBeautifyInOptionsRow = false  // switch back to tool options
            currentTool = tool
            // Auto-select first emoji when switching to stamp tool with nothing selected
            if tool == .stamp && currentStampImage == nil {
                currentStampImage = StampEmojis.renderEmoji(StampEmojis.common[0])
                currentStampEmoji = StampEmojis.common[0]
            }
            needsDisplay = true
        case .loupe:
            currentTool = .loupe
            needsDisplay = true
        case .color:
            if PopoverHelper.toggleClosedIfOpen() { break }
            let colorBtn = bottomStripView?.buttonViews.first { if case .color = $0.action { return true }; return false }
            showColorPickerPopover(target: .drawColor, anchorView: colorBtn)
        case .sizeDisplay:
            break
        case .adjustSelection:
            autoAdjustSelection()
        case .moveSelection:
            guard let win = window else { break }
            isToolbarMoveDragActive = true
            var moveButton = rightStripView?.buttonViews.first {
                if case .moveSelection = $0.action { return true }
                return false
            }
            setToolbarHoverSuppressed(true)
            clearToolbarHoverState(suppressUntilMouseMoved: true, clearPressed: false)
            // Moving breaks window snap — revert to normal beautify mode
            if selectionIsWindowSnap {
                selectionIsWindowSnap = false
                snappedWindowID = nil
                snappedWindowImage = nil
                rebuildToolbarLayout()
                setToolbarHoverSuppressed(true)
                moveButton = rightStripView?.buttonViews.first {
                    if case .moveSelection = $0.action { return true }
                    return false
                }
            }
            moveButton?.isPressed = true
            moveButton?.needsDisplay = true
            moveButton?.displayIfNeeded()
            showMoveDragTooltip(anchor: moveButton)
            needsDisplay = true
            displayIfNeeded()
            // Synchronous drag loop: tracks mouse from button press until release.
            // Convert the current mouse via screen coords (the move button may
            // live in a glass chrome panel, so events target that window, not the
            // overlay — we read app-wide events and map by screen location).
            func overlayPoint(fromScreen screen: NSPoint) -> NSPoint {
                convert(win.convertPoint(fromScreen: screen), from: nil)
            }
            let startPoint = overlayPoint(fromScreen: NSEvent.mouseLocation)
            let offset = NSPoint(x: startPoint.x - selectionRect.origin.x, y: startPoint.y - selectionRect.origin.y)
            let hasWebcam = webcamSetupPreview != nil
            while true {
                guard let event = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                                  until: .distantFuture, inMode: .eventTracking, dequeue: true) else { break }
                let point = overlayPoint(fromScreen: NSEvent.mouseLocation)
                var moved = selectionRect
                moved.origin = NSPoint(x: point.x - offset.x, y: point.y - offset.y)
                // Snap the moved selection to nearby image edges (Option bypasses).
                selectionRect = boundarySnappedMovedRect(moved, modifiers: event.modifierFlags)
                if hasWebcam { repositionWebcamSetupPreview() }
                updateResolutionBox()  // track the box live during the move drag
                repositionToolbars()
                showMoveDragTooltip(anchor: moveButton)
                needsDisplay = true
                displayIfNeeded()
                if event.type == .leftMouseUp { break }
            }
            // Clear any boundary-snap guide lines left from the move.
            boundarySnapGuideX = nil
            boundarySnapGuideY = nil
            needsDisplay = true
            moveButton?.isPressed = false
            moveButton?.needsDisplay = true
            moveButton?.displayIfNeeded()
            clearToolbarHoverState(suppressUntilMouseMoved: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.clearToolbarHoverState(suppressUntilMouseMoved: true)
                self.setToolbarHoverSuppressed(false)
                self.isToolbarMoveDragActive = false
            }
        case .undo:
            undo()
        case .redo:
            redo()
        case .copy:
            overlayDelegate?.overlayViewDidConfirm()
        case .save:
            overlayDelegate?.overlayViewDidRequestSave()
        case .upload:
            #if !OFFLINE
            let confirmEnabled = UserDefaults.standard.bool(forKey: "uploadConfirmEnabled")
            if confirmEnabled {
                let provider = UserDefaults.standard.string(forKey: "uploadProvider") ?? "imgbb"
                let title: String
                switch provider {
                case "gdrive": title = L("Upload to Google Drive?")
                case "s3": title = L("Upload to S3?")
                default: title = L("Upload to imgbb.com?")
                }
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = L("Your screenshot will be uploaded.")
                alert.addButton(withTitle: L("Upload"))
                alert.addButton(withTitle: L("Cancel"))
                alert.alertStyle = .informational
                // Temporarily lower window level so the alert is visible
                let originalLevel = window?.level ?? .statusBar
                window?.level = .normal
                let response = alert.runModal()
                window?.level = originalLevel
                if response == .alertFirstButtonReturn {
                    overlayDelegate?.overlayViewDidRequestUpload()
                }
            } else {
                overlayDelegate?.overlayViewDidRequestUpload()
            }
            #endif
        case .share:
            // Show share picker anchored to the share button, then dismiss on selection
            let shareBtn = rightStripView?.buttonViews.first { if case .share = $0.action { return true }; return false }
            overlayDelegate?.overlayViewDidRequestShare(anchorView: shareBtn)
        case .pin:
            overlayDelegate?.overlayViewDidRequestPin()
        case .ocr:
            overlayDelegate?.overlayViewDidRequestOCR()
        case .autoRedact:
            performAutoRedact()
        case .removeBackground:
            if #available(macOS 14.0, *) {
                overlayDelegate?.overlayViewDidRequestRemoveBackground()
            }
        case .invertColors:
            invertImageColors()
        case .effects:
            let btn = bottomStripView?.buttonViews.first { if case .effects = $0.action { return true }; return false }
            showEffectsPopover(anchorView: btn)
        case .beautify:
            commitTextFieldIfNeeded()
            stampPreviewPoint = nil
            loupeCursorPoint = .zero
            // Load the custom background eagerly if that style is selected (the
            // beautifyConfig getter no longer does this as a side effect).
            ensureCustomBeautifyBackgroundLoaded()
            showBeautifyInOptionsRow = true
            needsDisplay = true
        case .beautifyStyle:
            beautifyStyleIndex = (beautifyStyleIndex + 1) % BeautifyRenderer.styles.count
            UserDefaults.standard.set(beautifyStyleIndex, forKey: "beautifyStyleIndex")
            needsDisplay = true
        case .delayCapture:
            break
        case .translate:
            if translateEnabled {
                // Toggle off: remove overlays, restore original
                translateEnabled = false
                annotations.removeAll { $0.tool == .translateOverlay }
                isTranslating = false
            } else {
                translateEnabled = true
                performTranslate(targetLang: TranslationService.targetLanguage)
            }
            needsDisplay = true
        case .record:
            // Enter recording mode — shows recording setup toolbar
            overlayDelegate?.overlayViewDidRequestEnterRecordingMode()
        case .startRecord:
            // Start recording — overlay will be dismissed by AppDelegate
            overlayDelegate?.overlayViewDidRequestStartRecording(rect: selectionRect)
        case .stopRecord:
            // Exit recording mode — dismiss overlay entirely (user changed mind)
            isRecording = false
            overlayDelegate?.overlayViewDidCancel()
        case .mouseHighlight:
            toggleInputMonitoredRecordingOverlay(forKey: "recordMouseHighlight")
        case .showKeystrokes:
            toggleInputMonitoredRecordingOverlay(forKey: "recordKeystroke")
        case .systemAudio:
            let current = UserDefaults.standard.bool(forKey: "recordSystemAudio")
            UserDefaults.standard.set(!current, forKey: "recordSystemAudio")
            rebuildToolbarLayout()
        case .micAudio:
            toggleMicAudio()
        case .webcam:
            toggleWebcamOverlay()
        case .cancel:
            overlayDelegate?.overlayViewDidCancel()
        case .detach:
            overlayDelegate?.overlayViewDidRequestDetach()
        case .scrollCapture:
            overlayDelegate?.overlayViewDidRequestScrollCapture(rect: selectionRect)
        case .addCapture:
            overlayDelegate?.overlayViewDidRequestAddCapture()
        case .recordSettings:
            let gearBtn = rightStripView?.buttonViews.first { if case .recordSettings = $0.action { return true }; return false }
            showRecordingSettingsPopover(anchorView: gearBtn)
        }

        // Rebuild toolbars to reflect new state (selected tool, color, etc.)
        rebuildToolbarLayout()
    }

    /// Returns a color if a preset swatch was clicked, toggles the inline HSB picker
    /// if the custom picker swatch was clicked, or picks from the HSB gradient.
    /// Returns nil if nothing was hit.

    private func applyColorToTextIfEditing() {
        if textEditor.isEditing {
            textEditor.applyColorToLiveText(color: annotationColor)
        }
    }

    /// Push a property change undo entry. Called by ToolOptionsRowView when editing completes.
    func updateBeautifySwatch(styleIndex: Int) {
        toolOptionsRowView?.updateBeautifySwatch(styleIndex: styleIndex)
    }

    func pushPropertyChangeUndo(annotation: Annotation, snapshot: Annotation) {
        undoStack.append(.propertyChange(annotation: annotation, snapshot: snapshot))
        redoStack.removeAll()
        cachedCompositedImage = nil
    }

    private func applyColorToSelectedAnnotation() {
        guard !selectedAnnotations.isEmpty else { return }
        for ann in selectedAnnotations {
            ann.color = opacityAppliedColor(for: ann.tool)
        }
        cachedCompositedImage = nil
        needsDisplay = true
    }

    /// Apply current text formatting from textEditor to selected text annotations (when not actively editing).
    func applyTextFormattingToSelectedAnnotations() {
        guard textEditor.textView == nil else { return }  // skip if actively editing
        var changed = false
        for ann in selectedAnnotations where ann.tool == .text {
            ann.fontSize = textEditor.fontSize
            ann.isBold = textEditor.bold
            ann.isItalic = textEditor.italic
            ann.isUnderline = textEditor.underline
            ann.isStrikethrough = textEditor.strikethrough
            ann.fontFamilyName = textEditor.fontFamily == "System" ? nil : textEditor.fontFamily
            ann.textAlignment = textEditor.alignment
            ann.reRenderTextImage()
            changed = true
        }
        if changed {
            cachedCompositedImage = nil
            needsDisplay = true
        }
    }

    /// Apply current glyph-stroke state to the live NSTextView (if open).
    /// Touches existing text + future typing so the change is visible immediately.
    func applyGlyphStrokeToLiveTextView() {
        guard let tv = textEditor.textView, let storage = tv.textStorage else { return }
        let range = NSRange(location: 0, length: storage.length)
        let enabled = textEditor.glyphStrokeEnabled
        if range.length > 0 {
            OutlineTextRenderer.applyOutline(enabled ? textEditor.glyphStrokeColor : nil,
                                             to: storage, range: range)
        }
        if enabled {
            tv.typingAttributes[.macshotOutlineColor] = textEditor.glyphStrokeColor
        } else {
            tv.typingAttributes.removeValue(forKey: .macshotOutlineColor)
        }
        tv.needsDisplay = true
    }

    /// Apply text background/outline toggle to selected text annotations.
    func applyTextBgOutlineToSelectedAnnotations() {
        guard textEditor.textView == nil else { return }
        var changed = false
        for ann in selectedAnnotations where ann.tool == .text {
            ann.textBgColor = textEditor.bgEnabled ? textEditor.bgColor : nil
            ann.textOutlineColor = textEditor.outlineEnabled ? textEditor.outlineColor : nil
            ann.textGlyphStrokeColor = textEditor.glyphStrokeEnabled ? textEditor.glyphStrokeColor : nil
            ann.reRenderTextImage()
            changed = true
        }
        if changed {
            cachedCompositedImage = nil
        }
    }

    /// Returns currentColor with opacity applied for tools that respect it.
    /// Marker uses a fixed alpha in its draw method; loupe/measure/pixelate/blur are color-independent.
    func opacityAppliedColor(for tool: AnnotationTool) -> NSColor {
        switch tool {
        case .marker, .loupe, .measure, .pixelate, .blur, .translateOverlay:
            return currentColor
        default:
            return annotationColor
        }
    }

    // MARK: - Annotation Creation

    private func startAnnotation(at point: NSPoint) {
        // No drawing in recording setup mode
        guard !isRecording else { return }

        // Click-to-select: if clicking on an existing annotation, select it instead of
        // starting a new annotation. Pencil and marker use long-press instead (so taps
        // and drags always draw, even single dots).
        let isPencilOrMarker = currentTool == .pencil || currentTool == .marker

        // Option = draw-through: with a drawing tool active, ignore annotations
        // (and their controls) under the cursor so the tool draws/places over
        // them instead of selecting/moving them. The select tool keeps its
        // normal behavior — its whole job is annotation interaction.
        let drawThrough = currentTool != .select && NSEvent.modifierFlags.contains(.option)

        // Multi-select delete button — check before single-select controls
        if !drawThrough && selectedAnnotations.count > 1 && multiSelectDeleteButtonRect.contains(point) {
            for ann in selectedAnnotations {
                if let idx = annotations.firstIndex(where: { $0 === ann }) {
                    annotations.remove(at: idx)
                    undoStack.append(.deleted(ann, idx))
                }
            }
            redoStack.removeAll()
            selectedAnnotations = []
            cachedCompositedImage = nil
            needsDisplay = true
            return
        }

        // Always check selected annotation controls (delete, resize, etc.) for all tools
        if currentTool != .colorSampler && !drawThrough {
            if let selected = selectedAnnotation {
                if handleSelectedAnnotationClick(selected, at: point) { return }
            }
        }

        // Click-to-select body: Ctrl+click adds/removes from multi-selection
        // (consistent with Ctrl+drag for lasso). Shift is reserved for angle/shape
        // constraining during drawing.
        // For pencil/marker, only instant-select when Ctrl is held or a multi-selection
        // already exists (so the user can drag the group without a modifier).
        // Text tool: allow selecting annotations on click; only skip instant-select
        // when clicking empty space (where a new text box should be created).
        let ctrlHeld = NSEvent.modifierFlags.contains(.control)
        // Past the image edge nothing new is drawn; a click there can only pick
        // up an annotation whose controls or body stick out (see mouseDown).
        let outsideCanvas = currentTool != .colorSampler && !selectionRect.contains(point)
        let pencilHasMultiSelection = isPencilOrMarker && selectedAnnotations.count > 1
        let textHitsAnnotation = currentTool == .text
            && annotations.reversed().contains(where: { $0.isMovable && $0.hitTest(point: point) })
        let useInstantSelect = !drawThrough
            && currentTool != .colorSampler
            && (currentTool != .text || ctrlHeld || textHitsAnnotation || outsideCanvas)
            && (!isPencilOrMarker || ctrlHeld || pencilHasMultiSelection || outsideCanvas)
        if useInstantSelect {
            if let clicked = annotations.reversed().first(where: { $0.isMovable && $0.hitTest(point: point) }) {
                shiftClickPendingDeselect = nil
                if ctrlHeld {
                    if isSelected(clicked) {
                        // Defer deselect to mouseUp — allows dragging the full
                        // multi-selection even when ctrl+clicking a selected item.
                        shiftClickPendingDeselect = clicked
                    } else {
                        selectedAnnotations.append(clicked)
                    }
                } else if !isSelected(clicked) {
                    // Not Ctrl, not already selected: replace selection
                    selectedAnnotation = clicked
                }
                // Two-circle loupe: if the click landed on the small SOURCE circle
                // (and not the lens), drag the source — even on the first click
                // that also selects the loupe. Otherwise the first click would
                // fall through to the lens drag below.
                if clicked.tool == .loupe, let src = clicked.loupeSourceRect, src.width > 4 {
                    let sr = min(src.width, src.height) / 2 + 6
                    let onSource = hypot(point.x - src.midX, point.y - src.midY) <= sr
                    let onLens = NSBezierPath(ovalIn: clicked.loupeLensSquareRect).contains(point)
                    if onSource && !onLens {
                        isDraggingLoupeSource = true
                        didMoveAnnotation = false
                        preMoveSnapshots = [(clicked, clicked.clone())]
                        loupeSourceDragStart = point
                        loupeSourceDragOrig = src
                        cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
                        NSCursor.closedHand.set()
                        needsDisplay = true
                        return
                    }
                }
                // If already selected without Ctrl: keep current selection (allows multi-drag)
                isDraggingAnnotation = true
                didMoveAnnotation = false
                annotationDragStart = point
                // Build cache of non-selected annotations for fast drag rendering
                cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
                NSCursor.closedHand.set()
                needsDisplay = true
                return
            }
        }

        if outsideCanvas { return }

        // Ctrl+click on empty space, or any empty-space drag with the Select
        // tool, starts a lasso marquee selection. Without Ctrl it starts from
        // nothing selected, so a plain click on empty space deselects.
        if ctrlHeld || currentTool == .select {
            if !ctrlHeld && !selectedAnnotations.isEmpty { selectedAnnotations = [] }
            isLassoSelecting = true
            lassoStart = point
            lassoRect = .zero
            needsDisplay = true
            return
        }

        // Pencil/marker without Ctrl: start a long-press timer. If the user holds
        // still for 300ms on an annotation, select it. Otherwise drawing starts
        // normally (the timer is cancelled in mouseDragged when movement exceeds 3px).
        if isPencilOrMarker && !ctrlHeld && !drawThrough {
            let hasAnnotationUnder = annotations.reversed().contains(where: { $0.isMovable && $0.hitTest(point: point) })
            if hasAnnotationUnder {
                longPressPoint = point
                longPressTriggered = false
                longPressTimer?.invalidate()
                longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                    guard let self = self else { return }
                    self.longPressTriggered = true
                    self.longPressTimer = nil
                    // Select the annotation under the long-press point
                    if let clicked = self.annotations.reversed().first(where: { $0.isMovable && $0.hitTest(point: point) }) {
                        self.shiftClickPendingDeselect = nil
                        if NSEvent.modifierFlags.contains(.control) {
                            if self.isSelected(clicked) {
                                self.shiftClickPendingDeselect = clicked
                            } else {
                                self.selectedAnnotations.append(clicked)
                            }
                        } else if !self.isSelected(clicked) {
                            self.selectedAnnotation = clicked
                        }
                        self.isDraggingAnnotation = true
                        self.didMoveAnnotation = false
                        self.annotationDragStart = point
                        // Build cache of non-selected annotations for fast drag rendering
                        self.cachedAnnotationLayerExcludingSelected = self.buildAnnotationLayer(excluding: Set(self.selectedAnnotations.map { ObjectIdentifier($0) }))
                        // Cancel any in-progress pencil stroke
                        self.currentAnnotation = nil
                        NSCursor.closedHand.set()
                        self.needsDisplay = true
                    }
                }
            }
        }

        // Clicking empty space — clear selection and start new annotation
        if !selectedAnnotations.isEmpty { selectedAnnotations = [] }

        // Dispatch to extracted tool handler if available
        if let handler = toolHandlers[currentTool] {
            if let annotation = handler.start(at: point, canvas: self) {
                // Apply outline color from settings for supported tools
                let outlineTools: [AnnotationTool] = [.arrow, .line, .rectangle, .ellipse, .number]
                if outlineTools.contains(currentTool) && UserDefaults.standard.bool(forKey: "annotationOutlineEnabled") {
                    annotation.outlineColor = ToolOptionsRowView.savedOutlineColor
                }
                currentAnnotation = annotation
                needsDisplay = true
            }
            return
        }

        // Color sampler: click sets the current drawing color, no annotation created.
        // Note: point is already in canvas space (converted by caller).
        if currentTool == .colorSampler {
            if let result = sampleCanvasColor(at: point) {
                currentColor = result.color
                currentColorOpacity = 1.0
                OverlayView.lastUsedOpacity = 1.0
                UserDefaults.standard.set(1.0, forKey: "lastUsedColorOpacity")
                // Also save to selected custom slot
                if selectedColorSlot >= 0 && selectedColorSlot < customColors.count {
                    customColors[selectedColorSlot] = result.color.withAlphaComponent(1.0)
                    saveCustomColors()
                    // Advance to next slot for rapid collection
                    let nextSlot = selectedColorSlot + 1
                    if nextSlot < customColors.count { selectedColorSlot = nextSlot }
                }
                showOverlayError(String(format: L("Set color %@"), result.hex))
                needsDisplay = true
            }
            return
        }

        if currentTool == .text && !drawThrough {
            // Click on existing text annotation → select it (double-click enters edit via handleSelectedAnnotationClick)
            if let existingAnn = annotations.reversed().first(where: {
                $0.tool == .text && $0.hitTest(point: point)
            }) {
                selectedAnnotation = existingAnn
                needsDisplay = true
                // If double-click, immediately enter edit mode
                if let event = NSApp.currentEvent, event.clickCount >= 2 {
                    textEditor.editingAnnotation = existingAnn
                    textEditor.restoreState(from: existingAnn)
                    if let idx = annotations.firstIndex(where: { $0 === existingAnn }) {
                        annotations.remove(at: idx)
                        selectedAnnotation = nil
                    }
                    showTextField(
                        at: existingAnn.textDrawRect.origin,
                        existingText: existingAnn.attributedText,
                        existingFrame: existingAnn.textDrawRect)
                    cachedCompositedImage = nil
                }
            } else if !justDismissedTextEditor {
                // Click on empty space → new text annotation, immediately enter
                // edit. Skipped when this same click just dismissed an open editor
                // (clicking out should close it, not place a new field).
                showTextField(at: point)
            }
        }
    }

    private func updateAnnotation(at point: NSPoint, shiftHeld: Bool = false) {
        guard let annotation = currentAnnotation else { return }
        if let handler = toolHandlers[annotation.tool] {
            handler.update(to: point, shiftHeld: shiftHeld, canvas: self)
        }
    }

    private func finishAnnotation(_ annotation: Annotation) {
        if let handler = toolHandlers[annotation.tool] {
            handler.finish(canvas: self)
        }
    }

    /// Handle click on the selected annotation's controls (resize handles, rotation, delete).
    /// Returns true if the click was consumed. Does NOT check the annotation body — that's
    /// handled by the caller's hit-test loop.
    private func handleSelectedAnnotationClick(_ selected: Annotation, at point: NSPoint) -> Bool {
        // Unrotate point for resize handle hit test
        let handleTestPoint: NSPoint
        if selected.rotation != 0 && selected.supportsRotation {
            let center = NSPoint(x: selected.boundingRect.midX, y: selected.boundingRect.midY)
            let cos_r = cos(-selected.rotation)
            let sin_r = sin(-selected.rotation)
            let dx = point.x - center.x
            let dy = point.y - center.y
            handleTestPoint = NSPoint(
                x: center.x + dx * cos_r - dy * sin_r,
                y: center.y + dx * sin_r + dy * cos_r)
        } else {
            handleTestPoint = point
        }
        // Two-circle loupe: source-circle resize handle (changes zoom).
        if selected.tool == .loupe, loupeSourceHandleRect != .zero,
           loupeSourceHandleRect.insetBy(dx: -6, dy: -6).contains(point) {
            isResizingLoupeSource = true
            didMoveAnnotation = false
            preMoveSnapshots = [(selected, selected.clone())]
            loupeSourceDragStart = point
            loupeSourceDragOrig = selected.loupeSourceRect ?? .zero
            cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
            NSCursor.closedHand.set()
            needsDisplay = true
            return true
        }
        // Check resize handles (populated by drawAnnotationControls)
        for (handleIdx, handleEntry) in annotationResizeHandleRects.enumerated() {
            let (handle, rect) = handleEntry
            if rect.insetBy(dx: -4, dy: -4).contains(handleTestPoint) {
                isResizingAnnotation = true
                // Snapshot for undo + change detection (resize records an edit).
                preMoveSnapshots = [(selected, selected.clone())]
                // Build cache of non-selected annotations for fast resize rendering
                cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
                annotationResizeHandle = handle
                annotationResizeOrigStart = selected.startPoint
                annotationResizeOrigEnd = selected.endPoint
                annotationResizeOrigTextOrigin = selected.textDrawRect.origin
                annotationResizeMouseStart = point
                annotationResizeAnchorIndex = -1
                if let anchors = selected.anchorPoints, anchors.count >= 3, handleIdx >= 2 {
                    let anchorIdx = handleIdx - 2 + 1
                    if anchorIdx > 0 && anchorIdx < anchors.count - 1 {
                        annotationResizeAnchorIndex = anchorIdx
                        annotationResizeOrigControlPoint = anchors[anchorIdx]
                    }
                } else if handle == .none || (handle != .bottomLeft && handle != .topRight) {
                    if annotationResizeAnchorIndex < 0 {
                        annotationResizeOrigControlPoint =
                            selected.controlPoint
                            ?? NSPoint(
                                x: (selected.startPoint.x + selected.endPoint.x) / 2,
                                y: (selected.startPoint.y + selected.endPoint.y) / 2
                            )
                    }
                }
                NSCursor.closedHand.set()
                needsDisplay = true
                return true
            }
        }
        // Check rotation handle
        if annotationRotateHandleRect != .zero
            && annotationRotateHandleRect.insetBy(dx: -6, dy: -6).contains(point)
        {
            isRotatingAnnotation = true
            // Snapshot for undo + change detection (rotate records an edit).
            preMoveSnapshots = [(selected, selected.clone())]
            cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
            let center = NSPoint(x: selected.boundingRect.midX, y: selected.boundingRect.midY)
            rotationStartAngle = atan2(point.x - center.x, point.y - center.y)
            rotationOriginal = selected.rotation
            NSCursor.closedHand.set()
            needsDisplay = true
            return true
        }
        // Check edit button (text annotations only)
        if selected.tool == .text && annotationEditButtonRect != .zero && annotationEditButtonRect.contains(point) {
            textEditor.restoreState(from: selected)
            if let idx = annotations.firstIndex(where: { $0 === selected }) {
                annotations.remove(at: idx)
                selectedAnnotation = nil
            }
            showTextField(
                at: selected.textDrawRect.origin, existingText: selected.attributedText,
                existingFrame: selected.textDrawRect)
            needsDisplay = true
            return true
        }
        // Check delete button
        if annotationDeleteButtonRect.contains(point) {
            if let idx = annotations.firstIndex(where: { $0 === selected }) {
                annotations.remove(at: idx)
                undoStack.append(.deleted(selected, idx))
                redoStack.removeAll()
            }
            selectedAnnotation = nil
            needsDisplay = true
            return true
        }
        // Double-click on text annotation — enter edit mode
        if selected.tool == .text && selected.hitTest(point: point) {
            if let event = NSApp.currentEvent, event.clickCount >= 2 {
                textEditor.editingAnnotation = selected
                textEditor.restoreState(from: selected)
                if let idx = annotations.firstIndex(where: { $0 === selected }) {
                    annotations.remove(at: idx)
                    selectedAnnotation = nil
                }
                showTextField(
                    at: selected.textDrawRect.origin, existingText: selected.attributedText,
                    existingFrame: selected.textDrawRect)
                cachedCompositedImage = nil
                return true
            }
        }
        // Two-circle loupe: pressing the small SOURCE circle drags it
        // independently (re-roots what's magnified), with the connecting line
        // auto-adjusting. Check this BEFORE the lens body so the source wins when
        // the press is over it but not over the lens.
        if selected.tool == .loupe, let src = selected.loupeSourceRect, src.width > 4 {
            let sr = min(src.width, src.height) / 2 + 6
            let onSource = hypot(point.x - src.midX, point.y - src.midY) <= sr
            let onLens = NSBezierPath(ovalIn: selected.loupeLensSquareRect).contains(point)
            if onSource && !onLens {
                isDraggingLoupeSource = true
                didMoveAnnotation = false
                loupeSourceDragStart = point
                loupeSourceDragOrig = src
                cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
                NSCursor.closedHand.set()
                needsDisplay = true
                return true
            }
        }
        // Click on the annotation body — start drag (annotation already selected)
        if selected.hitTest(point: point) {
            isDraggingAnnotation = true
            didMoveAnnotation = false
            annotationDragStart = point
            cachedAnnotationLayerExcludingSelected = buildAnnotationLayer(excluding: Set(selectedAnnotations.map { ObjectIdentifier($0) }))
            NSCursor.closedHand.set()
            needsDisplay = true
            return true
        }
        return false
    }

    // MARK: - Text Field

    private func showTextField(
        at point: NSPoint, existingText: NSAttributedString? = nil, existingFrame: NSRect = .zero
    ) {
        textEditor.show(
            in: self, at: point, color: currentColor,
            existingText: existingText, existingFrame: existingFrame,
            canvas: self)
        textEditor.textView?.delegate = self
        rebuildToolbarLayout()
        needsDisplay = true
    }

    func cancelTextEditing() {
        textToolDoubleClickCopyDeadline = 0
        textEditor.cancel(canvas: self)
        window?.makeFirstResponder(self)
        rebuildToolbarLayout()
        needsDisplay = true
    }

    private func toggleInputMonitoredRecordingOverlay(forKey key: String) {
        let current = UserDefaults.standard.bool(forKey: key)
        // Turning an option off must still work after access is revoked.
        guard current || hasRecordingInputMonitoringPermission else {
            overlayDelegate?.overlayViewDidRequestInputMonitoringPermission()
            return
        }
        UserDefaults.standard.set(!current, forKey: key)
        rebuildToolbarLayout()
    }

    func commitTextFieldIfNeeded() {
        guard textEditor.isEditing else { return }
        textToolDoubleClickCopyDeadline = 0
        textEditor.commit(canvas: self)
        window?.makeFirstResponder(self)
        rebuildToolbarLayout()
        needsDisplay = true
    }

    // MARK: - Mic Permission & Toggle

    private func toggleMicAudio() {
        let current = UserDefaults.standard.bool(forKey: "recordMicAudio")
        if current {
            // Turning off — no permission needed
            UserDefaults.standard.set(false, forKey: "recordMicAudio")
            stopMicLevelMonitor()
            rebuildToolbarLayout()
            return
        }
        // Turning on — check mic permission first
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            UserDefaults.standard.set(true, forKey: "recordMicAudio")
            rebuildToolbarLayout()
            startMicLevelMonitor()
        case .notDetermined:
            // Lower overlay so the system permission dialog is clickable
            let savedLevel = window?.level
            window?.level = .normal
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    if let saved = savedLevel { self?.window?.level = saved }
                    if granted {
                        UserDefaults.standard.set(true, forKey: "recordMicAudio")
                        self?.startMicLevelMonitor()
                    }
                    self?.rebuildToolbarLayout()
                }
            }
        case .denied, .restricted:
            showMicPermissionAlert()
        @unknown default:
            break
        }
    }

    private func showMicPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = L("Microphone Access Required")
        alert.informativeText =
            L("macshot needs microphone permission to record voice audio. Open System Settings to grant access.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Open Settings"))
        alert.addButton(withTitle: L("Cancel"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            ) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Mic Level Monitor

    func startMicLevelMonitor() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        stopMicLevelMonitor()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        guard MicrophoneDeviceSelection.configureLevelMeter(inputNode,
            savedID: UserDefaults.standard.string(forKey: "selectedMicDeviceUID")) else { return }

        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else { return }

        var peakLevel: Float = 0
        let lock = NSLock()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            var peak: Float = 0
            for i in 0..<frames {
                let val = abs(channelData[0][i])
                if val > peak { peak = val }
            }
            lock.lock()
            peakLevel = peak
            lock.unlock()
        }

        do {
            try engine.start()
        } catch {
            return
        }
        micLevelEngine = engine

        // Poll level at ~20fps and drive the mic button's built-in level meter
        var displayLevel: Float = 0
        micLevelTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            lock.lock()
            let level = peakLevel
            peakLevel = 0
            lock.unlock()
            // Smooth: fast attack, slow release
            displayLevel = level > displayLevel ? level : displayLevel * 0.8 + level * 0.2
            self?.setMicButtonLevel(displayLevel)
        }
    }

    func stopMicLevelMonitor() {
        micLevelTimer?.invalidate()
        micLevelTimer = nil
        micLevelEngine?.inputNode.removeTap(onBus: 0)
        micLevelEngine?.stop()
        micLevelEngine = nil
        setMicButtonLevel(0)
    }

    private func setMicButtonLevel(_ level: Float) {
        // Find mic button in both toolbar strips
        let strips: [ToolbarStripView?] = [bottomStripView, rightStripView]
        for strip in strips {
            if let btn = strip?.buttonViews.first(where: {
                if case .micAudio = $0.action { return true }; return false
            }) {
                btn.micLevel = level
            }
        }
    }

    // MARK: - Context Menu Actions

    /// Add an anchor point to a line/arrow annotation at the position closest to `canvasPoint`.
    /// Inserts the point between the two nearest existing waypoints.
    private func addAnchorPoint(to annotation: Annotation, at canvasPoint: NSPoint) {
        var pts = annotation.waypoints

        // Find which segment the point is closest to, and insert there
        var bestIdx = 1
        var bestDist = CGFloat.greatestFiniteMagnitude
        for i in 1..<pts.count {
            let d = distanceToSegment(point: canvasPoint, from: pts[i - 1], to: pts[i])
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }

        // Project the point onto the segment for exact placement
        let a = pts[bestIdx - 1]
        let b = pts[bestIdx]
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        let t: CGFloat =
            lenSq < 0.001
            ? 0.5
            : max(
                0.05, min(0.95, ((canvasPoint.x - a.x) * dx + (canvasPoint.y - a.y) * dy) / lenSq))
        let projected = NSPoint(x: a.x + t * dx, y: a.y + t * dy)

        pts.insert(projected, at: bestIdx)

        // Store as anchorPoints, update startPoint/endPoint to match
        annotation.anchorPoints = pts
        annotation.startPoint = pts.first!
        annotation.endPoint = pts.last!
        // Clear legacy controlPoint since we're using anchorPoints now
        annotation.controlPoint = nil
    }

    private func distanceToSegment(point: NSPoint, from a: NSPoint, to b: NSPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 0.001 { return hypot(point.x - a.x, point.y - a.y) }
        var t = ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq
        t = max(0, min(1, t))
        let proj = NSPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(point.x - proj.x, point.y - proj.y)
    }

    @objc private func saveAsMenuAction() {
        overlayDelegate?.overlayViewDidRequestSaveAs()
    }

    @objc private func saveToFolderMenuAction() {
        overlayDelegate?.overlayViewDidRequestFileSave()
    }

    // MARK: - Keyboard

    override func flagsChanged(with event: NSEvent) {
        // Re-apply shift constraint immediately when Shift is pressed/released during annotation drag
        if currentAnnotation != nil, let lastPoint = lastDragPoint {
            let shiftHeld = event.modifierFlags.contains(.shift)
            updateAnnotation(at: lastPoint, shiftHeld: shiftHeld)
            needsDisplay = true
        }
    }

    /// Called by the Character Palette when the user selects an emoji.
    override func insertText(_ insertString: Any) {
        guard currentTool == .stamp, let str = insertString as? String, !str.isEmpty else { return }
        currentStampImage = StampEmojis.renderEmoji(str)
        currentStampEmoji = str
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isRecognizingText { return true }
        // Typing in a popover's text field over this canvas (hex color code,
        // emoji search): its shortcuts belong to that field, not the capture.
        if ForeignTextEditing.isActive(outside: window) {
            return ForeignTextEditing.keyEquivalentResult(for: event)
        }
        // The scroll-capture key monitor normally consumes these first; never
        // let ⌘C reach the overlay's own Copy mid-capture (#437).
        if isScrollCapturing, Self.scrollCaptureKeyAction(for: event) == .stopAndCopy {
            overlayDelegate?.overlayViewDidRequestCopyScrollCapture()
            return true
        }
        // Text editing: forward standard commands to the active text view.
        if let tv = textEditView {
            if let action = EditorCommandShortcutManager.action(for: event) {
                if action == .undo { tv.undoManager?.undo() } else { tv.undoManager?.redo() }
                return true
            }
            if KeyboardShortcutMatcher.matches(event, character: "c", modifiers: .command) {
                if tv.selectedRange().length > 0 {
                    tv.copy(nil)
                } else {
                    // No text selected — commit, copy annotation, then deselect
                    // so the purple selection chrome doesn't flash.
                    commitTextFieldIfNeeded()
                    if selectedAnnotations.isEmpty, let last = annotations.last, last.tool == .text {
                        selectedAnnotation = last
                    }
                    copySelectedAnnotations()
                    selectedAnnotations = []
                    needsDisplay = true
                }
                return true
            }
            if KeyboardShortcutMatcher.matches(event, character: "v", modifiers: .command) {
                if NSPasteboard.general.data(forType: Self.annotationPasteboardType) != nil {
                    commitTextFieldIfNeeded()
                    pasteAnnotations()
                    selectedAnnotations = []
                    needsDisplay = true
                } else if NSPasteboard.general.canReadObject(forClasses: [NSString.self], options: nil) {
                    tv.paste(nil)
                } else if isEditorMode {
                    commitTextFieldIfNeeded()
                    _ = pasteImageFromClipboard()
                } else {
                    tv.paste(nil)
                }
                return true
            }
            if KeyboardShortcutMatcher.matches(event, character: "x", modifiers: .command) {
                tv.cut(nil)
                return true
            }
            if KeyboardShortcutMatcher.matches(event, character: "a", modifiers: .command) {
                tv.selectAll(nil)
                return true
            }
        }

        // Annotation copy/paste/duplicate (no text editing active).
        if state == .selected {
            if KeyboardShortcutMatcher.matches(event, character: "c", modifiers: .command) {
                if !selectedAnnotations.isEmpty {
                    copySelectedAnnotations()
                } else if event.timestamp - lastMouseUpAt < Self.injectedCopyWindow {
                    // Another app's synthetic ⌘C right after a drag: swallow it.
                } else {
                    overlayDelegate?.overlayViewDidConfirm()
                }
                return true
            }
            if KeyboardShortcutMatcher.matches(event, character: "v", modifiers: .command) {
                if NSPasteboard.general.data(forType: Self.annotationPasteboardType) != nil {
                    pasteAnnotations()
                    return true
                }
                if pasteImageFromClipboard() { return true }
            }
            if KeyboardShortcutMatcher.matches(event, character: "d", modifiers: .command),
               !selectedAnnotations.isEmpty {
                duplicateSelectedAnnotations()
                return true
            }
            if let action = EditorCommandShortcutManager.action(for: event) {
                if action == .undo { undo() } else { redo() }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if isRecognizingText {
            if event.keyCode == 53 {  // Escape abandons the OCR run
                overlayDelegate?.overlayViewDidCancel()
            }
            return
        }
        // Recording setup allows Move and Escape, without activating screenshot
        // tools or output shortcuts. The actual recording uses a separate HUD.
        if isRecording {
            if event.keyCode == 53 { // Escape
                handleToolbarAction(.stopRecord)
            } else if !event.isARepeat, !isKeyboardMoveSelectionActive,
                      eventMatchesToolShortcut(event, action: .moveSelection) {
                _ = startKeyboardMoveSelection()
            }
            return
        }

        // Character-based so the shortcut follows QWERTZ/AZERTY/Dvorak.
        if state == .idle && snapMode != .off
            && KeyboardShortcutMatcher.matches(event, character: "f", modifiers: [])
        {
            selectionRect = bounds
            state = .selected
            hoveredSnapRect = nil
            if !hasPendingSelectionAction { showToolbars = true }
            overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
            runPendingSelectionActions()
            needsDisplay = true
            return
        }

        // R restores the previous capture region while the overlay is still
        // waiting for a selection. Once selected, R keeps its normal Rectangle
        // tool shortcut behavior.
        if state == .idle, !isEditorMode, textEditView == nil,
           KeyboardShortcutMatcher.matches(event, character: "r", modifiers: []) {
            overlayDelegate?.overlayViewDidRequestRestoreLastSelection()
            return
        }

        // Arrow keys nudge the selected annotations: 1 pt, or 10 pt with Shift.
        if (123...126).contains(event.keyCode), state == .selected, textEditView == nil,
           !selectedAnnotations.isEmpty, !isDraggingAnnotation, !isResizingAnnotation, !isRotatingAnnotation,
           KeyboardShortcutMatcher.modifiers(in: event).subtracting(.shift).isEmpty {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: NSPoint
            switch event.keyCode {
            case 123: delta = NSPoint(x: -step, y: 0)
            case 124: delta = NSPoint(x: step, y: 0)
            case 125: delta = NSPoint(x: 0, y: -step)
            default: delta = NSPoint(x: 0, y: step)
            }
            nudgeSelectedAnnotations(by: delta)
            return
        }

        // Space: reposition shape/selection mid-drag (design tool convention).
        // When it is not actionable, still consume it so key repeat never falls
        // through to AppKit's "unhandled key" beep while the overlay is focused.
        if event.keyCode == 49 && textEditView == nil
            && !event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.option)
            && !event.modifierFlags.contains(.control)
        {
            // Swallow all repeats while repositioning to prevent system beep
            if spaceRepositioning { return }

            if !event.isARepeat {
                let isDrawingAnnotation =
                    currentAnnotation != nil && currentAnnotation!.tool != .pencil
                    && currentAnnotation!.tool != .marker
                let isResizingExistingAnnotation = isResizingAnnotation && selectedAnnotation != nil
                let isResizingCaptureSelection = isResizingSelection
                let isDraggingNewSelection = state == .selecting

                if isDrawingAnnotation || isResizingExistingAnnotation
                    || isResizingCaptureSelection || isDraggingNewSelection
                {
                    spaceRepositioning = true
                    if isDrawingAnnotation {
                        spaceRepositionLast = lastDragPoint ?? currentCanvasMousePoint ?? .zero
                    } else if isResizingExistingAnnotation {
                        spaceRepositionLast = currentCanvasMousePoint ?? annotationResizeMouseStart
                    } else if isResizingCaptureSelection, let windowPoint = window?.mouseLocationOutsideOfEventStream {
                        spaceRepositionLast = convert(windowPoint, from: nil)
                    } else if let windowPoint = window?.mouseLocationOutsideOfEventStream {
                        spaceRepositionLast = convert(windowPoint, from: nil)
                    }
                    return
                }
            }
            // Space may be a user-configured action shortcut (Copy, Save, Pin, …).
            // The reposition feature only owns Space during an active drag, so an
            // idle press must go through the same dispatch as every other key (#292).
            if !event.isARepeat, state == .selected,
               let action = ToolShortcutManager.lookupAction(for: " ", inEditor: isEditorMode) {
                switch action {
                case .moveSelection:
                    if !isKeyboardMoveSelectionActive {
                        _ = startKeyboardMoveSelection()
                    }
                case .detach:
                    if shouldAllowDetach() { handleToolbarAction(.detach) }
                case .pin, .scrollCapture:
                    if !isEditorMode { handleToolbarAction(action) }
                default:
                    handleToolbarAction(action)
                }
                return
            }
            // Unbound Space is still consumed so key repeat never falls through
            // to AppKit's "unhandled key" beep while the overlay is focused.
            return
        }

        switch event.keyCode {
        case 53:  // Escape
            if isScrollCapturing {
                overlayDelegate?.overlayViewDidRequestCancelScrollCapture()
                return
            }
            if isAnchoredSelecting {
                cancelAnchoredSelection()
                return
            }
            if colorWheel.isVisible && colorWheel.isSticky {
                colorWheel.dismiss()
                needsDisplay = true
            } else if textEditView != nil {
                cancelTextEditing()
            } else if PopoverHelper.isVisible {
                PopoverHelper.dismiss()
            } else if !selectedAnnotations.isEmpty {
                selectedAnnotations = []
                needsDisplay = true
            } else {
                overlayDelegate?.overlayViewDidCancel()
            }
        case 48:  // Tab
            if state == .idle {
                // Cycle capture snapping: window -> off -> element.
                snapMode = snapMode.next
                hoveredSnapRect = nil
                hoveredSnapWindowID = nil
                needsDisplay = true
                // Notify other overlays to redraw (for multi-monitor setups)
                overlayDelegate?.overlayViewDidChangeSnapMode()
                // Element mode stays selected so it works on the next capture once granted.
                if snapMode == .element && !AXIsProcessTrusted() {
                    showOverlayError(L("Accessibility Access Required"))
                    overlayDelegate?.overlayViewDidRequestAccessibilityPermission()
                    return
                }
                if snapMode != .off {
                    querySnapTarget(at: NSEvent.mouseLocation)
                }
            }
        case 36, 76:  // Return / numpad Enter — quick capture (respects quickCaptureMode setting)
            if textEditView == nil, state == .selected {
                overlayDelegate?.overlayViewDidRequestQuickSave()
            }
        case 51, 117:  // Backspace / Forward-Delete — remove selected annotation(s)
            guard textEditView == nil, state == .selected, !selectedAnnotations.isEmpty else { break }
            for ann in selectedAnnotations {
                if let idx = annotations.firstIndex(where: { $0 === ann }) {
                    annotations.remove(at: idx)
                    undoStack.append(.deleted(ann, idx))
                }
            }
            redoStack.removeAll()
            selectedAnnotations = []
            cachedCompositedImage = nil
            needsDisplay = true
        default:
            // Auto-measure: hold "1" = vertical preview, hold "2" = horizontal preview
            if state == .selected && currentTool == .measure && textEditView == nil
                && !startsInSelectionMoveMode && !event.modifierFlags.contains(.command)
            {
                if let char = event.charactersIgnoringModifiers {
                    if char == "1" || char == "2" {
                        autoMeasureVertical = (char == "1")
                        if !autoMeasureKeyHeld {
                            autoMeasureKeyHeld = true
                            updateAutoMeasurePreview()
                        }
                        return
                    }
                }
            }
            // Single-key tool shortcuts (only when selected, not editing text, no modifiers)
            if state == .selected && textEditView == nil && !event.modifierFlags.contains(.command)
                && !event.modifierFlags.contains(.option) && !event.modifierFlags.contains(.control)
            {
                let action = KeyboardShortcutMatcher.toolCharacters(for: event)
                    .lazy
                    .compactMap { [isEditorMode] in ToolShortcutManager.lookupAction(for: $0, inEditor: isEditorMode) }
                    .first
                if let action {
                    if case .tool(.crop) = action, event.isARepeat { return }
                    switch action {
                    case .moveSelection:
                        if !isKeyboardMoveSelectionActive {
                            _ = startKeyboardMoveSelection()
                        }
                    case .detach:
                        if shouldAllowDetach() { handleToolbarAction(.detach) }
                    case .pin, .scrollCapture:
                        if !isEditorMode { handleToolbarAction(action) }
                    default:
                        handleToolbarAction(action)
                    }
                    return
                }
            }
            if event.modifierFlags.contains(.command) {
                // Editing and history commands are handled in performKeyEquivalent.
                // Only Cmd+S and zoom shortcuts remain here.
                if KeyboardShortcutMatcher.matches(event, character: "s", modifiers: .command) {
                    if state == .selected {
                        overlayDelegate?.overlayViewDidRequestSave()
                    }
                    return
                }
                let commandModifiers = KeyboardShortcutMatcher.modifiers(in: event)
                let isCommandCharacter = commandModifiers == .command
                    || commandModifiers == [.command, .shift]
                let commandCharacter = KeyboardShortcutMatcher.semanticCharacter(for: event)
                if isCommandCharacter && commandCharacter == "0" {
                    // Cmd+0 resets zoom in the editor only; the capture overlay
                    // doesn't zoom.
                    if isInsideScrollView, let sv = enclosingScrollView {
                        sv.magnification = 1.0
                        findTopBar()?.updateZoom(1.0)
                    }
                    return
                }
                if isInsideScrollView {
                    if isCommandCharacter && (commandCharacter == "=" || commandCharacter == "+") {
                        if let sv = enclosingScrollView, let doc = sv.documentView {
                            let newMag = min(sv.maxMagnification, sv.magnification * 1.25)
                            sv.setMagnification(newMag, centeredAt: NSPoint(x: doc.bounds.midX, y: doc.bounds.midY))
                            findTopBar()?.updateZoom(newMag)
                        }
                        return
                    }
                    if isCommandCharacter && commandCharacter == "-" {
                        if let sv = enclosingScrollView, let doc = sv.documentView {
                            let newMag = max(sv.minMagnification, sv.magnification / 1.25)
                            sv.setMagnification(newMag, centeredAt: NSPoint(x: doc.bounds.midX, y: doc.bounds.midY))
                            findTopBar()?.updateZoom(newMag)
                        }
                        return
                    }
                    if isCommandCharacter && commandCharacter == "1" {
                        if let sv = enclosingScrollView, let doc = sv.documentView {
                            let unscaledW = doc.frame.width / sv.magnification
                            let unscaledH = doc.frame.height / sv.magnification
                            guard unscaledW > 0, unscaledH > 0 else { return }
                            let clipSize = sv.contentView.bounds.size
                            let fitMag = min(clipSize.width / unscaledW, clipSize.height / unscaledH)
                            let clamped = max(sv.minMagnification, min(sv.maxMagnification, fitMag))
                            sv.magnification = clamped
                            findTopBar()?.updateZoom(clamped)
                        }
                        return
                    }
                }
            }
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if isKeyboardMoveSelectionActive && eventEndsKeyboardMoveSelection(event) {
            endKeyboardMoveSelection()
            return
        }
        if event.keyCode == 49 && spaceRepositioning {
            spaceRepositioning = false
            return
        }
        if event.keyCode == 49 && textEditView == nil
            && !event.modifierFlags.contains(.command)
            && !event.modifierFlags.contains(.option)
            && !event.modifierFlags.contains(.control)
        {
            return
        }
        // Clear auto-measure preview on key release (click to commit instead)
        if let char = event.charactersIgnoringModifiers, char == "1" || char == "2" {
            if autoMeasureKeyHeld {
                autoMeasureKeyHeld = false
                autoMeasurePreview = nil
                autoMeasureBitmapCtx = nil  // free cached bitmap
                needsDisplay = true
                return
            }
        }
        super.keyUp(with: event)
    }

    // MARK: - Annotation Copy/Paste

    private static let annotationPasteboardType = NSPasteboard.PasteboardType("com.sw33tlie.macshot.annotations")

    /// Copy selected annotations to the pasteboard.
    func copySelectedAnnotations() {
        let toCopy = selectedAnnotations.isEmpty ? [] : selectedAnnotations
        guard !toCopy.isEmpty else { return }
        guard let data = AnnotationSerializer.encode(toCopy) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: Self.annotationPasteboardType)
    }

    /// Paste annotations from the pasteboard, offset slightly so they're visible.
    func pasteAnnotations() {
        let pb = NSPasteboard.general
        guard let data = pb.data(forType: Self.annotationPasteboardType),
              let pasted = AnnotationSerializer.decode(data) else { return }
        selectedAnnotations = []
        var newAnnotations: [Annotation] = []
        for ann in pasted {
            let copy = ann.clone()
            copy.move(dx: 15, dy: -15)
            annotations.append(copy)
            undoStack.append(.added(copy))
            newAnnotations.append(copy)
        }
        redoStack.removeAll()
        selectedAnnotations = newAnnotations
        selectToolForNewAnnotationsInMoveMode()
        cachedCompositedImage = nil
        needsDisplay = true
    }

    /// A capture still in move mode has no tool, so pasted or duplicated
    /// annotations would show as selected but every drag would move the
    /// selection. Switch to Select, as pasting an image already does.
    private func selectToolForNewAnnotationsInMoveMode() {
        guard startsInSelectionMoveMode else { return }
        currentTool = .select
        rebuildToolbarLayout()
    }

    /// Duplicate the selected annotations in place (Cmd+D) — same offset behavior
    /// as copy+paste, but the user's clipboard is left untouched.
    func duplicateSelectedAnnotations() {
        let toDuplicate = selectedAnnotations
        guard !toDuplicate.isEmpty else { return }
        // Fresh groupID per action: a multi-duplicate undoes as one step, and the
        // clone doesn't inherit the source's groupID (which would batch its undo
        // with unrelated entries, e.g. auto-redact groups).
        let groupID = toDuplicate.count > 1 ? UUID() : nil
        var newAnnotations: [Annotation] = []
        for ann in toDuplicate {
            let copy = ann.clone()
            copy.groupID = groupID
            copy.move(dx: 15, dy: -15)
            annotations.append(copy)
            undoStack.append(.added(copy))
            newAnnotations.append(copy)
        }
        redoStack.removeAll()
        selectedAnnotations = newAnnotations
        selectToolForNewAnnotationsInMoveMode()
        cachedCompositedImage = nil
        needsDisplay = true
    }

    /// Editor only: paste an image from the clipboard as a draggable stamp placed
    /// below the canvas (auto-expands to fit), mirroring the "Add Capture" flow.
    /// Returns true if an image was found and pasted.
    func pasteImageFromClipboard() -> Bool {
        guard isEditorMode else { return false }
        guard let image = NSImage(pasteboard: NSPasteboard.general), image.size.width > 0, image.size.height > 0 else {
            return false
        }
        addCaptureImage(image)
        return true
    }

    /// Push undo entries for a finished drag/resize/rotate manipulation, but only
    /// for annotations whose geometry actually changed vs the pre-manipulation
    /// snapshot. Recording these makes such edits undoable AND makes them count as
    /// a change (so the editor shows "Done" and prompts on close).
    private func commitAnnotationManipulationUndo() {
        guard !preMoveSnapshots.isEmpty else { return }
        let changed = preMoveSnapshots.filter { Self.annotationGeometryChanged($0.0, $0.1) }
        preMoveSnapshots = []
        var pushed = false
        if changed.count > 1 {
            // A multi-selection moved together undoes together.
            undoStack.append(.annotationsChange(annotationSnapshots: changed))
            pushed = true
        } else if let (ann, snapshot) = changed.first {
            undoStack.append(.propertyChange(annotation: ann, snapshot: snapshot))
            pushed = true
        }
        if pushed {
            redoStack.removeAll()
            cachedCompositedImage = nil
        }
    }

    /// Whether two annotations differ in position/size/rotation (the things a
    /// drag/resize/rotate changes).
    private static func annotationGeometryChanged(_ a: Annotation, _ b: Annotation) -> Bool {
        if a.startPoint != b.startPoint || a.endPoint != b.endPoint { return true }
        if abs(a.rotation - b.rotation) > 0.0001 { return true }
        if a.controlPoint != b.controlPoint { return true }
        if (a.points ?? []) != (b.points ?? []) { return true }
        if (a.anchorPoints ?? []) != (b.anchorPoints ?? []) { return true }
        if a.textDrawRect != b.textDrawRect { return true }
        if a.loupeSourceRect != b.loupeSourceRect { return true }
        if abs(a.loupeMagnification - b.loupeMagnification) > 0.0001 { return true }
        return false
    }

    // MARK: - Undo/Redo

    func undo() {
        guard let entry = undoStack.last else { return }
        undoStack.removeLast()
        switch entry {
        case .added(let ann):
            // Undo an addition — handle batch (groupID) or single
            if let groupID = ann.groupID {
                var batch: [UndoEntry] = [.added(ann)]
                while let prev = undoStack.last, prev.annotation.groupID == groupID {
                    undoStack.removeLast()
                    batch.append(prev)
                }
                for e in batch { annotations.removeAll { $0 === e.annotation } }
                if ann.tool == .number { numberCounter = max(0, numberCounter - batch.count) }
                if ann.tool == .translateOverlay { translateEnabled = false; rebuildToolbarLayout() }
                redoStack.append(contentsOf: batch)
                clearHoverIfNeeded(batch.map { $0.annotation })
            } else {
                annotations.removeAll { $0 === ann }
                if ann.tool == .number { numberCounter = max(0, numberCounter - 1) }
                if ann.tool == .translateOverlay { translateEnabled = false; rebuildToolbarLayout() }
                redoStack.append(.added(ann))
                clearHoverIfNeeded([ann])
            }
        case .deleted(let ann, let idx):
            // Undo a deletion — re-insert at original position
            let safeIdx = min(idx, annotations.count)
            annotations.insert(ann, at: safeIdx)
            if ann.tool == .number { numberCounter += 1 }
            redoStack.append(.deleted(ann, idx))
        case .propertyChange(let ann, let snapshot):
            // Undo property change — swap current state with snapshot
            let currentSnapshot = ann.clone()
            ann.copyProperties(from: snapshot)
            redoStack.append(.propertyChange(annotation: ann, snapshot: currentSnapshot))
            cachedCompositedImage = nil
        case .imageTransform(let previousImage, let previousSnapped, let snapshots):
            // Undo crop/flip — swap the current image with the saved one, and the
            // annotations the transform moved with their saved geometry.
            let currentImage = screenshotImage?.copy() as? NSImage ?? previousImage
            let currentSnapped = previousSnapped != nil ? snappedWindowImage : nil
            redoStack.append(.imageTransform(previousImage: currentImage,
                                             previousSnappedWindowImage: currentSnapped,
                                             annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedOpaqueRect = nil
            screenshotImage = previousImage
            if previousSnapped != nil { snappedWindowImage = previousSnapped }
            // Update selectionRect to match restored image size
            if isEditorMode {
                selectionRect = NSRect(origin: .zero, size: previousImage.size)
                layoutEditorDocument(forImageSize: previousImage.size)
            }
            rebindEffectSourcesToCanvas()
            cachedCompositedImage = nil
            resetZoom()
        case .measureCalibration(let previous, let snapshots):
            let current = measureCalibration
            measureCalibration = previous
            redoStack.append(.measureCalibration(previous: current,
                                                 annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedCompositedImage = nil
            refreshToolOptionsAfterMeasureScaleChange()
        case .annotationsChange(let snapshots):
            redoStack.append(.annotationsChange(annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedCompositedImage = nil
        }
        needsDisplay = true
    }

    /// Put each annotation back to its snapshot; returns snapshots of the state
    /// it had just before, for the opposite stack.
    private func restoreAnnotationSnapshots(_ snapshots: [(Annotation, Annotation)]) -> [(Annotation, Annotation)] {
        snapshots.map { ann, snapshot in
            let current = ann.clone()
            ann.copyProperties(from: snapshot)
            return (ann, current)
        }
    }

    private func clearHoverIfNeeded(_ removed: [Annotation]) {
        var changed = false
        if let h = hoveredAnnotation, removed.contains(where: { $0 === h }) {
            hoveredAnnotationClearTimer?.invalidate()
            hoveredAnnotationClearTimer = nil
            hoveredAnnotation = nil
            changed = true
        }
        let beforeCount = selectedAnnotations.count
        selectedAnnotations.removeAll { ann in removed.contains(where: { $0 === ann }) }
        if selectedAnnotations.count != beforeCount {
            changed = true
        }
    }

    func redo() {
        guard let entry = redoStack.last else { return }
        isReplayingRedo = true
        defer { isReplayingRedo = false }
        redoStack.removeLast()
        switch entry {
        case .added(let ann):
            if let groupID = ann.groupID {
                var batch: [UndoEntry] = [.added(ann)]
                while let next = redoStack.last, next.annotation.groupID == groupID {
                    redoStack.removeLast()
                    batch.append(next)
                }
                for e in batch { annotations.append(e.annotation) }
                if ann.tool == .number { numberCounter += batch.count }
                undoStack.append(contentsOf: batch)
            } else {
                annotations.append(ann)
                if ann.tool == .number { numberCounter += 1 }
                undoStack.append(.added(ann))
            }
        case .deleted(let ann, let idx):
            // Redo a deletion — remove again
            annotations.removeAll { $0 === ann }
            if ann.tool == .number { numberCounter = max(0, numberCounter - 1) }
            undoStack.append(.deleted(ann, idx))
        case .propertyChange(let ann, let snapshot):
            // Redo property change — swap again
            let currentSnapshot = ann.clone()
            ann.copyProperties(from: snapshot)
            undoStack.append(.propertyChange(annotation: ann, snapshot: currentSnapshot))
            cachedCompositedImage = nil
        case .imageTransform(let redoImage, let redoSnapped, let snapshots):
            // Redo crop/flip — swap back
            let currentImage = screenshotImage?.copy() as? NSImage ?? redoImage
            let currentSnapped = redoSnapped != nil ? snappedWindowImage : nil
            undoStack.append(.imageTransform(previousImage: currentImage,
                                             previousSnappedWindowImage: currentSnapped,
                                             annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedOpaqueRect = nil
            screenshotImage = redoImage
            if redoSnapped != nil { snappedWindowImage = redoSnapped }
            if isEditorMode {
                selectionRect = NSRect(origin: .zero, size: redoImage.size)
                layoutEditorDocument(forImageSize: redoImage.size)
            }
            rebindEffectSourcesToCanvas()
            cachedCompositedImage = nil
            if !isInsideScrollView { resetZoom() }
        case .measureCalibration(let next, let snapshots):
            let current = measureCalibration
            measureCalibration = next
            undoStack.append(.measureCalibration(previous: current,
                                                 annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedCompositedImage = nil
            refreshToolOptionsAfterMeasureScaleChange()
        case .annotationsChange(let snapshots):
            undoStack.append(.annotationsChange(annotationSnapshots: restoreAnnotationSnapshots(snapshots)))
            cachedCompositedImage = nil
        }
        needsDisplay = true
    }

    // MARK: - Annotation layer cache

    /// Render all committed annotations into a transparent bitmap (canvas-space, no zoom).
    /// Reused across frames until annotations change, avoiding per-frame iteration.
    private func annotationLayerImage() -> NSImage {
        if let cached = cachedAnnotationLayer { return cached }
        let image = renderAnnotationBitmap(annotations: annotations)
        cachedAnnotationLayer = image
        return image
    }

    var annotationLayerCache: NSImage? { cachedAnnotationLayer }

    /// Incrementally add a newly committed annotation onto a previous cache snapshot.
    /// Avoids a full rebuild which can cause a visible lag (cursor disappears for a frame).
    func appendToAnnotationCache(_ annotation: Annotation, previousCache: NSImage) {
        guard let existingCG = previousCache.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        let size = bounds.size
        let scale = window?.backingScaleFactor ?? 2.0
        let pxW = Int(ceil(size.width * scale))
        let pxH = Int(ceil(size.height * scale))
        let colorSpace = window?.screen?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cgCtx = CGContext(
            data: nil, width: pxW, height: pxH,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        cgCtx.scaleBy(x: scale, y: scale)

        // Draw existing cache
        cgCtx.draw(existingCG, in: CGRect(origin: .zero, size: size))

        // Draw new annotation on top
        let nsCtx = NSGraphicsContext(cgContext: cgCtx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        annotation.draw(in: nsCtx)
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgCtx.makeImage() else { return }
        cachedAnnotationLayer = NSImage(cgImage: cgImage, size: size)
    }

    /// Build annotation layer excluding specific annotations (used during drag/resize).
    /// Skips the highlight dim: while dragging/resizing, the dim is a moving union
    /// of ALL highlights, so it's drawn live in the draw pass over this static
    /// layer rather than baked here (which would dim using stale positions and
    /// double up with the live pass).
    private func buildAnnotationLayer(excluding: Set<ObjectIdentifier>) -> NSImage {
        let filtered = annotations.filter { !excluding.contains(ObjectIdentifier($0)) }
        return renderAnnotationBitmap(annotations: filtered, skipHighlightDim: true)
    }

    /// Render annotations into a fixed bitmap at the current backing scale.
    /// Uses CGBitmapContext with the window's color space so colors match exactly.
    /// Returns an NSImage backed by a CGImage so AppKit never re-invokes a
    /// drawing handler when the image is drawn into a zoomed context.
    private func renderAnnotationBitmap(annotations: [Annotation], skipHighlightDim: Bool = false) -> NSImage {
        let size = bounds.size
        let scale = window?.backingScaleFactor ?? 2.0
        let pxW = Int(ceil(size.width * scale))
        let pxH = Int(ceil(size.height * scale))
        let colorSpace = window?.screen?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cgCtx = CGContext(
            data: nil, width: pxW, height: pxH,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return NSImage(size: size) }
        // Scale so drawing in points maps to pixels
        cgCtx.scaleBy(x: scale, y: scale)

        let nsCtx = NSGraphicsContext(cgContext: cgCtx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        for annotation in annotations where annotation.tool == .pixelate {
            annotation.draw(in: nsCtx)
        }
        // Spotlight dim: a single union pass over all highlight rects, after the
        // censor effects and before the shape annotations (so shapes stay
        // readable over the dimming). Highlights' own draw() only adds a border.
        if !skipHighlightDim {
            Annotation.drawHighlightDim(for: annotations, in: highlightDimBounds)
        }
        for annotation in annotations where annotation.tool != .pixelate {
            annotation.draw(in: nsCtx)
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgCtx.makeImage() else { return NSImage(size: size) }
        return NSImage(cgImage: cgImage, size: size)
    }

    // MARK: - Output

    /// Render screenshot + all existing annotations into a full-size image.
    /// Used as source for pixelate/blur so they operate on the composited result.
    func compositedImage() -> NSImage? {
        if let cached = cachedCompositedImage { return cached }
        guard let screenshot = captureSourceImage ?? screenshotImage else { return nil }
        if annotations.isEmpty { return screenshot }

        let drawRect = captureDrawRect
        let dimBounds = highlightDimBounds
        let annotationsCopy = annotations
        var success = false
        let image = NSImage(size: drawRect.size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current else {
                return true
            }
            screenshot.draw(
                in: NSRect(origin: .zero, size: drawRect.size), from: .zero, operation: .copy,
                fraction: 1.0)
            // Translate so annotations at selectionRect coords render correctly
            context.cgContext.translateBy(x: -drawRect.origin.x, y: -drawRect.origin.y)
            // Censor annotations render first so other annotations appear on top
            for annotation in annotationsCopy where annotation.tool == .pixelate {
                annotation.draw(in: context)
            }
            Annotation.drawHighlightDim(for: annotationsCopy, in: dimBounds)
            for annotation in annotationsCopy where annotation.tool != .pixelate {
                annotation.draw(in: context)
            }
            success = true
            return true
        }
        if !success {
            _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        if !success { return screenshot }
        cachedCompositedImage = image
        return image
    }
    func captureSelectedRegion() -> NSImage? {
        return renderSelectedRegion(includeAnnotations: true)
    }

    /// Capture the selected region WITHOUT annotations — just the raw screenshot.
    /// Used for editable history: the raw image is stored alongside annotation data.
    func captureSelectedRegionRaw() -> NSImage? {
        return renderSelectedRegion(includeAnnotations: false)
    }

    /// Determine the source image's actual pixel scale so we render at
    /// native resolution instead of relying on lockFocus() which always
    /// picks the highest backing scale of any connected display.  This
    /// prevents interpolation-upscaling when a 1x external monitor is
    /// captured while a Retina display is also connected.
    private var captureRenderScale: CGFloat {
        if let screenshot = captureSourceImage ?? screenshotImage,
            let cg = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            return CGFloat(cg.width) / screenshot.size.width
        }
        return window?.backingScaleFactor ?? 2.0
    }

    /// The selection snapped to pixel boundaries — exactly the region
    /// `captureSelectedRegion()` renders. Overlay coordinates only: in the
    /// editor the selection is the document, not a place on screen.
    var pixelSnappedSelectionRect: NSRect {
        pixelSnapped(selectionRect, scale: captureRenderScale)
    }

    // Snap selection rect to pixel boundaries to prevent sub-pixel
    // interpolation blur (especially visible on 1x non-Retina displays
    // where fractional mouse coordinates aren't absorbed by 2x scaling).
    private func pixelSnapped(_ rect: NSRect, scale: CGFloat) -> NSRect {
        NSRect(
            x: round(rect.origin.x * scale) / scale,
            y: round(rect.origin.y * scale) / scale,
            width: round(rect.width * scale) / scale,
            height: round(rect.height * scale) / scale
        )
    }

    private func renderSelectedRegion(includeAnnotations: Bool) -> NSImage? {
        guard selectionRect.width > 0, selectionRect.height > 0 else { return nil }

        let scale = captureRenderScale
        let snappedRect = pixelSnapped(selectionRect, scale: scale)

        let pixelW = Int(snappedRect.width * scale)
        let pixelH = Int(snappedRect.height * scale)
        guard pixelW > 0, pixelH > 0 else { return nil }
        // Use the source image's color space to avoid expensive color conversion on render.
        // Fall back to sRGB if unavailable.
        let cs: CGColorSpace
        if let screenshot = captureSourceImage ?? screenshotImage,
           let cg = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let srcCS = cg.colorSpace {
            cs = srcCS
        } else {
            cs = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard
            let cgCtx = CGContext(
                data: nil,
                width: pixelW, height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: pixelW * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            )
        else { return nil }

        // Disable interpolation for pixel-perfect output — the screenshot
        // pixels should map 1:1 to the output without any filtering.
        cgCtx.interpolationQuality = .none
        // Scale the CG context so drawing in points maps to the correct pixels.
        cgCtx.scaleBy(x: scale, y: scale)
        cgCtx.translateBy(x: -snappedRect.origin.x, y: -snappedRect.origin.y)

        let nsContext = NSGraphicsContext(cgContext: cgCtx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        if let screenshot = captureSourceImage ?? screenshotImage {
            // In editor mode the image is at selectionRect (natural size);
            // in overlay mode it fills bounds (full screen).
            let drawRect = captureDrawRect
            screenshot.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
        }

        if includeAnnotations {
            // Match the live draw order: censor effects first, then the spotlight
            // dim (union of highlight rects), then the regular shape annotations
            // on top — so the exported image matches what's on screen.
            for annotation in annotations where annotation.tool == .pixelate {
                annotation.draw(in: nsContext)
            }
            Annotation.drawHighlightDim(for: annotations, in: highlightDimBounds)
            for annotation in annotations where annotation.tool != .pixelate {
                annotation.draw(in: nsContext)
            }
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgCtx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: snappedRect.size)
    }

    // MARK: - Cleanup

    deinit {
        if let magnifierKeyMonitor { NSEvent.removeMonitor(magnifierKeyMonitor) }
        if let magnifierFlagsMonitor { NSEvent.removeMonitor(magnifierFlagsMonitor) }
    }

    /// Pre-set a selection (used by delay capture to restore the previous region)
    func snapshotEditorState() -> OverlayEditorState {
        return OverlayEditorState(
            screenshotImage: screenshotImage,
            selectionRect: selectionRect,
            annotations: annotations,
            undoStack: undoStack,
            redoStack: redoStack,
            currentTool: currentTool,
            currentColor: currentColor,
            currentStrokeWidth: currentStrokeWidth,
            currentMarkerSize: currentMarkerSize,
            currentNumberSize: currentNumberSize,
            numberCounter: numberCounter,
            beautifyEnabled: beautifyEnabled,
            beautifyStyleIndex: beautifyStyleIndex,
            effectsPreset: effectsPreset,
            effectsBrightness: effectsBrightness,
            effectsContrast: effectsContrast,
            effectsSaturation: effectsSaturation,
            effectsSharpness: effectsSharpness
        )
    }

    /// Restore editor state.
    /// Translates annotation coordinates by `offset` (the selection origin in the original view).
    func setAnnotations(_ anns: [Annotation]) {
        // Point loupes and censors at the editor's image so they can re-bake
        // (loupes now, censors only if they arrive unbaked or are moved later).
        if let img = screenshotImage {
            let bounds = captureDrawRect
            for ann in anns {
                // Every censor gets a source, not just unbaked ones: moving or
                // resizing it later re-bakes, and without a source it would drop
                // to its translucent preview. An existing bake is kept.
                if ann.tool == .loupe || ann.tool == .pixelate || ann.tool == .blur {
                    ann.sourceImage = img
                    ann.sourceImageBounds = bounds
                    if ann.tool == .loupe { ann.bakeLoupe() }
                    if ann.tool == .pixelate && ann.bakedBlurNSImage == nil { ann.bakePixelate() }
                }
            }
        }
        annotations = anns
        undoStack = anns.map { .added($0) }
        redoStack = []
        adoptMeasureCalibrationFromAnnotationsIfNeeded()
        cachedCompositedImage = nil
        needsDisplay = true
    }

    func applySelection(_ rect: NSRect) {
        selectionRect = rect
        selectionStart = rect.origin
        state = .selected
        if !hasPendingSelectionAction { showToolbars = true }
        runPendingSelectionActions()
        needsDisplay = true
    }

    func applyFullScreenSelection() {
        selectionRect = bounds
        selectionStart = bounds.origin
        state = .selected
        showToolbars = true
        overlayDelegate?.overlayViewDidFinishSelection(selectionRect)
        needsDisplay = true
    }

    func clearSelection() {
        state = .idle
        selectionRect = .zero
        remoteSelectionRect = .zero
        remoteSelectionFullRect = .zero
        showToolbars = false
        updateResolutionBox()  // remove the box (no selection)
        needsDisplay = true
    }

    // MARK: - Tool options API (used by ToolOptionsRowView)

    func activeStrokeWidthForTool(_ tool: AnnotationTool) -> CGFloat {
        switch tool {
        case .number: return currentNumberSize
        case .marker: return currentMarkerSize
        case .loupe: return currentLoupeSize
        default: return currentStrokeWidth
        }
    }

    func setActiveStrokeWidth(_ value: CGFloat, for tool: AnnotationTool) {
        switch tool {
        case .number:
            currentNumberSize = value
            UserDefaults.standard.set(Double(value), forKey: "numberStrokeWidth")
        case .marker:
            currentMarkerSize = value
            UserDefaults.standard.set(Double(value), forKey: "markerStrokeWidth")
        case .loupe:
            currentLoupeSize = value
            UserDefaults.standard.set(Double(value), forKey: "loupeSize")
        default:
            currentStrokeWidth = value
            UserDefaults.standard.set(Double(value), forKey: "currentStrokeWidth")
        }
        needsDisplay = true
    }

    func setActiveStampSize(_ value: CGFloat) {
        currentStampSize = min(256, max(16, value))
        UserDefaults.standard.set(Double(currentStampSize), forKey: "stampSize")
    }

    func setActiveLoupeMagnification(_ value: CGFloat) {
        currentLoupeMagnification = min(6.0, max(1.1, value))
        UserDefaults.standard.set(Double(currentLoupeMagnification), forKey: "loupeMagnification")
        needsDisplay = true
    }


    /// Invalidate the cached layers so loupe appearance changes (outline color/
    /// toggle) repaint immediately.
    func invalidateLoupeCaches() {
        cachedAnnotationLayer = nil
        cachedAnnotationLayerExcludingSelected = nil
        cachedCompositedImage = nil
    }

    func showColorPickerPopover(target: ColorPickerTarget, anchorView: NSView? = nil, anchorRect: NSRect = .zero) {
        colorPickerTarget = target
        let picker = ColorPickerView()
        let initialColor: NSColor
        switch target {
        case .drawColor: initialColor = currentColor
        case .textBg: initialColor = textEditor.bgColor
        case .textOutline: initialColor = textEditor.outlineColor
        case .textGlyphStroke: initialColor = textEditor.glyphStrokeColor
        case .annotationOutline:
            if let data = UserDefaults.standard.data(forKey: "annotationOutlineColor"),
               let c = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
                initialColor = c
            } else {
                initialColor = .white
            }
        case .loupeOutline:
            let editingLoupe = toolOptionsRowView?.editingAnnotation.flatMap { $0.tool == .loupe ? $0 : nil }
            initialColor = (editingLoupe ?? selectedAnnotations.first { $0.tool == .loupe })?.outlineColor
                ?? currentLoupeOutlineColor
        }
        picker.setColor(initialColor, opacity: currentColorOpacity)
        picker.customColors = customColors
        picker.selectedColorSlot = selectedColorSlot

        picker.onColorChanged = { [weak self] color in
            guard let self = self else { return }
            self.applyPickedColor(color)
            picker.saveToSelectedSlot(color)
            // Update toolbar color swatches without rebuilding (which destroys the popover anchor)
            self.toolOptionsRowView?.updateSwatchColors()
            self.needsDisplay = true
        }
        picker.onOpacityChanged = { [weak self] opacity in
            guard let self = self else { return }
            self.currentColorOpacity = opacity
            OverlayView.lastUsedOpacity = opacity
            UserDefaults.standard.set(Double(opacity), forKey: "lastUsedColorOpacity")
            self.applyColorToSelectedAnnotation()
            self.needsDisplay = true
        }
        picker.onCustomSlotSelected = { [weak self] idx in
            self?.selectedColorSlot = idx
        }
        picker.onCustomColorsChanged = { [weak self] colors in
            self?.customColors = colors
            self?.saveCustomColors()
        }

        let size = picker.preferredSize
        if let anchor = anchorView {
            PopoverHelper.show(picker, size: size, relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if anchorRect != .zero {
            PopoverHelper.showAtPoint(picker, size: size, at: NSPoint(x: anchorRect.midX, y: anchorRect.midY), in: self, preferredEdge: .minY)
        } else {
            PopoverHelper.showAtPoint(picker, size: size, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self, preferredEdge: .minY)
        }
    }

    private func applyPickedColor(_ color: NSColor) {
        switch colorPickerTarget {
        case .drawColor:
            currentColor = color
            applyColorToTextIfEditing()
            applyColorToSelectedAnnotation()
        case .textBg:
            textEditor.bgColor = color
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false) {
                UserDefaults.standard.set(data, forKey: "textBgColor")
            }
        case .textOutline:
            textEditor.outlineColor = color
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false) {
                UserDefaults.standard.set(data, forKey: "textOutlineColor")
            }
        case .textGlyphStroke:
            textEditor.glyphStrokeColor = color
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false) {
                UserDefaults.standard.set(data, forKey: "textGlyphStrokeColor")
            }
            applyGlyphStrokeToLiveTextView()
            applyTextBgOutlineToSelectedAnnotations()
        case .annotationOutline:
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false) {
                UserDefaults.standard.set(data, forKey: "annotationOutlineColor")
            }
            // Apply to selected annotations
            for ann in selectedAnnotations {
                ann.outlineColor = color
            }
            cachedCompositedImage = nil
        case .loupeOutline:
            currentLoupeOutlineColor = color
            currentLoupeOutlineEnabled = true
            if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false) {
                UserDefaults.standard.set(data, forKey: "loupeOutlineColor")
            }
            UserDefaults.standard.set(true, forKey: "loupeOutlineEnabled")
            // Apply to the loupe being edited / selected loupes.
            var targets = selectedAnnotations.filter { $0.tool == .loupe }
            if let editing = toolOptionsRowView?.editingAnnotation, editing.tool == .loupe,
               !targets.contains(where: { $0 === editing }) {
                targets.append(editing)
            }
            for ann in targets {
                ann.outlineColor = color
                ann.loupeOutlineEnabled = true
            }
            cachedAnnotationLayer = nil
            cachedAnnotationLayerExcludingSelected = nil
            cachedCompositedImage = nil
            toolOptionsRowView?.updateSwatchColors()
        }
        needsDisplay = true
    }

    func reset() {
        presetSession = PresetSession()
        state = .idle
        selectionRect = .zero
        selectionIsWindowSnap = false
        snappedWindowID = nil
        snappedWindowImage = nil
        remoteSelectionRect = .zero
        remoteSelectionFullRect = .zero
        annotations.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        currentAnnotation = nil
        currentTool = OverlayView.initialTool
        hasChosenCaptureTool = false
        isDraggingSelection = false
        numberCounter = 0
        showToolbars = false
        dismissResolutionBox()
        bottomStripView?.isHidden = true
        rightStripView?.isHidden = true
        toolOptionsRowView?.isHidden = true
        PopoverHelper.dismiss()
        editorTooltipView?.removeFromSuperview()
        editorTooltipView = nil
        captureSourceImage = nil
        isTranslating = false
        translateEnabled = false
        autoMeasurePreview = nil
        autoMeasureKeyHeld = false
        autoMeasureBitmapCtx = nil
        // The scale belongs to one image; a pooled overlay must not carry it
        // into the next capture.
        measureCalibration = nil
        isAwaitingMeasureReference = false
        nudgeCanvasTimer?.invalidate()
        nudgeCanvasTimer = nil
        nudgeSession = nil
        isKeyboardMoveSelectionActive = false
        isToolbarMoveDragActive = false
        keyboardMoveSelectionShortcut = ""
        pendingAutoAdjustSelection = false
        selectedAnnotation = nil
        isDraggingAnnotation = false
        hoveredAnnotationClearTimer?.invalidate()
        hoveredAnnotationClearTimer = nil
        hoveredAnnotation = nil
        colorWheel.dismiss()
        beautifyEnabled = UserDefaults.standard.bool(forKey: "beautifyEnabled")
        beautifyStyleIndex = UserDefaults.standard.integer(forKey: "beautifyStyleIndex")
        beautifyMode =
            BeautifyMode(rawValue: UserDefaults.standard.integer(forKey: "beautifyMode")) ?? .window
        beautifyPadding = CGFloat(
            UserDefaults.standard.object(forKey: "beautifyPadding") as? Double ?? 48)
        beautifyCornerRadius = CGFloat(
            UserDefaults.standard.object(forKey: "beautifyCornerRadius") as? Double ?? 10)
        beautifyShadowRadius = CGFloat(
            UserDefaults.standard.object(forKey: "beautifyShadowRadius") as? Double ?? 20)
        beautifyBackgroundEnabled = {
            guard UserDefaults.standard.object(forKey: "beautifyBackgroundEnabled") != nil else { return true }
            return UserDefaults.standard.bool(forKey: "beautifyBackgroundEnabled")
        }()
        beautifyBgRadius = CGFloat(
            UserDefaults.standard.object(forKey: "beautifyBgRadius") as? Double ?? 8)
        // The custom-style background is loaded here (not lazily in the
        // beautifyConfig getter) so reads during draw never mutate state.
        customBeautifyBackground = nil
        ensureCustomBeautifyBackgroundLoaded()
        currentLineStyle =
            LineStyle(rawValue: UserDefaults.standard.integer(forKey: "currentLineStyle")) ?? .solid
        currentArrowStyle =
            ArrowStyle(rawValue: UserDefaults.standard.integer(forKey: "currentArrowStyle"))
            ?? .single
        currentRectFillStyle =
            RectFillStyle(rawValue: UserDefaults.standard.integer(forKey: "currentRectFillStyle"))
            ?? .stroke
        currentRectCornerRadius = CGFloat(
            UserDefaults.standard.object(forKey: "currentRectCornerRadius") as? Double ?? 0)
        textEditor.dismiss()
        dismissResolutionBox()
        hidePreSelectionPresetButton()
        lockedAspect = activePreSelectionRatio
        isResizingAnnotation = false
        loupeCursorPoint = .zero
        colorSamplerPoint = .zero
        colorSamplerBitmap = nil
        magnifierShiftWasDown = false
        magnifierOptionWasDown = false
        magnifierCachedCGImage = nil
        magnifierPanelView?.content = nil
        Self.magnifierToggledOn = false
        overlayErrorTimer?.invalidate()
        overlayErrorTimer = nil
        overlayErrorMessage = nil
        hoveredSnapRect = nil
        pendingSnapQueryPoint = nil
        for workItem in browserAccessibilityRetryWorkItems {
            workItem.cancel()
        }
        browserAccessibilityRetryWorkItems.removeAll()
        Self.resetBrowserAccessibilityPreparation()
        isRecording = false
        // Webcam setup preview (if any) — clear so a reused overlay doesn't
        // show a stale camera feed on the next session.
        webcamSetupPreview?.stopPreview()
        webcamSetupPreview?.close()
        webcamSetupPreview = nil
        // Auto-mode flags — these are set per-session by the controller and
        // must NOT leak into the next session.
        autoEnterRecordingMode = false
        autoOCRMode = false
        autoTranslateOverlayMode = false
        autoTranslateOverlayLang = nil
        autoQuickSaveMode = false
        autoScrollCaptureMode = false
        autoConfirmMode = false
        isRecognizingText = false
        pendingDoubleClickCopy = nil
        lastMouseUpAt = -.infinity
        needsDisplay = true
    }
}

// MARK: - NSTextViewDelegate

extension OverlayView: NSTextViewDelegate {
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            textView.insertNewlineIgnoringFieldEditor(self)
            textDidChange(Notification(name: NSText.didChangeNotification))
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTextEditing()
            return true
        }
        return false
    }

    func textDidChange(_ notification: Notification) {
        textEditor.resizeToFit()
        needsDisplay = true
    }
}

// MARK: - AnnotationCanvas conformance

// MARK: - Image Effects helpers

extension OverlayView {
    /// Returns the effects-processed screenshot, cached for performance during draw().
    func effectsProcessedScreenshot(_ screenshot: NSImage) -> NSImage {
        if let cached = cachedEffectsScreenshot { return cached }
        let config = effectsConfig
        guard !config.isIdentity else { return screenshot }
        let processed = ImageEffects.apply(to: screenshot, config: config)
        cachedEffectsScreenshot = processed
        return processed
    }
}

extension OverlayView: AnnotationCanvas {
    var activeAnnotation: Annotation? {
        get { currentAnnotation }
        set { currentAnnotation = newValue }
    }

    func setNeedsDisplay() {
        needsDisplay = true
    }
}

// MARK: - TextEditingCanvas conformance

extension OverlayView: TextEditingCanvas {}

/// Small rounded-rect tooltip view used for editor mode toolbar hover labels.
private class TooltipBackgroundView: NSView {
    var text: String = ""

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: ToolbarLayout.iconColor,
        ]
        ToolbarLayout.bgColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        let pad: CGFloat = 6
        (text as NSString).draw(at: NSPoint(x: pad, y: pad / 2), withAttributes: attrs)
    }
}

/// Compact icon-only control shown in the pre-selection helper. It opens the
/// same ratio/resolution presets as the selected-area size control without
/// turning the idle helper into a full toolbar.
private final class PreSelectionPresetButton: NSButton {
    private var hovered = false
    private var activePreset = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        focusRingType = .none
        setButtonType(.momentaryChange)
        if #available(macOS 11.0, *) {
            let symbol = NSImage(systemSymbolName: "aspectratio", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "rectangle.dashed", accessibilityDescription: nil)
            symbol?.isTemplate = true
            image = symbol
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(hudColorsChanged),
            name: .toolbarColorsDidChange, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func hudColorsChanged() {
        contentTintColor = activePreset ? ToolbarLayout.accentColor : ToolbarLayout.iconColor.withAlphaComponent(0.88)
        needsDisplay = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(active: Bool, tooltip: String) {
        activePreset = active
        toolTip = tooltip
        contentTintColor = active ? ToolbarLayout.accentColor : ToolbarLayout.iconColor.withAlphaComponent(0.88)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg: NSColor
        if isHighlighted {
            bg = ToolbarLayout.accentColor.withAlphaComponent(0.28)
        } else if hovered {
            bg = ToolbarLayout.iconColor.withAlphaComponent(0.14)
        } else if ToolbarLayout.usesLightPalette {
            bg = NSColor.black.withAlphaComponent(0.05)
        } else {
            bg = NSColor.white.withAlphaComponent(0.07)
        }
        bg.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()

        let stroke = activePreset
            ? ToolbarLayout.accentColor.withAlphaComponent(0.85)
            : ToolbarLayout.iconColor.withAlphaComponent(0.18)
        stroke.setStroke()
        let border = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        border.lineWidth = activePreset ? 1.3 : 1.0
        border.stroke()

        super.draw(dirtyRect)
    }
}
