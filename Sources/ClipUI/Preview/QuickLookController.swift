import AppKit
import ClipCore
import Foundation
import QuickLookUI

private final class QuickLookPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

@MainActor
public final class QuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let storage: any ClipStorageProtocol
    private var currentPreviewItem: QuickLookPreviewItem?
    private var tempFileURL: URL?
    private var previewTask: Task<Void, Never>?

    public init(storage: any ClipStorageProtocol) {
        self.storage = storage
        super.init()
    }

    public var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    public func togglePreview(for item: ClipItem) {
        if isVisible || previewTask != nil {
            closeIfVisible()
            return
        }
        showPreview(for: item)
    }

    public func showPreview(for item: ClipItem) {
        cleanupTempFile()
        previewTask = Task { [weak self, storage] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.preparePreviewURL(for: item, storage: storage)
            }.value
            guard let self, !Task.isCancelled else {
                if let result, result.temporary { Self.removeTemporaryFile(result.url) }
                return
            }
            self.previewTask = nil
            guard let result else { return }
            self.tempFileURL = result.temporary ? result.url : nil
            self.present(url: result.url, title: item.title)
        }
    }

    private func present(url: URL, title: String) {
        currentPreviewItem = QuickLookPreviewItem(url: url, title: title)

        let panel = QLPreviewPanel.shared()!
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    public func closeIfVisible() {
        if QLPreviewPanel.sharedPreviewPanelExists() {
            let panel = QLPreviewPanel.shared()!
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
        cleanupTempFile()
    }

    nonisolated private static func preparePreviewURL(for item: ClipItem, storage: any ClipStorageProtocol)
        -> (url: URL, temporary: Bool)? {
        // 1. Local file URL directly
        if item.contentType == .file,
           let firstPath = item.previewMeta.filePaths?.first,
           FileManager.default.fileExists(atPath: firstPath) {
            return (URL(fileURLWithPath: firstPath), false)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReclipQuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // 同一条目可能连续打开两次，过期任务只能清理自己创建的文件。
        let name = UUID().uuidString

        // 2. Image: materialize full resolution representation
        if item.contentType == .image {
            if let reps = try? storage.fetchRepresentations(forItemID: item.id) {
                let orderedUTIs = ["public.png", "public.jpeg", "public.tiff"]
                for targetUTI in orderedUTIs {
                    if let rep = reps.first(where: { $0.uti == targetUTI }),
                       let data = try? storage.loadRepresentationData(rep) {
                        let ext = targetUTI == "public.jpeg" ? "jpg" : (targetUTI == "public.tiff" ? "tiff" : "png")
                        let fileURL = tempDir.appendingPathComponent("\(name).\(ext)")
                        if (try? data.write(to: fileURL, options: .atomic)) != nil {
                            return (fileURL, true)
                        }
                    }
                }
            }
            if let thumb = item.thumbnailPath {
                return (storage.thumbnailURL(for: thumb), false)
            }
            return nil
        }

        // 3. RTF / HTML
        if item.contentType == .rtf || item.contentType == .html,
           let reps = try? storage.fetchRepresentations(forItemID: item.id) {
            let targetUTI = item.contentType == .rtf ? "public.rtf" : "public.html"
            let ext = item.contentType == .rtf ? "rtf" : "html"
            if let rep = reps.first(where: { $0.uti == targetUTI }),
               let data = try? storage.loadRepresentationData(rep) {
                let fileURL = tempDir.appendingPathComponent("\(name).\(ext)")
                if (try? data.write(to: fileURL, options: .atomic)) != nil {
                    return (fileURL, true)
                }
            }
        }

        // 4. Plain text / code / link / color
        let content = item.plainText ?? item.title
        let fileURL = tempDir.appendingPathComponent("\(name).txt")
        if (try? Data(content.utf8).write(to: fileURL, options: .atomic)) != nil {
            return (fileURL, true)
        }
        return nil
    }

    private static func removeTemporaryFile(_ url: URL) {
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: url) }
    }

    private func cleanupTempFile() {
        previewTask?.cancel()
        previewTask = nil
        if let tempFileURL {
            Self.removeTemporaryFile(tempFileURL)
            self.tempFileURL = nil
        }
        currentPreviewItem = nil
    }

    // MARK: - QLPreviewPanelDataSource

    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentPreviewItem == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        currentPreviewItem
    }
}
