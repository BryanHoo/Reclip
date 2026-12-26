# 构建与测试脚本

- `./scripts/run-tests.sh` 以 `swift run ReclipTestRunner` 运行命令行测试，存储用例使用临时目录。[测试脚本](../../../scripts/run-tests.sh) · [测试入口](../../../Sources/ReclipTestRunner/main.swift)
- `./scripts/bundle-app.sh --release` 生成 `build/Reclip.app` 并验证签名。涉及菜单栏模式、最低系统版本或辅助功能授权的改动时，核对脚本生成的 Info.plist、`com.reclip.app` 标识和签名方式。[打包脚本](../../../scripts/bundle-app.sh)
- GitHub Actions 在 Apple Silicon 运行器上打包，使用与 Codexly 同名的六项 Apple Secrets 完成 Developer ID 签名、公证和票据校验。手动运行时将 `tag` 留空，DMG 会上传为 Actions 产物。正式发布时使用与 `CFBundleShortVersionString` 匹配的版本标签，DMG 会上传到 GitHub Release。[发布工作流](../../../.github/workflows/release.yml)
