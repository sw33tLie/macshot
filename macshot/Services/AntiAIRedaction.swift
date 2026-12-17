import Cocoa
import Security

/// Irreversible redaction primitives designed to resist multimodal LLM
/// forward-rendering depixelation, deconvolution, and glyph-width side-channel
/// inference while preserving a subtle mosaic aesthetic.
///
/// Design invariants:
/// 1. Zero interior mutual information (`I(X_interior; Y_output) == 0`):
///    `bakeScramble` physically wipes all interior pixels in its working buffer
///    before reading the 4 pt exterior border ring to match local UI/background
///    color, then synthesizes mosaic tile shades exclusively from kernel CSPRNG
///    (`SecRandomCopyBytes`).
/// 2. Fringe and width side-channel mitigation:
///    `expandTextRedactionRect` adds vertical fringe clearance (covering
///    ascenders, descenders, and subpixel anti-aliasing) plus asymmetric CSPRNG
///    horizontal over-padding so exact character counts cannot be derived from
///    tight OCR bounding-box widths.
nonisolated enum AntiAIRedaction {

    // MARK: - Kernel CSPRNG

    static func randomBytes(count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &buffer)
        if status != errSecSuccess {
            var fallback = SystemRandomNumberGenerator()
            for i in 0..<count {
                buffer[i] = UInt8.random(in: 0...255, using: &fallback)
            }
        }
        return buffer
    }

    static func randomCGFloat(in range: ClosedRange<CGFloat>) -> CGFloat {
        let bytes = randomBytes(count: 4)
        let value = UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
        let unit = CGFloat(value) / CGFloat(UInt32.max)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    // MARK: - OCR Text Side-Channel Padding

    /// Expand an OCR text redaction rect vertically (to cover glyph fringes) and
    /// asymmetrically horizontally via CSPRNG (to obscure exact token width),
    /// clamped within `clampBounds` when valid.
    static func expandTextRedactionRect(_ rect: NSRect, within clampBounds: NSRect) -> NSRect {
        guard rect.width > 1, rect.height > 1 else { return rect }

        let vPad = max(4.0, min(7.0, rect.height * 0.28))
        let leftPad = randomCGFloat(in: 6.0...16.0)
        let rightPad = randomCGFloat(in: 8.0...20.0)

        var expanded = NSRect(
            x: floor(rect.minX - leftPad),
            y: floor(rect.minY - vPad),
            width: ceil(rect.width + leftPad + rightPad),
            height: ceil(rect.height + vPad * 2.0)
        )

        if clampBounds.width > 4, clampBounds.height > 4 {
            let clamped = expanded.intersection(clampBounds)
            if clamped.width >= min(rect.width, clampBounds.width),
               clamped.height >= min(rect.height, clampBounds.height) {
                expanded = clamped
            }
        }
        return expanded
    }

    // MARK: - Zero-Information CSPRNG Mosaic ("Scramble")

    /// Render a background-adapted mosaic over `rect` using zero interior pixels.
    static func bakeScramble(
        rect: NSRect,
        sourceImage: NSImage?,
        sourceImageBounds: NSRect,
        blockPointSize: CGFloat = 7.0
    ) -> NSImage? {
        guard rect.width > 2, rect.height > 2 else { return nil }

        let scale: CGFloat = 2.0
        let outW = max(2, Int(round(rect.width * scale)))
        let outH = max(2, Int(round(rect.height * scale)))
        let blockPx = max(4, Int(round(blockPointSize * scale)))

        var leftColors = Array(repeating: (r: CGFloat(0.90), g: CGFloat(0.90), b: CGFloat(0.90)), count: outH)
        var rightColors = leftColors
        var topColors = Array(repeating: (r: CGFloat(0.90), g: CGFloat(0.90), b: CGFloat(0.90)), count: outW)
        var bottomColors = topColors

        if let src = sourceImage,
           sourceImageBounds.width > 2,
           sourceImageBounds.height > 2,
           let srcCG = src.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let samplePad: CGFloat = 4.0
            let sampleRect = NSRect(
                x: rect.minX - samplePad,
                y: rect.minY - samplePad,
                width: rect.width + samplePad * 2.0,
                height: rect.height + samplePad * 2.0
            )
            let bmpW = max(6, Int(round(sampleRect.width * scale)))
            let bmpH = max(6, Int(round(sampleRect.height * scale)))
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
                sampleCtx.interpolationQuality = .medium
                sampleCtx.draw(srcCG, in: drawRect)

                let buf = rawPtr.bindMemory(to: UInt8.self, capacity: bmpW * bmpH * 4)
                let padX = max(1, Int(round(samplePad * scaleX)))
                let padY = max(1, Int(round(samplePad * scaleY)))
                let innerW = max(1, min(bmpW - padX, outW))
                let innerH = max(1, min(bmpH - padY, outH))

                // Physically zero every interior pixel before exterior ring sampling.
                // In CGContext backing memory, row 0 is the top edge (AppKit y = bmpH - 1).
                let memTopStart = max(0, bmpH - (padY + innerH))
                let memTopEnd = min(bmpH, bmpH - padY)
                if memTopStart < memTopEnd {
                    for memY in memTopStart..<memTopEnd {
                        for x in padX..<min(bmpW, padX + innerW) {
                            let idx = (memY * bmpW + x) * 4
                            buf[idx] = 0
                            buf[idx + 1] = 0
                            buf[idx + 2] = 0
                            buf[idx + 3] = 0
                        }
                    }
                }

                func sampleExteriorPixel(_ ax: Int, _ ayBottomUp: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
                    let cx = max(0, min(bmpW - 1, ax))
                    let cy = max(0, min(bmpH - 1, ayBottomUp))
                    let memY = (bmpH - 1) - cy
                    let idx = (memY * bmpW + cx) * 4
                    return (
                        CGFloat(buf[idx]) / 255.0,
                        CGFloat(buf[idx + 1]) / 255.0,
                        CGFloat(buf[idx + 2]) / 255.0
                    )
                }

                let nX = max(1, min(padX, 3))
                for row in 0..<outH {
                    let sy = min(bmpH - 1, padY + row)
                    var lr: CGFloat = 0, lg: CGFloat = 0, lb: CGFloat = 0
                    var rr: CGFloat = 0, rg: CGFloat = 0, rb: CGFloat = 0
                    for d in 1...nX {
                        let l = sampleExteriorPixel(padX - d, sy)
                        lr += l.r; lg += l.g; lb += l.b
                        let r = sampleExteriorPixel(min(bmpW - 1, padX + innerW - 1 + d), sy)
                        rr += r.r; rg += r.g; rb += r.b
                    }
                    leftColors[row] = (lr / CGFloat(nX), lg / CGFloat(nX), lb / CGFloat(nX))
                    rightColors[row] = (rr / CGFloat(nX), rg / CGFloat(nX), rb / CGFloat(nX))
                }

                let nY = max(1, min(padY, 3))
                for col in 0..<outW {
                    let sx = min(bmpW - 1, padX + col)
                    var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0
                    var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0
                    for d in 1...nY {
                        let t = sampleExteriorPixel(sx, min(bmpH - 1, padY + innerH - 1 + d))
                        tr += t.r; tg += t.g; tb += t.b
                        let b = sampleExteriorPixel(sx, padY - d)
                        br += b.r; bg += b.g; bb += b.b
                    }
                    topColors[col] = (tr / CGFloat(nY), tg / CGFloat(nY), tb / CGFloat(nY))
                    bottomColors[col] = (br / CGFloat(nY), bg / CGFloat(nY), bb / CGFloat(nY))
                }
            }
        }

        let cols = (outW + blockPx - 1) / blockPx
        let rows = (outH + blockPx - 1) / blockPx
        let tileCount = max(1, cols * rows)
        let entropy = randomBytes(count: tileCount * 3)

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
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
            let pyStart = ty * blockPx
            let pyEnd = min(outH, pyStart + blockPx)
            let sampleRow = min(outH - 1, (pyStart + pyEnd) / 2)
            let bottomUpRow = (outH - 1) - sampleRow
            let yFrac = CGFloat(bottomUpRow) / max(1, CGFloat(outH - 1))
            let lc = leftColors[bottomUpRow]
            let rc = rightColors[bottomUpRow]

            for tx in 0..<cols {
                let pxStart = tx * blockPx
                let pxEnd = min(outW, pxStart + blockPx)
                let sampleCol = min(outW - 1, (pxStart + pxEnd) / 2)
                let xFrac = CGFloat(sampleCol) / max(1, CGFloat(outW - 1))
                let tc = topColors[sampleCol]
                let bc = bottomColors[sampleCol]

                let baseR = ((lc.r + (rc.r - lc.r) * xFrac) + (bc.r + (tc.r - bc.r) * yFrac)) * 0.5
                let baseG = ((lc.g + (rc.g - lc.g) * xFrac) + (bc.g + (tc.g - bc.g) * yFrac)) * 0.5
                let baseB = ((lc.b + (rc.b - lc.b) * xFrac) + (bc.b + (tc.b - bc.b) * yFrac)) * 0.5

                let lum = 0.2126 * baseR + 0.7152 * baseG + 0.0722 * baseB
                let eIdx = (ty * cols + tx) * 3
                let uRole = CGFloat(entropy[eIdx]) / 255.0
                let uMag = CGFloat(entropy[eIdx + 1]) / 255.0
                let uJitter = (CGFloat(entropy[eIdx + 2]) / 255.0 - 0.5) * 0.04

                let direction: CGFloat = lum >= 0.48 ? -1.0 : 1.0
                let signedDelta: CGFloat = (uRole < 0.28)
                    ? direction * (0.015 + uMag * 0.065)
                    : direction * (0.09 + uMag * 0.30)

                let r8 = UInt8(max(0, min(255, round((baseR + signedDelta + uJitter) * 255.0))))
                let g8 = UInt8(max(0, min(255, round((baseG + signedDelta + uJitter) * 255.0))))
                let b8 = UInt8(max(0, min(255, round((baseB + signedDelta + uJitter) * 255.0))))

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
