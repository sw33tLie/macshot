import AppKit

/// Download, import, or remove the local Base Whisper model.
/// The offline build has no download button.
final class WhisperModelWindowController: NSWindowController {
    private let store = WhisperCaptionModelStore.shared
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
        store.onProgress = { [weak self] phase in
            self?.apply(phase)
        }
        refresh()
    }

    func show(relativeTo parent: NSWindow?) {
        guard let window else { return }
        refresh()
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

    private func refresh() { apply(store.phase) }

    private func apply(_ phase: WhisperCaptionModelStore.Phase) {
        let installed = store.isInstalled
        let working: Bool
        switch phase {
        case .idle:
            working = false
            progress.isHidden = true
            statusLabel.stringValue = installed ? L("Installed") : L("Not installed")
            detailLabel.stringValue = installed
                ? L("Base multilingual model. Captions stay on this Mac.")
                : L("Import the Base model folder. Nothing is downloaded for you.")
            #if !OFFLINE
            if !installed { detailLabel.stringValue = L("Download the Base model, or import a folder you already have.") }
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
        Task { [weak self] in
            do { try await self?.store.download() }
            catch is CancellationError { self?.apply(.idle) }
            catch let error as WhisperCaptionModelError where error == .cancelled { self?.apply(.idle) }
            catch { self?.apply(.failed(error.localizedDescription)) }
        }
        #endif
    }

    @objc private func importFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.prompt = L("Import")
        panel.message = L("Choose the Base model folder.")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            Task {
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do { try await self.store.importFolder(url) }
                catch let error as WhisperCaptionModelError where error == .cancelled { self.apply(.idle) }
                catch { self.apply(.failed(error.localizedDescription)) }
            }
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
