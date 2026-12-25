# 开发、测试与打包

[返回首页](../README.md) · [架构](architecture.md) · [贡献指南](../CONTRIBUTING.md)

以下命令均在项目根目录执行。Rust 核心使用稳定版 Rust 和 Cargo，依赖版本见 [Cargo.lock](../Cargo.lock)。在 macOS、Windows 或 Linux 上可独立测试核心，无需 Swift、桌面权限或模型密钥。

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

构建桌面应用和运行 Swift 测试还需要 macOS 14 或更高版本及带 Swift 6 工具链的 Xcode。完整检查还需要 Rust 的 rustfmt、Clippy、Python 3、Node.js 22+ 和 npm。

## 日常检查

```sh
./scripts/lint.sh
```

[检查脚本](../scripts/lint.sh)会检查无障碍访问、合成事件、日志和常见密钥格式，随后运行 Rust 格式检查、Clippy 和测试，编译 Rust 静态库，将 Swift 警告视为错误运行单元测试，最后编译 Live、Interaction 和 G2 宿主，运行合成 G2 测试。回环测试仅监听 127.0.0.1 随机端口。无需提供模型密钥。只检查静态规则可用 `./scripts/lint.sh --static`，只运行某个测试可用：

```sh
./scripts/build-rust.sh
swift test --filter urlShortenerStripsTrackingNoiseAndPreservesMeaningfulParams
```

[GitHub Actions 工作流](../.github/workflows/ci.yml)在拉取请求、推送到 main 或手动触发时运行完整检查，用临时签名构建应用并核对许可证。工作流不执行真实桌面任务，也不需要模型密钥。

直接使用 SwiftPM 时，首次构建、修改 Rust 源码或清理 `.build` 后都要先运行 `./scripts/build-rust.sh`。该脚本将优化后的静态库放在 `.build/rust`。常用的构建、检查和探针脚本已包含此步骤。

## 本地构建

```sh
./build.sh .build/app
open .build/app/Duplix.app
```

[构建脚本](../build.sh)在隔离目录签名、核对版本并在兼容架构上运行内核自检，然后替换输出目录中的同名 Duplix.app，旧产物保存在同级隐藏目录。默认构建当前架构，可用 `DUPLIX_ARCH=universal` 构建通用版本，也接受 `arm64` 和 `x86_64`。通用版本需要同时安装两个 Rust 目标，使用 rustup 时可运行 `rustup target add aarch64-apple-darwin x86_64-apple-darwin`。默认会查找本机可用的签名身份，找不到时使用临时签名。以下命令可显式使用临时签名验证打包，不会执行公证或发布：

```sh
DUPLIX_SIGNING_IDENTITY=- ./build.sh .build/check
cmp LICENSE .build/check/Duplix.app/Contents/Resources/LICENSE
```

## 按需手动验证

### 悬浮面板

在已解锁的交互式 macOS 桌面上运行。下列命令会打开测试面板，检查拖动、焦点、结果卡片和历史窗口。测试历史使用临时目录，自检进程跳过全局输入监听和快捷键注册。

```sh
.build/app/Duplix.app/Contents/MacOS/Duplix --panel-test
```

默认自检要求面板成为应用的键盘窗口，失败时会打印应用激活状态并返回 21。附加 `--window-events` 仅将快捷键交给窗口自身，用于区分窗口响应和应用事件投递。后续可见性检查仍执行，锁屏时可能返回 5。此模式不代替默认自检。

### 真实键鼠交互

[交互探针](../Tests/Interaction/Probe.swift)会在测试窗口中实际移动光标、点击和输入。只在可控桌面运行，先给终端授予辅助功能和屏幕录制权限。启动后等待结束，期间不要操作键鼠。

```sh
Tests/Interaction/run.sh
```

### 模型联调

以下测试会请求真实模型服务，可能计费。先在当前进程环境中安全提供对应密钥，避免把真实值写进脚本或命令历史。

| `DUPLIX_SERVICE` | 对应环境变量 |
| --- | --- |
| `gemini` | `GEMINI_API_KEY` 或 `GOOGLE_API_KEY` |
| `qwen` | `DASHSCOPE_API_KEY` |
| `openai`（Realtime） | `OPENAI_API_KEY` |
| `openai-responses`（按轮请求） | `OPENAI_API_KEY` |
| `openai-compatible`（两种协议） | `DUPLIX_COMPATIBLE_API_KEY`，本机可省略 |
| `deepseek` | `DEEPSEEK_API_KEY` |

[联调程序](../Tests/Live/Live.swift)在兼容模式下只读取专用密钥，还需指定 `DUPLIX_BASE_URL` 和 `DUPLIX_MODEL`。其他模式优先读取 `DUPLIX_API_KEY`。测试多个服务时，请检查通用密钥是否仍在环境中，避免发往错误的服务。可用 `DUPLIX_MODEL` 指定模型，用 `DUPLIX_REGION`、`DUPLIX_WORKSPACE` 配置 Qwen，或用 `DUPLIX_EFFORT` 配置 DeepSeek。

兼容模式通过 `DUPLIX_COMPATIBLE_API` 选择协议，可选 `chat`（默认）或 `responses`。`--ping` 测试文字往返，`--tool-ping` 使用合成画面和模拟动作。两者都不读取或操作真实桌面。

兼容模式还支持 `--models`，无需提供模型 ID。它会列出模型 ID、建议的协议和思考强度。使用 `DUPLIX_EFFORT` 指定强度时，Chat Completions 发送 `reasoning_effort`，Responses API 发送 `reasoning.effort`。省略该变量时使用服务默认值。

```sh
DUPLIX_SERVICE=gemini Tests/Live/run.sh --ping
DUPLIX_SERVICE=openai-responses Tests/Live/run.sh --tool-ping
DUPLIX_SERVICE=openai-compatible DUPLIX_BASE_URL=http://127.0.0.1:1234/v1 Tests/Live/run.sh --models
DUPLIX_SERVICE=openai-compatible DUPLIX_BASE_URL=http://127.0.0.1:1234/v1 DUPLIX_MODEL=your-model Tests/Live/run.sh --tool-ping
DUPLIX_SERVICE=openai-compatible DUPLIX_COMPATIBLE_API=responses DUPLIX_BASE_URL=http://127.0.0.1:1234/v1 DUPLIX_MODEL=your-model Tests/Live/run.sh --tool-ping
DUPLIX_SERVICE=deepseek Tests/Live/run.sh --tool-ping
```

**直接传入任务文本会读取真实桌面并执行键鼠操作。** 命令行程序不会显示应用里的首次确认面板。需要本机确认的操作会被拒绝，任务随即停止。如需批准，请改用桌面应用。只在隔离的测试桌面上运行，事先关闭敏感窗口。若设置了 `DUPLIX_TRACE_DIR`，记录会写入指定目录，详见[隐私说明](privacy.md)。

```sh
DUPLIX_SERVICE=deepseek Tests/Live/run.sh "读出当前测试通知的活动时间和地点，不要操作其他应用。"
```

## 打包源码

先检查 `git status --short` 和 `git ls-files`。确认密钥、签名材料、运行历史和私人截图未列入提交。以下命令需要已有提交，只打包当前提交的文件。未提交的修改不会进入压缩包。

```sh
mkdir -p dist
git archive --format=zip --prefix=Duplix/ --output=dist/Duplix-source.zip HEAD
unzip -t dist/Duplix-source.zip
unzip -l dist/Duplix-source.zip
```

解压后在干净目录运行一次 `./scripts/lint.sh`，确认不依赖本地构建缓存或未提交文件。

## 候选版 Mac 验收

使用 [本地验收记录](../spec/08-acceptance.md) 对照 [实施说明](../spec/07-implementation.md)。从同一份 Git 导出构建、签名和测试。以下命令从仓库根目录执行，双端图形演练仅适用于 Apple Silicon 交互会话。

```sh
npm ci --prefix prototypes/even-g2 --ignore-scripts --no-fund --no-audit
./scripts/lint.sh
python3 Tests/Acceptance/static.py
python3 Tests/Acceptance/handoff.py
node Tests/Acceptance/memory.mjs
node Tests/G2/demo.mjs
DUPLIX_SIGNING_IDENTITY=- DUPLIX_ARCH=universal ./build.sh .build/isolated
```

将 85a4653 导出到另一个私有目录，在那里构建 debug Swift 和原生 Rust 静态库，再从候选根目录执行 `Tests/Load/run.sh 基线目录`。脚本分别链接同一驱动，运行三轮各 120 帧合成负载，最后测主线程计时和停止。不要在压测时同时编译。

另外执行 `bash Tests/Load/bridge.sh 基线目录`。它在独立探针里编译两个版本的原始 Swift 源码，在调用实际 C 接口前后计数。再用 `node --test Tests/Load/pressure.mjs` 保持 16 个订阅者和一个不完整的请求，连续执行 30 个新任务的提交和停止。该测试使用上面检查生成的 `.build/g2-host`。

冻结候选的前台及全链路验收可按以下方式复验。先在解锁的 Apple Silicon 桌面上执行第一条命令。第二条命令需要本地已有两个 Git 提交及离线 Cargo 依赖，单独导出两个版本并编译临时观测程序。合成输入只通过环回地址传输，命令打印包含 `pipeline.log` 和 `pipeline.json` 的目录。

```sh
bash Tests/Acceptance/panel.sh dist/Duplix-embedded-d2aa92f-universal.zip e60975a2f680e6631cb6f133fedb0152d18754258d25703b3218dfc37b19597f
bash Tests/Load/pipeline.sh d2aa92f
```

媒体观测点与源码逐处对应。若导出版本的语句发生变化，准备脚本会中止。修改探针时同时核对 [Rust 观测点](../Tests/Load/Pipeline/prepare.py)、[Swift 观测点](../Tests/Load/Pipeline/swift.py)、[独立接收端](../Tests/Load/Pipeline/recipient.mjs) 和 [逐帧断言](../Tests/Load/Pipeline/measure.mjs)。核验现有记录时，在仓库根目录运行 `python3 Tests/Acceptance/report.py dist/Duplix-embedded-d2aa92f/verify.log --evidence dist/Duplix-embedded-d2aa92f`。

运行 `python3 Tests/Acceptance/negative.py dist/Duplix-embedded-d2aa92f` 可在临时副本上验证八个错误输入会被拒绝。证据检查使用本次记录提交中的脚本，应用与负载驱动来自 `d2aa92f`。

在菜单「本地评审查询」中打开 [示例](review-example.json)，输入 `u`。预期依次出现 team/one#3 与 team/two#5，并说明 team/missing 未覆盖。时间使用相同单位的整数，起止边界均包含。明确空数组表示已查询且无记录，缺失键表示信息不足。文件上限 2 MB，最多 16 个仓库，每仓库 1000 行。

模板菜单的「比较逐项核对模板」用固定合成样本比较 C0 与 C1。只有「批准并应用」会改变新查询的选择。撤回报告将暂停新查询，核验并批准回退后可恢复。示例中的缺失仓库必须一直显示为范围缺口。

动作日志和执行记录都可用包内的 `Duplix --inspect-log 任务UUID 文件路径` 在本机只读核实。文件名为 `任务UUID_执行UUID.sqlite`。按原命令复核使用 `Duplix --lookup-log 任务UUID 执行UUID 文件路径`，后者还要求未过期的原始关联。JSON 包含执行标识、采用标识（如有）、次数、风险标记和分项回执。参数错误退出 64，无法核实退出 1。禁止把无法核实解释成可以重发。

0.4.0 回退包只用于新入口开放前的人工交还。冻结写入后，独立核实 [检查项](../scripts/check_handoff.py) 中的每个事实，用 `python3 scripts/check_handoff.py 记录.json` 检查当次记录。顶层字段为 `baseline`、`phase`、`evidence`，分别填 `85a4653`、`before_open` 和以检查项为键的布尔值对象。只有逐项确认才允许人工交还，仅受理新任务。脚本只检查记录完整性，无法证明提交者陈述为真，不启动程序或修改数据。已开放、撤销记录不兼容、存在未决影响或缺证时保留新存储并停止受影响的派发，使用只读核实或修复版本。
