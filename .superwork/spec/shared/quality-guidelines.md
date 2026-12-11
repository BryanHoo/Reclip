# 共享契约与回归测试

- 修改持久化模型时，检查旧预览元数据和 `UserDefaults` 设置的解码，保留旧数据需要的默认值和回归覆盖。[剪贴板模型](../../../Sources/ClipCore/Models/ClipItem.swift) · [设置](../../../Sources/ClipCore/Models/Settings.swift)
- 修改快捷键、去重、采集隐私或存储行为时，先查看 `ReclipTestRunner` 的现有用例，再按受影响的入口补齐回归覆盖。`ReclipTests` 另有采集和存储的 Swift Testing 用例。[命令行测试入口](../../../Sources/ReclipTestRunner/main.swift) · [ReclipTests](../../../Tests/ReclipTests)
