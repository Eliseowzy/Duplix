# Duplix 工程与协议规范

本文件约束所有对 Duplix 仓库的修改，确保代码整洁、可维护，并持续符合底层执行协议。

## 1. 规范来源与版本

- 规范位于 [spec/](spec/)，包含执行模型（[02-agent-execution-model.md](spec/02-agent-execution-model.md)）、评估模型（[03-agent-evaluation-model.md](spec/03-agent-evaluation-model.md)）和适应模型（[04-agent-adaptation-model.md](spec/04-agent-adaptation-model.md)），其中执行模型第 1–8 节为规范性正文，当前版本 `v0.1`。
- 修改规范性条款时必须同步升级规范版本号，并更新 [crates/duplix-conformance/conformance.json](crates/duplix-conformance/conformance.json) 及对应验证；不得静默漂移。

## 2. 分层架构与写权限

对应执行模型附录 A 的四层边界：

| 层级 | 对应模块 | 职责与禁令 |
| --- | --- | --- |
| Core（决策内核） | `crates/duplix-core`、`crates/duplix-types` | 纯函数确定性转移，唯一入口 `step`；禁止时钟、随机、网络、文件、设备与全局可变状态，受 [scripts/replay.py](scripts/replay.py) 依赖白名单约束 |
| Shell（编排提交） | `crates/duplix-shell` | 唯一状态提交者与 `step` 调用方；负责修订号、去重、阻断、撤销与先提交后派发 |
| Runtime / FFI | `crates/duplix-runtime`、`crates/duplix-ffi`、`crates/duplix-protocol`、`crates/duplix-models` | 实例调度、SQLite 持久化、C ABI 与模型协议编解码；不得直接调用 `step`，不得改写候选转移 |
| 宿主（Client + Executor） | `Sources/Duplix`、`Sources/DuplixCore` | 界面、采集、网络传输、本机确认与键鼠执行；只提交命令和回执，在执行前保留最终拒绝权 |

五条架构不变量：
- **ARCH-001（内核独立）**：仅 `duplix-core` + `duplix-types` + 白名单依赖即可离线重放。
- **ARCH-002（内核无外部影响）**：`step` 只读显式输入，无 I/O 或隐式环境。
- **ARCH-003（领域模型独立）**：ABI、存储与视图的版本转换只放在边界模块。
- **ARCH-004（决策入口唯一）**：只有 `duplix-shell` 可调用 `step`，由 `protocol-single-step` 静态规则强制执行。
- **ARCH-005（运行时可替换）**：相同初态与已提交事件序列在任意运行时下必须逐步一致。

## 3. 协议变更流程

- 改动 `Phase`、`Event`、`Effect`、`Outcome` 或 `Shell` 校验规则时，必须同步更新：
  1. [crates/duplix-conformance/src/adapter.rs](crates/duplix-conformance/src/adapter.rs) 的穷举映射（禁止通配符 `_`）；
  2. [crates/duplix-conformance/src/monitor.rs](crates/duplix-conformance/src/monitor.rs) 的不变量谓词；
  3. [crates/duplix-conformance/tests/negative.rs](crates/duplix-conformance/tests/negative.rs) 的负例与 [crates/duplix-conformance/conformance.json](crates/duplix-conformance/conformance.json) 的声明；
  4. 运行 `./scripts/lint.sh --protocol` 验证通过。
- 新增不变量必须同时交付“谓词 + 负例 + 声明”。监视器只编码规范要求；实现比规范更严格的行为写入 `conformance.json` 的 `stricter_than_spec`，不写进谓词。
- 未在 `conformance.json` 中声明的可选能力不得当作执行保证使用。
- 探索或监视器发现反例时，必须保留最小复现历史并先核对规范与实现，不得通过放宽谓词或删改测试掩盖问题。

## 4. 工程纪律

- 保持手术式改动，只解决当前需求，不做推测性抽象或无关重构。
- 不向 `duplix-core` / `duplix-types` 引入新外部依赖。
- 每新增一条 `scripts/lint.sh` 静态规则，必须在 [Tests/Acceptance/static.py](Tests/Acceptance/static.py) 中补充对应负例。
- 禁止在生产源码中残留 `print(`、硬编码密钥或本机 `/Users/` 路径；AX IPC 与合成 `CGEvent` 必须集中在指定文件。

## 5. 验证与报告标准

- 修改后先跑 `./scripts/lint.sh --static`（< 1s）和 `./scripts/lint.sh --protocol`；提交或宣称完成前必须跑全量 `./scripts/lint.sh`。
- 结论严格按执行模型 §8.4 分为 **通过**、**不通过**、**证据不足**、**不适用** 四类；证据不足不得计作通过，合成回执不得当作线上成功率。

## 6. 常用命令

```bash
./scripts/lint.sh --static      # 静态架构与安全规则（<1s）
./scripts/lint.sh --protocol    # 协议符合性、漂移检测、负例与有界状态探索
python3 scripts/replay.py       # 离线内核纯度与双时区重放
python3 Tests/Acceptance/static.py  # 静态 lint 负例自检
./scripts/lint.sh               # 全量检查（fmt、clippy、Rust/Swift/Node 测试与探针编译）
```
