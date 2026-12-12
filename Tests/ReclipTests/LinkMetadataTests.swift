@testable import ClipEnrichment
import Foundation
import Testing

private final class PreviewProtocol: URLProtocol, @unchecked Sendable {
    private var disconnect: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/octet-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("abcd".utf8))
        if url.path == "/stream" {
            client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 64 * 1024))
            // 无 Content-Length 的响应在超限后断开。读完整个响应才截断会收到这个错误。
            let failure = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            disconnect = failure
            DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: failure)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() { disconnect?.cancel() }
}

@Test("Link previews stop reading oversized responses and accept exact-size images")
func boundedLinkDownloads() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PreviewProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let url = URL(string: "https://example.invalid/")!
    let exact = try await LinkMetadataWorker.download(url, session: session, maxBytes: 4)
    #expect(exact?.0 == Data("abcd".utf8))
    let stream = url.appendingPathComponent("stream")
    let html = try await LinkMetadataWorker.download(stream, session: session, maxBytes: 3, allowPrefix: true)
    #expect(html?.0 == Data("abc".utf8))
    let image = try await LinkMetadataWorker.download(stream, session: session, maxBytes: 3)
    #expect(image == nil)
}
