import ClipCore
import Darwin
import Foundation

package final class LinkPreviewPolicy: NSObject, URLSessionTaskDelegate {
    private let settingsStore: SettingsStore

    package init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask,
                            willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, allows(url) else { return nil }
        return request
    }

    package func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host(percentEncoded: false), !host.isEmpty, !host.contains("\0") else { return false }
        let settings = settingsStore.current
        guard settings.fetchLinkFavicons || settings.fetchLinkThumbnails else { return false }
        guard settings.blockLocalLinkPreviews else { return true }

        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        guard name.contains(".") || name.contains(":"),
              ![".local", ".localhost", ".lan", ".internal", ".home.arpa"].contains(where: name.hasSuffix) else { return false }

        // 同一域名可能同时解析到公网和内网。只要有一个地址不适合公开访问就跳过预览。
        // shortcut: 预检与 URLSession 建连可能分别解析 DNS，若需强制网络隔离应在连接层限制目标地址。
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let first = result else { return false }
        defer { freeaddrinfo(first) }
        var cursor = result
        while let entry = cursor?.pointee {
            guard let address = entry.ai_addr else { return false }
            switch entry.ai_family {
            case AF_INET:
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                guard withUnsafeBytes(of: ip, Self.isPublicIPv4) else { return false }
            case AF_INET6:
                let ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                // 仅接受全球单播地址，排除本机、链路本地、唯一本地及 IPv4 映射地址。
                guard withUnsafeBytes(of: ip, { $0[0] & 0xe0 == 0x20 }) else { return false }
            default:
                return false
            }
            cursor = entry.ai_next
        }
        return true
    }

    private static func isPublicIPv4(_ bytes: UnsafeRawBufferPointer) -> Bool {
        switch (bytes[0], bytes[1]) {
        case (0, _), (10, _), (100, 64...127), (127, _), (169, 254),
             (172, 16...31), (192, 168), (198, 18...19), (224..., _):
            return false
        default:
            return true
        }
    }
}
