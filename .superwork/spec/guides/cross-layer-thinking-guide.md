# 跨层契约

- `PasteboardMonitor` 在隐私过滤通过后读取剪贴板表示。分类结果经 `NewClipPayload` 交给 `ClipStorageProtocol`，新入库的图片和链接分别进入 OCR 和链接元数据任务。[采集流程](../../../Sources/ClipCapture/PasteboardMonitor.swift) · [服务协议](../../../Sources/ClipCore/Protocols/ServiceProtocols.swift)
- 采集、OCR 和链接任务完成后，由 `DependencyContainer` 切回主 actor 刷新可见卡片台。修改回调时，核对面板隐藏期间、异步更新完成后和面板再次打开时的状态。[依赖装配](../../../Sources/ReclipApp/DependencyContainer.swift)
- `PasteExecutor` 写入剪贴板后通知采集器跳过应用自身的变更。自动粘贴需要辅助功能权限，权限缺失时保留已复制的内容。[粘贴执行器](../../../Sources/ClipCapture/PasteExecutor.swift)
