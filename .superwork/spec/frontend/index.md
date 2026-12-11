# macOS 界面与应用入口

- `ReclipApp/main.swift` 启动 AppKit 应用。`AppDelegate` 管理应用生命周期和标准编辑菜单，`DependencyContainer` 装配并启动服务。[应用入口](../../../Sources/ReclipApp/main.swift) · [应用代理](../../../Sources/ReclipApp/AppDelegate.swift) · [依赖装配](../../../Sources/ReclipApp/DependencyContainer.swift)
- `ClipUI` 按 `Shelf`、`Panel`、`Settings`、`MenuBar`、`HotKey` 和 `Preview` 划分。设置窗口由 AppKit 控制器承载 SwiftUI。[界面目录](../../../Sources/ClipUI) · [设置窗口控制器](../../../Sources/ClipUI/Settings/SettingsWindowController.swift)
- 卡片选择、搜索焦点和看板切换由 `ShelfWindowController` 管理。应用设置经 `SettingsStore` 持久化，由 `DependencyContainer` 将变更传给服务。更新窗口和视图的服务回调切回主 actor。[卡片台控制器](../../../Sources/ClipUI/Shelf/ShelfWindowController.swift) · [设置存储](../../../Sources/ClipCore/Models/SettingsStore.swift)
- [界面验证清单](quality-guidelines.md)
