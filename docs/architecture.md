# 架构与源码导航

[返回首页](../README.md) · [开发与测试](development.md)

[决策内核](../crates/duplix-core/src/decision.rs)通过 `step` 计算候选状态和有序意图。[Shell](../crates/duplix-shell/src/lib.rs)核验修订、输入、许可和回执，[Runtime](../crates/duplix-runtime/src/host.rs)管理实例和提交。默认在内存运行。独立重放仅需要 Core 和 [Types](../crates/duplix-types/src/lib.rs)。候选范围及尚未放行的部分见[实施记录](../spec/07-implementation.md)。

[Swift 包](../Package.swift)中的 Duplix 负责 AppKit / SwiftUI 界面、异步任务调度、授权、钥匙串、网络、历史记录和实际桌面操作。DuplixCore 将平台数据转换为共享核心能处理的值，包括把控件排序结果重新绑定到原始无障碍句柄。Windows 和 Linux 尚无桌面客户端。

[Swift 桥接](../Sources/DuplixCore/Rust.swift)通过 [C 接口](../Sources/CDuplix/duplix.h)调用[静态库](../crates/duplix-ffi/src/lib.rs)。结构化请求使用带长度的 JSON 数据，返回的缓冲区由 Rust 释放。音频能量、输入冲突和画面指纹比较直接传递数值或借用字节。模型密钥和系统对象由 macOS 端持有。

## 一次任务如何执行

```mermaid
flowchart LR
    A[悬浮输入条] --> B[Assistant]
    B -->|检查配置与授权| C[Operator]
    C -->|获取画面和上下文| D[Screen + Accessibility]
    D --> C
    C <-->|指令、观察结果与工具调用| E[Conversation]
    C <-->|命令与有序工作| R[EmbeddedRun / FFI]
    R <--> S[Runtime / Shell]
    S <-->|状态和事件| K[Core step]
    S <--> J[内存或 SQLite]
    C -->|取得开始许可后执行| F[Desktop]
    F -->|操作回执| C
    C -->|完成或提问| B
    B --> A
```

1. [应用入口](../Sources/Duplix/main.swift)启动 [Host](../Sources/Duplix/AppHost.swift)，绑定菜单栏、悬浮条、全局快捷键和输入监听。[Assistant](../Sources/Duplix/Assistant.swift) 管理授权、语音和任务生命周期。新任务开始前会等待上一次任务完成清理。
2. [Screen](../Sources/Duplix/Screen.swift) 截取当前显示器并编码为 JPEG。Qwen 从最长边 1280 像素开始尝试，其他服务从 1600 开始，必要时缩小。[Accessibility](../Sources/Duplix/Accessibility.swift) 采集前台窗口及控件信息。针对特定 Chromium 浏览器和 Electron 应用，Duplix 会尝试临时启用 `AXEnhancedUserInterface` 或 `AXManualAccessibility`，在任务结束或异常退出后重启时尝试恢复。
3. [Operator](../Sources/Duplix/Operator.swift) 把指令和观察结果交给 [Conversation](../Sources/Duplix/Transport.swift)。实时服务走 WebSocket，OpenAI Responses、OpenAI 兼容和 DeepSeek 按轮发送 HTTP 请求。兼容接口地址由 Swift 的 URLComponents 校验，消息编码和事件解析见 [模型协议](../crates/duplix-models/src/lib.rs)。
4. 模型从[工具定义](../crates/duplix-core/src/tools.json)中选择动作。[Desktop](../Sources/Duplix/Desktop.swift) 执行前会检查目标，按编号输入时还会确认键盘焦点。执行后通过 `ActionReceipt` 返回结果与实际位置。遇到 `ask_user` 时跳过本批其余动作，带着用户答复和新画面继续。
5. 开启历史后，[RunRecorder](../Sources/Duplix/History.swift) 会记录步骤与截图。写入、导出和清理由同一串行队列处理。任务结束后释放按键和鼠标，清理观察状态。

## 修改功能时先看哪里

| 需要调整的行为 | 相关源码 | 推荐先看的测试 |
| --- | --- | --- |
| 工具校验、任务预算和批次 | [action.rs](../crates/duplix-core/src/action.rs)、[agent.rs](../crates/duplix-core/src/agent.rs) | [Rust 测试](../crates/duplix-core/tests/engine.rs)、[桥接测试](../Tests/DuplixCoreTests/RustIntegrationTests.swift) |
| 模型配置、消息编解码 | [模型协议](../crates/duplix-models/src/lib.rs)、[Realtime.swift](../Sources/DuplixCore/Realtime.swift) | [协议测试](../Tests/DuplixCoreTests/RealtimeTests.swift) |
| 网页控件去重、排序和编号 | [accessibility.rs](../crates/duplix-runtime/src/accessibility.rs)、[AccessibilityTree.swift](../Sources/DuplixCore/AccessibilityTree.swift) | [无障碍测试](../Tests/DuplixCoreTests/AccessibilityTreeTests.swift) |
| 键鼠接管和动作延迟 | [input.rs](../crates/duplix-runtime/src/input.rs)、[InputMonitor.swift](../Sources/Duplix/InputMonitor.swift)、[InputInterruption.swift](../Sources/DuplixCore/InputInterruption.swift) | [输入冲突测试](../Tests/DuplixCoreTests/InputInterruptionTests.swift) |
| 任务取消、语音和模型回合 | [Assistant.swift](../Sources/Duplix/Assistant.swift)、[Operator.swift](../Sources/Duplix/Operator.swift) | [任务测试](../Tests/DuplixTests/AssistantTests.swift) |
| 历史写入与截图 | [History.swift](../Sources/Duplix/History.swift)、[Screen.swift](../Sources/Duplix/Screen.swift) | [历史与采集测试](../Tests/DuplixTests/HistoryAndCaptureTests.swift) |

## 操作边界

[本机操作检查](../Sources/Duplix/ActionReview.swift)调用 [Rust 审核规则](../crates/duplix-core/src/review.rs)，根据动作种类、控件名称和实际命中信息决定是否暂停。确认只对当前动作生效，执行前重新检查目标。模型的 `ask_user` 回答与本机按钮使用独立的处理逻辑。无确认界面时默认拒绝。

合成键鼠事件带有 `DPLX` 标记（`0x44504C58`）。输入监听会区分合成事件和用户输入。用户移动鼠标时归还光标，部分动作要等下一帧画面再判断。悬浮窗外点击、滚动或执行键鼠操作时按下冲突按键会触发接管。参见[输入冲突实现](../Sources/DuplixCore/InputInterruption.swift)。

插话和接管共用运行时输入阻塞机制，保留原任务、执行编号、操作回执和时间预算。HTTP 会取消尚未写入对话的模型请求，实时会话会收完旧回复并跳过已过时的动作。接管前已完成的动作仍记入回执，同一批次剩余的操作和完成声明会被跳过。恢复后重新截图，并以用户消息发送补充要求。部分发出且影响不明的操作仍会终止任务。

单次任务默认限时 10 分钟，最多 100 步。[StallGuard](../crates/duplix-core/src/agent.rs) 结合画面指纹、界面状态和动作序列判断停滞或重复循环。过滤范围见[数据与隐私](privacy.md)。
