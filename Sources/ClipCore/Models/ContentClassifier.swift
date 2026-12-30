import Foundation

public struct ClassificationResult: Sendable {
    public let contentType: ContentType
    public let title: String
    public let plainText: String?
    public let previewMeta: PreviewMetadata

    public init(
        contentType: ContentType,
        title: String,
        plainText: String?,
        previewMeta: PreviewMetadata
    ) {
        self.contentType = contentType
        self.title = title
        self.plainText = plainText
        self.previewMeta = previewMeta
    }
}

public enum ContentClassifier {
    public static func classify(
        plainText: String?,
        hasRTF: Bool = false,
        hasHTML: Bool = false,
        hasImage: Bool = false,
        imageFormat: String? = nil,
        fileURLs: [URL] = [],
        sourceAccentHex: String? = nil
    ) -> ClassificationResult {
        var meta = PreviewMetadata(sourceAccentHex: sourceAccentHex)

        // 1. Files take precedence when file URLs are present
        if !fileURLs.isEmpty {
            let paths = fileURLs.map(\.path)
            meta.filePaths = paths
            meta.fileCount = paths.count
            let firstName = fileURLs.first?.lastPathComponent ?? "文件"
            let title = paths.count > 1 ? "\(firstName) 等 \(paths.count) 个文件" : firstName
            let textFallback = plainText ?? paths.joined(separator: "\n")
            return ClassificationResult(
                contentType: .file,
                title: title,
                plainText: textFallback,
                previewMeta: meta
            )
        }

        // 浏览器和聊天工具会附带网址或文件名；文档附带的渲染预览不能抢占正文。
        let trimmed = plainText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hasImage && (trimmed.isEmpty || (!hasRTF && !trimmed.contains(where: \.isNewline)
            && (parseWebURL(trimmed) != nil || ClipboardImage.isImageFile(trimmed)))) {
            meta.imageFormat = imageFormat ?? "PNG"
            return ClassificationResult(
                contentType: .image,
                title: "图片 (\(meta.imageFormat ?? "PNG"))",
                plainText: trimmed.isEmpty ? nil : plainText,
                previewMeta: meta
            )
        }

        // 3. Text-based classifications
        if let text = plainText, !trimmed.isEmpty {
            meta.charCount = text.count
            // 沿用 CharacterSet.newlines 的标量口径（CRLF 算两个分隔符），无需构造所有行。
            meta.lineCount = text.unicodeScalars.reduce(1) { count, scalar in
                switch scalar.value {
                case 10...13, 0x85, 0x2028, 0x2029: count + 1
                default: count
                }
            }

            // 3a. Color value
            if let parsedColor = parseColor(trimmed) {
                meta.colorHex = parsedColor.hex
                meta.colorRGB = parsedColor.rgb
                return ClassificationResult(
                    contentType: .color,
                    title: parsedColor.hex,
                    plainText: text,
                    previewMeta: meta
                )
            }

            // 3b. Single URL link
            if let url = parseWebURL(trimmed) {
                meta.linkURL = url.absoluteString
                meta.linkDomain = url.host
                return ClassificationResult(
                    contentType: .link,
                    title: url.host ?? url.absoluteString,
                    plainText: text,
                    previewMeta: meta
                )
            }

            let type: ContentType
            if looksLikeCode(trimmed) {
                type = .code
            } else if hasRTF {
                type = .rtf
            } else if hasHTML {
                type = .html
            } else {
                type = .text
            }

            return ClassificationResult(
                contentType: type,
                title: makeTitle(from: trimmed, singleLine: meta.lineCount == 1),
                plainText: text,
                previewMeta: meta
            )
        }

        return ClassificationResult(
            contentType: .text,
            title: "剪贴板项目",
            plainText: plainText,
            previewMeta: meta
        )
    }

    // MARK: - Helpers

    public static func parseColor(_ raw: String) -> (hex: String, rgb: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // #RGB or #RRGGBB or #RRGGBBAA
        if s.hasPrefix("#") {
            let hexPart = String(s.dropFirst())
            guard hexPart.allSatisfy({ $0.isHexDigit }) else { return nil }
            if hexPart.count == 3 {
                let chars = Array(hexPart)
                let expanded = "\(chars[0])\(chars[0])\(chars[1])\(chars[1])\(chars[2])\(chars[2])".uppercased()
                if let rgb = hexToRGBString(expanded) {
                    return ("#\(expanded)", rgb)
                }
            } else if hexPart.count == 6 || hexPart.count == 8 {
                let upper = hexPart.uppercased()
                let rgbHex = String(upper.prefix(6))
                if let rgb = hexToRGBString(rgbHex) {
                    return ("#\(upper)", rgb)
                }
            }
            return nil
        }

        // rgb(r, g, b) or rgba(r, g, b, a)
        guard s.hasSuffix(")") else { return nil }
        let lower = s.lowercased()
        if lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(") {
            let inside = lower
                .replacingOccurrences(of: "rgba(", with: "")
                .replacingOccurrences(of: "rgb(", with: "")
                .dropLast()
            let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3,
               let r = Int(parts[0]), (0...255).contains(r),
               let g = Int(parts[1]), (0...255).contains(g),
               let b = Int(parts[2]), (0...255).contains(b) {
                let hex = String(format: "#%02X%02X%02X", r, g, b)
                return (hex, "rgb(\(r), \(g), \(b))")
            }
        }

        // hsl(h, s%, l%)
        if lower.hasPrefix("hsl(") || lower.hasPrefix("hsla(") {
            let inside = lower
                .replacingOccurrences(of: "hsla(", with: "")
                .replacingOccurrences(of: "hsl(", with: "")
                .dropLast()
            let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3,
               let h = Double(parts[0]),
               let sat = Double(parts[1].replacingOccurrences(of: "%", with: "")),
               let light = Double(parts[2].replacingOccurrences(of: "%", with: "")) {
                let (r, g, b) = hslToRGB(h: h, s: sat / 100.0, l: light / 100.0)
                let hex = String(format: "#%02X%02X%02X", r, g, b)
                return (hex, "rgb(\(r), \(g), \(b))")
            }
        }

        return nil
    }

    private static func hexToRGBString(_ hex6: String) -> String? {
        guard hex6.count == 6, let val = UInt32(hex6, radix: 16) else { return nil }
        let r = (val >> 16) & 0xFF
        let g = (val >> 8) & 0xFF
        let b = val & 0xFF
        return "rgb(\(r), \(g), \(b))"
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Int, Int, Int) {
        let hue = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) / 360.0
        let sat = max(0, min(1, s))
        let light = max(0, min(1, l))
        if sat == 0 {
            let v = Int(round(light * 255))
            return (v, v, v)
        }
        let q = light < 0.5 ? light * (1 + sat) : light + sat - light * sat
        let p = 2 * light - q
        func hue2rgb(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6 }
            return p
        }
        return (
            Int(round(hue2rgb(hue + 1.0 / 3.0) * 255)),
            Int(round(hue2rgb(hue) * 255)),
            Int(round(hue2rgb(hue - 1.0 / 3.0) * 255))
        )
    }

    private static func parseWebURL(_ text: String) -> URL? {
        guard text.prefix(4).lowercased() == "http", text.count <= 2048,
              !text.contains(where: \.isNewline),
              !text.contains(" "),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              host.contains(".") || host == "localhost" else {
            return nil
        }
        return url
    }

    private static let codePrefixLength = 4096
    private static let codeKeywords = [
        "func ", "import ", "struct ", "class ", "enum ", "protocol ",
        "const ", "let ", "var ", "function ", "export ", "async ",
        "def ", "return ", "public ", "private ", "SELECT ", "INSERT INTO ",
        "CREATE TABLE ", "package ", "#include "
    ].map { Data($0.utf8) }
    private static let codeTokens = ["=>", "->", "&&", "||", "!=", "===", "();", "{}", "[]", "://"]
        .map { Data($0.utf8) }

    // 标记均为 ASCII，按 UTF-8 字节匹配即可。每种标记只计分一次，达到阈值后立即结束。
    private static func codeScore(_ bytes: Data) -> Int {
        // 长文本先记录出现过的相邻字节对。缺任意一对可排除该标记，完整匹配仍按原字节串判断。
        func pair(_ a: UInt8, _ b: UInt8) -> Int { Int(a) << 8 | Int(b) }
        var pairs: [Bool] = []
        if bytes.count > codePrefixLength {
            pairs = Array(repeating: false, count: 1 << 16)
            bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                for i in 1..<buffer.count {
                    pairs[pair(buffer[i - 1], buffer[i])] = true
                }
            }
        }

        func contains(_ marker: Data) -> Bool {
            if !pairs.isEmpty {
                for (a, b) in zip(marker, marker.dropFirst()) where !pairs[pair(a, b)] {
                    return false
                }
            }
            return bytes.range(of: marker) != nil
        }

        var score = 0
        for kw in codeKeywords where contains(kw) {
            score += 2
            if score >= 3 { return score }
        }
        for tok in codeTokens where contains(tok) {
            score += 1
            if score >= 3 { return score }
        }
        return score
    }

    public static func looksLikeCode(_ text: String) -> Bool {
        if text.hasPrefix("#!/") { return true }
        // 大段源码通常在开头就能确定类型。只有命中时才能提前返回，否则仍对全文独立计分。
        if text.utf8.count > codePrefixLength, codeScore(Data(text.utf8.prefix(codePrefixLength))) >= 3 { return true }
        let bytes = Data(text.utf8)
        if (text.hasPrefix("{") && text.hasSuffix("}")) || (text.hasPrefix("[") && text.hasSuffix("]")) {
            if bytes.range(of: Data("\":".utf8)) != nil { return true }
        }
        let score = codeScore(bytes)
        if score >= 3 { return true }

        // 缩进只值两分，没有命中其他标记时不需要检查整个文档。
        guard score > 0, text.rangeOfCharacter(from: .newlines) != nil,
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "{:;")) != nil else { return false }
        return text.range(of: #"(?m)^(?:\t|  )"#, options: .regularExpression) != nil
    }

    private static func makeTitle(from text: String, singleLine: Bool) -> String {
        // 正文已去掉首尾空白。单行时直接取前 80 个字符，避免为找换行和判断截断再遍历全文。
        let line: String
        if !singleLine, let end = text.rangeOfCharacter(from: .newlines)?.lowerBound {
            line = text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            line = text
        }
        let title = line.prefix(80)
        return title.endIndex == line.endIndex ? line : String(title) + "…"
    }
}
