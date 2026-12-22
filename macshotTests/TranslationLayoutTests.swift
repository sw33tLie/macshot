import AppKit
import CoreText
import XCTest

final class TranslationLayoutTests: XCTestCase {
    private typealias Block = TranslationLayout.Block
    private let white = CGColor(gray: 1, alpha: 1)
    private let black = CGColor(gray: 0, alpha: 1)

    private func cg(_ image: NSImage) throws -> CGImage {
        try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    /// Check actual shaped glyph extents and UTF-16 coverage, not just the container.
    private func assertComplete(_ text: String, _ layout: TranslationText, in area: CGRect,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(layout.scale, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(layout.scale, 1, file: file, line: line)
        XCTAssertTrue(area.contains(layout.frame), file: file, line: line)
        var offset = 0
        var lastBottom = area.maxY
        for row in layout.rows {
            let range = CTLineGetStringRange(row.line)
            XCTAssertEqual(range.location, offset, file: file, line: line)
            offset += range.length
            let box = row.bounds.offsetBy(dx: row.baseline.x, dy: row.baseline.y)
                .applying(CGAffineTransform(scaleX: layout.scale, y: layout.scale))
                .offsetBy(dx: layout.frame.minX, dy: layout.frame.maxY)
            XCTAssertTrue(area.contains(box), "Overflow: \(box) in \(area)", file: file, line: line)
            XCTAssertLessThanOrEqual(box.maxY, lastBottom + 0.0001, file: file, line: line)
            lastBottom = box.minY
        }
        XCTAssertEqual(offset, text.utf16.count, file: file, line: line)
    }

    func testLongTranslationUsesRoomThenWrapsAtSourceSize() {
        let text = "请打开应用并检查播放进度是否正常。"
        let anchor = CGRect(x: 8, y: 22, width: 30, height: 14)
        for width: CGFloat in [300, 120] {
            let room = CGRect(x: 0, y: 0, width: width, height: 72)
            let layout = TranslationText(text, size: 14, bold: false, anchor: anchor, space: room)
            assertComplete(text, layout, in: room)
            XCTAssertEqual(layout.scale, 1)
            XCTAssertEqual(layout.rows.count == 1, width == 300)
            XCTAssertGreaterThan(layout.frame.width, anchor.width)
        }
    }

    func testNoTruncationInTightCellsAndMixedScripts() {
        let messages = [
            "完成后自动播放下一集，除非你关闭了该选项。",
            "version_1234567890_very_long_file_name_without_spaces.md",
            "第 1 步：Hello 🧑🏻‍💻\n第二行：测试 ABC 123\n结束。",
            "مرحبا بالعالم 中文 한글 日本語"
        ]
        for text in messages {
            for size in [CGSize(width: 5, height: 7), CGSize(width: 92, height: 24), CGSize(width: 76, height: 91)] {
                let area = CGRect(origin: CGPoint(x: -19, y: 145), size: size)
                let layout = TranslationText(text, size: 16, bold: true, anchor: area, space: area)
                assertComplete(text, layout, in: area)
                if size.width == 5 { XCTAssertLessThan(layout.scale * 16, 8) }
            }
        }
    }

    func testListContinuationIndentsAndActualPixelsStayInsideRoom() throws {
        let text = "1. 播放：检查进度条是否正常移动。播放完成后点击下一集。"
        let room = CGRect(x: 15, y: 15, width: 120, height: 45)
        let layout = TranslationText(text, size: 19, bold: false, anchor: room, space: room)
        assertComplete(text, layout, in: room)
        XCTAssertGreaterThan(layout.rows.count, 1)
        XCTAssertGreaterThan(layout.rows[1].baseline.x, layout.rows[0].baseline.x)
        let image = ImageProbe.makeImage(width: 300, height: 150) { ctx in
            ctx.scaleBy(x: 2, y: 2)
            layout.draw(in: ctx, color: .black)
        }
        let bitmap = try XCTUnwrap(ImageProbe.bitmap(from: image))
        var ink = 0, overflow = 0
        for y in 0..<150 {
            for x in 0..<300 where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                ink += 1
                if !room.contains(CGPoint(x: CGFloat(x) / 2, y: CGFloat(149 - y) / 2)) { overflow += 1 }
            }
        }
        XCTAssertGreaterThan(ink, 500)
        XCTAssertEqual(overflow, 0)
    }

    func testSourceFontEstimatesIgnoreExtraVisionPadding() throws {
        let image = ImageProbe.makeImage(width: 360, height: 160) { ctx in
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 160))
            let string = NSAttributedString(string: "Playback and resume", attributes: [
                .font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black
            ])
            let line = CTLineCreateWithAttributedString(string)
            for baseline: CGFloat in [30, 105] {
                ctx.textPosition = CGPoint(x: 14, y: baseline)
                CTLineDraw(line, ctx)
            }
        }
        let blocks = [CGRect(x: 0.03, y: 0.6, width: 0.75, height: 0.26),
                      CGRect(x: 0.03, y: 0.15, width: 0.75, height: 0.17)].map {
            Block(text: "Playback and resume", box: $0)
        }
        let regions = TranslationLayout.regions(for: blocks, image: try cg(image),
                                                selection: CGRect(x: 0, y: 0, width: 180, height: 80))
        let sizes = TranslationText.sourceSizes(blocks, regions: regions)
        XCTAssertEqual(sizes[0], sizes[1], accuracy: 0.05)
        XCTAssertEqual(sizes[0], 13, accuracy: 1.5)
    }

    func testSimilarBodyLinesShareSizeWithoutFlatteningHeadings() {
        let heights: [CGFloat] = [12, 24, 11.5, 12.5, 12]
        let blocks = heights.map { _ in Block(text: "Playback", box: .zero) }
        let regions = heights.map { height in
            let rect = CGRect(x: 0, y: 0, width: height * 4.5, height: height)
            return TranslationLayout.Region(ink: rect, mask: rect, space: rect,
                                            background: .init(r: 255, g: 255, b: 255), density: 0.15)
        }
        let sizes = TranslationText.sourceSizes(blocks, regions: regions)
        for i in [2, 3, 4] { XCTAssertEqual(sizes[i], sizes[0]) }
        XCTAssertGreaterThan(sizes[1], sizes[0] * 1.6)
    }

    func testToolbarSymbolsStayOutsideTheLabelMask() throws {
        let image = ImageProbe.makeImage(width: 240, height: 50) { ctx in
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 50))
            ctx.setStrokeColor(black)
            for x in [10, 48, 86] { ctx.stroke(CGRect(x: x, y: 19, width: 12, height: 12)) }
            ctx.stroke(CGRect(x: 128, y: 19, width: 87, height: 12))
        }
        let blocks = [Block(text: "8:25 PM", box: CGRect(x: 0.02, y: 0.3, width: 0.95, height: 0.4))]
        let regions = TranslationLayout.regions(for: blocks, image: try cg(image),
                                                selection: CGRect(origin: .zero, size: image.size))
        XCTAssertGreaterThan(regions[0].mask.minX, 100)
        XCTAssertLessThan(regions[0].mask.minX, 128)
        XCTAssertGreaterThan(regions[0].mask.maxX, 215)
    }

    func testRetinaCropRespectsEditorOriginAndTopLeftPixelRows() throws {
        let image = ImageProbe.quadrantImage(width: 160, height: 120)
        image.size = NSSize(width: 80, height: 60)
        let rect = CGRect(x: 100, y: 200, width: 80, height: 60)
        let top = CGRect(x: 100, y: 230, width: 40, height: 30)
        let crop = try XCTUnwrap(TranslateOverlay.crop(screenshot: image, selection: top, drawRect: rect))
        XCTAssertEqual(crop.width, 80)
        XCTAssertEqual(crop.height, 60)
        let pixel = try XCTUnwrap(ImageProbe.pixelColor(NSImage(cgImage: crop, size: top.size), x: 3, y: 3))
        XCTAssertGreaterThan(pixel.blueComponent, 0.99)
        XCTAssertLessThan(pixel.redComponent, 0.01)
    }

    func testBackgroundModeExcludesInkAndUsesCorrectRow() throws {
        let image = ImageProbe.makeImage(width: 200, height: 100) { ctx in
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: 0, y: 50, width: 200, height: 50))
            ctx.setFillColor(black)
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 50))
            ctx.fill(CGRect(x: 24, y: 69, width: 30, height: 12))
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: 24, y: 19, width: 30, height: 12))
        }
        let blocks = [0.65, 0.15].map { Block(text: "sample", box: CGRect(x: 0.1, y: $0, width: 0.5, height: 0.20)) }
        let selection = CGRect(x: 345, y: 66, width: 100, height: 50)
        let regions = TranslationLayout.regions(for: blocks, image: try cg(image), selection: selection)
        XCTAssertEqual(regions[0].background.r, 255)
        XCTAssertEqual(regions[1].background.r, 0)
        XCTAssertEqual(regions[0].ink.minX, 357)
        XCTAssertEqual(regions[0].ink.midY, 103.5, accuracy: 0.1)
        XCTAssertFalse(regions[0].space.intersects(regions[1].space))
        for region in regions {
            XCTAssertTrue(selection.contains(region.space))
            XCTAssertTrue(region.space.contains(region.mask))
            XCTAssertTrue(region.mask.contains(region.ink))
        }
    }

    func testExpansionStopsAtFaintRuleAndKeepsTableColumnsIndependent() throws {
        let image = ImageProbe.makeImage(width: 480, height: 80) { ctx in
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: 0, y: 0, width: 480, height: 80))
            ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 140, y: 0, width: 1, height: 80))
        }
        let blocks = [0.03, 0.80].map { Block(text: "Step", box: CGRect(x: $0, y: 0.4, width: 0.09, height: 0.2)) }
        let regions = TranslationLayout.regions(for: blocks, image: try cg(image),
                                                selection: CGRect(origin: .zero, size: image.size))
        XCTAssertEqual(regions[0].space.maxX, 140)
        XCTAssertGreaterThan(regions[1].space.minX, 140)
        let translations = ["这个步骤需要比原文更多的空间，请继续阅读。", "结果"]
        let plan = TranslateOverlay.Layout(blocks: blocks, regions: regions)
        let preview = try XCTUnwrap(plan.preview([1: translations[1]]).first)
        let anns = plan.annotations(translations)
        XCTAssertEqual(preview.text, translations[1])
        XCTAssertEqual(preview.boundingRect, anns[1].boundingRect)
        XCTAssertEqual(preview.textDrawRect, anns[1].textDrawRect)
        XCTAssertEqual(preview.fontSize, anns[1].fontSize)
        XCTAssertEqual(preview.isBold, anns[1].isBold)
        XCTAssertEqual(anns.map(\.text), translations)
        XCTAssertEqual(anns[0].groupID, anns[1].groupID)
        for (ann, text) in zip(anns, translations) {
            let layout = TranslationText(text, size: ann.fontSize, bold: ann.isBold, anchor: ann.boundingRect, space: ann.textDrawRect)
            assertComplete(text, layout, in: ann.textDrawRect)
        }
        let data = try XCTUnwrap(AnnotationSerializer.encode(anns))
        let restored = try XCTUnwrap(AnnotationSerializer.decode(data, requireAll: true))
        XCTAssertEqual(restored.map(\.textDrawRect), anns.map(\.textDrawRect))
        let clone = restored[0].clone()
        clone.move(dx: 82, dy: -41)
        XCTAssertEqual(clone.textDrawRect, anns[0].textDrawRect.offsetBy(dx: 82, dy: -41))
    }

    func testUnsortedOverlappingOCRBoxesStayInSeparateCells() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 150)
        let boxes = [
            CGRect(x: 210, y: 60, width: 99, height: 24),
            CGRect(x: 10, y: 80, width: 340, height: 24),
            CGRect(x: 10, y: 58, width: 80, height: 26),
            CGRect(x: 10, y: 15, width: 80, height: 27)
        ]
        let cells = TranslationLayout.partition(boxes, in: rect)
        for i in cells.indices {
            XCTAssertTrue(rect.contains(cells[i]))
            XCTAssertTrue(cells[i].contains(CGPoint(x: boxes[i].midX, y: boxes[i].midY)))
            for other in cells[..<i] { XCTAssertFalse(other.intersects(cells[i])) }
        }
    }
}
