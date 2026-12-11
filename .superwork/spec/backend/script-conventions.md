# 构建与测试脚本

- `./scripts/run-tests.sh` 以 `swift run ClioTestRunner` 运行命令行测试，存储用例使用临时目录。[测试脚本](../../../scripts/run-tests.sh) · [测试入口](../../../Sources/ClioTestRunner/main.swift)
- `./scripts/bundle-app.sh --release` 生成 `build/Clio.app` 并验证签名。涉及菜单栏模式、最低系统版本或辅助功能授权的改动时，核对脚本生成的 Info.plist、`com.clio.app` 标识和签名方式。[打包脚本](../../../scripts/bundle-app.sh)
