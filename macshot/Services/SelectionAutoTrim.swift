//
//  Code adapted from Snapzy MeasureEdgeScanner.swift and MeasureRaster.swift.
//  Copyright (c) 2026, Trong Duong Duc
//  SPDX-License-Identifier: BSD-3-Clause
//  See SnapzyMeasureCore-LICENSE.txt for the full license.
//  Upstream: https://github.com/duongductrong/Snapzy/tree/297751f2d05941b3897aeb70835e142fc1e5d3cb/Packages/SnapzyCLIKit/Sources/SnapzyMeasureCore
//
//  代码目的：在区域截图中检测内容边缘并收紧选区。
//
//  代码逻辑：
//  1. 将选区换算为原始截图像素坐标，只读取选区内的像素。
//  2. 使用 Snapzy 的自适应边缘检测，从四边向内扫描。
//  3. 在原选区内按原生像素向外留边，将截图框换回选区坐标。
//
//  必需输入：原始截图、截图绘制范围、已对齐像素的选区。
//  预期输出：加留白的截图框，或 nil。
//
import CoreGraphics
import Foundation

nonisolated enum SelectionAutoTrim {
    static let enabledKey = "autoTrimSelectionEnabled"
    static let paddingKey = "autoTrimPaddingPixels"

    static var paddingPixels: Int {
        max(0, UserDefaults.standard.integer(forKey: paddingKey))
    }

    @discardableResult
    static func setPadding(from text: String) -> Bool {
        guard let pixels = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pixels >= 0 else { return false }
        UserDefaults.standard.set(pixels, forKey: paddingKey)
        return true
    }

    private static let defaultTolerance = 3
    private static let minimumSelectionSize: CGFloat = 4

    nonisolated static func adjustedSelection(
        in image: CGImage,
        drawRect: CGRect,
        selection: CGRect,
        paddingPixels: Int = 0,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> CGRect? {
        guard !isCancelled(),
              drawRect.width.isFinite, drawRect.height.isFinite,
              drawRect.minX.isFinite, drawRect.minY.isFinite,
              drawRect.maxX.isFinite, drawRect.maxY.isFinite,
              drawRect.width > 0, drawRect.height > 0,
              selection.width >= minimumSelectionSize,
              selection.height >= minimumSelectionSize,
              drawRect.contains(selection)
        else { return nil }

        let scaleX = CGFloat(image.width) / drawRect.width
        let scaleY = CGFloat(image.height) / drawRect.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return nil }

        // AppKit's selection uses a bottom-left origin. CGImage crops use a top-left origin.
        let left = ((selection.minX - drawRect.minX) * scaleX).rounded()
        let top = ((drawRect.maxY - selection.maxY) * scaleY).rounded()
        let right = ((selection.maxX - drawRect.minX) * scaleX).rounded()
        let bottom = ((drawRect.maxY - selection.minY) * scaleY).rounded()
        let cropRect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        guard cropRect.width > 0, cropRect.height > 0,
              CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(cropRect),
              let crop = image.cropping(to: cropRect),
              !isCancelled(),
              let raster = Raster(image: crop),
              !raster.isUniform,
              !isCancelled()
        else { return nil }

        // The scanner includes the last pixel. CGRect uses the boundary after it.
        let input = PixelRect(minX: 0, minY: 0, maxX: raster.width - 1, maxY: raster.height - 1)
        guard let snapped = snap(input, in: raster, tolerance: defaultTolerance, isCancelled: isCancelled),
              snapped != input
        else { return nil }

        func overlayRect(for pixels: PixelRect) -> CGRect {
            CGRect(
                x: drawRect.minX + (left + CGFloat(pixels.minX)) / scaleX,
                y: drawRect.maxY - (top + CGFloat(pixels.maxY + 1)) / scaleY,
                width: CGFloat(pixels.width) / scaleX,
                height: CGFloat(pixels.height) / scaleY
            ).intersection(selection)
        }
        let contentRect = overlayRect(for: snapped)
        guard contentRect.width >= minimumSelectionSize,
              contentRect.height >= minimumSelectionSize
        else { return nil }

        // Clamp every side's expansion before arithmetic, even for imported extreme values.
        let padding = max(0, paddingPixels)
        let capturePixels = PixelRect(
            minX: snapped.minX - min(padding, snapped.minX - input.minX),
            minY: snapped.minY - min(padding, snapped.minY - input.minY),
            maxX: snapped.maxX + min(padding, input.maxX - snapped.maxX),
            maxY: snapped.maxY + min(padding, input.maxY - snapped.maxY)
        )
        guard capturePixels != input else { return nil }
        return overlayRect(for: capturePixels)
    }

    private struct PixelRect: Equatable {
        let minX: Int
        let minY: Int
        let maxX: Int
        let maxY: Int

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
    }

    /// The threshold is at least `noiseFactor × noise + 1`.
    private static let noiseFactor = 3.0
    /// Noise level from which single-pixel deviations need confirmation by the next pixel.
    private static let noisyLevel = 0.5
    /// Share of the smallest neighbor differences averaged into the noise level; the rest are
    /// treated as edges (a hairline near the origin adds two columns of large differences).
    private static let noiseTrim = 0.7
    /// Longest transition examined for its sharpest step.
    private static let maxTransitionLength = 64
    /// An edge's step must be this many times sharper than the rest of its transition.
    private static let sharpnessRatio = 3

    /// `rect` shrunk to the sharp edges inside it: every row is scanned in from the left and
    /// right border, every column from the top and bottom. Returns `rect` (clamped) unchanged
    /// when nothing inside has a sharp edge, so a box drawn over empty space keeps its size.
    private static func snap(
        _ rect: PixelRect,
        in raster: Raster,
        tolerance: Int,
        isCancelled: @Sendable () -> Bool
    ) -> PixelRect? {
        let r = PixelRect(
            minX: max(rect.minX, 0),
            minY: max(rect.minY, 0),
            maxX: min(rect.maxX, raster.width - 1),
            maxY: min(rect.maxY, raster.height - 1)
        )
        guard r.minX <= r.maxX, r.minY <= r.maxY else { return rect }
        let noise = borderNoiseLevel(of: r, in: raster)

        // Each side keeps the outermost edge over all rows (columns), so once one is found, later
        // lines only need scanning up to it (plus a pixel for anti-aliasing): with content in the
        // box this skips most pixels.
        var minX = Int.max
        var maxX = Int.min
        var minY = Int.max
        var maxY = Int.min
        let completed = raster.withPixels { pixels in
            let finder = EdgeFinder(raster: raster, pixels: pixels, tolerance: tolerance, noise: noise)
            for y in r.minY...r.maxY {
                guard !isCancelled() else { return false }
                let leftLimit = minX == Int.max ? r.width : min(r.width, minX - r.minX + 2)
                if let fromLeft = finder.edgeIndex(x: r.minX, y: y, dx: 1, dy: 0, count: leftLimit) {
                    minX = min(minX, r.minX + fromLeft)
                } else if leftLimit == r.width {
                    continue // The whole line has no edge, so scanning it back from the right is moot.
                }
                let rightLimit = maxX == Int.min ? r.width : min(r.width, r.maxX - maxX + 2)
                if let fromRight = finder.edgeIndex(x: r.maxX, y: y, dx: -1, dy: 0, count: rightLimit) {
                    maxX = max(maxX, r.maxX - fromRight)
                }
            }
            for x in r.minX...r.maxX {
                guard !isCancelled() else { return false }
                let topLimit = minY == Int.max ? r.height : min(r.height, minY - r.minY + 2)
                if let fromTop = finder.edgeIndex(x: x, y: r.minY, dx: 0, dy: 1, count: topLimit) {
                    minY = min(minY, r.minY + fromTop)
                } else if topLimit == r.height {
                    continue
                }
                let bottomLimit = maxY == Int.min ? r.height : min(r.height, r.maxY - maxY + 2)
                if let fromBottom = finder.edgeIndex(x: x, y: r.maxY, dx: 0, dy: -1, count: bottomLimit) {
                    maxY = max(maxY, r.maxY - fromBottom)
                }
            }
            guard !isCancelled() else { return false }

            guard minX <= maxX, minY <= maxY else { return true }

            // A scan that starts on content finds its exit edge. Keep a side with an edge
            // along it. When opposite scans of a border meet at a single transition, either
            // color could be the background (for example, a full-height sidebar).
            func border(x: Int, y: Int, dx: Int, dy: Int, count: Int) -> (hasEdge: Bool, isAmbiguous: Bool) {
                let forward = finder.edgeIndex(x: x, y: y, dx: dx, dy: dy, count: count)
                let backward = finder.edgeIndex(x: x + (count - 1) * dx, y: y + (count - 1) * dy,
                                                dx: -dx, dy: -dy, count: count)
                let isAmbiguous = (forward ?? 0) + (backward ?? 0) >= count
                return (forward != nil || backward != nil, isAmbiguous)
            }
            let left = border(x: r.minX, y: r.minY, dx: 0, dy: 1, count: r.height)
            let right = border(x: r.maxX, y: r.minY, dx: 0, dy: 1, count: r.height)
            let top = border(x: r.minX, y: r.minY, dx: 1, dy: 0, count: r.width)
            let bottom = border(x: r.minX, y: r.maxY, dx: 1, dy: 0, count: r.width)
            if left.hasEdge || top.isAmbiguous || bottom.isAmbiguous { minX = r.minX }
            if right.hasEdge || top.isAmbiguous || bottom.isAmbiguous { maxX = r.maxX }
            if top.hasEdge || left.isAmbiguous || right.isAmbiguous { minY = r.minY }
            if bottom.hasEdge || left.isAmbiguous || right.isAmbiguous { maxY = r.maxY }
            return true
        }
        guard completed, !isCancelled() else { return nil }
        guard minX <= maxX, minY <= maxY else { return r }
        return PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    /// Noise along the box border, which the user drew over background.
    private static func borderNoiseLevel(of r: PixelRect, in raster: Raster) -> Double {
        var samples: [Int] = []
        if r.minX < r.maxX {
            for x in (r.minX + 1)...r.maxX {
                samples.append(raster.delta(x, r.minY, x - 1, r.minY))
                samples.append(raster.delta(x, r.maxY, x - 1, r.maxY))
            }
        }
        if r.minY < r.maxY {
            for y in (r.minY + 1)...r.maxY {
                samples.append(raster.delta(r.minX, y, r.minX, y - 1))
                samples.append(raster.delta(r.maxX, y, r.maxX, y - 1))
            }
        }
        return trimmedMean(samples)
    }

    private static func trimmedMean(_ values: [Int]) -> Double {
        guard !values.isEmpty else { return 0 }
        let kept = values.sorted().prefix(max(1, Int(Double(values.count) * noiseTrim)))
        return Double(kept.reduce(0, +)) / Double(kept.count)
    }

    // MARK: - 1D edge finder

    private struct EdgeFinder {
        let raster: Raster
        let pixels: UnsafePointer<UInt8>
        /// Smallest deviation from the reference that starts a transition.
        let threshold: Int
        /// Whether single-pixel deviations need the next pixel to agree.
        let isNoisy: Bool

        init(raster: Raster, pixels: UnsafePointer<UInt8>, tolerance: Int, noise: Double) {
            self.raster = raster
            self.pixels = pixels
            let noiseThreshold = noise > 0 ? Int((noise * SelectionAutoTrim.noiseFactor).rounded(.up)) + 1 : 0
            threshold = max(tolerance, noiseThreshold)
            isNoisy = noise >= SelectionAutoTrim.noisyLevel
        }

        /// Index (steps from the start pixel) of the first pixel past the edge, or nil when the
        /// line has no edge. The start pixel itself is index 0 and always matches.
        func edgeIndex(x: Int, y: Int, dx: Int, dy: Int, count: Int) -> Int? {
            guard count > 1 else { return nil }
            // On noisy backgrounds each sample averages three pixels across the scan direction:
            // edges crossing the line stay sharp, noise drops by √3.
            let px = dy
            let py = dx
            let width = raster.width
            let height = raster.height
            let rowBytes = raster.bytesPerRow
            let pixels = pixels
            let smooths = isNoisy
            let origin = y * rowBytes + x * 4
            let stride = dy * rowBytes + dx * 4
            @inline(__always) func value(_ i: Int, _ c: Int) -> Int {
                guard smooths else { return Int(pixels[origin + i * stride + c]) }
                let sx = x + i * dx
                let sy = y + i * dy
                let ax = min(max(sx - px, 0), width - 1)
                let ay = min(max(sy - py, 0), height - 1)
                let bx = min(max(sx + px, 0), width - 1)
                let by = min(max(sy + py, 0), height - 1)
                let sum = Int(pixels[ay * rowBytes + ax * 4 + c]) + Int(pixels[origin + i * stride + c])
                    + Int(pixels[by * rowBytes + bx * 4 + c])
                return (sum + 1) / 3
            }

            var reference = Reference()
            reference.reset(value(0, 0), value(0, 1), value(0, 2))
            var i = 1
            while i < count {
                let r = value(i, 0)
                let g = value(i, 1)
                let b = value(i, 2)
                guard reference.exceeds(r, g, b, threshold) else {
                    reference.add(r, g, b)
                    i += 1
                    continue
                }
                let (deviation, channel) = reference.deviation(r, g, b)
                var starts = deviation > threshold
                if starts, isNoisy, deviation <= 2 * threshold {
                    // A lone noisy pixel: only a transition if the next pixel deviates too.
                    starts = i + 1 < count
                        && reference.deviation(value(i + 1, 0), value(i + 1, 1), value(i + 1, 2)).0 > threshold
                }
                guard starts else {
                    reference.add(r, g, b)
                    i += 1
                    continue
                }

                let transition = examineTransition(at: i, count: count, channel: channel, value: value)
                if let edge = transition.edge {
                    return edge
                }
                // A soft ramp (shadow, vignette): keep scanning from where it ended.
                i = max(transition.end, i + 1)
                if i < count {
                    reference.reset(value(i - 1, 0), value(i - 1, 1), value(i - 1, 2))
                }
            }
            return nil
        }

        /// Walks the monotonic run that starts at `start` (plus one step back the other way, which
        /// is how a shadow meets the element casting it) and picks its sharpest step.
        private func examineTransition(
            at start: Int,
            count: Int,
            channel: Int,
            value: (Int, Int) -> Int
        ) -> (edge: Int?, end: Int) {
            let direction = value(start, channel) >= value(start - 1, channel) ? 1 : -1
            var steps: [(index: Int, size: Int)] = []
            var terminal: (index: Int, size: Int)?
            var j = start
            while j < count, j - start < SelectionAutoTrim.maxTransitionLength {
                let step = value(j, channel) - value(j - 1, channel)
                if step * direction > 0 {
                    steps.append((j, abs(step)))
                    j += 1
                    continue
                }
                if step * direction < 0, abs(step) > threshold {
                    terminal = (j, abs(step))
                }
                break
            }

            // The sharpest step; an anti-aliased edge splits it over two neighboring pixels.
            var bestIndex: Int?
            var bestStrength = 0
            var bestStart = 0
            var bestEnd = 0
            var bestStepCount = 1
            for (offset, step) in steps.enumerated() {
                let neighbor = offset + 1 < steps.count ? steps[offset + 1].size : 0
                let strength = step.size + neighbor
                if strength > bestStrength {
                    bestStrength = strength
                    bestIndex = offset
                    bestStart = step.index
                    bestStepCount = neighbor > 0 ? 2 : 1
                    bestEnd = step.index + bestStepCount - 1
                }
            }
            let end = terminal.map { $0.index } ?? j
            let ratio = SelectionAutoTrim.sharpnessRatio
            // A step is sharp when it towers over the steps right next to it: the middle of a
            // blurred shadow has a large step too, but its neighbors are almost as large.
            if let bestIndex, bestStrength > threshold {
                // On noisy backgrounds the neighbors carry noise; only what exceeds it is slope.
                let noiseFloor = isNoisy ? threshold : 0
                let before = bestIndex > 0 ? max(0, steps[bestIndex - 1].size - noiseFloor) : 0
                let afterOffset = bestIndex + bestStepCount
                let after = afterOffset < steps.count ? max(0, steps[afterOffset].size - noiseFloor) : 0
                // ...so a sharp step in the run itself (an edge, a hairline) is the edge...
                // Per step: an anti-aliased pair is compared step for step, not as one big jump.
                if bestStrength >= ratio * max(before, after) * bestStepCount {
                    return (refine(start: bestStart, end: bestEnd, count: count, channel: channel, value: value), end)
                }
            }
            // ...otherwise the run is a soft ramp, and a sharp step back the other way is the element
            // that casts it (a card at the end of its shadow).
            if let terminal, terminal.size > threshold, terminal.size >= ratio * (steps.last?.size ?? 0) {
                return (refine(start: terminal.index, end: terminal.index, count: count, channel: channel, value: value), end)
            }
            return (nil, end)
        }

        /// The first pixel past the edge: the transition's first pixel, unless the scanned side
        /// covers at least half of it.
        private func refine(start: Int, end: Int, count: Int, channel: Int, value: (Int, Int) -> Int) -> Int {
            let after = min(end + (end > start ? 0 : 1), count - 1)
            guard after > start else { return start }
            let before = value(start - 1, channel)
            let partial = value(start, channel)
            let settled = value(after, channel)
            let span = settled - before
            guard span != 0, (partial - before) * span >= 0, (settled - partial) * span >= 0 else { return start }
            let coverageOfScannedSide = Double(settled - partial) / Double(span)
            return coverageOfScannedSide >= 0.5 ? start + 1 : start
        }
    }

    /// Running mean of the last four matched pixels, in fixed storage (it is reset per line,
    /// so it must not allocate).
    private struct Reference {
        private var reds = SIMD4<Int32>()
        private var greens = SIMD4<Int32>()
        private var blues = SIMD4<Int32>()
        private var count = 0
        private var next = 0
        private var sum = (0, 0, 0)

        mutating func reset(_ r: Int, _ g: Int, _ b: Int) {
            reds = SIMD4(repeating: 0)
            greens = SIMD4(repeating: 0)
            blues = SIMD4(repeating: 0)
            reds[0] = Int32(r)
            greens[0] = Int32(g)
            blues[0] = Int32(b)
            count = 1
            next = 1
            sum = (r, g, b)
        }

        mutating func add(_ r: Int, _ g: Int, _ b: Int) {
            if count < 4 {
                count += 1
            } else {
                sum.0 -= Int(reds[next])
                sum.1 -= Int(greens[next])
                sum.2 -= Int(blues[next])
            }
            reds[next] = Int32(r)
            greens[next] = Int32(g)
            blues[next] = Int32(b)
            next = (next + 1) & 3
            sum.0 += r
            sum.1 += g
            sum.2 += b
        }

        /// Whether any channel is more than `threshold` from the mean (no division).
        @inline(__always)
        func exceeds(_ r: Int, _ g: Int, _ b: Int, _ threshold: Int) -> Bool {
            let limit = threshold * count
            return abs(r * count - sum.0) > limit || abs(g * count - sum.1) > limit || abs(b * count - sum.2) > limit
        }

        /// Largest channel deviation from the mean, and which channel it is in.
        func deviation(_ r: Int, _ g: Int, _ b: Int) -> (Int, Int) {
            let n = count
            let dr = abs(r * n - sum.0) / n
            let dg = abs(g * n - sum.1) / n
            let db = abs(b * n - sum.2) / n
            if dr >= dg, dr >= db { return (dr, 0) }
            return dg >= db ? (dg, 1) : (db, 2)
        }
    }

    private struct Raster {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        private let bytes: [UInt8]

        private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

        init?(image: CGImage) {
            let width = image.width
            let height = image.height
            // Bound the temporary RGBA buffer, using the same pixel ceiling as BoundarySnapIndex.
            guard width > 0, height > 0, width <= 40_000_000 / height else { return nil }
            let bytesPerRow = width * 4
            var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ) else { return false }
                context.interpolationQuality = .none
                context.setBlendMode(.copy)
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.bytes = bytes
        }

        /// Largest per-channel difference between two pixels (top-left pixel coordinates).
        @inline(__always)
        func delta(_ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int) -> Int {
            let a = y1 * bytesPerRow + x1 * 4
            let b = y2 * bytesPerRow + x2 * 4
            return max(
                abs(Int(bytes[a]) - Int(bytes[b])),
                abs(Int(bytes[a + 1]) - Int(bytes[b + 1])),
                abs(Int(bytes[a + 2]) - Int(bytes[b + 2]))
            )
        }

        var isUniform: Bool {
            // Compare against the same buffer shifted by one pixel to detect flat fills.
            withPixels { memcmp($0, $0 + 4, bytes.count - 4) == 0 }
        }

        /// Raw RGBA bytes for hot loops; the pointer is valid only inside `body`.
        func withPixels<R>(_ body: (UnsafePointer<UInt8>) throws -> R) rethrows -> R {
            try bytes.withUnsafeBufferPointer { try body($0.baseAddress!) }
        }
    }
}
