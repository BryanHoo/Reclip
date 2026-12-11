# Reclip 工程规范

Reclip 是一个 SwiftPM 包，使用 Swift 6 工具链，最低运行版本为 macOS 14。[Package.swift](../../../Package.swift)

| 范围 | Swift target | 规范 |
| --- | --- | --- |
| macOS 界面与应用装配 | `ReclipApp`、`ClipUI` | [界面](../frontend/index.md) |
| 本地剪贴板服务与存储 | `ClipCapture`、`ClipStorage`、`ClipEnrichment` | [本地服务](../backend/index.md) |
| 共享模型、服务协议与键盘路由 | `ClipCore` | [共享层](../shared/index.md) |

## 修改前检查

- 按受影响的 target 阅读上表对应规范。Superwork 将 Swift 源码路径归到共享层时，仍按上表定位实际边界。
- 修改采集、搜索、回贴或设置联动时，核对实际调用链和回归用例。[跨层契约](cross-layer-thinking-guide.md)
- 修改分类、去重或快捷键时，先定位现有实现和调用者。[复用指南](code-reuse-thinking-guide.md)
- 修改系统交互或打包时，核对最低系统版本与回退路径。[平台兼容](cross-platform-thinking-guide.md)

## 验证入口

- `./scripts/run-tests.sh` 运行 `ReclipTestRunner`。[测试脚本](../../../scripts/run-tests.sh)
- `swift build --product Reclip` 编译应用可执行产品。[产品定义](../../../Package.swift)
