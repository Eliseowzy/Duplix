# 嵌入式候选验收记录

本页按 [路线图](refactoring-roadmap.md) 第 9、10 节核对。观察来自合成样例。每行给出本地检查能支持的最窄结论和仍缺的证据。没有跨平台执行、真实操作或故障注入记录的路径保持待验。不能以总数放行。

## 可复现输入

- [独立重放](../crates/duplix-core/tests/replay.rs) 使用 [初态和事件](../crates/duplix-core/tests/replay.json) 与 [人工预期](../crates/duplix-core/tests/expected.json)。用 python3 scripts/replay.py 运行。
- [执行和恢复](../crates/duplix-runtime/tests/execution.rs)、[配置及报告](../crates/duplix-runtime/tests/governance.rs)、[句柄](../crates/duplix-ffi/src/handles.rs) 使用 cargo test --locked -- --nocapture。故障子进程退出码为 73。
- [Mac 宿主](../Tests/DuplixTests/AssistantTests.swift) 使用注入的连接、桌面与观察，测试 SQLite 日志和配置使用临时文件。用 ./scripts/lint.sh 同时运行这些测试和 [G2 回环](../Tests/G2/loopback.mjs)。

## 架构

| 编号 | 已检查的行为 | 待验 |
| --- | --- | --- |
| ARCH-001 | 两个 crate 在隔离目录按锁文件离线编译和重放 | Linux、Windows 实际执行 |
| ARCH-002 | 样例只消费显式值，无模型或桌面调用 | 传递依赖的间接 I/O 审计 |
| ARCH-003 | C 结构和导出集中在 FFI，核心预算无 C 布局 | 协议和快照版本升级 |
| ARCH-004 | 真实宿主通过 EmbeddedRun 提交事实，Swift 中的旧策略仅供兼容测试 | 公开兼容 API 收口和负例 |
| ARCH-005 | same_fixture_across_embedded_and_persistent_hosts 在内核、宿主、内存和每步重启的 SQLite 上逐步核对同一批输入 | 真实平台的完整轨迹导出 |

## 执行

| 编号 | 观察结果 | 边界或补测 |
| --- | --- | --- |
| INV-001 | independent_trace_and_fault_location 逐步匹配，扰动定位到第 3 步 | 跨平台运行 |
| INV-002 | conflicts_revoke_and_stop 同一父修订只接受一个候选 | 多进程写入权 |
| INV-003 | cancelled_join_and_late_results 终态后不再推进 | 迟到外部证据归档 |
| INV-004 | 准备后、派发前撤销均被拒绝 | 授权过期与资源代次 |
| INV-005 | DesktopLease 串行持有桌面 | X08 |
| INV-006 | 重放未调用宿主，扰动断言不改后续轨迹 | 扩大合成轨迹集 |
| INV-007 | 停止淘汰旧观察与答复，取消后不允许领取 | 在途分段输入 |
| INV-008 | companionRaceAndLocalApprovalRedaction 拒绝第二份答复 | X07 |
| INV-009 | permit_start_and_partial_receipt 重投不会发出第二次开始信号 | 单独目标端计数 |
| INV-010 | 只开日志时可查未决影响，无法恢复 Run | 跨会话过期 |
| INV-011 | 过期候选无法生成可领取的工作 | 多资源竞争 |
| INV-012 | 同一宿主换任务等待旧任务清理 | 多会话同 Task 并发受理 |
| INV-013 | 并行回执按原提议顺序汇合一次，提问阻断尾部动作 | 多批并行读取 |
| INV-014 | judgment 合成事实可重放 | 线上反馈关闭，隔离撤回联验待补 |
| INV-015 | SQLite 一次更新包含快照、命令和日志 | 提交中断与丢通知全矩阵 |
| INV-016 | Shell epoch、配置代次和报告依赖均有冲突测试 | 跨域提交竞争 |
| INV-017 | 同一许可、尝试和重投只有一次派发，Swift 端验证重复开始 | 外部接收端丢响应 |
| INV-018 | 分段回执可保留已知、未知、未开始计数 | Mac 目前保守记录已发出的输入为未知，需细分证据 |
| INV-019 | 补充语音使未开始的同批操作失效 | X11 |
| INV-020 | 日志不可续跑，绑定不匹配拒绝恢复 | 原生完整恢复依赖检查 |

## 评估与适应

| 编号 | 观察结果 | 边界或补测 |
| --- | --- | --- |
| EVAL-001 | 变更评估绑定版本与证据引用 | 用途和准则版本扩展 |
| EVAL-002 | 缺失分数不能满足 Pass | 删除证据后级联 |
| EVAL-003 | 同一请求不可更换内容和终态 | 新身份复评 |
| EVAL-004 | 保存阈值、输入版本与分数 | 独立评估器版本 |
| EVAL-005 | 报告有效后仍需变更批准 | 跨主体授权 |
| EVAL-006 | 生产宿主拒绝输入 Judgment | 隔离反馈竞争 |
| EVAL-007 | 分项撤回使依赖汇总不可用 | 多层汇总失效 |
| EVAL-008 | 核验请求需显式保留许可 | 到期处理 |
| EVAL-009 | 发布后拒绝另一结果，取消不能覆盖发布 | 并发写入中断 |
| EVAL-010 | 激活前再次检查所有必需报告 | X04 |
| EVAL-011 | 持久事务保留撤回状态 | 子进程重启三处中断 |
| ADAPT-001 | 同 ID 不同候选拒绝 | 差异审计 |
| ADAPT-002 | 分项撤回后激活被拒绝 | 撤回与激活双时序 |
| ADAPT-003 | 撤销变更授权后不能激活 | 与执行授权并发撤回 |
| ADAPT-004 | 同一基线只产生一份激活，重试返回旧代次 | 真实并发调度 |
| ADAPT-005 | 优先级相同的重叠范围拒绝并用 | 归属动态变化 |
| ADAPT-006 | 已取得的绑定不因新版本激活而改变 | 跨版本重放 |
| ADAPT-007 | 停止会清理进行中的操作 | 变更与在途动作并发 |
| ADAPT-008 | 回退增加代次，禁用的引用不重新启用 | 真实凭据撤销演练 |
| ADAPT-009 | 自动启用未开放 | 本版不声明 |
| ADAPT-010 | 查询区分当前版本和上一可用版本 | 缺失采用记录 |
| ADAPT-011 | 激活时重新核对代次、凭据、报告和授权 | 跨进程竞争 |
| ADAPT-012 | 版本化配置整体读取，绑定随初态保存 | 跨域原子采用 |
| ADAPT-013 | 候选使用独立凭据引用，冲突后原配置不变 | 孤立候选回收和 X09 |

## 项目组合测试

| 场景 | 本地证据 | 尚待验证的条件 |
| --- | --- | --- |
| X01 | process_restart_after_lost_receipt | 独立接收方计数和外部查证 |
| X02 | permit_start_and_partial_receipt | 真实分段边界、未知范围 |
| X03 | conflicts_revoke_and_stop | 领取与录音阻断相反顺序 |
| X04 | concurrent_withdrawal_fences_prepared_activation、activation_then_withdrawal_keeps_history_but_disables_new_use | 激活后对用户可见的复核流程 |
| X05 | activation_overlap_rollback_and_stale_replay | 与 Run 创建并发 |
| X06 | changedReviewTargetCannotConsumeApproval | 跨画面同号引用 |
| X07 | 模型协议与旧回调测试 | 重连后更换调用 ID |
| X08 | DesktopLease | 两进程虚拟桌面交还 |
| X09 | configurationGenerationAndCredentialIsolation | 钥匙串故障与重启 |
| X10 | virtual_host_replay、process_restart_after_lost_receipt | 无记录时跨实例新旧请求区分 |
| X11 | supplementInvalidatesUnstartedBatchAndFinish | 多次重叠录音和超时 |
| X12 | responsesTasksReplayReasoningAndRetry | 延迟响应与超时并发 |
| X13 | restorationIntentRejectsOverflowOrUnwritableLocation | 第三方变更归属与中断后核实 |
| X14 | final_reservation_has_one_winner、重投测试 | 未执行与未知情况下的额度结算 |
| X15 | time_is_monotone_and_question_waits_are_free | 睡眠、重启、调钟 |
| X16 | paired.mjs、loopback.mjs | 订阅持续饱和、原生 UI |
| X17 | 启动与派发前的旧版检测 | 多路径旧进程和降级 |
| X18 | journalBoundToTaskOmitsGoalAndArguments | 删除阶段重启和跨用途回收 |
| X19 | generations_and_version、旧捕获清理 | 满队列与借用媒体并发关闭 |
| X20 | 仅日志重启、主体隔离 | 跨端重试关联和映射到期 |
