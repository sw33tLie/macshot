import AppKit
import XCTest

@MainActor
final class TranslationCacheTests: XCTestCase {
    private func withOverlay(_ run: (OverlayView) -> Void) {
        withDefaults(["translationProvider": "deepseek", "translateTargetLang": "zh-CN",
                      "translateSourceLang": "auto", "deepSeekModel": nil,
                      "boundarySnapEnabled": false, "beautifyEnabled": false]) {
            let view = OverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 240))
            view.screenshotImage = ImageProbe.quadrantImage(width: 400, height: 240)
            view.applySelection(CGRect(x: 20, y: 20, width: 360, height: 200))
            run(view)
        }
    }

    private static func overlays(_ value: String) -> [Annotation] {
        let group = UUID()
        return [40, 80].map { y in
            let ann = Annotation(tool: .translateOverlay, startPoint: CGPoint(x: 40, y: y),
                                 endPoint: CGPoint(x: 200, y: y + 30), color: .white, strokeWidth: 0)
            ann.groupID = group
            ann.text = value
            ann.textDrawRect = ann.boundingRect
            return ann
        }
    }

    func testRepeatedToolbarComparisonsSkipOCRAndPreserveOtherEdits() {
        withOverlay { view in
            var calls = 0
            view.translateSelection = { _, _, _, _, _, _, complete in
                calls += 1
                complete(Self.overlays("我的 → 播放诊断"))
            }
            let mark = Annotation(tool: .arrow, startPoint: .zero, endPoint: .zero, color: .red, strokeWidth: 2)
            view.setAnnotations([mark])
            let original = view.undoStateIdentity
            for _ in 0..<10 {
                view.handleToolbarAction(.translate)
                XCTAssertTrue(view.translateEnabled)
                XCTAssertFalse(view.isTranslating)
                XCTAssertEqual(view.annotations.count, 3)
                XCTAssertEqual(view.annotations.last?.text, "我的 → 播放诊断")
                XCTAssertEqual(view.annotations.last?.startPoint, CGPoint(x: 40, y: 80))
                view.annotations.last?.move(dx: 10, dy: 10)
                view.handleToolbarAction(.translate)
                XCTAssertEqual(view.annotations.count, 1)
                XCTAssertTrue(view.annotations.first === mark)
                XCTAssertEqual(view.undoStack.count, 1)
                XCTAssertEqual(view.undoStateIdentity, original)
            }
            XCTAssertEqual(calls, 1)
            view.undo()
            XCTAssertTrue(view.annotations.isEmpty)
        }
    }

    func testPreviewDrawsOnlyReturnedLinesUntilOneUndoableCachedResult() {
        withOverlay { view in
            let rows = Self.overlays("译文")
            var calls = 0
            var finish: (([Annotation]) -> Void)?
            view.translateSelection = { _, _, _, _, preview, _, complete in
                calls += 1
                preview([rows[1]])
                finish = complete
            }
            view.handleToolbarAction(.translate)
            XCTAssertTrue(view.isTranslating)
            XCTAssertTrue(view.annotations.isEmpty)
            XCTAssertTrue(view.undoStack.isEmpty)
            XCTAssertEqual(view.translationPreview.count, 1)
            let image = ImageProbe.makeImage(width: 400, height: 240) { cg in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
                view.draw(view.bounds)
                NSGraphicsContext.restoreGraphicsState()
            }
            // Both lines were red originally. Only the second mask is white now.
            XCTAssertGreaterThan(ImageProbe.pixelColor(image, x: 180, y: 145)?.greenComponent ?? 0, 0.95)
            XCTAssertLessThan(ImageProbe.pixelColor(image, x: 180, y: 185)?.greenComponent ?? 1, 0.05)
            finish?(rows)
            XCTAssertTrue(view.translationPreview.isEmpty)
            XCTAssertEqual(view.annotations.count, 2)
            view.undo()
            XCTAssertTrue(view.annotations.isEmpty)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(view.annotations.count, 2)
        }
    }

    func testPreviewClearsOnCancelFailureAndLanguageChangeWithoutCaching() {
        withOverlay { view in
            var calls = 0
            var late: (@MainActor @Sendable ([Annotation]) -> Void)?
            var fail: ((String) -> Void)?
            view.translateSelection = { _, _, _, request, preview, error, _ in
                calls += 1
                late = preview
                fail = error
                let rows = Self.overlays(request.options.target)
                preview([rows[1]])
                preview([rows[0]])
            }
            view.handleToolbarAction(.translate)
            XCTAssertEqual(view.translationPreview.count, 2)
            let previous = late
            view.performTranslate(targetLang: "ja")
            previous?(Self.overlays("stale"))
            XCTAssertEqual(view.translationPreview.map(\.text), ["ja", "ja"])
            view.handleToolbarAction(.translate)
            late?(Self.overlays("stale"))
            XCTAssertTrue(view.translationPreview.isEmpty)
            view.handleToolbarAction(.translate)
            fail?("Failed batch")
            XCTAssertTrue(view.translationPreview.isEmpty)
            XCTAssertFalse(view.translateEnabled)
            XCTAssertTrue(view.annotations.isEmpty)
            XCTAssertTrue(view.undoStack.isEmpty)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(calls, 4)
        }
    }

    func testQwenMTModelRegionAndKeychainIsolation() {
        withDefaults(["qwenMTRegion": nil, "qwenMTModel": nil]) {
            withOverlay { view in
                TranslationService.provider = .qwenMT
                XCTAssertEqual(TranslationService.qwenMTModel, .flash)
                XCTAssertEqual(TranslationService.qwenMTRegion, .beijing)
                XCTAssertEqual(TranslationService.targetLanguages.count, TranslationService.availableLanguages.count)
                var requests: [TranslationService.Request] = []
                view.translateSelection = { _, _, _, request, _, _, complete in
                    requests.append(request)
                    complete(Self.overlays(String(requests.count)))
                }
                view.handleToolbarAction(.translate)
                TranslationService.qwenMTModel = .lite
                XCTAssertFalse(TranslationService.targetLanguages.contains { $0.code == "uk" })
                view.performTranslate(targetLang: "zh-CN")
                TranslationService.qwenMTRegion = .singapore
                view.performTranslate(targetLang: "zh-CN")
                XCTAssertEqual(requests.map(\.options.model), [.qwenMT(.flash, .beijing), .qwenMT(.lite, .beijing), .qwenMT(.lite, .singapore)])
                TranslationService.qwenMTRegion = .beijing
                view.performTranslate(targetLang: "zh-CN")
                XCTAssertEqual(view.annotations.first?.text, "2")
                XCTAssertEqual(requests.count, 3)
                XCTAssertFalse(SettingsPortability.isPortable("qwenMTAPIKey"))
                XCTAssertTrue(SettingsPortability.isPortable("qwenMTRegion"))
                XCTAssertTrue(SettingsPortability.isPortable("qwenMTModel"))
                let deepSeek = TranslationKeychain.deepSeek.service
                #if DEBUG
                XCTAssertTrue(deepSeek.hasSuffix(".translation.deepseek.development"))
                #else
                XCTAssertTrue(deepSeek.hasSuffix(".translation.deepseek"))
                #endif
                XCTAssertEqual(Set([deepSeek, TranslationKeychain.qwenMT(.beijing).service,
                                    TranslationKeychain.qwenMT(.singapore).service]).count, 3)
            }
        }
    }

    func testTranslationPreferencesAndUndoRedo() {
        withOverlay { view in
            var calls = 0
            view.translateSelection = { _, _, _, request, _, _, complete in
                calls += 1
                complete(Self.overlays(request.options.target))
            }
            view.handleToolbarAction(.translate)
            view.undo()
            XCTAssertFalse(view.translateEnabled)
            view.redo()
            XCTAssertTrue(view.translateEnabled)
            view.performTranslate(targetLang: "ja")
            XCTAssertEqual(view.annotations.last?.text, "ja")
            view.performTranslate(targetLang: "zh-CN")
            XCTAssertEqual(view.annotations.last?.text, "zh-CN")
            XCTAssertEqual(calls, 2)
            TranslationService.deepSeekModel = .pro
            view.performTranslate(targetLang: "zh-CN")
            TranslationService.sourceLanguage = .english
            view.performTranslate(targetLang: "zh-CN")
            TranslationService.provider = .google
            view.performTranslate(targetLang: "zh-CN")
            XCTAssertEqual(calls, 5)
            XCTAssertEqual(view.undoStack.count, 2)
        }
    }

    func testSelectionImageAndSessionChangesDiscardCachedResults() {
        withOverlay { view in
            var calls = 0
            view.translateSelection = { _, _, _, _, _, _, complete in
                calls += 1
                complete(Self.overlays(String(calls)))
            }
            view.handleToolbarAction(.translate)
            let moved = view.selectionRect.offsetBy(dx: 1, dy: 0)
            view.applySelection(moved)
            XCTAssertTrue(view.annotations.isEmpty)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(view.annotations.first?.text, "2")
            view.handleToolbarAction(.translate)
            view.screenshotImage = ImageProbe.quadrantImage(width: 400, height: 240)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(view.annotations.first?.text, "3")
            view.reset()
            view.applySelection(moved)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(view.annotations.first?.text, "4")
        }
    }

    func testLateResultCannotPopulateNextSessionOrReplaceCachedLanguage() {
        withOverlay { view in
            var finishes: [([Annotation]) -> Void] = []
            view.translateSelection = { _, _, _, _, _, _, complete in finishes.append(complete) }
            view.handleToolbarAction(.translate)
            let previous = view.translationRequest
            let layout = Task<Void, Never> { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            previous?.cancelLayout = { layout.cancel() }
            let rect = view.selectionRect
            view.reset()
            view.applySelection(rect)
            XCTAssertEqual(previous?.cancelled, true)
            XCTAssertTrue(layout.isCancelled)
            finishes[0](Self.overlays("stale"))
            view.handleToolbarAction(.translate)
            XCTAssertTrue(view.isTranslating)
            guard finishes.count == 2 else { return XCTFail("Expected fresh translation") }
            finishes[1](Self.overlays("中文"))
            view.performTranslate(targetLang: "ja")
            let pending = view.translationRequest
            view.performTranslate(targetLang: "zh-CN")
            XCTAssertEqual(pending?.cancelled, true)
            XCTAssertEqual(finishes.count, 3)
            finishes.last?(Self.overlays("late"))
            XCTAssertEqual(view.annotations.last?.text, "中文")
        }
    }

    func testOCRPreviewKeepsSourceAndUndoHistoryIntactAcrossOutOfOrderBatches() {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 140))
        let editor = ScopedUndoTextView(frame: scroll.bounds)
        editor.allowsUndo = true
        scroll.documentView = editor
        let source = "First line\n\nSecond line\nThird line"
        editor.string = source
        editor.setSelectedRange(NSRange(location: 2, length: 4))
        var preview = OCRTranslationPreview(editor: editor, lines: source.components(separatedBy: "\n"))
        preview.show([3: "第三行"])
        let visible = scroll.documentView as? NSTextView
        XCTAssertEqual(visible?.isEditable, false)
        XCTAssertEqual(visible?.string, "First line\n\nSecond line\n第三行")
        preview.show([0: "第一行\n换行"])
        XCTAssertEqual(visible?.string, "第一行\n换行\n\nSecond line\n第三行")
        XCTAssertEqual(editor.string, source)
        preview.dismiss()
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertEqual(editor.string, source)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 4))
        XCTAssertEqual(editor.undoManager?.canUndo, false)
    }

    func testOCRPreviewCanSwitchTargetWithoutUsingPartialTextAsSource() {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 140))
        let editor = NSTextView(frame: scroll.bounds)
        scroll.documentView = editor
        editor.string = "旧译文"
        let lines = ["Open", "Close"]
        var first = OCRTranslationPreview(editor: editor, lines: lines)
        first.show([0: "打开"])
        first.dismiss()
        var second = OCRTranslationPreview(editor: editor, lines: lines)
        second.show([1: "閉じる"])
        XCTAssertEqual((scroll.documentView as? NSTextView)?.string, "Open\n閉じる")
        second.dismiss()
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertEqual(editor.string, "旧译文")
    }

    func testOCRTextCacheRequiresMatchingSourceAndDestination() {
        var cache = TranslationService.Cache<String, String>()
        let zh = TranslationService.Request(target: "zh-CN").options
        cache["Open", zh] = "打开"
        XCTAssertEqual(cache["Open", zh], "打开")
        XCTAssertNil(cache["Open", TranslationService.Request(target: "fr").options])
        XCTAssertNil(cache["Open file", zh])
    }

    func testEmptyOrCancelledTranslationIsRetriedAndInFlightClicksAreCoalesced() {
        withOverlay { view in
            var finishes: [([Annotation]) -> Void] = []
            view.translateSelection = { _, _, _, _, _, _, complete in finishes.append(complete) }
            view.handleToolbarAction(.translate)
            view.performTranslate(targetLang: "zh-CN")
            XCTAssertEqual(finishes.count, 1)
            finishes.first?([])
            XCTAssertFalse(view.translateEnabled)
            view.handleToolbarAction(.translate)
            let pending = view.translationRequest
            view.handleToolbarAction(.translate)
            XCTAssertEqual(pending?.cancelled, true)
            finishes.last?(Self.overlays("cancelled"))
            XCTAssertTrue(view.annotations.isEmpty)
            view.handleToolbarAction(.translate)
            XCTAssertEqual(finishes.count, 3)
            finishes.last?(Self.overlays("重试成功"))
            XCTAssertEqual(view.annotations.first?.text, "重试成功")
        }
    }
}
