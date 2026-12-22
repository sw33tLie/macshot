import Cocoa

/// Handles text translation overlay: OCR → translate → create overlay annotations.
enum TranslateOverlay {

    /// Perform OCR + translation on the selected region. Calls completion with overlay annotations.
    static func translate(
        screenshot: NSImage,
        selectionRect: NSRect,
        captureDrawRect: NSRect,
        request: TranslationService.Request,
        onPreview: @escaping @MainActor @Sendable ([Annotation]) -> Void,
        onError: @escaping (String) -> Void,
        completion: @escaping ([Annotation]) -> Void
    ) {
        guard let cgImage = crop(screenshot: screenshot, selection: selectionRect, drawRect: captureDrawRect) else {
            onError("Failed to process image")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            TranslationOCR.recognize(cgImage) { observations, error in
                if let error = error {
                    DispatchQueue.main.async { onError("OCR failed: \(error.localizedDescription)") }
                    return
                }

                let blocks = observations.compactMap { obs -> TranslationLayout.Block? in
                    let text = obs.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let box = obs.box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                    guard !text.isEmpty, !box.isEmpty else { return nil }
                    return TranslationLayout.Block(text: text, box: box)
                }
                DispatchQueue.main.async {
                    guard !request.cancelled else { return }
                    guard !blocks.isEmpty else {
                        onError("No text found in selection.")
                        return
                    }
                    // Once OCR has finished, pixel measurements and translation are independent.
                    let measurements = Task.detached(priority: .userInitiated) {
                        TranslationLayout.regions(for: blocks, image: cgImage, selection: selectionRect)
                    }
                    request.cancelLayout = { measurements.cancel() }
                    let layout = Task { @MainActor () -> Layout? in
                        let regions = await measurements.value
                        guard !request.cancelled, regions.count == blocks.count else { return nil }
                        return Layout(blocks: blocks, regions: regions)
                    }
                    // A fast response can beat pixel measurement. Wait for geometry
                    // off the request path so the remaining batches can keep running.
                    request.translate(blocks.map(\.text), onBatch: { batch in
                        Task { @MainActor in
                            guard let plan = await layout.value, !request.cancelled else { return }
                            onPreview(plan.preview(batch))
                        }
                    }) { result in
                        switch result {
                        case .failure(let error):
                            measurements.cancel()
                            onError("\(L("Translation Failed")): \(TranslationService.message(for: error))")
                        case .success(let translations):
                            Task { @MainActor in
                                let plan = await layout.value
                                guard !request.cancelled else { return }
                                guard let plan else {
                                    onError("No text found in selection.")
                                    return
                                }
                                completion(plan.annotations(translations))
                            }
                        }
                    }
                }
            }
        }
    }

    /// Keep native Retina pixels for OCR and ink measurement. CGImage crops are
    /// top-left based, and the editor's image need not start at the view origin.
    static func crop(screenshot: NSImage, selection: CGRect, drawRect: CGRect) -> CGImage? {
        guard !selection.isEmpty, !drawRect.isEmpty,
              let source = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let sx = CGFloat(source.width) / drawRect.width
        let sy = CGFloat(source.height) / drawRect.height
        let pixels = CGRect(x: (selection.minX - drawRect.minX) * sx,
                            y: (drawRect.maxY - selection.maxY) * sy,
                            width: selection.width * sx, height: selection.height * sy)
        if drawRect.contains(selection) {
            return source.cropping(to: pixels.integral)
        }
        // A cross-display selection can extend beyond this image. Preserve that
        // offset so the cropped content isn't stretched across the selection.
        let region = NSImage(size: selection.size, flipped: false) { _ in
            screenshot.draw(in: drawRect.offsetBy(dx: -selection.minX, dy: -selection.minY),
                            from: .zero, operation: .copy, fraction: 1)
            return true
        }
        return region.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Measure all source lines together once. A heading or body line has the
    /// same size and available space regardless of the order batches arrive in.
    struct Layout {
        private let regions: [TranslationLayout.Region]
        private let sizes: [CGFloat]
        private let groupID = UUID()

        init(blocks: [TranslationLayout.Block], regions: [TranslationLayout.Region]) {
            self.regions = regions
            sizes = TranslationText.sourceSizes(blocks, regions: regions)
        }

        func preview(_ batch: [Int: String]) -> [Annotation] {
            batch.compactMap { annotation(at: $0.key, translation: $0.value) }
        }

        func annotations(_ translations: [String]) -> [Annotation] {
            translations.enumerated().compactMap { annotation(at: $0.offset, translation: $0.element) }
        }

        private func annotation(at index: Int, translation: String) -> Annotation? {
            guard sizes.indices.contains(index) else { return nil }
            let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let region = regions[index]
            let mask = region.mask
            let annotation = Annotation(tool: .translateOverlay, startPoint: mask.origin,
                                        endPoint: CGPoint(x: mask.maxX, y: mask.maxY),
                                        color: region.background.color, strokeWidth: 0)
            annotation.text = text
            annotation.fontSize = sizes[index]
            // Normalize ink coverage by the estimated em so lines with descenders
            // keep the same weight as labels with compact glyph bounds.
            annotation.isBold = region.density * region.ink.height > sizes[index] * 0.235
            annotation.textDrawRect = region.space
            annotation.groupID = groupID
            return annotation
        }
    }
}
