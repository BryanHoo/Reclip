import ClipCore
import Foundation
import GRDB

private extension DeduplicationPolicy {
    var keyPolicy: Self {
        Self(mergeAcrossTextFormats: mergeAcrossTextFormats,
             ignoreWhitespaceDifferences: ignoreWhitespaceDifferences,
             normalizeURLsAndColors: normalizeURLsAndColors,
             deduplicateImagesByPixels: deduplicateImagesByPixels)
    }
}

public final class DatabaseManager: ClipStorageProtocol, Sendable {
    public let baseDirectory: URL
    public let databaseURL: URL
    public let blobStore: BlobStore
    private let dbPool: DatabasePool
    // 文件先落盘、引用后提交。统一在进入数据库前加锁，避免 GC 在两步之间误删文件。
    private let mediaLock = NSLock()
    // 启动补齐和设置页扫描共用一套指纹。只串行化这两条路径，采集和编辑仍能并发写入。
    private let dedupLock = NSLock()

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Reclip", isDirectory: true)
    }

    public init(baseDirectory: URL = DatabaseManager.defaultBaseDirectory()) throws {
        self.baseDirectory = baseDirectory
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        self.databaseURL = baseDirectory.appendingPathComponent("reclip.sqlite", isDirectory: false)
        self.blobStore = try BlobStore(baseDirectory: baseDirectory)

        var config = Configuration()
        config.foreignKeysEnabled = true
        // 其他连接短暂占用写锁时等待提交，避免后台采集因 SQLITE_BUSY 直接丢失。
        // DatabasePool 已在写连接上设置 WAL 和 synchronous=NORMAL。
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            db.add(function: PinyinSearch.indexFunction)
            // 老记录可能缺少字符数。沿用采集时的 Swift 字符计数，避免把组合表情和 CRLF 拆开。
            db.add(function: DatabaseFunction("reclip_char_count", argumentCount: 1, pure: true) { values in
                String.fromDatabaseValue(values[0])?.count
            })
        }

        self.dbPool = try DatabasePool(path: databaseURL.path, configuration: config)
        try SchemaMigrations.makeMigrator().migrate(dbPool)
    }

    // MARK: - Upsert & Deduplication

    public func upsertClip(_ payload: NewClipPayload) throws -> UpsertResult {
        try upsertClip(payload, policy: .default)
    }

    public func upsertClip(_ payload: NewClipPayload, policy: DeduplicationPolicy) throws -> UpsertResult {
        var meta = payload.previewMeta
        if payload.contentType == .image, policy.deduplicateImagesByPixels, meta.imagePixelHash == nil {
            // 相同编码的图片可以沿用历史指纹；跨编码时仍按旧算法比较像素。
            let json = try dbPool.read { db in
                try String.fetchOne(db, sql: """
                    SELECT preview_meta_json FROM clip_items
                    WHERE content_hash = ? AND content_type = 'image' LIMIT 1
                    """, arguments: [payload.contentHash])
            }
            meta.imagePixelHash = PreviewMetadata.fromJSONString(json).imagePixelHash
            if meta.imagePixelHash == nil, let bytes = payload.imageDataForThumbnail ?? payload.representations.first?.data {
                meta.imagePixelHash = ImagePixelHasher.pixelHash(from: bytes)
            }
        }

        let effectiveDedupKey: String
        if let explicit = payload.dedupKey, !explicit.isEmpty {
            effectiveDedupKey = explicit
        } else {
            effectiveDedupKey = DeduplicationFingerprint.computeKey(
                contentType: payload.contentType,
                plainText: payload.plainText,
                previewMeta: meta,
                filePaths: meta.filePaths,
                imagePixelHash: meta.imagePixelHash,
                fallbackHash: payload.contentHash,
                policy: policy
            )
        }

        var preparedReps: [(uti: String, inlineData: Data?, blobHash: String?, byteSize: Int64)] = []
        var totalByteSize: Int64 = 0
        var generatedThumbnailPath: String?

        func mergeDuplicate(in db: Database, beforePreparation: Bool) throws -> UpsertResult? {
            // 设置切换时可能还有旧规则的采集在排队。混合指纹不能当作同一规则的完整缓存。
            if let stored = try storedKeyPolicy(db), stored != policy.keyPolicy || payload.dedupKey != nil {
                try db.execute(sql: "DELETE FROM dedup_state")
            }
            if policy.isEnabled,
               let existingRow = try findMatchingDuplicateRow(
                   in: db,
                   contentHash: payload.contentHash,
                   dedupKey: effectiveDedupKey,
                   timestamp: payload.timestamp,
                   policy: policy
               ) {
                if beforePreparation && (existingRow["content_type"] as String) != ContentType.image.rawValue {
                    return nil
                }
                if let thumb = generatedThumbnailPath {
                    try? FileManager.default.removeItem(at: blobStore.thumbnailURL(for: thumb))
                }

                let existingID: String = existingRow["id"]
                let existingTypeRaw: String = existingRow["content_type"]
                let existingType = ContentType(rawValue: existingTypeRaw) ?? .text
                let existingBundleID: String? = existingRow["source_bundle_id"]
                let existingAppName: String? = existingRow["source_app_name"]
                let newBundleID: String? = payload.sourceBundleID ?? existingBundleID
                let newAppName: String? = payload.sourceAppName ?? existingAppName

                switch policy.strategy {
                case .ignoreDuplicate:
                    try db.execute(
                        sql: "UPDATE clip_items SET duplicate_count = duplicate_count + 1 WHERE id = ?",
                        arguments: [existingID]
                    )

                case .mergeKeepPosition:
                    try db.execute(
                        sql: """
                        UPDATE clip_items
                        SET duplicate_count = duplicate_count + 1, dedup_key = ?
                        WHERE id = ?
                        """,
                        arguments: [effectiveDedupKey, existingID]
                    )
                    if policy.keepRicherFormatOnMerge,
                       DeduplicationFingerprint.formatRichnessScore(for: payload.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: existingType) {
                        try upgradeItemFormat(
                            db: db,
                            itemID: existingID,
                            newType: payload.contentType,
                            newReps: preparedReps,
                            totalByteSize: totalByteSize
                        )
                    }

                case .mergeAndBumpToTop:
                    try db.execute(
                        sql: """
                        UPDATE clip_items
                        SET last_copied_at = ?, source_bundle_id = ?, source_app_name = ?,
                            duplicate_count = duplicate_count + 1, dedup_key = ?
                        WHERE id = ?
                        """,
                        arguments: [payload.timestamp, newBundleID, newAppName, effectiveDedupKey, existingID]
                    )
                    if policy.keepRicherFormatOnMerge,
                       DeduplicationFingerprint.formatRichnessScore(for: payload.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: existingType) {
                        try upgradeItemFormat(
                            db: db,
                            itemID: existingID,
                            newType: payload.contentType,
                            newReps: preparedReps,
                            totalByteSize: totalByteSize
                        )
                    }

                case .disabled:
                    break
                }

                // 同一路径的文件可能已被替换。合并时只同步本次采集的预览权限，保留自定义标题等元数据。
                if existingType == .file, payload.contentType == .file, policy.strategy != .ignoreDuplicate {
                    var previous = PreviewMetadata.fromJSONString(existingRow["preview_meta_json"])
                    if previous.fileReferenceOnly != meta.fileReferenceOnly {
                        previous.fileReferenceOnly = meta.fileReferenceOnly
                        try db.execute(sql: "UPDATE clip_items SET preview_meta_json = ? WHERE id = ?",
                                       arguments: [previous.toJSONString(), existingID])
                    }
                }

                let updatedRow = try Row.fetchOne(db, sql: "SELECT * FROM clip_items WHERE id = ?", arguments: [existingID])!
                return UpsertResult(item: Self.clipItem(from: updatedRow), wasDeduplicated: true)
            }

            return nil
        }

        // 同类型图片合并不需要升级格式。先在短事务内尝试合并，避免生成无用的原图和缩略图。
        if payload.contentType == .image, policy.isEnabled,
           let result = try dbPool.write({ try mergeDuplicate(in: $0, beforePreparation: true) }) {
            return result
        }

        mediaLock.lock()
        defer { mediaLock.unlock() }
        for rep in payload.representations {
            let size = Int64(rep.data.count)
            totalByteSize += size
            if rep.data.count > ClioConstants.inlineDataThresholdBytes {
                let hash = try blobStore.writeBlob(rep.data)
                preparedReps.append((rep.uti, nil, hash, size))
            } else {
                preparedReps.append((rep.uti, rep.data, nil, size))
            }
        }

        let candidateID = UUID().uuidString
        if let imgData = payload.imageDataForThumbnail,
           let thumbResult = ThumbnailGenerator.generateThumbnail(from: imgData) {
            let filename = "\(candidateID).jpg"
            generatedThumbnailPath = try blobStore.writeThumbnail(thumbResult.jpegData, filename: filename)
            if meta.imageWidth == nil { meta.imageWidth = thumbResult.originalWidth }
            if meta.imageHeight == nil { meta.imageHeight = thumbResult.originalHeight }
        }

        return try dbPool.write { db in
            if let result = try mergeDuplicate(in: db, beforePreparation: false) { return result }
            let metaJSON = meta.toJSONString()
            try db.execute(
                sql: """
                INSERT INTO clip_items (
                    id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                ) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                arguments: [
                    candidateID,
                    payload.contentHash,
                    effectiveDedupKey,
                    payload.contentType.rawValue,
                    payload.title,
                    payload.plainText,
                    payload.sourceBundleID,
                    payload.sourceAppName,
                    metaJSON,
                    generatedThumbnailPath,
                    totalByteSize,
                    payload.timestamp,
                    payload.timestamp
                ]
            )

            for rep in preparedReps {
                try db.execute(
                    sql: """
                    INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [candidateID, rep.uti, rep.inlineData, rep.blobHash, rep.byteSize]
                )
            }

            let item = ClipItem(
                id: candidateID,
                contentHash: payload.contentHash,
                contentType: payload.contentType,
                title: payload.title,
                plainText: payload.plainText,
                ocrText: nil,
                sourceBundleID: payload.sourceBundleID,
                sourceAppName: payload.sourceAppName,
                previewMetaJSON: metaJSON,
                thumbnailPath: generatedThumbnailPath,
                byteSize: totalByteSize,
                createdAt: payload.timestamp,
                lastCopiedAt: payload.timestamp,
                duplicateCount: 0
            )
            return UpsertResult(item: item, wasDeduplicated: false)
        }
    }

    private func findMatchingDuplicateRow(
        in db: Database,
        contentHash: String,
        dedupKey: String,
        timestamp: TimeInterval,
        policy: DeduplicationPolicy
    ) throws -> Row? {
        switch policy.scope {
        case .consecutiveOnly:
            guard let latest = try Row.fetchOne(
                db,
                sql: "SELECT * FROM clip_items ORDER BY last_copied_at DESC LIMIT 1"
            ) else {
                return nil
            }
            let latestHash: String = latest["content_hash"]
            let latestDedupKey: String? = latest["dedup_key"]
            if latestDedupKey == dedupKey || latestHash == contentHash {
                return latest
            }
            let (computed, _) = computeDedupKeyAndUpdatedMeta(for: latest, db: db, policy: policy)
            return computed == dedupKey ? latest : nil

        case .recent24Hours:
            let cutoff = timestamp - 86_400
            return try Row.fetchOne(
                db,
                sql: """
                SELECT * FROM clip_items
                WHERE last_copied_at >= ?
                  AND (dedup_key = ? OR content_hash = ?)
                ORDER BY last_copied_at DESC
                LIMIT 1
                """,
                arguments: [cutoff, dedupKey, contentHash]
            )

        case .allHistory:
            return try Row.fetchOne(
                db,
                sql: """
                SELECT * FROM clip_items
                WHERE dedup_key = ? OR content_hash = ?
                ORDER BY last_copied_at DESC
                LIMIT 1
                """,
                arguments: [dedupKey, contentHash]
            )
        }
    }

    private func upgradeItemFormat(
        db: Database,
        itemID: String,
        newType: ContentType,
        newReps: [(uti: String, inlineData: Data?, blobHash: String?, byteSize: Int64)],
        totalByteSize: Int64
    ) throws {
        try db.execute(
            sql: "UPDATE clip_items SET content_type = ?, byte_size = ? WHERE id = ?",
            arguments: [newType.rawValue, totalByteSize, itemID]
        )
        try db.execute(
            sql: "DELETE FROM clip_representations WHERE item_id = ?",
            arguments: [itemID]
        )
        for rep in newReps {
            try db.execute(
                sql: """
                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [itemID, rep.uti, rep.inlineData, rep.blobHash, rep.byteSize]
            )
        }
    }

    // MARK: - Queries

    public func fetchItem(id: String) throws -> ClipItem? {
        try dbPool.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM clip_items WHERE id = ?", arguments: [id])
                .map(Self.clipItem(from:))
        }
    }

    // 只限制返回给卡片的列，全文检索、筛选、排序和分页仍基于同一份原始记录。
    private static let shelfColumns = """
        ci.id, ci.content_hash, ci.content_type, ci.title,
        substr(ci.plain_text, 1, 2048) AS plain_text, NULL AS ocr_text,
        coalesce(ci.ocr_text > '', 0) AS has_ocr,
        CASE WHEN ci.content_type IN ('text', 'code', 'rtf', 'html')
            AND CASE WHEN json_valid(ci.preview_meta_json)
                     THEN json_extract(ci.preview_meta_json, '$.charCount') END IS NULL
            THEN reclip_char_count(ci.plain_text) END AS legacy_count,
        ci.source_bundle_id, ci.source_app_name, ci.preview_meta_json, ci.thumbnail_path,
        ci.byte_size, ci.created_at, ci.last_copied_at, ci.duplicate_count
        """

    private static func shelfClip(from row: Row) -> ShelfClip {
        var item = clipItem(from: row)
        if let count: Int = row["legacy_count"] {
            var meta = item.previewMeta
            meta.charCount = count
            item.previewMetaJSON = meta.toJSONString()
        }
        return ShelfClip(preview: item, hasOCR: row["has_ocr"])
    }

    public func fetchShelfItem(id: String) throws -> ShelfClip? {
        try dbPool.read { db in
            try Row.fetchOne(db, sql: "SELECT \(Self.shelfColumns) FROM clip_items ci WHERE ci.id = ?", arguments: [id])
                .map(Self.shelfClip(from:))
        }
    }

    public func fetchHistory(limit: Int = 100, offset: Int = 0, contentType: ContentType? = nil) throws -> [ClipItem] {
        try searchClips(query: "", contentType: contentType, limit: limit, offset: offset)
    }

    public func sourceAppNames() throws -> [String] {
        try dbPool.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT source_app_name FROM clip_items
                WHERE source_app_name > '' ORDER BY source_app_name COLLATE NOCASE
                """)
        }
    }

    public func searchClips(
        query: String,
        contentType: ContentType? = nil,
        pinboardID: String? = nil,
        sourceApp: String? = nil,
        limit: Int = 100,
        offset: Int = 0,
        fromEnd: Bool = false
    ) throws -> [ClipItem] {
        try searchRows(columns: "ci.*", query: query, contentType: contentType, pinboardID: pinboardID,
                       sourceApp: sourceApp, limit: limit, offset: offset, fromEnd: fromEnd).map(Self.clipItem(from:))
    }

    public func searchShelfClips(
        query: String, contentType: ContentType? = nil, pinboardID: String? = nil,
        sourceApp: String? = nil, limit: Int = 100, offset: Int = 0, fromEnd: Bool = false
    ) throws -> [ShelfClip] {
        try searchRows(columns: Self.shelfColumns, query: query, contentType: contentType, pinboardID: pinboardID,
                       sourceApp: sourceApp, limit: limit, offset: offset, fromEnd: fromEnd).map(Self.shelfClip(from:))
    }

    private func searchRows(
        columns: String, query: String, contentType: ContentType?, pinboardID: String?,
        sourceApp: String?, limit: Int, offset: Int, fromEnd: Bool
    ) throws -> [Row] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try dbPool.read { db in
            var sql = "SELECT \(columns) FROM clip_items ci"
            var filters: [String] = []
            var arguments: [DatabaseValueConvertible] = []
            if let pinboardID {
                sql += " JOIN pinboard_items pi ON pi.item_id = ci.id"
                filters.append("pi.pinboard_id = ?")
                arguments.append(pinboardID)
            }
            if let contentType {
                filters.append("ci.content_type = ?")
                arguments.append(contentType.rawValue)
            }
            if let sourceApp {
                filters.append("ci.source_app_name = ?")
                arguments.append(sourceApp)
            }
            var matches: [String] = []
            if trimmed.count >= 3 {
                // MATCH 独立查询，拼音与原文取并集后再应用筛选、排序和分页。
                matches.append("ci.rowid IN (SELECT rowid FROM clip_items_fts WHERE clip_items_fts MATCH ?)")
                arguments.append("\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\"")
            } else if !trimmed.isEmpty {
                // trigram 不索引短词；LIKE 的通配符也必须按用户输入的字面值匹配。
                let escaped = trimmed.replacingOccurrences(of: "!", with: "!!")
                    .replacingOccurrences(of: "%", with: "!%").replacingOccurrences(of: "_", with: "!_")
                let fields = ["title", "plain_text", "ocr_text", "source_app_name"]
                matches = fields.map { "ci.\($0) LIKE ? ESCAPE '!'" }
                for _ in fields { arguments.append("%\(escaped)%") }
            }
            if let key = PinyinSearch.query(trimmed) {
                matches.append("ci.id IN (SELECT item_id FROM clip_pinyin WHERE instr(keys, ?))")
                arguments.append(key)
            }
            if !matches.isEmpty { filters.append("(" + matches.joined(separator: " OR ") + ")") }
            if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
            // 看板按归档顺序浏览，搜索按复制时间排序。同一时间的条目也要有稳定的分页边界。
            if pinboardID != nil && trimmed.isEmpty {
                sql += fromEnd ? " ORDER BY pi.sort_order DESC, pi.pinned_at, pi.item_id DESC"
                               : " ORDER BY pi.sort_order, pi.pinned_at DESC, pi.item_id"
            } else {
                sql += fromEnd ? " ORDER BY ci.last_copied_at, ci.rowid DESC"
                               : " ORDER BY ci.last_copied_at DESC, ci.rowid"
            }
            sql += " LIMIT ? OFFSET ?"
            arguments.append(contentsOf: [limit, offset])
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        }
    }

    public func fetchRepresentations(forItemID itemID: String) throws -> [ClipRepresentation] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM clip_representations WHERE item_id = ? ORDER BY id ASC",
                arguments: [itemID]
            )
            return rows.map { row in
                ClipRepresentation(
                    id: row["id"],
                    itemID: row["item_id"],
                    uti: row["uti"],
                    inlineData: row["inline_data"],
                    blobHash: row["blob_hash"],
                    byteSize: row["byte_size"]
                )
            }
        }
    }

    public func loadRepresentationData(_ representation: ClipRepresentation) throws -> Data? {
        if let inline = representation.inlineData {
            return inline
        }
        if let hash = representation.blobHash {
            return try blobStore.readBlob(hash: hash)
        }
        return nil
    }

    public func thumbnailURL(for relativePath: String) -> URL {
        blobStore.thumbnailURL(for: relativePath)
    }

    public func saveThumbnailData(_ data: Data, filename: String) throws -> String {
        try blobStore.writeThumbnail(data, filename: filename)
    }

    // MARK: - Mutations

    public func touchItem(id: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE clip_items SET last_copied_at = ? WHERE id = ?",
                arguments: [timestamp, id]
            )
        }
    }

    public func deleteItem(id: String) throws {
        mediaLock.lock()
        defer { mediaLock.unlock() }
        var obsolete: [URL] = []
        try dbPool.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT thumbnail_path, preview_meta_json FROM clip_items WHERE id = ?
                """, arguments: [id]) else { return }
            let meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            let thumbnails = [row["thumbnail_path"] as String?, meta.linkThumbnailPath, meta.linkFaviconPath]
            let hashes = try String.fetchAll(db, sql: """
                SELECT DISTINCT blob_hash FROM clip_representations
                WHERE item_id = ? AND blob_hash IS NOT NULL
                """, arguments: [id])
            try db.execute(sql: "DELETE FROM clip_items WHERE id = ?", arguments: [id])
            // 备份中的文件名不可信；仅处理应用生成的哈希及单层缩略图文件名。
            for hash in hashes where hash.count == 64 && hash.allSatisfy(\.isHexDigit) {
                let used = try Int.fetchOne(db, sql: "SELECT 1 FROM clip_representations WHERE blob_hash = ? LIMIT 1", arguments: [hash])
                if used == nil { obsolete.append(blobStore.blobURL(for: hash)) }
            }
            for name in thumbnails.compactMap({ $0 }) where name.hasSuffix(".jpg") && !name.contains("/") {
                let used = try Int.fetchOne(db, sql: """
                    SELECT 1 FROM clip_items WHERE thumbnail_path = ?
                    OR CASE WHEN json_valid(preview_meta_json) THEN
                        ? IN (json_extract(preview_meta_json, '$.linkThumbnailPath'),
                              json_extract(preview_meta_json, '$.linkFaviconPath')) END
                    LIMIT 1
                    """, arguments: [name, name])
                if used == nil { obsolete.append(blobStore.thumbnailURL(for: name)) }
            }
        }
        // 提交成功后再删文件；失败的文件留给周期 GC 重试。
        for url in obsolete { try? FileManager.default.removeItem(at: url) }
    }

    public func clearUnpinnedHistory() throws -> GCReport {
        let deletedItems = try dbPool.write { db -> Int in
            try db.execute(sql: """
                DELETE FROM clip_items
                WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                """)
            return db.changesCount
        }
        let (blobs, thumbs) = try cleanupOrphanFiles()
        return GCReport(
            deletedItemCount: deletedItems,
            deletedBlobCount: blobs,
            deletedThumbnailCount: thumbs
        )
    }

    public func updateOCRText(itemID: String, ocrText: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE clip_items SET ocr_text = ? WHERE id = ?",
                arguments: [ocrText, itemID]
            )
        }
    }

    public func updateCustomTitle(itemID: String, customTitle: String?) throws {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil

        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT preview_meta_json, content_type, plain_text FROM clip_items WHERE id = ?",
                arguments: [itemID]
            ) else { return }

            var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            meta.customTitle = normalized
            // title 同时用于全文检索。清除备注时按当前内容恢复，不能沿用已被备注覆盖的旧值。
            let type = ContentType(rawValue: row["content_type"])
            let newTitle = normalized ?? meta.linkTitle ?? ContentClassifier.classify(
                plainText: row["plain_text"], hasImage: type == .image, imageFormat: meta.imageFormat,
                fileURLs: (meta.filePaths ?? []).map { URL(fileURLWithPath: $0) }
            ).title
            try db.execute(
                sql: "UPDATE clip_items SET title = ?, preview_meta_json = ? WHERE id = ?",
                arguments: [newTitle, meta.toJSONString(), itemID]
            )
        }
    }

    public func updatePlainText(itemID: String, newText: String) throws {
        let newData = Data(newText.utf8)
        let newSize = Int64(newData.count)
        let classification = ContentClassifier.classify(plainText: newText)
        let contentType = classification.contentType
        let newExactHash = DeduplicationFingerprint.contentHash(type: contentType, data: newData)

        mediaLock.lock()
        defer { mediaLock.unlock() }
        let blobHash: String? = newData.count > ClioConstants.inlineDataThresholdBytes
            ? try blobStore.writeBlob(newData)
            : nil
        let inlineData: Data? = blobHash == nil ? newData : nil

        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT content_type, plain_text, preview_meta_json FROM clip_items WHERE id = ?",
                arguments: [itemID]
            ) else {
                return
            }
            // 未改动时保留原格式；实际编辑后富文本不再有与新内容匹配的格式数据。
            let original = ContentType(rawValue: row["content_type"]) ?? .text
            guard original != .image, original != .file, (row["plain_text"] as String?) != newText else { return }
            // 链接、色值和格式信息都由正文派生；仅保留独立于正文的用户备注和来源配色。
            let previous = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            var meta = classification.previewMeta
            meta.customTitle = previous.customTitle
            meta.sourceAccentHex = previous.sourceAccentHex

            let newDedupKey = DeduplicationFingerprint.computeKey(
                contentType: contentType,
                plainText: newText,
                previewMeta: meta,
                policy: try storedKeyPolicy(db) ?? .default
            )

            try db.execute(
                sql: """
                UPDATE clip_items
                SET content_type = ?, plain_text = ?, title = ?, preview_meta_json = ?, byte_size = ?, content_hash = ?, dedup_key = ?
                WHERE id = ?
                """,
                arguments: [contentType.rawValue, newText, meta.customTitle ?? classification.title, meta.toJSONString(), newSize, newExactHash, newDedupKey, itemID]
            )

            // 目标应用可能优先读取旧 RTF、HTML 或 URL，必须在同一事务内替换所有表示。
            try db.execute(
                sql: "DELETE FROM clip_representations WHERE item_id = ?",
                arguments: [itemID]
            )
            try db.execute(
                sql: """
                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                VALUES (?, 'public.utf8-plain-text', ?, ?, ?)
                """,
                arguments: [itemID, inlineData, blobHash, newSize]
            )
        }
    }

    public func updateLinkMetadata(itemID: String, title: String?, previewMeta: PreviewMetadata,
                                   thumbnail: Data? = nil, favicon: Data? = nil) throws {
        mediaLock.lock()
        defer { mediaLock.unlock() }
        try dbPool.write { db in
            // 网络请求可能晚于编辑或删除。先核对网址，再向最新记录合并预览字段。
            guard let row = try Row.fetchOne(db, sql: """
                SELECT title, preview_meta_json FROM clip_items WHERE id = ? AND content_type = 'link'
                """, arguments: [itemID]) else { return }
            var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            guard meta.linkURL == previewMeta.linkURL else { return }
            if let title, !title.isEmpty { meta.linkTitle = title }
            if let thumbnail {
                meta.linkThumbnailPath = try saveThumbnailData(thumbnail, filename: "link-\(itemID).jpg")
            }
            if let favicon {
                meta.linkFaviconPath = try saveThumbnailData(favicon, filename: "fav-\(itemID).jpg")
            }
            let displayTitle = meta.customTitle ?? meta.linkTitle ?? (row["title"] as String)
            try db.execute(
                sql: "UPDATE clip_items SET title = ?, preview_meta_json = ? WHERE id = ?",
                arguments: [displayTitle, meta.toJSONString(), itemID]
            )
        }
    }

    // MARK: - Pinboards

    public func fetchPinboards() throws -> [Pinboard] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM pinboards ORDER BY sort_order ASC, created_at ASC")
            return rows.map { row in
                Pinboard(
                    id: row["id"],
                    name: row["name"],
                    colorHex: row["color_hex"],
                    sortOrder: row["sort_order"],
                    createdAt: row["created_at"]
                )
            }
        }
    }

    public func createPinboard(name: String, colorHex: String = "#007AFF", itemID: String? = nil) throws -> Pinboard {
        try dbPool.write { db in
            let maxOrder = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order), -1) FROM pinboards") ?? -1
            let board = Pinboard(
                id: UUID().uuidString,
                name: name,
                colorHex: colorHex,
                sortOrder: maxOrder + 1,
                createdAt: Date().timeIntervalSince1970
            )
            try db.execute(
                sql: "INSERT INTO pinboards (id, name, color_hex, sort_order, created_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [board.id, board.name, board.colorHex, board.sortOrder, board.createdAt]
            )
            // 从卡片菜单创建时，首条归档失败应同时撤销新看板。
            if let itemID {
                try db.execute(sql: """
                    INSERT INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at) VALUES (?, ?, 0, ?)
                    """, arguments: [board.id, itemID, board.createdAt])
            }
            return board
        }
    }

    public func updatePinboard(id: String, name: String, colorHex: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE pinboards SET name = ?, color_hex = ? WHERE id = ?",
                arguments: [name, colorHex, id]
            )
        }
    }

    public func reorderPinboards(orderedIDs: [String]) throws {
        try dbPool.write { db in
            for (idx, id) in orderedIDs.enumerated() {
                try db.execute(
                    sql: "UPDATE pinboards SET sort_order = ? WHERE id = ?",
                    arguments: [idx, id]
                )
            }
        }
    }

    public func deletePinboard(id: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM pinboards WHERE id = ?", arguments: [id])
        }
    }

    public func addItem(_ itemID: String, toPinboard pinboardID: String) throws {
        try addItem(itemID, toPinboard: pinboardID, movingFrom: nil)
    }

    public func moveItem(_ itemID: String, fromPinboard source: String, toPinboard target: String) throws {
        guard source != target else { return }
        try addItem(itemID, toPinboard: target, movingFrom: source)
    }

    private func addItem(_ itemID: String, toPinboard pinboardID: String, movingFrom source: String?) throws {
        try dbPool.write { db in
            // 目标已归档时保留其排序；若目标已删除，外键错误会回滚原看板的移除。
            if let source {
                try db.execute(sql: "DELETE FROM pinboard_items WHERE pinboard_id = ? AND item_id = ?",
                               arguments: [source, itemID])
            }
            let maxOrder = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sort_order), -1) FROM pinboard_items WHERE pinboard_id = ?",
                arguments: [pinboardID]
            ) ?? -1
            try db.execute(
                sql: """
                INSERT INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(pinboard_id, item_id) DO NOTHING
                """,
                arguments: [pinboardID, itemID, maxOrder + 1, Date().timeIntervalSince1970]
            )
        }
    }

    public func removeItem(_ itemID: String, fromPinboard pinboardID: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM pinboard_items WHERE pinboard_id = ? AND item_id = ?",
                arguments: [pinboardID, itemID]
            )
        }
    }

    public func pinboardIDs(forItemID itemID: String) throws -> Set<String> {
        try pinboardIDs(forItemIDs: [itemID])[itemID] ?? []
    }

    public func pinboardIDs(forItemIDs itemIDs: [String]) throws -> [String: Set<String>] {
        guard !itemIDs.isEmpty else { return [:] }
        return try dbPool.read { db in
            var memberships: [String: Set<String>] = [:]
            // 连续翻页和跳到末尾后，已加载的记录可能超过单条 SQL 的参数上限。
            let batchSize = 900
            for start in stride(from: 0, to: itemIDs.count, by: batchSize) {
                let batch = itemIDs[start...].prefix(batchSize)
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT item_id, pinboard_id FROM pinboard_items WHERE item_id IN (\(placeholders))",
                    arguments: StatementArguments(batch)
                )
                for row in rows {
                    memberships[row["item_id"], default: []].insert(row["pinboard_id"])
                }
            }
            return memberships
        }
    }

    public func fetchItems(
        inPinboard pinboardID: String,
        contentType: ContentType? = nil,
        limit: Int = 100,
        offset: Int = 0
    ) throws -> [ClipItem] {
        try searchClips(query: "", contentType: contentType, pinboardID: pinboardID, limit: limit, offset: offset)
    }

    // MARK: - Deduplication Management

    private func storedKeyPolicy(_ db: Database) throws -> DeduplicationPolicy? {
        guard let data = try Data.fetchOne(db, sql: "SELECT policy FROM dedup_state") else { return nil }
        return try JSONDecoder().decode(DeduplicationPolicy.self, from: data)
    }

    // 只比较参与指纹计算的选项。规则标记和对应的全部键必须在同一事务中提交；
    // 将来指纹算法变更时，迁移中清空 dedup_state 即可触发一次全量重算。
    private func updateKeyPolicy(_ policy: DeduplicationPolicy, db: Database) throws -> Bool {
        let keyPolicy = policy.keyPolicy
        guard try storedKeyPolicy(db) != keyPolicy else { return false }
        try db.execute(
            sql: "INSERT OR REPLACE INTO dedup_state (id, policy) VALUES (1, ?)",
            arguments: [try JSONEncoder().encode(keyPolicy)]
        )
        return true
    }

    private typealias KeyUpdate = (id: String, key: String, metaJSON: String?)

    private func keyUpdates(db: Database, policy: DeduplicationPolicy, all: Bool) throws -> [KeyUpdate] {
        // 游标逐条处理大文本，扫描结束后只保留需要写回的指纹和补齐的图片元数据。
        var sql = "SELECT id, content_hash, content_type, plain_text, preview_meta_json, dedup_key FROM clip_items"
        if !all { sql += " WHERE dedup_key IS NULL OR dedup_key = ''" }
        let rows = try Row.fetchCursor(db, sql: sql)
        var updates: [KeyUpdate] = []
        while let row = try rows.next() {
            try Task.checkCancellation()
            let (key, metaJSON) = computeDedupKeyAndUpdatedMeta(for: row, db: db, policy: policy)
            if metaJSON != nil || (row["dedup_key"] as String?) != key {
                updates.append((row["id"], key, metaJSON))
            }
        }
        return updates
    }

    private func applyKeyUpdates(_ updates: [KeyUpdate], db: Database) throws {
        for (id, key, metaJSON) in updates {
            try Task.checkCancellation()
            if let metaJSON {
                try db.execute(sql: "UPDATE clip_items SET dedup_key = ?, preview_meta_json = ? WHERE id = ?",
                               arguments: [key, metaJSON, id])
            } else {
                try db.execute(sql: "UPDATE clip_items SET dedup_key = ? WHERE id = ?", arguments: [key, id])
            }
        }
    }

    public func rebuildDedupKeys(policy: DeduplicationPolicy) throws {
        try dedupLock.withLock { try refreshDedupKeys(policy: policy) }
    }

    private func refreshDedupKeys(policy: DeduplicationPolicy) throws {
        try Task.checkCancellation()
        // 两次都在连接池的同一写连接上取值。totalChangesCount 只统计本连接的写入，
        // data_version 只反映其他连接的提交，合起来才能识别计算期间发生的编辑或采集。
        func revision(_ db: Database) throws -> (Int, Int?) {
            (db.totalChangesCount, try Int.fetchOne(db, sql: "PRAGMA data_version"))
        }
        let before = try dbPool.writeWithoutTransaction(revision)
        let (changed, updates) = try dbPool.read { db in
            let changed = try storedKeyPolicy(db) != policy.keyPolicy
            return (changed, try keyUpdates(db: db, policy: policy, all: changed))
        }
        guard changed || !updates.isEmpty else { return }

        try dbPool.write { db in
            try Task.checkCancellation()
            // 通常只需在写锁内提交结果。快照过期时沿用事务内重算，避免覆盖新备注或漏掉新记录。
            let stale = try revision(db) != before
            let all = try updateKeyPolicy(policy, db: db)
            let current = stale ? try keyUpdates(db: db, policy: policy, all: all) : updates
            try applyKeyUpdates(current, db: db)
        }
    }

    public func scanDuplicates(policy: DeduplicationPolicy) throws -> DuplicateScanReport {
        // 刷新到读取分组之间不能切换规则，否则严格匹配也可能返回宽松匹配的结果。
        dedupLock.lock()
        defer { dedupLock.unlock() }
        try refreshDedupKeys(policy: policy)
        try Task.checkCancellation()
        return try dbPool.read { db in
            // 在同一读快照里统计总数、筛选重复指纹。普通单例无需加载正文或解码元数据。
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip_items") ?? 0
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM clip_items WHERE dedup_key IN (
                    SELECT dedup_key FROM clip_items GROUP BY dedup_key HAVING COUNT(*) > 1
                ) ORDER BY last_copied_at DESC, created_at DESC
                """)
            guard !rows.isEmpty else { return DuplicateScanReport(groups: [], scannedItemCount: count) }
            let pinnedIDs = Set(try String.fetchAll(db, sql: "SELECT DISTINCT item_id FROM pinboard_items"))

            var buckets: [String: [ClipItem]] = [:]
            var keyOrder: [String] = []

            for row in rows {
                try Task.checkCancellation()
                let item = Self.clipItem(from: row)
                let key: String = row["dedup_key"]

                if buckets[key] == nil {
                    keyOrder.append(key)
                    buckets[key] = [item]
                } else {
                    buckets[key]?.append(item)
                }
            }

            var groups: [DuplicateGroup] = []
            for key in keyOrder {
                guard let items = buckets[key], items.count >= 2 else { continue }
                let sorted = items.sorted { lhs, rhs in
                    if lhs.lastCopiedAt != rhs.lastCopiedAt {
                        return lhs.lastCopiedAt > rhs.lastCopiedAt
                    }
                    let lhsPinned = pinnedIDs.contains(lhs.id)
                    let rhsPinned = pinnedIDs.contains(rhs.id)
                    if lhsPinned != rhsPinned {
                        return lhsPinned
                    }
                    return DeduplicationFingerprint.formatRichnessScore(for: lhs.contentType)
                        > DeduplicationFingerprint.formatRichnessScore(for: rhs.contentType)
                }
                let primary = sorted[0]
                let duplicates = Array(sorted.dropFirst())
                let reclaimable = duplicates.reduce(Int64(0)) { $0 + $1.byteSize }
                groups.append(DuplicateGroup(
                    dedupKey: key,
                    primaryItem: primary,
                    duplicateItems: duplicates,
                    reclaimableBytes: reclaimable
                ))
            }

            groups.sort { lhs, rhs in
                if lhs.duplicateItems.count != rhs.duplicateItems.count {
                    return lhs.duplicateItems.count > rhs.duplicateItems.count
                }
                if lhs.reclaimableBytes != rhs.reclaimableBytes {
                    return lhs.reclaimableBytes > rhs.reclaimableBytes
                }
                return lhs.primaryItem.lastCopiedAt > rhs.primaryItem.lastCopiedAt
            }

            return DuplicateScanReport(groups: groups, scannedItemCount: count)
        }
    }

    public func mergeDuplicateGroups(
        _ groups: [DuplicateGroup],
        keepRicherFormat: Bool = true
    ) throws -> DuplicateCleanupReport {
        var mergedGroupCount = 0
        var removedItemCount = 0
        var preservedPinboardLinks = 0
        var reclaimedBytes: Int64 = 0

        try dbPool.write { db in
            for group in groups {
                guard !group.duplicateItems.isEmpty else { continue }

                // 扫描后可能改过内容或切换过去重规则。即使新旧文本归一化后相同，
                // 也不能按旧快照删除用户刚编辑的记录。检查与删除必须在同一写事务内。
                func unchangedRow(_ item: ClipItem) throws -> Row? {
                    try Row.fetchOne(db, sql: """
                        SELECT * FROM clip_items WHERE id = ? AND dedup_key = ? AND content_hash = ?
                        """, arguments: [item.id, group.dedupKey, item.contentHash])
                }
                guard let primaryRow = try unchangedRow(group.primaryItem) else { continue }

                var primary = Self.clipItem(from: primaryRow)
                var primaryMeta = primary.previewMeta
                var maxLastCopied = primary.lastCopiedAt
                var minCreated = primary.createdAt
                var mergedDuplicateCount = primary.duplicateCount
                var mergedOCRText = primary.ocrText
                var mergedTitle = primary.title
                var richerSourceID: String?
                var richerSourceType: ContentType = primary.contentType
                var richerSourceSize: Int64 = primary.byteSize

                var existingDuplicateIDs: [String] = []

                for dup in group.duplicateItems {
                    guard dup.id != primary.id, let dupRow = try unchangedRow(dup) else { continue }

                    let dupItem = Self.clipItem(from: dupRow)
                    existingDuplicateIDs.append(dupItem.id)
                    reclaimedBytes += dupItem.byteSize
                    maxLastCopied = max(maxLastCopied, dupItem.lastCopiedAt)
                    minCreated = min(minCreated, dupItem.createdAt)
                    mergedDuplicateCount += 1 + dupItem.duplicateCount

                    if (mergedOCRText == nil || mergedOCRText?.isEmpty == true),
                       let dupOCR = dupItem.ocrText, !dupOCR.isEmpty {
                        mergedOCRText = dupOCR
                    }

                    let dupMeta = dupItem.previewMeta
                    if primaryMeta.customTitle == nil, let dupCustomTitle = dupMeta.customTitle {
                        primaryMeta.customTitle = dupCustomTitle
                        mergedTitle = dupCustomTitle
                    }
                    if primaryMeta.linkTitle == nil, let dupLinkTitle = dupMeta.linkTitle {
                        primaryMeta.linkTitle = dupLinkTitle
                    }
                    if primaryMeta.linkThumbnailPath == nil, let dupThumb = dupMeta.linkThumbnailPath {
                        primaryMeta.linkThumbnailPath = dupThumb
                    }
                    if primaryMeta.linkFaviconPath == nil, let dupFavicon = dupMeta.linkFaviconPath {
                        primaryMeta.linkFaviconPath = dupFavicon
                    }
                    if primaryMeta.imagePixelHash == nil, let dupPx = dupMeta.imagePixelHash {
                        primaryMeta.imagePixelHash = dupPx
                    }

                    if keepRicherFormat,
                       DeduplicationFingerprint.formatRichnessScore(for: dupItem.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: richerSourceType) {
                        richerSourceID = dupItem.id
                        richerSourceType = dupItem.contentType
                        richerSourceSize = dupItem.byteSize
                    }

                    // Preserve all pinboard memberships on the primary item
                    let boardRows = try Row.fetchAll(
                        db,
                        sql: "SELECT pinboard_id, sort_order, pinned_at FROM pinboard_items WHERE item_id = ?",
                        arguments: [dupItem.id]
                    )
                    for bRow in boardRows {
                        try db.execute(
                            sql: """
                            INSERT OR IGNORE INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                            VALUES (?, ?, ?, ?)
                            """,
                            arguments: [bRow["pinboard_id"], primary.id, bRow["sort_order"], bRow["pinned_at"]]
                        )
                        if db.changesCount > 0 {
                            preservedPinboardLinks += 1
                        }
                    }
                }

                guard !existingDuplicateIDs.isEmpty else { continue }

                if let richerID = richerSourceID {
                    let richerReps = try Row.fetchAll(
                        db,
                        sql: "SELECT uti, inline_data, blob_hash, byte_size FROM clip_representations WHERE item_id = ?",
                        arguments: [richerID]
                    )
                    if !richerReps.isEmpty {
                        try db.execute(
                            sql: "DELETE FROM clip_representations WHERE item_id = ?",
                            arguments: [primary.id]
                        )
                        for repRow in richerReps {
                            try db.execute(
                                sql: """
                                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                                VALUES (?, ?, ?, ?, ?)
                                """,
                                arguments: [primary.id, repRow["uti"], repRow["inline_data"], repRow["blob_hash"], repRow["byte_size"]]
                            )
                        }
                        primary.contentType = richerSourceType
                        primary.byteSize = richerSourceSize
                    }
                }

                try db.execute(
                    sql: """
                    UPDATE clip_items
                    SET content_type = ?, title = ?, ocr_text = ?, preview_meta_json = ?,
                        byte_size = ?, created_at = ?, last_copied_at = ?,
                        duplicate_count = ?, dedup_key = ?
                    WHERE id = ?
                    """,
                    arguments: [
                        primary.contentType.rawValue,
                        mergedTitle,
                        mergedOCRText,
                        primaryMeta.toJSONString(),
                        primary.byteSize,
                        minCreated,
                        maxLastCopied,
                        mergedDuplicateCount,
                        group.dedupKey,
                        primary.id
                    ]
                )

                for dupID in existingDuplicateIDs {
                    try db.execute(sql: "DELETE FROM clip_items WHERE id = ?", arguments: [dupID])
                    removedItemCount += db.changesCount
                }

                mergedGroupCount += 1
            }
        }

        let (deletedBlobs, deletedThumbs) = try cleanupOrphanFiles()
        return DuplicateCleanupReport(
            mergedGroupCount: mergedGroupCount,
            removedItemCount: removedItemCount,
            preservedPinboardLinks: preservedPinboardLinks,
            deletedBlobCount: deletedBlobs,
            deletedThumbnailCount: deletedThumbs,
            reclaimedBytes: reclaimedBytes
        )
    }

    public func deduplicateHistory(policy: DeduplicationPolicy) throws -> DuplicateCleanupReport {
        let report = try scanDuplicates(policy: policy)
        return try mergeDuplicateGroups(report.groups, keepRicherFormat: policy.keepRicherFormatOnMerge)
    }

    public func deduplicationStats() throws -> DeduplicationStats {
        try dbPool.read { db in
            let totalHits = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(duplicate_count), 0) FROM clip_items"
            ) ?? 0
            let itemsWithDuplicates = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM clip_items WHERE duplicate_count > 0"
            ) ?? 0
            return DeduplicationStats(
                totalDeduplicatedHits: totalHits,
                itemsWithDuplicates: itemsWithDuplicates
            )
        }
    }

    private func computeDedupKeyAndUpdatedMeta(
        for row: Row,
        db: Database,
        policy: DeduplicationPolicy
    ) -> (String, String?) {
        let type = ContentType(rawValue: row["content_type"]) ?? .text
        var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
        var updatedMetaJSON: String?

        if type == .image,
           policy.deduplicateImagesByPixels,
           meta.imagePixelHash == nil {
            let placeholders = ClipboardImage.utis.map { _ in "?" }.joined(separator: ",")
            if let repRow = try? Row.fetchOne(
                db,
                sql: """
                    SELECT inline_data, blob_hash FROM clip_representations
                    WHERE item_id = ? AND uti IN (\(placeholders))
                    ORDER BY id ASC LIMIT 1
                    """,
                arguments: StatementArguments([row["id"] as String] + ClipboardImage.utis)
            ) {
                let inlineData: Data? = repRow["inline_data"]
                let blobHash: String? = repRow["blob_hash"]
                let rawData: Data? = inlineData ?? (blobHash.flatMap { try? blobStore.readBlob(hash: $0) })
                if let rawData, let pxHash = ImagePixelHasher.pixelHash(from: rawData) {
                    meta.imagePixelHash = pxHash
                    updatedMetaJSON = meta.toJSONString()
                }
            }
        }

        let key = DeduplicationFingerprint.computeKey(
            contentType: type,
            plainText: row["plain_text"],
            previewMeta: meta,
            filePaths: meta.filePaths,
            imagePixelHash: meta.imagePixelHash,
            fallbackHash: row["content_hash"],
            policy: policy
        )
        return (key, updatedMetaJSON)
    }

    // MARK: - Retention, Stats & Backup

    public func runGarbageCollection(
        policy: RetentionPolicy,
        now: TimeInterval = Date().timeIntervalSince1970
    ) throws -> GCReport {
        var totalDeletedItems = 0

        try dbPool.write { db in
            if let maxAgeDays = policy.maxAgeDays {
                let cutoff = now - TimeInterval(maxAgeDays) * 86_400
                try db.execute(
                    sql: """
                    DELETE FROM clip_items
                    WHERE last_copied_at < ?
                      AND id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                    """,
                    arguments: [cutoff]
                )
                totalDeletedItems += db.changesCount
            }

            if let maxStorageBytes = policy.maxStorageBytes, maxStorageBytes > 0 {
                // 按历史列表顺序累计各条目的原始内容大小。单条已超限的内容单独淘汰，
                // 不占用其他条目的容量和条数配额，避免一次大文件复制清空历史。
                try db.execute(
                    sql: """
                    WITH history AS (
                        SELECT id, byte_size,
                               SUM(byte_size) FILTER (WHERE byte_size <= :bytes) OVER (
                                   ORDER BY last_copied_at DESC, rowid
                               ) AS retained_bytes
                        FROM clip_items
                        WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                    )
                    DELETE FROM clip_items
                    WHERE id IN (
                        SELECT id FROM history WHERE byte_size > :bytes OR retained_bytes > :bytes
                    )
                    """,
                    arguments: ["bytes": maxStorageBytes]
                )
                totalDeletedItems += db.changesCount
            }

            if let maxItemCount = policy.maxItemCount, maxItemCount >= 0 {
                try db.execute(
                    sql: """
                    DELETE FROM clip_items
                    WHERE id IN (
                        SELECT id FROM clip_items
                        WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                        ORDER BY last_copied_at DESC, rowid
                        LIMIT -1 OFFSET ?
                    )
                    """,
                    arguments: [maxItemCount]
                )
                totalDeletedItems += db.changesCount
            }
        }

        let (deletedBlobs, deletedThumbs) = try cleanupOrphanFiles()
        return GCReport(
            deletedItemCount: totalDeletedItems,
            deletedBlobCount: deletedBlobs,
            deletedThumbnailCount: deletedThumbs
        )
    }

    public func storageStats() throws -> StorageStats {
        let (items, boards, references) = try dbPool.read { db in
            let items = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip_items") ?? 0
            let boards = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pinboards") ?? 0
            let references = try Row.fetchAll(db, sql: """
                SELECT DISTINCT blob_hash, uti FROM clip_representations WHERE blob_hash IS NOT NULL
                """)
            return (items, boards, references)
        }

        // 按实际格式归类，跨类别共享的文件仅在「其他」中统计一次。
        enum Kind { case image, text, richText, other }
        var kinds: [String: Kind] = [:]
        for row in references {
            let hash: String = row["blob_hash"]
            let uti: String = row["uti"]
            let kind: Kind = switch uti {
            case "public.html", "public.rtf": .richText
            case "public.utf8-plain-text", "public.url": .text
            default: ClipboardImage.utis.contains(uti) ? .image : .other
            }
            kinds[hash] = (kinds[hash] ?? kind) == kind ? kind : .other
        }

        // 按文件系统分配块计量，避免重复计算硬链接。历史清理仍按条目逻辑大小执行。
        var seen = Set<ino_t>()
        func allocated(_ url: URL) throws -> Int64 {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return 0 } // 统计期间 WAL 或媒体文件可能被清理
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG, seen.insert(info.st_ino).inserted else { return 0 }
            return info.st_blocks * 512
        }

        var stats = StorageStats(itemCount: items, pinboardCount: boards)
        stats.mainBytes = try allocated(databaseURL)
        stats.logBytes = try allocated(URL(fileURLWithPath: databaseURL.path + "-wal"))
            + allocated(URL(fileURLWithPath: databaseURL.path + "-shm"))
        let fm = FileManager.default
        for directory in [blobStore.thumbnailsDirectory, blobStore.blobsDirectory] {
            var failure: Error?
            guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [], errorHandler: { _, error in
                failure = error
                return false
            }) else { throw CocoaError(.fileReadUnknown) }
            for case let file as URL in files {
                try Task.checkCancellation()
                let bytes = try allocated(file)
                if directory == blobStore.thumbnailsDirectory {
                    stats.thumbnailsBytes += bytes
                    continue
                }
                let hash = file.deletingPathExtension().lastPathComponent
                switch kinds[hash] ?? .other {
                case .image: stats.imageBytes += bytes
                case .text: stats.textBytes += bytes
                case .richText: stats.richTextBytes += bytes
                case .other: stats.otherBytes += bytes
                }
            }
            if let failure { throw failure }
        }
        return stats
    }

    private static func validateBackupBlobs(in directory: URL, database: DatabaseQueue,
                                            action: BlobStore.BackupAction) throws -> [String] {
        let hashes = try database.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT blob_hash FROM clip_representations WHERE blob_hash IS NOT NULL")
        }
        let store = try BlobStore(baseDirectory: directory)
        for hash in hashes { try store.validateBlob(hash: hash, action: action) }
        return hashes
    }

    public func exportBackup(to zipURL: URL) throws {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ReclipBackup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // ZIP 内沿用旧文件名以兼容已有备份格式，快照只取自当前 Reclip 数据库。
        let snapshotDBURL = stagingDir.appendingPathComponent("clio.sqlite")
        // 快照引用的文件在复制完成前不能被删除；耗时的压缩只访问临时目录。
        try mediaLock.withLock {
            try dbPool.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM INTO ?", arguments: [snapshotDBURL.path])
            }
            if fm.fileExists(atPath: blobStore.blobsDirectory.path) {
                try fm.copyItem(at: blobStore.blobsDirectory, to: stagingDir.appendingPathComponent("Blobs"))
            }
            if fm.fileExists(atPath: blobStore.thumbnailsDirectory.path) {
                try fm.copyItem(at: blobStore.thumbnailsDirectory, to: stagingDir.appendingPathComponent("Thumbnails"))
            }
        }

        // 只校验快照，避免哈希计算阻塞新采集；原始文件不完整时不能替换旧备份。
        let snapshot = try DatabaseQueue(path: snapshotDBURL.path)
        _ = try Self.validateBackupBlobs(in: stagingDir, database: snapshot, action: .expandForExport)

        // 同目录压缩，成功后才替换旧备份。磁盘不足或 ditto 中断时只清理临时文件。
        let pendingZIP = zipURL.deletingLastPathComponent()
            .appendingPathComponent(".ReclipBackup-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: pendingZIP) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", stagingDir.path, pendingZIP.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "ClioBackup", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "压缩备份文件失败 (ditto exit \(proc.terminationStatus))"
            ])
        }
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: zipURL.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
            _ = try fm.replaceItemAt(zipURL, withItemAt: pendingZIP)
        } else {
            try fm.moveItem(at: pendingZIP, to: zipURL)
        }
    }

    public func importBackup(from zipURL: URL) throws -> BackupImportReport {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ReclipRestore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, stagingDir.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "ClioBackup", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "解压备份文件失败 (ditto exit \(proc.terminationStatus))"
            ])
        }

        let srcDBURL = stagingDir.appendingPathComponent("clio.sqlite")
        guard fm.fileExists(atPath: srcDBURL.path) else {
            throw NSError(domain: "ClioBackup", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "备份包中缺少剪贴板数据库"
            ])
        }

        let sourceQueue = try DatabaseQueue(path: srcDBURL.path)
        let hashes = try Self.validateBackupBlobs(in: stagingDir, database: sourceQueue, action: .compressForImport)
        let (srcItems, srcReps, srcBoards, srcBoardItems) = try sourceQueue.read { sdb in
            let items = try Row.fetchAll(sdb, sql: "SELECT * FROM clip_items")
            let reps = try Row.fetchAll(sdb, sql: "SELECT * FROM clip_representations")
            let boards = try Row.fetchAll(sdb, sql: "SELECT * FROM pinboards")
            let boardItems = try Row.fetchAll(sdb, sql: "SELECT * FROM pinboard_items")
            return (items, reps, boards, boardItems)
        }

        // 备份内所有引用校验通过后才接触本地数据，只合并快照实际引用的文件。
        mediaLock.lock()
        defer { mediaLock.unlock() }
        let source = try BlobStore(baseDirectory: stagingDir)
        for hash in hashes {
            let destination = blobStore.blobURL(for: hash)
            if fm.fileExists(atPath: destination.path) {
                try blobStore.validateBlob(hash: hash)
            } else {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source.blobURL(for: hash), to: destination)
            }
        }
        try Self.mergeDirectory(from: source.thumbnailsDirectory, to: blobStore.thumbnailsDirectory)

        var importedItems = 0
        var importedPinboards = 0

        try dbPool.write { db in
            // 关闭去重时，同内容的条目可以有不同标题、时间和看板。恢复只按 ID 合并。
            var sourceIDs = Set<String>()
            var insertedIDs = Set<String>()
            let hasDupCount = srcItems.first?.columnNames.contains("duplicate_count") ?? false

            for row in srcItems {
                let srcID: String = row["id"]
                let hash: String = row["content_hash"]
                sourceIDs.insert(srcID)
                let srcDupCount: Int = (hasDupCount ? (row["duplicate_count"] as Int?) : nil) ?? 0
                try db.execute(
                    sql: """
                    INSERT INTO clip_items (
                        id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                        source_bundle_id, source_app_name, preview_meta_json,
                        thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                    ) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO NOTHING
                    """,
                    arguments: [
                        srcID, hash, row["content_type"], row["title"], row["plain_text"], row["ocr_text"],
                        row["source_bundle_id"], row["source_app_name"], row["preview_meta_json"],
                        row["thumbnail_path"], row["byte_size"], row["created_at"], row["last_copied_at"], srcDupCount
                    ]
                )
                if db.changesCount > 0 {
                    insertedIDs.insert(srcID)
                    importedItems += 1
                }
            }

            for row in srcReps {
                let srcItemID: String = row["item_id"]
                // 同一备份再次导入时 ID 仍相等，但已有条目只需映射看板，不再追加格式数据。
                guard insertedIDs.contains(srcItemID) else { continue }
                try db.execute(
                    sql: """
                    INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [srcItemID, row["uti"], row["inline_data"], row["blob_hash"], row["byte_size"]]
                )
            }

            // 备份可能使用不同的去重规则；等原始格式就位后再按本库规则补齐指纹。
            if !insertedIDs.isEmpty {
                let updates = try keyUpdates(db: db, policy: storedKeyPolicy(db) ?? .default, all: false)
                try applyKeyUpdates(updates, db: db)
            }

            for row in srcBoards {
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO pinboards (id, name, color_hex, sort_order, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [row["id"], row["name"], row["color_hex"], row["sort_order"], row["created_at"]]
                )
                if db.changesCount > 0 {
                    importedPinboards += 1
                }
            }

            for row in srcBoardItems {
                let boardID: String = row["pinboard_id"]
                let srcItemID: String = row["item_id"]
                guard sourceIDs.contains(srcItemID) else { continue }
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [boardID, srcItemID, row["sort_order"], row["pinned_at"]]
                )
            }
        }

        return BackupImportReport(importedItems: importedItems, importedPinboards: importedPinboards)
    }

    private func cleanupOrphanFiles() throws -> (blobs: Int, thumbnails: Int) {
        mediaLock.lock()
        defer { mediaLock.unlock() }
        let (referencedBlobs, referencedThumbs) = try dbPool.read { db -> (Set<String>, Set<String>) in
            let blobs = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT blob_hash FROM clip_representations WHERE blob_hash IS NOT NULL"
            )
            var thumbs = Set(try String.fetchAll(
                db,
                sql: "SELECT DISTINCT thumbnail_path FROM clip_items WHERE thumbnail_path IS NOT NULL"
            ))
            // 合并后的卡片也可能引用链接图片，不能只按当前内容类型过滤。
            let links = try Row.fetchAll(db, sql: """
                SELECT json_extract(preview_meta_json, '$.linkThumbnailPath') AS thumb,
                       json_extract(preview_meta_json, '$.linkFaviconPath') AS icon
                FROM clip_items WHERE CASE WHEN json_valid(preview_meta_json)
                    THEN thumb IS NOT NULL OR icon IS NOT NULL END
                """)
            for row in links {
                if let path: String = row["thumb"] { thumbs.insert(path) }
                if let path: String = row["icon"] { thumbs.insert(path) }
            }
            return (Set(blobs), thumbs)
        }

        let deletedBlobs = try blobStore.deleteBlobs(excluding: referencedBlobs)
        let deletedThumbs = try blobStore.deleteThumbnails(excluding: referencedThumbs)
        return (deletedBlobs, deletedThumbs)
    }

    private static func mergeDirectory(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let resolvedSource = source.resolvingSymlinksInPath()
        let resolvedDest = destination.resolvingSymlinksInPath()
        try fm.createDirectory(at: resolvedDest, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(at: resolvedSource, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let prefix = resolvedSource.path.hasSuffix("/") ? resolvedSource.path : resolvedSource.path + "/"
        for case let srcURL as URL in enumerator {
            let resolvedSrc = srcURL.resolvingSymlinksInPath()
            guard resolvedSrc.path.hasPrefix(prefix) else { continue }
            let relPath = String(resolvedSrc.path.dropFirst(prefix.count))
            let dstURL = resolvedDest.appendingPathComponent(relPath)
            let isDir = (try? resolvedSrc.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
            } else if !fm.fileExists(atPath: dstURL.path) {
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: resolvedSrc, to: dstURL)
            }
        }
    }

    private static func clipItem(from row: Row) -> ClipItem {
        let typeRaw: String = row["content_type"]
        return ClipItem(
            id: row["id"],
            contentHash: row["content_hash"],
            contentType: ContentType(rawValue: typeRaw) ?? .text,
            title: row["title"],
            plainText: row["plain_text"],
            ocrText: row["ocr_text"],
            sourceBundleID: row["source_bundle_id"],
            sourceAppName: row["source_app_name"],
            previewMetaJSON: row["preview_meta_json"],
            thumbnailPath: row["thumbnail_path"],
            byteSize: row["byte_size"],
            createdAt: row["created_at"],
            lastCopiedAt: row["last_copied_at"],
            duplicateCount: (row["duplicate_count"] as Int?) ?? 0
        )
    }
}
