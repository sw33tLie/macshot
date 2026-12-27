import AppKit

/// Download, import, or remove the Whisper model selected in the inspector.
/// The offline build has no download button.
final class WhisperModelWindowController: NSWindowController {
    private var store = WhisperCaptionModelStore.selected
    private var selectionObserver: NSObjectProtocol?
    private let statusLabel = VideoEditorStyle.label("", size: 13, weight: .semibold)
    private let detailLabel = VideoEditorStyle.label("", size: 11.5, color: VideoEditorStyle.textSecondary)
    private let progress = NSProgressIndicator()
    private let buttons = NSStackView()
    private var downloadButton: VideoPillButton?
    private var importButton: VideoPillButton?
    private var removeButton: VideoPillButton?
    private var cancelButton: VideoPillButton?

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 188),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("Whisper Model")
        self.init(window: window)
        build()
        selectionObserver = NotificationCenter.default.addObserver(forName: .whisperCaptionModelDidChange, object: nil,
                                                                   queue: .main) { [weak self] _ in
            self?.bindToSelection()
        }
        bindToSelection()
    }

    deinit {
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        store.onProgress = nil
    }

    func show(relativeTo parent: NSWindow?) {
        guard let window else { return }
        bindToSelection()
        if let parent {
            window.center()
            let origin = parent.frame.origin
            window.setFrameOrigin(NSPoint(x: origin.x + 80, y: origin.y + parent.frame.height - window.frame.height - 80))
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func build() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = VideoEditorStyle.panel.cgColor
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.maximumNumberOfLines = 2
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.cell?.wraps = true
        progress.minValue = 0
        progress.maxValue = 1
        progress.isIndeterminate = false
        progress.controlSize = .small
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.isHidden = true
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        let controls = CaptionInspectorControls.make(eligible: true, engine: .whisperKit,
                                                    allowsDownload: WhisperCaptionModelStore.allowsNetworkDownload,
                                                    modelInstalled: store.isInstalled)
        if controls.offersModelDownload {
            let button = VideoPillButton(title: L("Download"), symbol: "arrow.down", target: self, action: #selector(download))
            button.fill = VideoEditorStyle.accent
            button.textColor = .white
            downloadButton = button
            buttons.addArrangedSubview(button)
        }
        let importControl = VideoPillButton(title: L("Import…"), symbol: "folder", target: self, action: #selector(importFolder))
        importButton = importControl
        buttons.addArrangedSubview(importControl)
        let remove = VideoPillButton(title: L("Remove"), symbol: "trash", target: self, action: #selector(removeModel))
        removeButton = remove
        buttons.addArrangedSubview(remove)
        let cancel = VideoPillButton(title: L("Cancel"), symbol: "stop.fill", target: self, action: #selector(cancelWork))
        cancelButton = cancel
        buttons.addArrangedSubview(cancel)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(detailLabel)
        stack.addArrangedSubview(progress)
        stack.addArrangedSubview(buttons)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    /// Follows the inspector's model. A download already running on the other model keeps going.
    private func bindToSelection() {
        let next = WhisperCaptionModelStore.selected
        if next !== store {
            store.onProgress = nil
            store = next
        }
        store.onProgress = { [weak self] phase in
            self?.apply(phase)
        }
        apply(store.phase)
    }

    private func apply(_ phase: WhisperCaptionModelStore.Phase) {
        let installed = store.isInstalled
        let working: Bool
        switch phase {
        case .idle:
            working = false
            progress.isHidden = true
            statusLabel.stringValue = installed ? L("Installed") : L("Not installed")
            let name = L(store.displayName)
            detailLabel.stringValue = installed
                ? String(format: L("%@ multilingual model. Captions stay on this Mac."), name)
                : String(format: L("Import the %@ model folder. Nothing is downloaded for you."), name)
            #if !OFFLINE
            if !installed {
                detailLabel.stringValue = String(format: L("Download the %@ model, or import a folder you already have."), name)
            }
            #endif
        case .working(let kind, let fraction):
            working = true
            progress.isHidden = false
            progress.doubleValue = fraction
            switch kind {
            case .download: statusLabel.stringValue = L("Downloading…")
            case .importCopy: statusLabel.stringValue = L("Importing…")
            case .verify: statusLabel.stringValue = L("Verifying…")
            }
            detailLabel.stringValue = String(format: L("%d%%"), Int((fraction * 100).rounded()))
        case .failed(let message):
            working = false
            progress.isHidden = true
            statusLabel.stringValue = installed ? L("Installed") : L("Not installed")
            detailLabel.stringValue = message
        }
        downloadButton?.isEnabled = !working
        importButton?.isEnabled = !working
        removeButton?.isHidden = !installed
        removeButton?.isEnabled = !working && !store.isInUse
        cancelButton?.isHidden = !working
    }

    @objc private func download() {
        #if !OFFLINE
        let store = store
        Task { [weak self] in
            do { try await store.download() }
            catch { self?.finish(store, error) }
        }
        #endif
    }

    @objc private func importFolder() {
        guard let window else { return }
        let store = store
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.prompt = L("Import")
        panel.message = String(format: L("Choose the %@ model folder."), L(store.displayName))
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            Task {
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do { try await store.importFolder(url) }
                catch { self.finish(store, error) }
            }
        }
    }

    /// Ignore a finished job once the window is showing the other model.
    private func finish(_ store: WhisperCaptionModelStore, _ error: Error) {
        guard self.store === store else { return }
        if error is CancellationError || (error as? WhisperCaptionModelError) == .cancelled {
            apply(.idle)
        } else {
            apply(.failed(error.localizedDescription))
        }
    }

    @objc private func removeModel() {
        do {
            try store.remove()
            apply(.idle)
        } catch {
            apply(.failed(error.localizedDescription))
        }
    }

    @objc private func cancelWork() { store.cancel() }
}
