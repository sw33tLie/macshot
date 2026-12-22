import Foundation
import CoreGraphics

/// Vision chooses a dominant language for a line. Short labels in a different
/// script sometimes come back as plausible Latin words, even with auto-detection.
/// Re-read just the suspect words as independent lines in one bounded local scan.
nonisolated enum TranslationOCR {
    typealias Block = TranslationLayout.Block

    static func recognize(_ image: CGImage, completion: @escaping ([Block], Error?) -> Void) {
        VisionOCR.performTextRecognition(cgImage: image, includeCharacterBoxes: true) { lines, error in
            let original = lines.map { Block(text: $0.text, box: $0.boundingBox) }
            guard error == nil, !lines.isEmpty, let raster = TranslationLayout.Raster(image) else {
                completion(original, error)
                return
            }
            let words = candidates(lines, raster: raster)
            guard words.contains(where: { $0.kind != .arrow }), let sheet = makeSheet(words, image: image) else {
                completion(applying([], to: original, words: words), nil)
                return
            }
            // Use the same XPC isolation and timeouts as the first pass. A failed
            // optional pass must never lose the text we already have.
            VisionOCR.performTextRecognition(cgImage: sheet) { readings, error in
                completion(applying(error == nil ? readings : [], to: original, words: words), nil)
            }
        }
    }

    struct Word {
        enum Kind { case text, labelOnly, suffix, arrow }
        let line: Int
        let range: Range<String.Index>
        let box: CGRect
        var kind: Kind = .text
    }

    private static let maxWords = 64
    private static let rowHeight = 80
    private static let eastAsian = try! NSRegularExpression(pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]"#)

    static func candidates(_ lines: [OCRTextObservation], raster: TranslationLayout.Raster) -> [Word] {
        let bounds = CGRect(origin: .zero, size: raster.size)
        let pixels = CGAffineTransform(scaleX: bounds.width, y: bounds.height)
        var result: [Word] = []
        for (index, line) in lines.enumerated() {
            guard result.count < maxWords else { break }
            let rect = line.boundingBox.applying(pixels).intersection(bounds)
            guard !rect.isEmpty, rect.height >= 8, !line.text.isEmpty else { continue }
            let background = raster.dominantColor(in: rect)
            // Vision sometimes reads a row of toolbar icons as part of the time.
            // Re-read only the visible label if the layout excluded those icons.
            if rect.width > rect.height * 4, let (ink, _) = raster.ink(in: rect, background: background),
               rect.width - ink.width > max(rect.height * 2, rect.width * 0.4) {
                let box = CGRect(x: ink.minX, y: rect.minY, width: ink.width, height: rect.height)
                result.append(Word(line: index, range: line.text.startIndex..<line.text.endIndex,
                                   box: box.applying(pixels.inverted()), kind: .labelOnly))
                continue
            }

            var lastX = rect.minX
            for token in line.text.split(whereSeparator: \.isWhitespace) {
                let range = token.startIndex..<token.endIndex
                guard result.count < maxWords else { break }
                guard let box = line.boundingBox(for: range) else { continue }
                let area = box.applying(pixels).intersection(bounds)
                guard !area.isEmpty else { continue }
                // Sometimes the first pass omits the entire foreign label. Only
                // inspect a gap if it contains actual strokes between two words.
                if area.minX - lastX > rect.height, lastX > rect.minX {
                    let gap = CGRect(x: lastX, y: rect.minY, width: area.minX - lastX, height: rect.height)
                    if raster.hasDenseStrokes(in: gap, background: background) {
                        result.append(Word(line: index, range: range.lowerBound..<range.lowerBound,
                                           box: gap.applying(pixels.inverted())))
                        if result.count == maxWords { break }
                    }
                }
                lastX = area.maxX
                if token.first == "-" {
                    let dash = token.startIndex..<token.index(after: token.startIndex)
                    if let glyph = line.boundingBox(for: dash) {
                        let crop = glyph.applying(pixels).intersection(bounds)
                        if !crop.isEmpty, raster.isRightArrow(in: crop, background: background) {
                            result.append(Word(line: index, range: dash, box: glyph, kind: .arrow))
                            continue
                        }
                    }
                }
                if range.upperBound == line.text.endIndex, token.allSatisfy({ $0.isASCII && $0.isLetter }),
                   area.width > area.height * max(2, CGFloat(token.count)),
                   let suffix = raster.trailingLabel(in: area, background: background) {
                    result.append(Word(line: index, range: range.upperBound..<range.upperBound,
                                       box: suffix.applying(pixels.inverted()), kind: .suffix))
                    continue
                }
                // Short words with intermixed symbols, digits and letters can
                // evade stroke counting on a low-resolution capture.
                let cjkCount = eastAsian.numberOfMatches(in: line.text, range: NSRange(range, in: line.text))
                let oddSymbols = token.contains(where: { $0 == "#" || $0 == "*" }) ||
                    (token.contains(where: \.isSymbol) && token.contains(where: \.isLetter))
                let noisy = oddSymbols || (token.contains(where: \.isNumber) && token.contains(where: \.isLetter))
                guard cjkCount == 0 || oddSymbols || (cjkCount == 1 && noisy),
                      !token.contains("://"), area.width >= area.height * 0.5,
                      noisy || raster.hasDenseStrokes(in: area, background: background) else { continue }
                // A single label can be misread as several space-separated symbols.
                // Never merge over a real intervening word, arrow or number.
                var word = Word(line: index, range: range, box: area.applying(pixels.inverted()))
                if let previous = result.last, previous.line == index, previous.kind == .text, !previous.range.isEmpty,
                   line.text[previous.range.upperBound..<range.lowerBound].allSatisfy(\.isWhitespace),
                   abs(previous.box.maxX - word.box.minX) * bounds.width < rect.height * 0.22 {
                    result.removeLast()
                    word = Word(line: index, range: previous.range.lowerBound..<range.upperBound,
                                box: previous.box.union(word.box))
                }
                result.append(word)
            }
        }
        return result
    }

    private static func makeSheet(_ words: [Word], image: CGImage) -> CGImage? {
        let width = 1024
        let height = rowHeight * words.count
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        for (index, word) in words.enumerated() where word.kind != .arrow {
            let box = word.box
            let crop = CGRect(x: box.minX * CGFloat(image.width), y: (1 - box.maxY) * CGFloat(image.height),
                              width: box.width * CGFloat(image.width), height: box.height * CGFloat(image.height))
            guard let part = image.cropping(to: crop.integral) else { continue }
            let scale = min(48 / CGFloat(part.height), CGFloat(width - 32) / CGFloat(part.width))
            let h = CGFloat(part.height) * scale
            let center = CGFloat(height - rowHeight * index - rowHeight / 2)
            context.draw(part, in: CGRect(x: 16, y: center - h / 2, width: CGFloat(part.width) * scale, height: h))
        }
        return context.makeImage()
    }

    static func applying(_ readings: [OCRTextObservation], to blocks: [Block], words: [Word]) -> [Block] {
        let rows = Dictionary(grouping: readings) { Int((1 - $0.boundingBox.midY) * CGFloat(words.count)) }
        var result = blocks
        // Work from the right so earlier ranges are still offsets in the original string.
        for index in words.indices.reversed() {
            let word = words[index]
            let original = blocks[word.line].text
            let replacement: String
            if word.kind == .arrow {
                replacement = "→"
            } else {
                guard let hits = rows[index], hits.count == 1,
                      let value = validated(hits[0].text, for: word, original: original) else { continue }
                replacement = value
            }
            let line = result[word.line]
            let range = NSRange(word.range, in: original)
            let text = (line.text as NSString).replacingCharacters(in: range, with: replacement)
            result[word.line] = Block(text: text, box: line.box)
        }
        return result
    }

    private static func validated(_ reading: String, for word: Word, original: String) -> String? {
        let replacement = reading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty else { return nil }
        if word.kind == .labelOnly {
            let label = replacement.filter { !$0.isWhitespace }
            return original.filter { !$0.isWhitespace }.contains(label) ? replacement : nil
        }
        // Keep names and filenames if the second pass only offers a different
        // Latin guess. A single isolated symbol is insufficient evidence too.
        let count = eastAsian.numberOfMatches(in: replacement, range: NSRange(location: 0, length: replacement.utf16.count))
        guard count >= 2 else { return nil }
        let latin = replacement.filter { $0.isASCII && $0.isLetter }
        guard latin.isEmpty || latin == String(original[word.range]) else { return nil }
        if word.kind == .suffix { return " " + replacement }
        if word.range.isEmpty { return replacement + " " }
        return replacement
    }
}
