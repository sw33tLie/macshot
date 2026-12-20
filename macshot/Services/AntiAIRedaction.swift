import Cocoa
import Security

/// Zero-information background-adapted mosaic redaction (`CensorMode.scramble`).
///
/// Guarantees:
/// 1. `I(X_interior; Y_output) == 0`: All pixels inside (and within 1 px of)
///    the redacted rectangle are physically zero-wiped in the working buffer
///    before exterior border pixels are sampled for local background matching.
/// 2. Deterministic repeat rendering: Per-annotation `randomSeed` (drawn once
///    from `SecRandomCopyBytes`) drives a stateless SplitMix64 keyed tile
///    generator so redraws, clipboard/file exports, and reopened `.macshot`
///    projects render identically while distinct annotations remain uncorrelated.
/// 3. Full edge, thin-strip, fractional-origin, and missing-bake coverage:
///    Supports any positive `rect` (including 1–4 pt horizontal/vertical strips),
///    rounds destination coverage and source wipe bounds outward to pixel edges so
///    partially covered fractional edges never antialias against source pixels,
///    partitions the full target bitmap with `alpha = 255`, excludes out-of-bounds
///    exterior sides, and validates bakes once per bake with an opaque fallback.
nonisolated enum AntiAIRedaction {

    static let defaultBlockPointSize: CGFloat = 8.0

    /// Opaque neutral fill used underneath Scramble tiles and whenever a bake
    /// is missing, empty, or contains any non-opaque pixel.
    static let opaqueFallbackColor = NSColor(srgbRed: 0.14, green: 0.14, blue: 0.16, alpha: 1.0)

    // MARK: - Kernel CSPRNG Seed & Deterministic Tile Stream

    /// Draw a non-zero 32-bit seed from the kernel CSPRNG (`1...UInt32.max`;
    /// `0` is reserved by `CodableAnnotation` for unseeded legacy captures).
    static func generateSeed() -> UInt32 {
        var bytes = [UInt8](repeating: 0, count: 4)
        let status = SecRandomCopyBytes(kSecRandomDefault, 4, &bytes)
        let raw: UInt32
        if status == errSecSuccess {
            raw = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
        } else {
            var fallback = SystemRandomNumberGenerator()
            raw = UInt32.random(in: 1...UInt32.max, using: &fallback)
        }
        return raw == 0 ? 1 : raw
    }

    /// Stateless SplitMix64 avalanche mixer producing three independent `[0, 1]`
    /// uniforms for tile `(col, row)` under `seed`.
    private static func tileUniforms(
        seed: UInt32,
        col: Int,
        row: Int
    ) -> (role: CGFloat, magnitude: CGFloat, jitter: CGFloat) {
        let effectiveSeed = UInt64(seed == 0 ? 1 : seed)
        let c = UInt64(bitPattern: Int64(col))
        let r = UInt64(bitPattern: Int64(row))
        var z = (effectiveSeed &* 0x9E37_79B9_7F4A_7C15)
            ^ (r &* 0xBF58_476D_1CE4_E5B9)
            ^ (c &* 0x94D0_49BB_1331_11EB)
            ^ 0xD6E8_FEB8_6659_FD93
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)

        let u0 = CGFloat(z & 0xFFFF) / 65535.0
        let u1 = CGFloat((z >> 16) & 0xFFFF) / 65535.0
        let u2 = CGFloat((z >> 32) & 0xFFFF) / 65535.0
        return (u0, u1, u2)
    }

    // MARK: - Destination Pixel Alignment & Bake Validation

    /// Rounds `rect` outward to integral destination pixel boundaries in `cgContext`
    /// so partially covered fractional edges never antialias against underlying pixels.
    static func outwardPixelAlignedRect(_ rect: NSRect, in cgContext: CGContext) -> NSRect {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return rect
        }
        let deviceRect = cgContext.convertToDeviceSpace(rect).standardized
        guard deviceRect.origin.x.isFinite, deviceRect.origin.y.isFinite,
              deviceRect.width.isFinite, deviceRect.height.isFinite,
              deviceRect.width > 0, deviceRect.height > 0 else {
            return rect
        }
        // Tolerate IEEE-754 transform noise (~1e-13) on already pixel-aligned rects
        // while expanding any genuine fractional edge outward to cover touched pixels.
        let eps: CGFloat = 1e-7
        let minX = floor(deviceRect.minX + eps)
        let minY = floor(deviceRect.minY + eps)
        let maxX = max(minX + 1.0, ceil(deviceRect.maxX - eps))
        let maxY = max(minY + 1.0, ceil(deviceRect.maxY - eps))
        let alignedDevice = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        return cgContext.convertToUserSpace(alignedDevice).standardized
    }

    /// Validates that `image` has positive finite dimensions and every backing pixel
    /// is 100% opaque (`alpha == 255`), returning the verified `CGImage` or `nil`.
    static func validatedOpaqueCGImage(from image: NSImage?) -> CGImage? {
        guard let image,
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0,
              cg.width <= 8192, cg.height <= 8192,
              !cg.isMask else {
            return nil
        }

        switch cg.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return cg
        case .alphaOnly:
            return nil
        case .premultipliedLast, .last, .premultipliedFirst, .first:
            break
        @unknown default:
            break
        }

        let w = cg.width
        let h = cg.height

        // Fast zero-copy path for standard 8-bpc, 32-bpp RGBA/BGRA/ARGB/ABGR bitmaps.
        if cg.bitsPerComponent == 8,
           cg.bitsPerPixel == 32,
           !cg.bitmapInfo.contains(.floatComponents),
           cg.decode == nil {
            let alphaOffset: Int? = {
                let isLast = (cg.alphaInfo == .premultipliedLast || cg.alphaInfo == .last)
                let isFirst = (cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .first)
                switch cg.byteOrderInfo {
                case .orderDefault, .order32Big:
                    if isLast { return 3 }
                    if isFirst { return 0 }
                    return nil
                case .order32Little:
                    if isLast { return 0 }
                    if isFirst { return 3 }
                    return nil
                default:
                    return nil
                }
            }()

            if let alphaOffset,
               let provider = cg.dataProvider,
               let cfData = provider.data {
                let bpr = cg.bytesPerRow
                let len = CFDataGetLength(cfData)
                if bpr >= w * 4,
                   len >= (h - 1) * bpr + w * 4,
                   let base = CFDataGetBytePtr(cfData) {
                    for y in 0..<h {
                        var p = base.advanced(by: y * bpr + alphaOffset)
                        let end = p.advanced(by: w * 4)
                        while p < end {
                            if p.pointee < 255 {
                                return nil
                            }
                            p = p.advanced(by: 4)
                        }
                    }
                    return cg
                }
            }
        }

        // Fallback path for 16-bit, float, indexed, or non-standard pixel formats.
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let ptr = ctx.data else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        let bytes = ptr.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let total = w * h * 4
        var idx = 3
        while idx < total {
            if bytes[idx] < 255 {
                return nil
            }
            idx += 4
        }
        return ctx.makeImage()
    }

    /// Returns a verified 100% opaque `NSImage` sized to `targetSize` if `image`
    /// has positive dimensions and every backing pixel has `alpha == 255`.
    /// Returns `nil` when `image` is missing, empty, or partially/fully translucent.
    static func usableOpaqueImage(from image: NSImage?, targetSize: NSSize) -> NSImage? {
        guard targetSize.width.isFinite, targetSize.height.isFinite,
              targetSize.width > 0, targetSize.height > 0,
              let cg = validatedOpaqueCGImage(from: image) else {
            return nil
        }
        return NSImage(cgImage: cg, size: targetSize)
    }

    // MARK: - Zero-Information Background-Adapted Mosaic

    private struct RGB {
        var r: CGFloat
        var g: CGFloat
        var b: CGFloat
    }

    static func bakeScramble(
        rect: NSRect,
        sourceImage: NSImage?,
        sourceImageBounds: NSRect,
        seed: UInt32,
        blockPointSize: CGFloat = defaultBlockPointSize
    ) -> NSImage? {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0,
              let src = sourceImage,
              sourceImageBounds.width.isFinite, sourceImageBounds.height.isFinite,
              sourceImageBounds.width > 0, sourceImageBounds.height > 0,
              let srcCG = src.cgImage(forProposedRect: nil, context: nil, hints: nil),
              srcCG.width > 0, srcCG.height > 0 else {
            return nil
        }

        let srcScaleX = CGFloat(srcCG.width) / sourceImageBounds.width
        let srcScaleY = CGFloat(srcCG.height) / sourceImageBounds.height
        let renderScale = min(4.0, max(2.0, srcScaleX, srcScaleY))

        let outW = min(8192, max(1, Int(ceil(rect.width * renderScale))))
        let outH = min(8192, max(1, Int(ceil(rect.height * renderScale))))

        // Point-sized tile counts (8 pt blocks across 1x/2x/3x displays, with
        // at least 2 tiles along axes >= 10 pt so narrow censors still show mosaic structure).
        let safeBlockPt = max(2.0, blockPointSize)
        let rawCols = Int(round(rect.width / safeBlockPt))
        let rawRows = Int(round(rect.height / safeBlockPt))
        let cols = min(outW, rect.width >= 10 ? max(2, rawCols) : max(1, rawCols))
        let rows = min(outH, rect.height >= 10 ? max(2, rawRows) : max(1, rawRows))

        var leftColors = [RGB?](repeating: nil, count: outH)
        var rightColors = [RGB?](repeating: nil, count: outH)
        var topColors = [RGB?](repeating: nil, count: outW)
        var bottomColors = [RGB?](repeating: nil, count: outW)

        // Expand the wiped region outward to full source-image pixel boundaries so
        // any source pixel even partially touched by a fractional `rect` edge (e.g.
        // `x = 300.25` or `300.85` at 1x/2x) is completely excluded from exterior sampling.
        let eps: CGFloat = 1e-7
        let wipeMinX = min(
            rect.minX,
            sourceImageBounds.minX + floor((rect.minX - sourceImageBounds.minX) * srcScaleX + eps) / srcScaleX
        )
        let wipeMaxX = max(
            rect.maxX,
            sourceImageBounds.minX + ceil((rect.maxX - sourceImageBounds.minX) * srcScaleX - eps) / srcScaleX
        )
        let wipeMinY = min(
            rect.minY,
            sourceImageBounds.minY + floor((rect.minY - sourceImageBounds.minY) * srcScaleY + eps) / srcScaleY
        )
        let wipeMaxY = max(
            rect.maxY,
            sourceImageBounds.minY + ceil((rect.maxY - sourceImageBounds.minY) * srcScaleY - eps) / srcScaleY
        )

        let samplePad: CGFloat = 4.0
        let sampleRect = NSRect(
            x: wipeMinX - samplePad,
            y: wipeMinY - samplePad,
            width: (wipeMaxX - wipeMinX) + samplePad * 2.0,
            height: (wipeMaxY - wipeMinY) + samplePad * 2.0
        )
        let bmpW = min(8256, max(6, Int(ceil(sampleRect.width * renderScale))))
        let bmpH = min(8256, max(6, Int(ceil(sampleRect.height * renderScale))))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        if let sampleCtx = CGContext(
            data: nil,
            width: bmpW,
            height: bmpH,
            bitsPerComponent: 8,
            bytesPerRow: bmpW * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ), let rawPtr = sampleCtx.data {
            let scaleX = CGFloat(bmpW) / sampleRect.width
            let scaleY = CGFloat(bmpH) / sampleRect.height
            let drawRect = CGRect(
                x: -(sampleRect.minX - sourceImageBounds.minX) * scaleX,
                y: -(sampleRect.minY - sourceImageBounds.minY) * scaleY,
                width: sourceImageBounds.width * scaleX,
                height: sourceImageBounds.height * scaleY
            )
            // Nearest-neighbor without antialiasing avoids smearing interior edge pixels across boundaries.
            sampleCtx.setShouldAntialias(false)
            sampleCtx.interpolationQuality = .none
            sampleCtx.draw(srcCG, in: drawRect)

            let buf = rawPtr.bindMemory(to: UInt8.self, capacity: bmpW * bmpH * 4)

            // Interior bounds in bottom-up pixel coords, covering all touched source
            // pixels plus a 1 px guard ring before exterior sampling.
            let innerLeft = max(0, Int(floor((wipeMinX - sampleRect.minX) * scaleX)) - 1)
            let innerRight = min(bmpW, Int(ceil((wipeMaxX - sampleRect.minX) * scaleX)) + 1)
            let innerBottom = max(0, Int(floor((wipeMinY - sampleRect.minY) * scaleY)) - 1)
            let innerTop = min(bmpH, Int(ceil((wipeMaxY - sampleRect.minY) * scaleY)) + 1)

            // HARD WIPE: physically zero every interior & boundary-straddling byte
            // BEFORE any exterior border pixel is read.
            let memYStart = max(0, bmpH - innerTop)
            let memYEnd = min(bmpH, bmpH - innerBottom)
            if memYStart < memYEnd && innerLeft < innerRight {
                for memY in memYStart..<memYEnd {
                    let rowOff = memY * bmpW
                    for x in innerLeft..<innerRight {
                        let idx = (rowOff + x) * 4
                        buf[idx] = 0
                        buf[idx + 1] = 0
                        buf[idx + 2] = 0
                        buf[idx + 3] = 0
                    }
                }
            }

            // Valid `sourceImageBounds` region inside `sampleCtx` (bottom-up coords)
            // so censors touching screenshot edges never sample out-of-bounds black.
            let validLeft = max(0, Int(ceil(drawRect.minX)))
            let validRight = min(bmpW, Int(floor(drawRect.maxX)))
            let validBottom = max(0, Int(ceil(drawRect.minY)))
            let validTop = min(bmpH, Int(floor(drawRect.maxY)))

            func sampleValidExterior(_ x: Int, _ yBottomUp: Int) -> RGB? {
                guard x >= validLeft, x < validRight,
                      yBottomUp >= validBottom, yBottomUp < validTop else {
                    return nil
                }
                if x >= innerLeft && x < innerRight && yBottomUp >= innerBottom && yBottomUp < innerTop {
                    return nil
                }
                let memY = (bmpH - 1) - yBottomUp
                guard memY >= 0, memY < bmpH else { return nil }
                let idx = (memY * bmpW + x) * 4
                let a = buf[idx + 3]
                guard a > 0 else { return nil }
                let af = CGFloat(a)
                return RGB(
                    r: min(1.0, CGFloat(buf[idx]) / af),
                    g: min(1.0, CGFloat(buf[idx + 1]) / af),
                    b: min(1.0, CGFloat(buf[idx + 2]) / af)
                )
            }

            let maxDepth = 3
            let innerSpanY = max(1, innerTop - innerBottom)
            for row in 0..<outH {
                let sy = min(bmpH - 1, innerBottom + (row * innerSpanY) / max(1, outH))

                var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0, lCount = 0
                for d in 1...maxDepth {
                    if let c = sampleValidExterior(innerLeft - d, sy) {
                        lr += c.r; lg += c.g; lb += c.b; lCount += 1
                    }
                }
                if lCount > 0 {
                    leftColors[row] = RGB(r: lr / CGFloat(lCount), g: lg / CGFloat(lCount), b: lb / CGFloat(lCount))
                }

                var rr: CGFloat = 0, rg: CGFloat = 0, rb: CGFloat = 0, rCount = 0
                for d in 1...maxDepth {
                    if let c = sampleValidExterior(innerRight - 1 + d, sy) {
                        rr += c.r; rg += c.g; rb += c.b; rCount += 1
                    }
                }
                if rCount > 0 {
                    rightColors[row] = RGB(r: rr / CGFloat(rCount), g: rg / CGFloat(rCount), b: rb / CGFloat(rCount))
                }
            }

            let innerSpanX = max(1, innerRight - innerLeft)
            for col in 0..<outW {
                let sx = min(bmpW - 1, innerLeft + (col * innerSpanX) / max(1, outW))

                var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, tCount = 0
                for d in 1...maxDepth {
                    if let c = sampleValidExterior(sx, innerTop - 1 + d) {
                        tr += c.r; tg += c.g; tb += c.b; tCount += 1
                    }
                }
                if tCount > 0 {
                    topColors[col] = RGB(r: tr / CGFloat(tCount), g: tg / CGFloat(tCount), b: tb / CGFloat(tCount))
                }

                var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, bCount = 0
                for d in 1...maxDepth {
                    if let c = sampleValidExterior(sx, innerBottom - d) {
                        br += c.r; bg += c.g; bb += c.b; bCount += 1
                    }
                }
                if bCount > 0 {
                    bottomColors[col] = RGB(r: br / CGFloat(bCount), g: bg / CGFloat(bCount), b: bb / CGFloat(bCount))
                }
            }
        }

        // Compute average of any available border samples as fallback for sides
        // where an entire axis is flush with the screenshot edges.
        let fallbackBorder: RGB = {
            var sr: CGFloat = 0, sg: CGFloat = 0, sb: CGFloat = 0, n = 0
            for c in leftColors + rightColors + topColors + bottomColors {
                if let c {
                    sr += c.r; sg += c.g; sb += c.b; n += 1
                }
            }
            if n > 0 {
                return RGB(r: sr / CGFloat(n), g: sg / CGFloat(n), b: sb / CGFloat(n))
            }
            return RGB(r: 0.52, g: 0.52, b: 0.52)
        }()

        guard let outCtx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ), let outData = outCtx.data else { return nil }
        let outPtr = outData.bindMemory(to: UInt8.self, capacity: outW * outH * 4)

        for ty in 0..<rows {
            let pyStart = (ty * outH) / rows
            let pyEnd = ((ty + 1) * outH) / rows
            guard pyStart < pyEnd else { continue }

            let sampleRow = min(outH - 1, (pyStart + pyEnd) / 2)
            let bottomUpRow = (outH - 1) - sampleRow
            let yFrac = rows > 1 ? CGFloat((rows - 1) - ty) / CGFloat(rows - 1) : 0.5
            let lc = leftColors[bottomUpRow]
            let rc = rightColors[bottomUpRow]

            for tx in 0..<cols {
                let pxStart = (tx * outW) / cols
                let pxEnd = ((tx + 1) * outW) / cols
                guard pxStart < pxEnd else { continue }

                let sampleCol = min(outW - 1, (pxStart + pxEnd) / 2)
                let xFrac = cols > 1 ? CGFloat(tx) / CGFloat(cols - 1) : 0.5
                let tc = topColors[sampleCol]
                let bc = bottomColors[sampleCol]

                let horiz: RGB? = {
                    switch (lc, rc) {
                    case let (l?, r?):
                        return RGB(
                            r: l.r + (r.r - l.r) * xFrac,
                            g: l.g + (r.g - l.g) * xFrac,
                            b: l.b + (r.b - l.b) * xFrac
                        )
                    case let (l?, nil): return l
                    case let (nil, r?): return r
                    case (nil, nil): return nil
                    }
                }()

                let vert: RGB? = {
                    switch (bc, tc) {
                    case let (b?, t?):
                        return RGB(
                            r: b.r + (t.r - b.r) * yFrac,
                            g: b.g + (t.g - b.g) * yFrac,
                            b: b.b + (t.b - b.b) * yFrac
                        )
                    case let (b?, nil): return b
                    case let (nil, t?): return t
                    case (nil, nil): return nil
                    }
                }()

                let base: RGB
                switch (horiz, vert) {
                case let (h?, v?):
                    base = RGB(r: (h.r + v.r) * 0.5, g: (h.g + v.g) * 0.5, b: (h.b + v.b) * 0.5)
                case let (h?, nil):
                    base = h
                case let (nil, v?):
                    base = v
                case (nil, nil):
                    base = fallbackBorder
                }

                let lum = 0.2126 * base.r + 0.7152 * base.g + 0.0722 * base.b
                let u = tileUniforms(seed: seed, col: tx, row: ty)
                let uJitter = (u.jitter - 0.5) * 0.04
                let direction: CGFloat = lum >= 0.48 ? -1.0 : 1.0
                let signedDelta: CGFloat = (u.role < 0.28)
                    ? direction * (0.025 + u.magnitude * 0.060)
                    : direction * (0.090 + u.magnitude * 0.300)

                let r8 = UInt8(max(0, min(255, round((base.r + signedDelta + uJitter) * 255.0))))
                let g8 = UInt8(max(0, min(255, round((base.g + signedDelta + uJitter) * 255.0))))
                let b8 = UInt8(max(0, min(255, round((base.b + signedDelta + uJitter) * 255.0))))

                for py in pyStart..<pyEnd {
                    let rowBase = py * outW
                    for px in pxStart..<pxEnd {
                        let off = (rowBase + px) * 4
                        outPtr[off] = r8
                        outPtr[off + 1] = g8
                        outPtr[off + 2] = b8
                        outPtr[off + 3] = 255
                    }
                }
            }
        }

        guard let cgImg = outCtx.makeImage() else { return nil }
        return NSImage(cgImage: cgImg, size: rect.size)
    }
}
