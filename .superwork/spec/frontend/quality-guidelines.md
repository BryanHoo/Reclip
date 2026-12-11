# 界面验证清单

- 用全局快捷键在其他应用前呼出卡片台，检查方向键、搜索聚焦和中文输入法组合输入。按 `Esc` 依次验证 Quick Look、搜索和面板的退出顺序。[键盘路由](../../../Sources/ClipCore/Models/ShelfKeyRouter.swift)
- 对粘贴相关改动，核对原格式、纯文本、仅复制以及缺少辅助功能权限时的可见结果，并确认目标应用正确恢复焦点。[粘贴执行器](../../../Sources/ClipCapture/PasteExecutor.swift)
- 对面板或设置相关改动，检查键盘可达性、VoiceOver 标签和焦点。对显示相关改动，验证屏幕共享隐藏开关与系统版本对应的材质回退。[面板控制器](../../../Sources/ClipUI/Shelf/ShelfWindowController.swift) · [材质实现](../../../Sources/ClipUI/Panel/GlassSurfaceView.swift)
