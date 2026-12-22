import AppKit

/// A Vision box describes the source line, not a clipping rectangle for the translation.
/// Keep the area to erase separate from the whitespace a longer translation can use.
nonisolated enum TranslationLayout {
    struct Block: Sendable {
        let text: String
        let box: CGRect  // normalized, bottom left
    }

    struct Region: Sendable {
        let ink: CGRect
        let mask: CGRect
        let space: CGRect
        let background: RGB
        let density: CGFloat
    }

    struct RGB: Sendable, Hashable {
        let r, g, b: UInt8

        func distance(to other: RGB) -> Int {
            max(abs(Int(r) - Int(other.r)), abs(Int(g) - Int(other.g)), abs(Int(b) - Int(other.b)))
        }

        var color: NSColor {
            NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    /// Run off the main thread. All measurements are made on the same bounded sRGB raster,
    /// then mapped back to canvas points, independently of the display's backing scale.
    static func regions(for blocks: [Block], image: CGImage, selection: CGRect) -> [Region] {
        guard !Task.isCancelled, !blocks.isEmpty, selection.width > 0, selection.height > 0 else { return [] }
        let raster = Raster(image)
        let size = raster?.size ?? selection.size
        let bounds = CGRect(origin: .zero, size: size)
        let boxes = blocks.map { block in
            block.box.applying(CGAffineTransform(scaleX: size.width, y: size.height)).intersection(bounds)
        }
        let cells = partition(boxes, in: bounds)
        let transform = CGAffineTransform(translationX: selection.minX, y: selection.minY)
            .scaledBy(x: selection.width / size.width, y: selection.height / size.height)
        var regions: [Region] = []
        regions.reserveCapacity(boxes.count)
        for i in boxes.indices {
            guard !Task.isCancelled else { return [] }
            let cell = cells[i]
            let box = boxes[i].intersection(cell)
            let source = box.isEmpty ? cell : box
            let background = raster?.dominantColor(in: source) ?? RGB(r: 255, g: 255, b: 255)
            let search = source.insetBy(dx: -source.height * 0.09, dy: -source.height * 0.17).intersection(cell)
            let (ink, density) = raster?.ink(in: search, background: background) ?? (source, 0)
            // Cover antialiased glyph edges and inline-code borders above/below the ink.
            let mask = ink.insetBy(dx: -max(1, source.height * 0.11),
                                   dy: -max(1, source.height * 0.24)).intersection(cell)
            let space = raster?.clearSpace(around: mask, in: cell, background: background) ?? mask
            regions.append(Region(ink: ink.applying(transform), mask: mask.applying(transform),
                                  space: space.applying(transform), background: background, density: density))
        }
        return regions
    }

    /// Split at whitespace between lines first, then between columns. A column with its
    /// own line spacing can then be split independently. Never reorder the OCR indices.
    static func partition(_ boxes: [CGRect], in bounds: CGRect) -> [CGRect] {
        var cells = Array(repeating: bounds, count: boxes.count)
        var pending = [(Array(boxes.indices), bounds)]
        while let (indices, area) = pending.popLast() {
            guard indices.count > 1 else {
                if let i = indices.first { cells[i] = area }
                continue
            }
            // Prefer a cut near the middle to avoid quadratic work on long captures.
            func split(vertical: Bool, force: Bool = false) -> Bool {
                let minimum: KeyPath<CGRect, CGFloat> = vertical ? \.minX : \.minY
                let maximum: KeyPath<CGRect, CGFloat> = vertical ? \.maxX : \.maxY
                let center: KeyPath<CGRect, CGFloat> = vertical ? \.midX : \.midY
                let order = indices.sorted { boxes[$0][keyPath: minimum] < boxes[$1][keyPath: minimum] }
                let middle = order.count / 2
                let low = area[keyPath: minimum], high = area[keyPath: maximum]
                var boundary = (low + high) / 2
                var cut = middle
                var distance = Int.max
                var previous = boxes[order[0]]
                for i in 1..<order.count {
                    let next = boxes[order[i]]
                    let end = previous[keyPath: maximum], start = next[keyPath: minimum]
                    // Slight overlaps are common in tightly spaced text. Split through
                    // the extra OCR padding rather than bisecting a neighboring row.
                    let tolerance = vertical ? 0 : min(previous.height, next.height) * 0.25
                    let candidate = force ? (previous[keyPath: center] + next[keyPath: center]) / 2
                                          : (end + start) / 2
                    if (force || end - start <= tolerance), candidate > low, candidate < high,
                       abs(i - middle) < distance {
                        cut = i
                        distance = abs(i - middle)
                        boundary = candidate
                    }
                    if next[keyPath: maximum] > end { previous = next }
                }
                if !force && distance == Int.max { return false }
                let pair = area.divided(atDistance: boundary - low, from: vertical ? .minXEdge : .minYEdge)
                pending.append((Array(order[..<cut]), pair.slice))
                pending.append((Array(order[cut...]), pair.remainder))
                return true
            }
            if !split(vertical: false) && !split(vertical: true) {
                // Vision sometimes returns touching or overlapping boxes. Use the dominant
                // separation axis and still reserve a non-overlapping area for every string.
                let union = indices.reduce(CGRect.null) { $0.union(boxes[$1]) }
                let tallest = indices.map { boxes[$0].height }.max() ?? 0
                _ = split(vertical: union.height < tallest * 1.5, force: true)
            }
        }
        return cells
    }

    struct Raster {
        let width: Int
        let height: Int
        let pixels: [UInt8]
        var size: CGSize { CGSize(width: width, height: height) }

        init?(_ image: CGImage) {
            let scale = min(1, sqrt(8_000_000 / (CGFloat(image.width) * CGFloat(image.height))))
            let w = max(1, Int(CGFloat(image.width) * scale))
            let h = max(1, Int(CGFloat(image.height) * scale))
            var data = [UInt8](repeating: 0, count: w * h * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  data.withUnsafeMutableBytes({ bytes -> Bool in
                      guard let context = CGContext(data: bytes.baseAddress, width: w, height: h,
                          bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                      return true
                  }) else { return nil }
            width = w
            height = h
            pixels = data
        }

        private func pixel(_ x: Int, _ y: Int) -> RGB {
            // Vision and AppKit count up from the bottom. Row zero of the bitmap is the top.
            let offset = ((height - 1 - y) * width + x) * 4
            return RGB(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2])
        }

        /// The mode preserves a flat background exactly. Averaging the glyphs into
        /// the background used to leave gray bars on white pages.
        func dominantColor(in box: CGRect) -> RGB {
            var counts: [RGB: Int] = [:]
            var best = RGB(r: 255, g: 255, b: 255)
            var most = 0
            let step = max(1, Int(sqrt(box.width * box.height / 2048)))
            for y in stride(from: Int(box.minY), to: min(height, Int(ceil(box.maxY))), by: step) {
                for x in stride(from: Int(box.minX), to: min(width, Int(ceil(box.maxX))), by: step) {
                    let color = pixel(x, y)
                    counts[color, default: 0] += 1
                    if counts[color, default: 0] > most {
                        best = color
                        most = counts[color, default: 0]
                    }
                }
            }
            return best
        }

        /// Latin letters seldom have four separate strokes in a vertical slice.
        /// Several such columns in an apparently Latin word warrant another look.
        func hasDenseStrokes(in box: CGRect, background: RGB) -> Bool {
            let threshold = max(2, Int(box.height * 0.10))
            var dense = 0
            for x in Int(box.minX)..<min(width, Int(ceil(box.maxX))) {
                var strokes = 0
                var inside = false
                for y in Int(box.minY)..<min(height, Int(ceil(box.maxY))) {
                    let ink = pixel(x, y).distance(to: background) > 90
                    if ink && !inside { strokes += 1 }
                    inside = ink
                }
                if strokes >= 4 { dense += 1 }
                if dense >= threshold { return true }
            }
            return false
        }

        /// A short Latin word at the end of a line can inherit the box of a
        /// skipped label. Separate it at a visible word gap, never inside a glyph.
        func trailingLabel(in box: CGRect, background: RGB) -> CGRect? {
            let gap = max(3, Int(ceil(box.height * 0.20)))
            let bottom = Int(box.minY), top = min(height, Int(ceil(box.maxY)))
            var lastInk: Int?
            for x in Int(box.minX)..<min(width, Int(ceil(box.maxX))) {
                guard (bottom..<top).contains(where: { pixel(x, $0).distance(to: background) > 90 }) else { continue }
                if let lastInk, x - lastInk > gap, box.maxX - CGFloat(x) >= box.height * 1.25 {
                    let split = CGFloat(x + lastInk) / 2
                    let suffix = CGRect(x: split, y: box.minY, width: box.maxX - split, height: box.height)
                    if hasDenseStrokes(in: suffix, background: background) { return suffix }
                }
                lastInk = x
            }
            return nil
        }

        /// A navigation arrow can look like a hyphen to Vision. Require a full
        /// shaft and both angled strokes on its right before restoring the symbol.
        func isRightArrow(in box: CGRect, background: RGB) -> Bool {
            guard let (ink, _) = ink(in: box, background: background),
                  ink.width >= 8, ink.height >= ink.width * 0.45, ink.height <= ink.width * 1.15 else { return false }
            let left = Int(ink.minX), right = min(width, Int(ceil(ink.maxX)))
            var shaft = false, upper = false, lower = false
            for y in Int(ink.minY)..<min(height, Int(ceil(ink.maxY))) {
                let row = (left..<right).filter { pixel($0, y).distance(to: background) > 90 }
                guard let first = row.first else { continue }
                let offset = (CGFloat(y) + 0.5 - ink.midY) / ink.height
                if abs(offset) < 0.20 {
                    if CGFloat(row.count) > ink.width * 0.75 { shaft = true }
                } else {
                    if CGFloat(first) < ink.minX + ink.width * 0.32 { return false }
                    if offset > 0.30 { upper = true }
                    if offset < -0.30 { lower = true }
                }
            }
            return shaft && lower && upper
        }

        func ink(in box: CGRect, background: RGB) -> (CGRect, CGFloat)? {
            let left = Int(box.minX), right = min(width, Int(ceil(box.maxX)))
            let bottom = Int(box.minY), top = min(height, Int(ceil(box.maxY)))
            var counts = [Int](repeating: 0, count: right - left)
            var y0 = height, y1 = 0
            var solid = 0
            for y in bottom..<top {
                for x in left..<right {
                    let contrast = pixel(x, y).distance(to: background)
                    guard contrast > 36 else { continue }
                    counts[x - left] += 1
                    y0 = min(y0, y)
                    y1 = max(y1, y + 1)
                    if contrast >= 124 { solid += 1 }
                }
            }
            guard let first = counts.firstIndex(where: { $0 > 0 }),
                  let last = counts.lastIndex(where: { $0 > 0 }) else { return nil }
            let h = y1 - y0
            let density = CGFloat(solid) / CGFloat((last - first + 1) * h)
            // Vision can group a row of action icons with a short label. Preserve
            // isolated square symbols separated by large gaps from the text run.
            var start = first, end = last
            if last - first > h * 4 {
                var runs: [ClosedRange<Int>] = []
                var from = first, previous = first
                for i in first...last where counts[i] > 0 {
                    if CGFloat(i - previous) > CGFloat(h) * 0.7 {
                        runs.append(from...previous)
                        from = i
                    }
                    previous = i
                }
                runs.append(from...last)
                // Require a series of icons so a single list marker or short word
                // stays with its text, regardless of icon color or stroke weight.
                func isIcon(_ run: ClosedRange<Int>) -> Bool {
                    CGFloat(run.count) >= CGFloat(h) * 0.55 && CGFloat(run.count) <= CGFloat(h) * 1.5
                }
                let leading = runs.prefix(while: isIcon).count
                let trailing = runs.reversed().prefix(while: isIcon).count
                if leading >= 2, leading < runs.count {
                    start = runs[leading].lowerBound
                }
                if trailing >= 2, trailing < runs.count {
                    end = runs[runs.count - trailing - 1].upperBound
                }
            }
            let ink = CGRect(x: start + left, y: y0, width: end - start + 1, height: h).intersection(box)
            return (ink, density)
        }

        /// Grow only through matching background. Even faint, one-pixel table rules
        /// stop the expansion, as do icons and other content Vision didn't recognize.
        func clearSpace(around mask: CGRect, in cell: CGRect, background: RGB) -> CGRect {
            var left = Int(mask.minX), right = min(width, Int(ceil(mask.maxX)))
            var bottom = Int(mask.minY), top = min(height, Int(ceil(mask.maxY)))
            func clear(_ range: Range<Int>, at index: Int, column: Bool) -> Bool {
                for i in stride(from: range.lowerBound, to: range.upperBound, by: max(1, range.count / 96)) {
                    let sample = column ? pixel(index, i) : pixel(i, index)
                    if sample.distance(to: background) > 10 { return false }
                }
                return true
            }
            while right < Int(cell.maxX), clear(bottom..<top, at: right, column: true) { right += 1 }
            while left > Int(ceil(cell.minX)), clear(bottom..<top, at: left - 1, column: true) { left -= 1 }
            while top < Int(cell.maxY), clear(left..<right, at: top, column: false) { top += 1 }
            while bottom > Int(ceil(cell.minY)), clear(left..<right, at: bottom - 1, column: false) { bottom -= 1 }
            return CGRect(x: left, y: bottom, width: right - left, height: top - bottom).intersection(cell)
        }
    }
}
