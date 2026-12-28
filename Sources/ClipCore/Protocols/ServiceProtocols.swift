import Foundation

public struct UpsertResult: Sendable, Equatable {
    public let item: ClipItem
    public let wasDeduplicated: Bool

    public init(item: ClipItem, wasDeduplicated: Bool) {
        self.item = item
        self.wasDeduplicated = wasDeduplicated
    }
}

public struct GCReport: Sendable, Equatable {
    public let deletedItemCount: Int
    public let deletedBlobCount: Int
    public let deletedThumbnailCount: Int

    public init(deletedItemCount: Int, deletedBlobCount: Int, deletedThumbnailCount: Int) {
        self.deletedItemCount = deletedItemCount
        self.deletedBlobCount = deletedBlobCount
        self.deletedThumbnailCount = deletedThumbnailCount
    }
}

public struct BackupImportReport: Sendable, Equatable {
    public let importedItems: Int
    public let importedPinboards: Int

    public init(importedItems: Int, importedPinboards: Int) {
        self.importedItems = importedItems
        self.importedPinboards = importedPinboards
    }
}

public enum PasteMode: Sendable, Equatable {
    case originalFormat
    case plainText
}

public enum PasteResult: Sendable, Equatable {
    case pasted
    case copiedOnlyAccessibilityDenied
    case copiedOnly
    case failed(String)
}

/// 卡片仅持有预览。用独立类型隔开列表和原文，避免把截断的内容交给粘贴或编辑操作。
public struct ShelfClip: Identifiable, Sendable, Equatable {
    public var id: String { preview.id }
    public let preview: ClipItem
    public let hasOCR: Bool

    public init(preview: ClipItem, hasOCR: Bool) {
        self.preview = preview
        self.hasOCR = hasOCR
    }

    fileprivate init(item: ClipItem) {
        self.init(preview: item, hasOCR: item.ocrText?.isEmpty == false)
    }
}

public protocol ClipStorageProtocol: Sendable {
    func upsertClip(_ payload: NewClipPayload) throws -> UpsertResult
    func upsertClip(_ payload: NewClipPayload, policy: DeduplicationPolicy) throws -> UpsertResult
    func fetchHistory(limit: Int, offset: Int, contentType: ContentType?) throws -> [ClipItem]
    func fetchItem(id: String) throws -> ClipItem?
    func searchClips(query: String, contentType: ContentType?, pinboardID: String?, sourceApp: String?, limit: Int, offset: Int, fromEnd: Bool) throws -> [ClipItem]
    func fetchShelfItem(id: String) throws -> ShelfClip?
    func searchShelfClips(query: String, contentType: ContentType?, pinboardID: String?, sourceApp: String?, limit: Int, offset: Int, fromEnd: Bool) throws -> [ShelfClip]
    func sourceAppNames() throws -> [String]
    func fetchRepresentations(forItemID itemID: String) throws -> [ClipRepresentation]
    func loadRepresentationData(_ representation: ClipRepresentation) throws -> Data?
    func thumbnailURL(for relativePath: String) -> URL
    func saveThumbnailData(_ data: Data, filename: String) throws -> String
    func touchItem(id: String, at timestamp: TimeInterval) throws
    func deleteItem(id: String) throws
    func clearUnpinnedHistory() throws -> GCReport
    func updateOCRText(itemID: String, ocrText: String) throws
    func updatePlainText(itemID: String, newText: String) throws
    func updateCustomTitle(itemID: String, customTitle: String?) throws
    func updateLinkMetadata(itemID: String, title: String?, previewMeta: PreviewMetadata, thumbnail: Data?, favicon: Data?) throws

    // Pinboards
    func fetchPinboards() throws -> [Pinboard]
    func createPinboard(name: String, colorHex: String, itemID: String?) throws -> Pinboard
    func updatePinboard(id: String, name: String, colorHex: String) throws
    func reorderPinboards(orderedIDs: [String]) throws
    func deletePinboard(id: String) throws
    func addItem(_ itemID: String, toPinboard pinboardID: String) throws
    func moveItem(_ itemID: String, fromPinboard source: String, toPinboard target: String) throws
    func removeItem(_ itemID: String, fromPinboard pinboardID: String) throws
    func pinboardIDs(forItemID itemID: String) throws -> Set<String>
    func pinboardIDs(forItemIDs itemIDs: [String]) throws -> [String: Set<String>]
    func fetchItems(inPinboard pinboardID: String, contentType: ContentType?, limit: Int, offset: Int) throws -> [ClipItem]

    // Deduplication Management
    func rebuildDedupKeys(policy: DeduplicationPolicy) throws
    func scanDuplicates(policy: DeduplicationPolicy) throws -> DuplicateScanReport
    func mergeDuplicateGroups(_ groups: [DuplicateGroup], keepRicherFormat: Bool) throws -> DuplicateCleanupReport
    func deduplicateHistory(policy: DeduplicationPolicy) throws -> DuplicateCleanupReport
    func deduplicationStats() throws -> DeduplicationStats

    // Retention, Stats & Backup
    func runGarbageCollection(policy: RetentionPolicy, now: TimeInterval) throws -> GCReport
    func storageStats() throws -> StorageStats
    func exportBackup(to zipURL: URL) throws
    func importBackup(from zipURL: URL) throws -> BackupImportReport
}

public extension ClipStorageProtocol {
    // 兼容只实现完整记录查询的存储提供方。SQLite 实现在查询时直接裁剪预览。
    func fetchShelfItem(id: String) throws -> ShelfClip? {
        try fetchItem(id: id).map(ShelfClip.init(item:))
    }

    func searchShelfClips(query: String, contentType: ContentType?, pinboardID: String?, sourceApp: String?,
                          limit: Int, offset: Int, fromEnd: Bool) throws -> [ShelfClip] {
        try searchClips(query: query, contentType: contentType, pinboardID: pinboardID, sourceApp: sourceApp,
                        limit: limit, offset: offset, fromEnd: fromEnd).map(ShelfClip.init(item:))
    }

    func searchClips(query: String, contentType: ContentType?, pinboardID: String?, sourceApp: String?, limit: Int, offset: Int) throws -> [ClipItem] {
        try searchClips(query: query, contentType: contentType, pinboardID: pinboardID, sourceApp: sourceApp,
                        limit: limit, offset: offset, fromEnd: false)
    }

    func createPinboard(name: String, colorHex: String) throws -> Pinboard {
        try createPinboard(name: name, colorHex: colorHex, itemID: nil)
    }
}

/// Phase 2: Local Vision OCR service protocol
public protocol OCRServiceProtocol: Sendable {
    func enqueueOCR(forItemID itemID: String)
}

/// Phase 2: Asynchronous Link OG/Favicon metadata worker protocol
public protocol LinkMetadataServiceProtocol: Sendable {
    func enqueueLinkMetadata(for item: ClipItem, url: URL)
}

/// v2.0 extension point: iCloud / CloudKit sync engine
public protocol SyncEngineProtocol: Sendable {
    func start() async throws
    func stop() async
    func syncNow() async throws
}

/// v2.0 extension point: Local MCP Server bridge
public protocol MCPBridgeProtocol: Sendable {
    func start(port: Int) async throws
    func stop() async
}
