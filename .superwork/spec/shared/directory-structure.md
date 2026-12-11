# 共享层目录与依赖

- `Sources/ClipCore/Models` 保存 `ClipItem`、`PreviewMetadata`、设置、去重策略及 `ShelfKeyRouter`。[模型目录](../../../Sources/ClipCore/Models)
- `Sources/ClipCore/Protocols` 定义存储和后台任务的服务协议。由 `ReclipApp` 的 `DependencyContainer` 组装具体实现，`ClipCore` 保持无内部 target 依赖。[服务协议](../../../Sources/ClipCore/Protocols/ServiceProtocols.swift) · [依赖装配](../../../Sources/ReclipApp/DependencyContainer.swift)
