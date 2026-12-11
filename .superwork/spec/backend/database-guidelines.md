# 持久化契约

- 为兼容此前的历史与备份，默认数据目录沿用 `Library/Application Support/Clio`。`DatabaseManager` 管理 `clio.sqlite`、WAL 和外键，单个剪贴板表示超过 64 KiB 时保存到 `BlobStore`。[数据库实现](../../../Sources/ClipStorage/DatabaseManager.swift) · [BlobStore](../../../Sources/ClipStorage/BlobStore.swift)
- 结构变更通过 `SchemaMigrations` 追加迁移，并用临时数据库验证旧记录升级。修改搜索时覆盖全文检索、短词回退和 OCR 索引。[迁移](../../../Sources/ClipStorage/Migrations/SchemaMigrations.swift) · [存储测试](../../../Tests/ReclipTests/ClipStorageTests.swift)
- 修改清理或备份时，验证看板中的记录仍受清理保护、孤立文件正确回收，以及 ZIP 导入保留已有记录和看板关联。[清理与备份实现](../../../Sources/ClipStorage/DatabaseManager.swift) · [命令行测试入口](../../../Sources/ReclipTestRunner/main.swift)
