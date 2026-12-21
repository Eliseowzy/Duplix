# 架构与源码导航

[返回首页](../README.md) · [开发与测试](development.md)

[Package.swift](../Package.swift) 定义了两个主要目标。Duplix 负责应用界面、系统交互和网络连接，当前版本使用 macOS 的 AppKit 和 SwiftUI 构建界面。DuplixCore 负责模型协议、动作解析、无障碍数据处理和输入冲突判断。

## 一次任务如何执行

```mermaid
flowchart LR
    A[悬浮输入条] --> B[Assistant]
    B -->|检查配置与授权| C[Operator]
    C -->|获取画面和上下文| D[Screen + Accessibility]
    D --> C
    C <-->|指令、观察结果与工具调用| E[Conversation]
    C -->|校验并执行动作| F[Desktop]
    F -->|操作回执| C
    C -->|完成或提问| B
    B --> A
```

1. [应用入口](../Sources/Duplix/main.swift)启动 [Host](../Sources/Duplix/AppHost.swift)，绑定菜单栏、悬浮条、全局快捷键和输入监听。[Assistant](../Sources/Duplix/Assistant.swift) 管理授权、语音和任务生命周期。新任务开始前会等待上一次任务完成清理。
2. [Screen](../Sources/Duplix/Screen.swift) 截取当前显示器并编码为 JPEG。Qwen 从最长边 1280 像素开始尝试，其他服务从 1600 开始，必要时缩小。[Accessibility](../Sources/Duplix/Accessibility.swift) 采集前台窗口及控件信息。针对特定 Chromium 浏览器和 Electron 应用，Duplix 会尝试临时启用 `AXEnhancedUserInterface` 或 `AXManualAccessibility`，在任务结束或异常退出后重启时尝试恢复。
3. [Operator](../Sources/Duplix/Operator.swift) 把指令和观察结果交给 [Conversation](../Sources/Duplix/Transport.swift)。实时服务走 WebSocket，DeepSeek 使用按轮发送的 HTTP 请求。编码和事件解析见 [Wire](../Sources/DuplixCore/Realtime.swift)。
4. 模型从[工具定义](../Sources/Duplix/OperatorTools.swift)中选择动作。[Desktop](../Sources/Duplix/Desktop.swift) 执行前会检查目标，按编号输入时还会确认键盘焦点。执行后通过 `ActionReceipt` 返回结果与实际位置。遇到 `ask_user` 时跳过本批其余动作，带着用户答复和新画面继续。
5. 开启历史后，[RunRecorder](../Sources/Duplix/History.swift) 会记录步骤与截图。写入、导出和清理由同一串行队列处理。任务结束后释放按键和鼠标，清理观察状态。

## 修改功能时先看哪里

| 需要调整的行为 | 相关源码 | 推荐先看的测试 |
| --- | --- | --- |
| 模型配置、消息编解码 | [Realtime.swift](../Sources/DuplixCore/Realtime.swift) | [协议测试](../Tests/DuplixCoreTests/RealtimeTests.swift) |
| 网页控件去重、排序和编号 | [AccessibilityTree.swift](../Sources/DuplixCore/AccessibilityTree.swift) | [无障碍测试](../Tests/DuplixCoreTests/AccessibilityTreeTests.swift) |
| 键鼠接管和动作延迟 | [InputMonitor.swift](../Sources/Duplix/InputMonitor.swift)、[InputInterruption.swift](../Sources/DuplixCore/InputInterruption.swift) | [输入冲突测试](../Tests/DuplixCoreTests/InputInterruptionTests.swift) |
| 任务取消、语音和模型回合 | [Assistant.swift](../Sources/Duplix/Assistant.swift)、[Operator.swift](../Sources/Duplix/Operator.swift) | [任务测试](../Tests/DuplixTests/AssistantTests.swift) |
| 历史写入与截图 | [History.swift](../Sources/Duplix/History.swift)、[Screen.swift](../Sources/Duplix/Screen.swift) | [历史与采集测试](../Tests/DuplixTests/HistoryAndCaptureTests.swift) |

## 操作边界

[本机操作检查](../Sources/Duplix/ActionReview.swift)根据动作种类、控件名称和实际命中信息决定是否暂停。确认只对当前动作生效，执行前重新检查目标。模型的 `ask_user` 回答与本机按钮使用独立的处理逻辑。无确认界面时默认拒绝。

合成键鼠事件带有 `DPLX` 标记（`0x44504C58`）。输入监听会区分合成事件和用户输入。用户移动鼠标时归还光标，部分动作要等下一帧画面再判断。执行键鼠操作时的冲突按键可能中断任务。参见[输入冲突实现](../Sources/DuplixCore/InputInterruption.swift)。

单次任务默认限时 10 分钟，最多 100 步。[StallGuard](../Sources/DuplixCore/StallGuard.swift) 结合画面指纹、界面状态和动作序列判断停滞或重复循环。过滤范围见[数据与隐私](privacy.md)。
