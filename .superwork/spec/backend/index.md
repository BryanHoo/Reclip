# 本地服务与持久化

- `ClipCapture` 负责剪贴板轮询、隐私过滤、内容分类和回贴。[采集目录](../../../Sources/ClipCapture)
- `ClipStorage` 通过 GRDB 管理 SQLite、FTS5、备份和看板关系，通过 `BlobStore` 管理外置内容。[持久化契约](database-guidelines.md)
- `ClipEnrichment` 在后台执行 Vision OCR 和链接预览。OCR 在本机执行，链接元数据通过网络获取，网络失败时保留原始域名预览。[OCR 实现](../../../Sources/ClipEnrichment/VisionOCRWorker.swift) · [链接元数据实现](../../../Sources/ClipEnrichment/LinkMetadataWorker.swift)
- [构建与测试脚本](script-conventions.md)
