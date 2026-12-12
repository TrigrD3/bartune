import AppKit
import Foundation
import ImageIO

struct ExtractedAlbumColors: Sendable {
    let accentR: Double
    let accentG: Double
    let accentB: Double
    let backdropR: Double
    let backdropG: Double
    let backdropB: Double

    var accentNSColor: NSColor {
        accentNSColor(increaseContrast: false)
    }

    /// With Increase Contrast, the accent also moves away from the window background until it reaches 4.5:1.
    func accentNSColor(increaseContrast: Bool) -> NSColor {
        let r = accentR, g = accentG, b = accentB
        return NSColor(name: nil) { appearance in
            let base = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var accent = base
            if !isDark {
                var h: CGFloat = 0, s: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
                base.getHue(&h, saturation: &s, brightness: &bri, alpha: &a)
                accent = NSColor(hue: h, saturation: min(1.0, max(s, 0.65)), brightness: min(bri, 0.55), alpha: 1.0)
                    .usingColorSpace(.sRGB) ?? base
            }
            guard increaseContrast else { return accent }
            var backdrop = NSColor.windowBackgroundColor
            appearance.performAsCurrentDrawingAppearance {
                backdrop = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? backdrop
            }
            return ContrastRatio.readable(accent, on: backdrop)
        }
    }

    var backdropNSColor: NSColor {
        NSColor(srgbRed: backdropR, green: backdropG, blue: backdropB, alpha: 1.0)
    }
}

/// WCAG 2 contrast math for text colors.
enum ContrastRatio {
    static let minimumForText = 4.5

    /// Relative luminance of an sRGB color, from 0 (black) to 1 (white).
    static func luminance(_ color: NSColor) -> Double {
        guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: CGFloat) -> Double {
            let v = min(max(Double(c), 0), 1)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent) + 0.0722 * linear(srgb.blueComponent)
    }

    /// From 1 (same luminance) to 21 (black on white).
    static func ratio(_ first: NSColor, _ second: NSColor) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// `color` blended toward black on a light backdrop, or toward white on a dark one, until it reaches `minimum`.
    static func readable(_ color: NSColor, on backdrop: NSColor, minimum: Double = minimumForText) -> NSColor {
        guard ratio(color, backdrop) < minimum,
              let start = color.usingColorSpace(.sRGB)
        else { return color }
        let target: CGFloat = ratio(.black, backdrop) >= ratio(.white, backdrop) ? 0 : 1
        var candidate = start
        for step in 1...50 {
            let t = CGFloat(step) / 50
            candidate = NSColor(
                srgbRed: start.redComponent + (target - start.redComponent) * t,
                green: start.greenComponent + (target - start.greenComponent) * t,
                blue: start.blueComponent + (target - start.blueComponent) * t,
                alpha: start.alphaComponent
            )
            if ratio(candidate, backdrop) >= minimum { break }
        }
        return candidate
    }
}

actor AlbumArtColorExtractor {
    private var cache = LRUMemoryCache<ExtractedAlbumColors>()

    func extractColors(from urlString: String?) async -> ExtractedAlbumColors? {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else {
            return nil
        }

        if let cached = cache[urlString] {
            return cached
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            guard let colors = Self.analyzeImageData(data) else {
                return nil
            }
            cache[urlString] = colors
            return colors
        } catch {
            return nil
        }
    }

    private static func analyzeImageData(_ data: Data) -> ExtractedAlbumColors? {
        let size = 24
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: size * size * bytesPerPixel)

        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var bestScore: Double = -1
        var bestR: Double = 0.4
        var bestG: Double = 0.7
        var bestB: Double = 1.0

        var sumR: Double = 0
        var sumG: Double = 0
        var sumB: Double = 0
        var count: Double = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255.0
            let g = Double(pixels[i + 1]) / 255.0
            let b = Double(pixels[i + 2]) / 255.0
            let a = Double(pixels[i + 3]) / 255.0
            guard a > 0.5 else { continue }

            sumR += r
            sumG += g
            sumB += b
            count += 1

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let sat = maxC > 0 ? delta / maxC : 0
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b

            // Favor saturated, mid-to-bright colors that read well in the menu bar
            if lum > 0.12 && lum < 0.92 {
                let lumWeight = 1.0 - abs(lum - 0.55)
                let score = sat * 2.2 + lumWeight * 0.8
                if score > bestScore {
                    bestScore = score
                    bestR = r
                    bestG = g
                    bestB = b
                }
            }
        }

        guard count > 0 else { return nil }

        // Boost vibrant accent slightly so it pops nicely against dark/light menu bars
        var hue: CGFloat = 0
        var sat: CGFloat = 0
        var bri: CGFloat = 0
        var alpha: CGFloat = 0
        let rawAccent = NSColor(srgbRed: bestR, green: bestG, blue: bestB, alpha: 1.0)
        rawAccent.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)

        let tunedAccent = NSColor(
            hue: hue,
            saturation: min(1.0, max(sat, 0.55)),
            brightness: min(1.0, max(bri, 0.78)),
            alpha: 1.0
        ).usingColorSpace(.sRGB) ?? rawAccent

        // Deeper muted backdrop tint derived from average + vibrant hue
        let avgR = sumR / count
        let avgG = sumG / count
        let avgB = sumB / count
        let rawBack = NSColor(srgbRed: avgR * 0.5 + bestR * 0.5, green: avgG * 0.5 + bestG * 0.5, blue: avgB * 0.5 + bestB * 0.5, alpha: 1.0)
        var bHue: CGFloat = 0, bSat: CGFloat = 0, bBri: CGFloat = 0, bAlpha: CGFloat = 0
        rawBack.getHue(&bHue, saturation: &bSat, brightness: &bBri, alpha: &bAlpha)
        let tunedBack = NSColor(
            hue: bHue,
            saturation: min(0.65, max(bSat, 0.25)),
            brightness: min(0.32, max(bBri * 0.55, 0.14)),
            alpha: 1.0
        ).usingColorSpace(.sRGB) ?? rawBack

        return ExtractedAlbumColors(
            accentR: Double(tunedAccent.redComponent),
            accentG: Double(tunedAccent.greenComponent),
            accentB: Double(tunedAccent.blueComponent),
            backdropR: Double(tunedBack.redComponent),
            backdropG: Double(tunedBack.greenComponent),
            backdropB: Double(tunedBack.blueComponent)
        )
    }
}
