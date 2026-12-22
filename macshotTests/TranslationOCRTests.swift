import AppKit
import CoreText
import XCTest

final class TranslationOCRTests: XCTestCase {
    private let box = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.1)

    private func reading(_ text: String, row: Int, total: Int) -> OCRTextObservation {
        let center = 1 - (CGFloat(row) + 0.5) / CGFloat(total)
        return OCRTextObservation(text: text, boundingBox: CGRect(x: 0.1, y: center - 0.01, width: 0.3, height: 0.02))
    }

    func testRepairKeepsArrowsQuotesEmojiAndOriginalGeometry() throws {
        let text = "🎬 Open #Hy → altie and tap \"4X4#\" (Continue Watching)"
        let words = try ["#Hy", "altie", "\"4X4#\""].map {
            TranslationOCR.Word(line: 0, range: try XCTUnwrap(text.range(of: $0)), box: box)
        }
        let blocks = [TranslationLayout.Block(text: text, box: box), .init(text: "Second", box: .zero)]
        let readings = [reading("播放诊断", row: 1, total: 3), reading("\"继续观看\"", row: 2, total: 3),
                        reading("我的", row: 0, total: 3)]
        let result = TranslationOCR.applying(readings, to: blocks, words: words)
        XCTAssertEqual(result.map(\.text), ["🎬 Open 我的 → 播放诊断 and tap \"继续观看\" (Continue Watching)", "Second"])
        XCTAssertEqual(result.map(\.box), blocks.map(\.box))
    }

    func testAmbiguousMissingOrLatinOnlyReadingsKeepFirstPass() throws {
        let text = "Open examples README.md Code"
        let words = try text.split(separator: " ").map {
            TranslationOCR.Word(line: 0, range: try XCTUnwrap(text.range(of: $0)), box: box)
        }
        let readings = [reading("个", row: 0, total: 4), reading("example", row: 1, total: 4),
                        reading("设置", row: 2, total: 4), reading("继续", row: 2, total: 4)]
        let blocks = [TranslationLayout.Block(text: text, box: box)]
        XCTAssertEqual(TranslationOCR.applying(readings, to: blocks, words: words).first?.text, text)
        XCTAssertEqual(TranslationOCR.applying([], to: blocks, words: words).first?.text, text)
    }

    func testActualStrokesFindMisreadWordsWithoutMatchingOrdinaryLatinOrCorrectCJK() throws {
        let source = ["Open", "我的", "播放诊断", "続き", "확인", "关闭"]
        let reported = ["Open", "FAT", "fixieW", "X#X", "7+2", "关闭"]
        let image = ImageProbe.makeImage(width: 1200, height: 60) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 60))
            for (i, token) in source.enumerated() {
                context.textPosition = CGPoint(x: 200 * i + 6, y: 15)
                let string = NSAttributedString(string: token, attributes: [
                    .font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black
                ])
                CTLineDraw(CTLineCreateWithAttributedString(string), context)
            }
        }
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let raster = try XCTUnwrap(TranslationLayout.Raster(cg))
        let text = reported.joined(separator: " ")
        let observation = OCRTextObservation(text: text, boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1)) { range in
            guard let i = reported.firstIndex(of: String(text[range])) else { return nil }
            return CGRect(x: CGFloat(i) / 6, y: 0, width: 0.14, height: 1)
        }
        let words = TranslationOCR.candidates([observation], raster: raster)
        XCTAssertEqual(words.map { String(text[$0.range]) }, ["FAT", "fixieW", "X#X", "7+2"])
    }

    func testToolbarNoiseIsRemovedOnlyForAnExistingLabel() {
        let text = "0 个 8:25PM"
        let words = [TranslationOCR.Word(line: 0, range: text.startIndex..<text.endIndex, box: box, kind: .labelOnly)]
        let blocks = [TranslationLayout.Block(text: text, box: box)]
        for (value, expected) in [("8:25 PM", "8:25 PM"), ("8:26 PM", text)] {
            let result = TranslationOCR.applying([reading(value, row: 0, total: 1)], to: blocks, words: words)
            XCTAssertEqual(result.first?.text, expected)
        }
    }

    func testMissingLabelAndMixedWordRepairKeepOtherScripts() throws {
        let text = "Press after clicking on继续观看 and then"
        let gap = try XCTUnwrap(text.range(of: "after")).lowerBound
        let words = [
            TranslationOCR.Word(line: 0, range: gap..<gap, box: box),
            TranslationOCR.Word(line: 0, range: try XCTUnwrap(text.range(of: "then")), box: box)
        ]
        let blocks = [TranslationLayout.Block(text: text, box: box)]
        let readings = [reading("続きから見る", row: 0, total: 2), reading("then 재생하기", row: 1, total: 2)]
        let result = TranslationOCR.applying(readings, to: blocks, words: words)
        XCTAssertEqual(result.first?.text, "Press 続きから見る after clicking on继续观看 and then 재생하기")
    }

    func testFusedLastWordOnlyRechecksTheOmittedLabel() throws {
        let image = ImageProbe.makeImage(width: 240, height: 40) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 40))
            let string = NSAttributedString(string: "then   재생하기", attributes: [
                .font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black
            ])
            context.textPosition = CGPoint(x: 2, y: 9)
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let raster = try XCTUnwrap(TranslationLayout.Raster(cg))
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let line = OCRTextObservation(text: "then", boundingBox: rect) { _ in rect }
        let words = TranslationOCR.candidates([line], raster: raster)
        let suffix = try XCTUnwrap(words.first)
        XCTAssertEqual(suffix.kind, .suffix)
        XCTAssertGreaterThan(suffix.box.minX, 0.2)
        let result = TranslationOCR.applying([reading("재생하기", row: 0, total: 1)],
            to: [.init(text: "then", box: rect)], words: words)
        XCTAssertEqual(result.first?.text, "then 재생하기")
    }

    func testArrowRequiresVisibleHeadAndShaft() throws {
        let image = ImageProbe.makeImage(width: 100, height: 40) { context in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 40))
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.setLineWidth(3)
            for x: CGFloat in [5, 55] {
                context.move(to: CGPoint(x: x, y: 20))
                context.addLine(to: CGPoint(x: x + 32, y: 20))
            }
            context.move(to: CGPoint(x: 25, y: 8))
            context.addLine(to: CGPoint(x: 37, y: 20))
            context.addLine(to: CGPoint(x: 25, y: 32))
            context.strokePath()
        }
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let raster = try XCTUnwrap(TranslationLayout.Raster(cg))
        let text = "- -"
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let line = OCRTextObservation(text: text, boundingBox: rect) { range in
            CGRect(x: range.lowerBound == text.startIndex ? 0 : 0.5, y: 0, width: 0.5, height: 1)
        }
        let words = TranslationOCR.candidates([line], raster: raster)
        let result = TranslationOCR.applying([], to: [.init(text: text, box: rect)], words: words)
        XCTAssertEqual(result.first?.text, "→ -")
    }
}
