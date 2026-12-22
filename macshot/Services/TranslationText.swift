import AppKit
import CoreText

/// Measure and draw the same Core Text lines. In particular, the line height of the
/// Latin system font does not describe the actual bounds of Chinese fallback glyphs.
struct TranslationText {
    struct Row {
        let line: CTLine
        let bounds: CGRect
        let baseline: CGPoint
    }
    let rows: [Row]
    let scale: CGFloat
    let frame: CGRect

    // Keep the visual hierarchy of numbered steps. Wrapped lines align under the
    // text, and a short introductory label ending in a colon gets a heavier weight.
    private static let step = try! NSRegularExpression(pattern: #"^(\d{1,3}[.)、．]\h*)([^:：。！？\n]{1,18}[:：])?"#)

    static func sourceSizes(_ blocks: [TranslationLayout.Block], regions: [TranslationLayout.Region]) -> [CGFloat] {
        let estimates = zip(blocks, regions).map { block, region -> CGFloat in
            let height = region.ink.height
            let font = NSFont.systemFont(ofSize: max(1, height))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: block.text, attributes: [.font: font]))
            let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            // Compare like with like: visible glyphs exclude side bearings and line
            // padding. Height compensates for condensed fonts, width for short labels.
            let byWidth = region.ink.width / max(1, glyphs.width) * font.pointSize
            let byHeight = height / max(1, glyphs.height) * font.pointSize
            let estimate = byWidth * 0.6 + byHeight * 0.4
            return max(1, min(height * 1.32, max(height * 0.90, estimate * 0.94)))
        }

        // Vision's line boxes fluctuate even within one paragraph. Share a median
        // among similar sizes without flattening distinct headings into body text.
        var sizes = estimates
        let order = estimates.indices.sorted { estimates[$0] < estimates[$1] }
        var start = 0
        while start < order.count {
            var end = start + 1
            // Compare with the running median so one unusually narrow line doesn't
            // split the rest of a paragraph. Cap the spread across a whole group.
            while end < order.count,
                  estimates[order[end]] <= estimates[order[(start + end) / 2]] * 1.10,
                  estimates[order[end]] <= estimates[order[start]] * 1.24 {
                end += 1
            }
            let median = estimates[order[(start + end) / 2]]
            for i in order[start..<end] { sizes[i] = median }
            start = end
        }
        return sizes
    }

    init(_ text: String, size: CGFloat, bold: Bool, anchor: CGRect, space: CGRect) {
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        let string = NSMutableAttributedString(string: text, attributes: [
            .font: font, kCTForegroundColorFromContextAttributeName as NSAttributedString.Key: true
        ])
        var indent: CGFloat = 0
        if let step = Self.step.firstMatch(in: text, range: NSRange(location: 0, length: string.length)) {
            indent = string.attributedSubstring(from: step.range(at: 1)).size().width
            if step.range(at: 2).location != NSNotFound {
                string.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .semibold), range: step.range(at: 2))
            }
        }
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        let inset = min(size * 0.06, min(space.width, space.height) * 0.05)
        let area = space.insetBy(dx: inset, dy: inset)
        let leading = min(anchor.midX, anchor.minX + size * 0.12)
        let preferredWidth = max(area.width * 0.01, area.maxX - max(area.minX, leading))

        struct Lines {
            let rows: [Row]
            let size: CGSize
        }

        func wrap(width: CGFloat) -> Lines {
            var offset = 0
            var rows: [Row] = []
            var widest: CGFloat = 0
            var depth: CGFloat = 0
            var previousBaseline: CGFloat?
            while offset < string.length {
                let inset = offset > 0 && indent < width * 0.25 ? indent : 0
                var count = CTTypesetterSuggestLineBreak(typesetter, offset, Double(width - inset))
                if count <= 0 {
                    // A very narrow cell may not fit even one cluster at the initial size.
                    count = (text as NSString).rangeOfComposedCharacterSequence(at: offset).length
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: count))
                var bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                if bounds.isEmpty || bounds.isNull {
                    bounds = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
                }
                let baseline = max(depth + bounds.maxY, previousBaseline.map { $0 + size * 1.22 } ?? 0)
                rows.append(Row(line: line, bounds: bounds, baseline: CGPoint(x: inset - bounds.minX, y: -baseline)))
                depth = baseline - bounds.minY
                if offset + count < string.length { depth += size * 0.12 }
                previousBaseline = baseline
                widest = max(widest, bounds.width + inset)
                offset += count
            }
            return Lines(rows: rows, size: CGSize(width: widest, height: depth))
        }

        // Preserve the original left edge when possible. Borrow space to its left
        // only if the translation would otherwise need to shrink.
        var lines = wrap(width: preferredWidth)
        if (lines.size.width > preferredWidth || lines.size.height > area.height) && preferredWidth < area.width {
            lines = wrap(width: area.width)
        }
        func fit(_ lines: Lines) -> CGFloat {
            min(1, area.width / max(0.001, lines.size.width), area.height / max(0.001, lines.size.height))
        }
        var best = fit(lines)
        if best < 1 {
            // Reflow as the size changes. An arbitrary minimum point size would silently
            // drop the last line in small cells. The measured fit is always a safe fallback.
            var upper: CGFloat = 1
            for _ in 0..<10 {
                let candidate = (best + upper) / 2
                let trial = wrap(width: area.width / candidate)
                let limit = fit(trial)
                if limit > best {
                    best = limit
                    lines = trial
                }
                if limit < candidate { upper = candidate }
                if upper - best < 0.001 { break }
            }
        }
        rows = lines.rows
        scale = best
        let w = lines.size.width * best
        let h = lines.size.height * best
        frame = CGRect(x: max(area.minX, min(leading, area.maxX - w)),
                       y: max(area.minY, min(anchor.midY - h / 2, area.maxY - h)),
                       width: w, height: h)
    }

    func draw(in context: CGContext, color: NSColor) {
        context.saveGState()
        let previousMatrix = context.textMatrix
        context.translateBy(x: frame.minX, y: frame.maxY)
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = .identity
        context.setFillColor(color.cgColor)
        for row in rows {
            context.textPosition = row.baseline
            CTLineDraw(row.line, context)
        }
        context.textMatrix = previousMatrix
        context.restoreGState()
    }
}
