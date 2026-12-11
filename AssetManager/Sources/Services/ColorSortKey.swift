import CoreGraphics
import Foundation

/// Perceptual color sort key using Björn Ottosson's OKLCH color space (Lightness, Chroma, Hue).
///
/// Packs into a single `UInt32` so sorting 10,000+ assets is a single integer compare (<1 ms):
/// - **Chromatic images** (`bit 22 == 0`): 12 perceptual OKLCH hue bands (Red -> Orange -> Yellow ->
///   Green -> Teal -> Cyan -> Blue -> Indigo -> Purple -> Magenta/Pink), ordered **light -> dark**
///   within each band (with chroma as a fine tie-breaker).
/// - **Neutral images** (`bit 22 == 1`): white -> light gray -> dark gray -> black at the end of
///   the spectrum (matches Eagle; avoids scattering grays across random hue angles).
struct ColorSortKey: Hashable, Sendable, Comparable {
    static let hueBandCount: Int = 12
    /// Shifts OKLCH hue so pure sRGB Red (~29.2°) sits centered inside Band 0 (`0°..<30°`).
    private static let redCenterOffsetDegrees: Double = 14.0

    let packed: UInt32

    init(packed: UInt32) {
        self.packed = packed
    }

    var isNeutral: Bool { (packed >> 22) & 1 == 1 }
    var hueBand: Int { Int((packed >> 18) & 0xF) }

    static func < (lhs: ColorSortKey, rhs: ColorSortKey) -> Bool {
        lhs.packed < rhs.packed
    }

    /// OKLCH components in standard ranges: `L ∈ [0, 1]`, `C ≥ 0` (~0..0.33 in sRGB), `H ∈ [0, 360)`.
    struct OKLCH: Sendable {
        let l: Double
        let c: Double
        let h: Double

        var isNeutral: Bool {
            c < 0.042 || (l < 0.13 && c < 0.065) || (l > 0.96 && c < 0.05)
        }
    }

    /// Converts sRGB (`0...1`) to perceptual OKLCH.
    static func sRGBToOKLCH(r: Double, g: Double, b: Double) -> OKLCH {
        @inline(__always)
        func toLinear(_ v: Double) -> Double {
            v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        let lr = toLinear(r)
        let lg = toLinear(g)
        let lb = toLinear(b)

        let l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb
        let m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb
        let s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb

        let l_ = cbrt(max(0, l))
        let m_ = cbrt(max(0, m))
        let s_ = cbrt(max(0, s))

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let bVal = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let C = hypot(a, bVal)
        var H = atan2(bVal, a) * (180.0 / .pi)
        if H < 0 { H += 360.0 }
        return OKLCH(l: min(max(L, 0), 1), c: max(0, C), h: H)
    }

    /// Packs an OKLCH color into its deterministic `UInt32` sort key.
    static func fromOKLCH(_ oklch: OKLCH) -> ColorSortKey {
        let invLightness = UInt32(min(max(Int(((1.0 - oklch.l) * 1023.0).rounded()), 0), 1023))
        if oklch.isNeutral {
            let packed: UInt32 = (1 << 22) | (invLightness << 8)
            return ColorSortKey(packed: packed)
        }
        var shifted = oklch.h - redCenterOffsetDegrees
        if shifted < 0 { shifted += 360.0 }
        let band = min(max(Int(shifted / (360.0 / Double(hueBandCount))), 0), hueBandCount - 1)
        let normChroma = min(max(oklch.c / 0.35, 0), 1)
        let invChroma = UInt32(min(max(Int(((1.0 - normChroma) * 255.0).rounded()), 0), 255))
        let packed: UInt32 = (UInt32(band) << 18) | (invLightness << 8) | invChroma
        return ColorSortKey(packed: packed)
    }

    /// Extracts the visually dominant perceptual `ColorSortKey` from a `CGImage`.
    /// Prefers chromatic focal colors whenever ≥15% of opaque pixels carry real color so posters,
    /// scans, and stickers with paper-white or dark borders sort by their subject color.
    static func extract(from cgImage: CGImage) -> ColorSortKey? {
        let sampleW = 24
        let sampleH = 24
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var buckets: [UInt32: (r: Int, g: Int, b: Int, n: Int)] = [:]
        buckets.reserveCapacity(64)
        var totalOpaque = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[i + 3])
            if alpha < 32 { continue }
            totalOpaque += 1
            let r = min(255, Int(pixels[i]) * 255 / alpha)
            let g = min(255, Int(pixels[i + 1]) * 255 / alpha)
            let b = min(255, Int(pixels[i + 2]) * 255 / alpha)
            let key = (UInt32(r / 32) << 10) | (UInt32(g / 32) << 5) | UInt32(b / 32)
            if var existing = buckets[key] {
                existing.r += r
                existing.g += g
                existing.b += b
                existing.n += 1
                buckets[key] = existing
            } else {
                buckets[key] = (r, g, b, 1)
            }
        }
        guard totalOpaque > 0 else { return nil }

        var chromaticPixels = 0
        var bestChromaticScore: Double = -1
        var bestChromaticOKLCH: OKLCH?
        var weightedLightnessSum: Double = 0

        for bucket in buckets.values {
            let count = Double(bucket.n)
            let oklch = sRGBToOKLCH(
                r: Double(bucket.r) / (count * 255.0),
                g: Double(bucket.g) / (count * 255.0),
                b: Double(bucket.b) / (count * 255.0)
            )
            weightedLightnessSum += oklch.l * count
            if !oklch.isNeutral {
                chromaticPixels += bucket.n
                // Slightly favor vivid focal colors over slightly larger muted edges/backgrounds.
                let score = count * (1.0 + oklch.c * 2.5)
                if score > bestChromaticScore {
                    bestChromaticScore = score
                    bestChromaticOKLCH = oklch
                }
            }
        }

        if let dominant = bestChromaticOKLCH,
           Double(chromaticPixels) / Double(totalOpaque) >= 0.15 {
            return fromOKLCH(dominant)
        }

        let avgL = min(max(weightedLightnessSum / Double(totalOpaque), 0), 1)
        return fromOKLCH(OKLCH(l: avgL, c: 0, h: 0))
    }
}
