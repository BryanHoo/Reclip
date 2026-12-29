import AppKit
import Foundation
import os

public final class AppIconColorExtractor: Sendable {
    public static let shared = AppIconColorExtractor()

    private struct CacheState: @unchecked Sendable {
        var accentHexByBundleID: [String: String] = [:]
        var iconByBundleID: [String: NSImage?] = [:]
    }

    private let cache = OSAllocatedUnfairLock(initialState: CacheState())

    private init() {}

    /// 外层 nil 表示尚未查询，内层 nil 表示已确认应用不存在。卡片配置时只读缓存。
    package func cachedAppearance(forBundleID bundleID: String) -> (icon: NSImage?, accent: String?)? {
        cache.withLock { state in
            guard let icon = state.iconByBundleID[bundleID] else { return nil }
            let accent = state.accentHexByBundleID[bundleID]
            guard icon == nil || accent != nil else { return nil }
            return (icon, accent)
        }
    }

    public func icon(forBundleID bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let cached = cache.withLock({ $0.iconByBundleID[bundleID] }) {
            return cached
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            cache.withLock { $0.iconByBundleID[bundleID] = .some(nil) }
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: 64, height: 64)
        cache.withLock { $0.iconByBundleID[bundleID] = icon }
        return icon
    }

    public func dominantAccentHex(forBundleID bundleID: String?, icon existingIcon: NSImage? = nil) -> String? {
        guard let bundleID else { return nil }
        if let cached = cache.withLock({ $0.accentHexByBundleID[bundleID] }) {
            return cached
        }

        let targetIcon = existingIcon ?? icon(forBundleID: bundleID)
        guard let targetIcon else { return nil }

        let hex = extractDominantHex(from: targetIcon) ?? "#7A7A80"
        cache.withLock {
            $0.accentHexByBundleID[bundleID] = hex
            if $0.iconByBundleID[bundleID] == nil || existingIcon != nil {
                $0.iconByBundleID[bundleID] = targetIcon
            }
        }
        return hex
    }

    private func extractDominantHex(from image: NSImage) -> String? {
        let size = 24
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        guard let icon = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        // 采集和卡片加载都在后台取色。使用独立的 sRGB 位图，避免切换 AppKit 绘图上下文。
        // CGContext 只在缓冲区地址有效的闭包中使用，离开后再读取 RGBA 分量。
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size,
                bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(icon, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard rendered else { return nil }

        var hueBuckets: [(r: Double, g: Double, b: Double, weight: Double)] = Array(repeating: (0, 0, 0, 0), count: 12)
        var darkPixelWeight: Double = 0
        var totalOpaqueWeight: Double = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let opacity = Double(pixels[i + 3])
            let alpha = opacity / 255
            guard alpha > 0.5 else { continue }
            totalOpaqueWeight += alpha

            // 还原预乘的颜色，避免半透明图标偏暗。沿用原来的 12 个色相区间和深色权重。
            let r = Double(pixels[i]) / opacity
            let g = Double(pixels[i + 1]) / opacity
            let b = Double(pixels[i + 2]) / opacity
            let peak = max(r, g, b)
            let delta = peak - min(r, g, b)
            let sat = peak > 0 ? delta / peak : 0
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            if lum < 0.22 && sat < 0.25 {
                darkPixelWeight += alpha
                continue
            }
            guard sat >= 0.18 else { continue }

            let hue: Double
            if peak == r {
                hue = (g - b) / delta + (g < b ? 6 : 0)
            } else if peak == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            let bucket = min(11, Int(hue * 2))
            let weight = (0.3 + sat * 2.2) * alpha
            hueBuckets[bucket].r += r * weight
            hueBuckets[bucket].g += g * weight
            hueBuckets[bucket].b += b * weight
            hueBuckets[bucket].weight += weight
        }

        // Find strongest vivid hue bucket
        let bestBucket = hueBuckets.max(by: { $0.weight < $1.weight })

        // If the app icon is predominantly monochrome/black (e.g. Terminal, ChatGPT, Notion, Arc dark),
        // return a deep obsidian black header like Paste (#0B0B0D)
        if let best = bestBucket, best.weight > max(darkPixelWeight * 0.55, 3.0) {
            let avg = NSColor(
                srgbRed: CGFloat(best.r / best.weight),
                green: CGFloat(best.g / best.weight),
                blue: CGFloat(best.b / best.weight),
                alpha: 1.0
            )
            var h: CGFloat = 0
            var s: CGFloat = 0
            var br: CGFloat = 0
            var a: CGFloat = 1
            avg.getHue(&h, saturation: &s, brightness: &br, alpha: &a)

            // High-saturation, vibrant Paste-grade header colors with crisp white text legibility
            let tunedSat = min(max(s * 1.18, 0.72), 0.94)
            let isYellowish = (h > 0.11 && h < 0.22)
            let maxBri: CGFloat = isYellowish ? 0.72 : 0.86
            let tunedBri = min(max(br * 0.95, 0.56), maxBri)
            let tuned = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let hsb = NSColor(hue: h, saturation: tunedSat, brightness: tunedBri, alpha: 1.0)
                .usingColorSpace(.sRGB) ?? tuned

            return String(
                format: "#%02X%02X%02X",
                Int(round(hsb.redComponent * 255)),
                Int(round(hsb.greenComponent * 255)),
                Int(round(hsb.blueComponent * 255))
            )
        }

        if totalOpaqueWeight > 0 && darkPixelWeight / totalOpaqueWeight > 0.14 {
            return "#0B0B0D"
        }

        // Neutral Paste-style slate gray fallback for colorless / light-gray icons (never force blue)
        return "#7A7A80"
    }
}
