# 复用 Reclip 的现有实现

- 支持新的剪贴板内容时，从 `ContentClassifier` 和 `ContentType` 查起，核对卡片预览、原格式回贴和纯文本回贴使用的数据表示。[分类器](../../../Sources/ClipCapture/ContentClassifier.swift) · [内容类型](../../../Sources/ClipCore/Models/ContentType.swift) · [粘贴执行器](../../../Sources/ClipCapture/PasteExecutor.swift)
- 更改去重口径时，复用 `DeduplicationFingerprint`，核对实时采集、重新计算去重键和重复扫描采用的策略。[去重模型](../../../Sources/ClipCore/Models/Deduplication.swift) · [存储实现](../../../Sources/ClipStorage/DatabaseManager.swift)
- 更改快捷键时，在 `ShelfKeyRouter` 表达决策，由 `ShelfWindowController` 收集事件上下文并执行动作。[键盘路由](../../../Sources/ClipCore/Models/ShelfKeyRouter.swift) · [卡片台控制器](../../../Sources/ClipUI/Shelf/ShelfWindowController.swift)
