# 常见问题

[返回首页](../README.md) · [模型配置](configuration.md) · [报告问题](../CONTRIBUTING.md)

## 构建时找不到 Cargo 或 duplix_core

先用 `cargo --version` 和 `rustc --version` 确认稳定版 Rust 工具链可用。若 Swift 链接时报 `library not found for -lduplix_core`，在项目根目录运行 `./scripts/build-rust.sh` 后再执行 SwiftPM 命令。跨架构打包请检查[所需的 Rust 目标](development.md)。

## 构建时找不到 Swift 或 macOS SDK

在含有 `Package.swift` 的目录运行：

```sh
xcode-select -p
swift --version
xcodebuild -version
```

检查是否选中了带有 Swift 6 工具链的 Xcode。在 Xcode 设置中的 Locations 页面可以选择 Command Line Tools。若提示脚本没有执行权限，检查解压工具是否保留了权限。可在确认源码可信后运行 `chmod +x build.sh scripts/build-rust.sh scripts/lint.sh Tests/Interaction/run.sh Tests/Live/run.sh`。

## 应用启动了，找不到窗口

Duplix 在菜单栏运行。点菜单栏图标选择「显示 / 隐藏 Duplix」，或按 `Control + Option + D`。如果只有快捷键无效，检查是否被其他应用占用。

## 提示检测到另一个 Duplix 实例

同时运行安装版和本地构建版时，Duplix 会阻止保存、回退配置和清除密钥。等任务结束后，从旧版菜单中选择「退出 Duplix」，保留正在编辑的窗口并重试。只隐藏面板无法解除冲突，无需清除密钥。

## 已授权但仍提示缺少权限

1. 确认给正在运行的 Duplix 授权。若运行命令行交互探针，需检查启动它的终端应用。
2. 完全退出 Duplix，重新打开同一路径下的应用。隐藏面板不会退出进程。
3. 重新构建或更换签名后仍失败，可在系统隐私设置中移除过期的 Duplix 条目，再添加当前应用并重启。

## 连接成功却不能完成任务

- 「测试连接」只验证文字往返。先用首页的虚构通知试一次，确认屏幕录制和辅助功能已授权，再核对模型是否接受截图和工具调用。
- 遇到密钥错误，重新选择服务、模型和地域后填写密钥。Qwen 还需核对业务空间。切换配置后可能无法沿用原密钥。
- 看见超时提示时，检查网络、代理及服务状态。任务因画面无变化或重复循环停止时，先确认上次操作是否已生效，再把任务拆成一步重试，避免重复提交。
- 若模型未读到网页文字，确认目标窗口位于前台，页面已加载。部分应用不会提供完整的无障碍信息。

## 麦克风按钮不见了

选择实时模型，清空输入条中的文字，再检查麦克风权限。OpenAI Responses、OpenAI 兼容和 DeepSeek 在 Duplix 中仅接受文字指令。实时模型执行期间可点麦克风录制补充要求，结束录音后在下一步生效。

## 如何提供排查信息

记录 macOS 版本、芯片架构、Duplix 版本或提交号、模型 ID 和脱敏后的错误提示。用虚构通知复现问题。请勿提交 API Key、完整终端日志或运行历史。
