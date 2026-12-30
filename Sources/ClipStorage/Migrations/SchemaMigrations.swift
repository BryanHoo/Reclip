import Foundation
import GRDB

enum SchemaMigrations {
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.execute(sql: """
                CREATE TABLE clip_items (
                    id TEXT PRIMARY KEY NOT NULL,
                    content_hash TEXT NOT NULL UNIQUE,
                    content_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    plain_text TEXT,
                    ocr_text TEXT,
                    source_bundle_id TEXT,
                    source_app_name TEXT,
                    preview_meta_json TEXT,
                    thumbnail_path TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    last_copied_at REAL NOT NULL
                );
                CREATE INDEX idx_clip_items_last_copied_at ON clip_items(last_copied_at DESC);
                CREATE INDEX idx_clip_items_content_type ON clip_items(content_type);

                CREATE TABLE clip_representations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    item_id TEXT NOT NULL REFERENCES clip_items(id) ON DELETE CASCADE,
                    uti TEXT NOT NULL,
                    inline_data BLOB,
                    blob_hash TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_clip_reps_item_id ON clip_representations(item_id);
                CREATE INDEX idx_clip_reps_blob_hash ON clip_representations(blob_hash);

                CREATE TABLE pinboards (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    color_hex TEXT NOT NULL,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL
                );

                CREATE TABLE pinboard_items (
                    pinboard_id TEXT NOT NULL REFERENCES pinboards(id) ON DELETE CASCADE,
                    item_id TEXT NOT NULL REFERENCES clip_items(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    pinned_at REAL NOT NULL,
                    PRIMARY KEY (pinboard_id, item_id)
                );
                CREATE INDEX idx_pinboard_items_item_id ON pinboard_items(item_id);

                CREATE VIRTUAL TABLE clip_items_fts USING fts5(
                    title,
                    plain_text,
                    ocr_text,
                    source_app_name,
                    content='clip_items',
                    content_rowid='rowid',
                    tokenize='trigram'
                );

                CREATE TRIGGER clip_items_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                CREATE TRIGGER clip_items_ad AFTER DELETE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                END;

                CREATE TRIGGER clip_items_au AFTER UPDATE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;
                """)
        }

        migrator.registerMigration("v2_deduplication_management", foreignKeyChecks: .deferred) { db in
            try db.execute(sql: """
                DROP TRIGGER IF EXISTS clip_items_ai;
                DROP TRIGGER IF EXISTS clip_items_ad;
                DROP TRIGGER IF EXISTS clip_items_au;

                CREATE TABLE clip_items_new (
                    id TEXT PRIMARY KEY NOT NULL,
                    content_hash TEXT NOT NULL,
                    dedup_key TEXT,
                    content_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    plain_text TEXT,
                    ocr_text TEXT,
                    source_bundle_id TEXT,
                    source_app_name TEXT,
                    preview_meta_json TEXT,
                    thumbnail_path TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    last_copied_at REAL NOT NULL,
                    duplicate_count INTEGER NOT NULL DEFAULT 0
                );

                INSERT INTO clip_items_new (
                    id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                )
                SELECT
                    id, content_hash, content_hash, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, 0
                FROM clip_items;

                DROP TABLE clip_items;
                ALTER TABLE clip_items_new RENAME TO clip_items;

                CREATE INDEX idx_clip_items_last_copied_at ON clip_items(last_copied_at DESC);
                CREATE INDEX idx_clip_items_content_type ON clip_items(content_type);
                CREATE INDEX idx_clip_items_content_hash ON clip_items(content_hash);
                CREATE INDEX idx_clip_items_dedup_key ON clip_items(dedup_key);

                CREATE TRIGGER clip_items_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                CREATE TRIGGER clip_items_ad AFTER DELETE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                END;

                CREATE TRIGGER clip_items_au AFTER UPDATE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                INSERT INTO clip_items_fts(clip_items_fts) VALUES('rebuild');
                """)
        }

        migrator.registerMigration("v3_incremental_indexing") { db in
            // 保留已有全文索引；置顶、去重等操作不应重写未变化的搜索内容。
            try db.execute(sql: """
                DROP TRIGGER clip_items_au;
                CREATE TRIGGER clip_items_au
                AFTER UPDATE OF title, plain_text, ocr_text, source_app_name ON clip_items
                WHEN old.title IS NOT new.title OR old.plain_text IS NOT new.plain_text
                  OR old.ocr_text IS NOT new.ocr_text OR old.source_app_name IS NOT new.source_app_name
                BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                CREATE TABLE dedup_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    policy BLOB NOT NULL
                );
                """)
        }

        migrator.registerMigration("v4_source_filter") { db in
            try db.execute(sql: "CREATE INDEX idx_clip_items_source_time ON clip_items(source_app_name, last_copied_at DESC)")
        }

        migrator.registerMigration("v5_consistent_fallback_keys") { db in
            // 旧采集路径对无文本或无像素指纹的内容使用原始字节，重建则使用内容哈希。
            // 仅标记可能走过该回退路径的记录，由启动时的增量刷新统一补齐。
            try db.execute(sql: """
                UPDATE clip_items SET dedup_key = NULL
                WHERE content_type = 'image' OR (plain_text IS NULL AND content_type != 'file')
                """)
        }

        migrator.registerMigration("v6_pinyin_search") { db in
            try db.execute(sql: """
                CREATE TABLE clip_pinyin (
                    item_id TEXT PRIMARY KEY REFERENCES clip_items(id) ON DELETE CASCADE,
                    keys TEXT NOT NULL
                ) WITHOUT ROWID;

                INSERT INTO clip_pinyin
                    SELECT id, reclip_pinyin(title, plain_text, ocr_text, source_app_name) FROM clip_items;

                CREATE TRIGGER clip_pinyin_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_pinyin VALUES (
                        new.id, reclip_pinyin(new.title, new.plain_text, new.ocr_text, new.source_app_name)
                    );
                END;

                CREATE TRIGGER clip_pinyin_au AFTER UPDATE OF title, plain_text, ocr_text, source_app_name ON clip_items
                WHEN old.title IS NOT new.title OR old.plain_text IS NOT new.plain_text
                  OR old.ocr_text IS NOT new.ocr_text OR old.source_app_name IS NOT new.source_app_name
                BEGIN
                    UPDATE clip_pinyin SET keys = reclip_pinyin(new.title, new.plain_text, new.ocr_text, new.source_app_name)
                    WHERE item_id = new.id;
                END;
                """)
        }

        migrator.registerMigration("v7_shelf_previews") { db in
            // SQLite 读取大段正文之后的列也可能遍历溢出页。单独保存卡片需要的短文本和后续字段，
            // 与原记录在同一事务内更新。备份恢复只导入原记录，由触发器生成本机预览。
            let textPreview = """
                substr(plain_text, 1, 2048),
                CASE WHEN content_type IN ('text', 'code', 'rtf', 'html')
                    AND CASE WHEN json_valid(preview_meta_json)
                             THEN json_extract(preview_meta_json, '$.charCount') END IS NULL
                    THEN reclip_char_count(plain_text) END
                """
            let insertPreview = """
                INSERT INTO clip_shelf
                    SELECT id, \(textPreview), coalesce(ocr_text > '', 0),
                           source_bundle_id, source_app_name, preview_meta_json, thumbnail_path,
                           byte_size, created_at, last_copied_at, duplicate_count FROM clip_items
                """
            try db.execute(sql: """
                CREATE TABLE clip_shelf (
                    id TEXT PRIMARY KEY NOT NULL REFERENCES clip_items(id) ON DELETE CASCADE,
                    plain_text TEXT, legacy_count INTEGER, has_ocr INTEGER NOT NULL,
                    source_bundle_id TEXT, source_app_name TEXT, preview_meta_json TEXT,
                    thumbnail_path TEXT, byte_size INTEGER, created_at REAL,
                    last_copied_at REAL, duplicate_count INTEGER
                );
                \(insertPreview);

                CREATE TRIGGER clip_shelf_ai AFTER INSERT ON clip_items BEGIN
                    \(insertPreview) WHERE rowid = new.rowid;
                END;

                CREATE TRIGGER clip_shelf_text AFTER UPDATE OF plain_text ON clip_items BEGIN
                    UPDATE clip_shelf SET (plain_text, legacy_count) =
                        (SELECT \(textPreview) FROM clip_items WHERE rowid = new.rowid)
                    WHERE id = new.id;
                END;

                CREATE TRIGGER clip_shelf_ocr AFTER UPDATE OF ocr_text ON clip_items BEGIN
                    UPDATE clip_shelf SET has_ocr = coalesce(new.ocr_text > '', 0) WHERE id = new.id;
                END;

                CREATE TRIGGER clip_shelf_meta AFTER UPDATE OF source_bundle_id, source_app_name,
                    preview_meta_json, thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                ON clip_items BEGIN
                    UPDATE clip_shelf SET source_bundle_id = new.source_bundle_id, source_app_name = new.source_app_name,
                        preview_meta_json = new.preview_meta_json, thumbnail_path = new.thumbnail_path,
                        byte_size = new.byte_size, created_at = new.created_at,
                        last_copied_at = new.last_copied_at, duplicate_count = new.duplicate_count
                    WHERE id = new.id;
                END;

                DROP INDEX idx_clip_items_content_type;
                CREATE INDEX idx_clip_items_type_time ON clip_items(content_type, last_copied_at DESC);
                CREATE INDEX idx_pinboard_items_order ON pinboard_items(pinboard_id, sort_order, pinned_at DESC, item_id);
                """)
        }

        migrator.registerMigration("v8_sparse_indexes") { db in
            // 拼音查询只接受非空字母串。空键永远不会命中，无需让每次英文搜索遍历这些行。
            // 编辑和 OCR 都可能让键从空变为非空或反向变化，必须同时维护插入和移除。
            let insertPinyin = """
                INSERT INTO clip_pinyin(item_id, keys)
                    SELECT new.id, keys FROM (
                        SELECT reclip_pinyin(new.title, new.plain_text, new.ocr_text, new.source_app_name) AS keys
                    ) WHERE keys <> '';
                """
            try db.execute(sql: """
                DELETE FROM clip_pinyin WHERE keys = '';
                DROP TRIGGER clip_pinyin_ai;
                DROP TRIGGER clip_pinyin_au;
                CREATE TRIGGER clip_pinyin_ai AFTER INSERT ON clip_items BEGIN
                    \(insertPinyin)
                END;
                CREATE TRIGGER clip_pinyin_au AFTER UPDATE OF title, plain_text, ocr_text, source_app_name ON clip_items
                WHEN old.title IS NOT new.title OR old.plain_text IS NOT new.plain_text
                  OR old.ocr_text IS NOT new.ocr_text OR old.source_app_name IS NOT new.source_app_name
                BEGIN
                    DELETE FROM clip_pinyin WHERE item_id = old.id;
                    \(insertPinyin)
                END;
                """)

            // 仅索引实际存在的引用。单条删除和周期清理查询同一视图，避免逐条解析整库的预览 JSON。
            // 旧库可能含无法解析的元数据，沿用旧查询的 json_valid 保护。
            let paths = [
                "thumbnail_path",
                "CASE WHEN json_valid(preview_meta_json) THEN json_extract(preview_meta_json, '$.linkThumbnailPath') END",
                "CASE WHEN json_valid(preview_meta_json) THEN json_extract(preview_meta_json, '$.linkFaviconPath') END"
            ]
            var queries: [String] = []
            for (index, path) in paths.enumerated() {
                try db.execute(sql: "CREATE INDEX idx_clip_path_\(index) ON clip_items(\(path)) WHERE \(path) IS NOT NULL")
                queries.append("SELECT \(path) FROM clip_items WHERE \(path) IS NOT NULL")
            }
            try db.execute(sql: """
                CREATE VIEW clip_thumbnail_paths(path) AS \(queries.joined(separator: " UNION ALL "));
                CREATE INDEX idx_clip_duplicates ON clip_items(duplicate_count) WHERE duplicate_count <> 0;
                """)
        }

        return migrator
    }
}
