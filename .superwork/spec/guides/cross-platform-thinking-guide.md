# macOS 与工具链兼容

- 以 `Package.swift` 声明的 macOS 14 为运行下限。修改玻璃材质时，维护 `GlassSurfaceView` 的 macOS 26 API 分支和较早版本的 `NSVisualEffectView` 回退。[包清单](../../../Package.swift) · [材质实现](../../../Sources/ClipUI/Panel/GlassSurfaceView.swift)
- 保持 `./scripts/run-tests.sh` 的命令行工具测试路径。手动验证依赖应用包或签名的行为时，用 `./scripts/bundle-app.sh --debug` 生成 `build/Reclip.app`。[测试脚本](../../../scripts/run-tests.sh) · [打包脚本](../../../scripts/bundle-app.sh)
