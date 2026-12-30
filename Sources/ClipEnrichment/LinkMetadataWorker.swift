import ClipCore
import ClipStorage
import Foundation

public struct ParsedHTMLMetadata: Sendable, Equatable {
    public let title: String?
    public let ogImageURL: URL?
    public let faviconURL: URL?

    public init(title: String?, ogImageURL: URL?, faviconURL: URL?) {
        self.title = title
        self.ogImageURL = ogImageURL
        self.faviconURL = faviconURL
    }
}

public final class LinkMetadataWorker: LinkMetadataServiceProtocol, @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private let settingsStore: SettingsStore
    private let policy: LinkPreviewPolicy
    private let session: URLSession
    public var onMetadataUpdated: (@Sendable (String) -> Void)?

    public init(storage: any ClipStorageProtocol, settingsStore: SettingsStore = SettingsStore()) {
        self.storage = storage
        self.settingsStore = settingsStore
        self.policy = LinkPreviewPolicy(settingsStore: settingsStore)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) \(ClioConstants.appName)/1.0"
        ]
        self.session = URLSession(configuration: config, delegate: policy, delegateQueue: nil)
    }

    public func enqueueLinkMetadata(for item: ClipItem, url: URL) {
        // 两种资源共用一次网页请求；都关闭时也不单独请求网页标题。
        let settings = settingsStore.current
        guard settings.fetchLinkFavicons || settings.fetchLinkThumbnails else { return }
        let itemID = item.id
        let existingMeta = item.previewMeta

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.fetchAndPersist(itemID: itemID, url: url, existingMeta: existingMeta)
        }
    }

    private func fetchAndPersist(itemID: String, url: URL, existingMeta: PreviewMetadata) async {
        guard policy.allows(url) else { return }
        do {
            guard let (slice, http) = try await Self.download(url, session: session, maxBytes: 256 * 1024,
                                                             allowPrefix: true) else { return }
            guard let html = String(data: slice, encoding: .utf8)
                ?? String(data: slice, encoding: .isoLatin1) else {
                return
            }

            let parsed = Self.parseHTMLMetadata(html: html, baseURL: http.url ?? url)

            // 等网络请求全部结束后再一并落盘，避免未关联的缩略图被回收。
            var thumbnail: Data?
            var favicon: Data?
            if settingsStore.current.fetchLinkThumbnails,
               let ogURL = parsed.ogImageURL,
               let imgData = await downloadSmallData(from: ogURL, maxBytes: 2 * 1024 * 1024),
               let thumb = ThumbnailGenerator.generateThumbnail(from: imgData, maxPixelSize: 480) {
                thumbnail = thumb.jpegData
            }

            if settingsStore.current.fetchLinkFavicons,
               let favURL = parsed.faviconURL,
               let favData = await downloadSmallData(from: favURL, maxBytes: 256 * 1024),
               let thumb = ThumbnailGenerator.generateThumbnail(from: favData, maxPixelSize: 64) {
                favicon = thumb.jpegData
            }

            // 下载期间开关可能已变化，关闭的资源不再写入历史。
            let settings = settingsStore.current
            guard settings.fetchLinkFavicons || settings.fetchLinkThumbnails else { return }
            try storage.updateLinkMetadata(
                itemID: itemID,
                title: parsed.title,
                previewMeta: existingMeta,
                thumbnail: settings.fetchLinkThumbnails ? thumbnail : nil,
                favicon: settings.fetchLinkFavicons ? favicon : nil
            )
            onMetadataUpdated?(itemID)
        } catch {
            // Network timeout or offline: keep original domain preview silently
        }
    }

    private func downloadSmallData(from url: URL, maxBytes: Int) async -> Data? {
        guard policy.allows(url) else { return nil }
        return try? await Self.download(url, session: session, maxBytes: maxBytes)?.0
    }

    static func download(_ url: URL, session: URLSession, maxBytes: Int,
                         allowPrefix: Bool = false) async throws -> (Data, HTTPURLResponse)? {
        guard maxBytes > 0 else { return nil }
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              allowPrefix || http.expectedContentLength <= Int64(maxBytes) else { return nil }

        // 响应可能没有长度声明，按实际读取量限流。网页只需前缀，图片需读到结尾确认未超限。
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            guard data.count < maxBytes else { return nil }
            data.append(byte)
            guard allowPrefix else { continue }
            if data.count == maxBytes { break }
            // 只在标签结尾检查已收到的最后几个字节，分包不影响识别。没有闭合标签时仍按上限截断。
            if byte == UInt8(ascii: ">"), String(decoding: data.suffix(7), as: UTF8.self).lowercased() == "</head>" {
                break
            }
        }
        return data.isEmpty ? nil : (data, http)
    }

    public static func parseHTMLMetadata(html: String, baseURL: URL) -> ParsedHTMLMetadata {
        let ogTitle = extractMetaContent(in: html, attrName: "property", attrValue: "og:title")
            ?? extractMetaContent(in: html, attrName: "name", attrValue: "twitter:title")
        let htmlTitle = extractTagInnerText(in: html, tag: "title")
        let resolvedTitle = decodeHTMLEntities((ogTitle ?? htmlTitle)?.trimmingCharacters(in: .whitespacesAndNewlines))

        let ogImageRaw = extractMetaContent(in: html, attrName: "property", attrValue: "og:image")
            ?? extractMetaContent(in: html, attrName: "name", attrValue: "twitter:image")
        let ogImageURL = ogImageRaw.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }

        let iconHref = extractLinkIconHref(in: html)
        let faviconURL = iconHref.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            ?? URL(string: "/favicon.ico", relativeTo: baseURL)?.absoluteURL

        return ParsedHTMLMetadata(
            title: resolvedTitle?.isEmpty == true ? nil : resolvedTitle,
            ogImageURL: ogImageURL,
            faviconURL: faviconURL
        )
    }

    private static func extractTagInnerText(in html: String, tag: String) -> String? {
        let pattern = "<\(tag)[^>]*>([\\s\\S]*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[range])
    }

    private static func extractMetaContent(in html: String, attrName: String, attrValue: String) -> String? {
        let escapedVal = NSRegularExpression.escapedPattern(for: attrValue)
        let patterns = [
            "<meta[^>]*\\b\(attrName)\\s*=\\s*[\"']\(escapedVal)[\"'][^>]*\\bcontent\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>",
            "<meta[^>]*\\bcontent\\s*=\\s*[\"']([^\"']+)[\"'][^>]*\\b\(attrName)\\s*=\\s*[\"']\(escapedVal)[\"'][^>]*>"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                return String(html[range])
            }
        }
        return nil
    }

    private static func extractLinkIconHref(in html: String) -> String? {
        let patterns = [
            "<link[^>]*\\brel\\s*=\\s*[\"'][^\"']*icon[^\"']*[\"'][^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>",
            "<link[^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*\\brel\\s*=\\s*[\"'][^\"']*icon[^\"']*[\"'][^>]*>"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                return String(html[range])
            }
        }
        return nil
    }

    private static func decodeHTMLEntities(_ input: String?) -> String? {
        guard var s = input else { return nil }
        let entities: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
