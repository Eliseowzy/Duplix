# Mac 候选验收记录

代码为 `d2aa92fe0efe8f5ac05e33dab7d80cd9f24f79fe`，基线为 `85a4653`。规范采用同一提交下的[路线图](06-refactoring-roadmap.md)及其引用的三份模型。规则、嵌入协议和 SQLite 用户版本均为 1。另有[路线图逐节复查](09-roadmap-audit.md)。见[负载、阈值及产物](07-implementation.md)。

**不放行生产切换。** “通过”限本行的合成输入与公开接口。“证据不足”表示该行至少一项条件尚未实证。“不适用”仅用于没有启用的扩展。任务质量不由架构测试推断。未发起实际付款、消息或付费模型调用。

118 个编号中，本地合成路径通过 112 项，5 项扩展未启用，ARCH-001 缺两份原生执行记录。编号之外仍要核对[切换条件](07-implementation.md#切换条件复核)。同一签名包在解锁后通过了[前台焦点与窗口可见性复验](07-implementation.md#mac-前台复验)。[媒体全链路复验](07-implementation.md#媒体全链路复制复验)覆盖五种协议，1,200 帧的接收内容和应用层复制次数均与预期一致。

## 如何复核

在干净导出里执行 `./scripts/lint.sh`。单独复核配置竞争可执行 `cargo test --locked --test acceptance`。运行时崩溃与外部影响记录可用 `cargo test --locked -p duplix-runtime -- --nocapture --test-threads=1` 重采。测试名即日志定位键。运行完整 Rust 工作区以包含 X19 的关闭及等待队列补验。合成接收端以追加并同步文件模拟一次不可撤销的提交，本身不去重。

| 证据 | 源码与初态 |
| --- | --- |
| R | [重放](../crates/duplix-core/tests/replay.rs)、[输入](../crates/duplix-core/tests/replay.json)、[人工预期](../crates/duplix-core/tests/expected.json)。任务 t，执行 r，绑定 v1，1000 ms，三步。另见 [离线依赖检查](../scripts/replay.py) |
| S | [执行与持久化](../crates/duplix-runtime/tests/execution.rs)。默认 500 ms、五步。故障路径按确认、领取第 4 修订、消费、接收、回执顺序暂停 |
| G | [评估、激活及恢复](../crates/duplix-runtime/tests/governance.rs)、[两连接补验](../crates/duplix-runtime/tests/acceptance.rs)。隔离 SQLite 和合成授权主体，审批与接收方同意分开 |
| H | [配置、重试与派发](../Tests/DuplixTests/AdoptionTests.swift)、[宿主](../Tests/DuplixTests/AssistantTests.swift)、[只读查询](../Tests/DuplixTests/ReviewBoardTests.swift)、[控件](../Tests/DuplixTests/ArchitectureLintTests.swift)。注入会话、观察、模拟输入和临时凭据 |
| F | [句柄](../crates/duplix-ffi/src/handles.rs)、[媒体与停止](../Tests/Load/Stop.swift)、[接口借用](../Tests/Load/Bridge.swift)。128 个活动句柄。普通、回执与停止[三个队列](../crates/duplix-runtime/src/queue.rs)各容纳 16 项，停止优先 |
| P | [独立进程](../Tests/G2/paired.mjs)、[故障探针](../Tests/G2/RecoveryProbe.swift)、[内存重启](../Tests/Acceptance/memory.mjs)、[降级检查](../Tests/Acceptance/handoff.py)、[独立 HTTP 接收方](../Tests/Acceptance/retry.mjs)。临时目录、不同进程、模拟旧程序和 AX 目标 |
| D | [回环](../Tests/G2/loopback.mjs)、[满订阅复测](../Tests/Load/pressure.mjs)、[原生双端预览](../Tests/G2/demo.mjs)。随机端口，合成会话，逐次校验会话、任务、执行、游标和命令。停止按执行身份校验，允许游标落后 |

## 架构

| 编号 | 判定 | 观察结果 |
| --- | --- | --- |
| ARCH-001 | 证据不足 | R 仅复制两个 crate 和锁定依赖，Mac 两时区独立离线执行成功。Linux、Windows 原生运行按要求暂缓 |
| ARCH-002 | 通过 | R 冻结依赖图，禁止宿主、构建脚本、时间、环境与 I/O 引用，检查负例，两个时区输出一致。静态检查只覆盖已列路径 |
| ARCH-003 | 通过 | C 布局及分配释放在 FFI，领域对象无宿主句柄。F 拒绝协议错版，S 拒绝修改版本 23 的库 |
| ARCH-004 | 通过 | Operator 通过 EmbeddedRun 提交事实，Shell 只提交候选。静态负例插入旧预算、AX 调用或未受控输入均失败。兼容函数只用于独立调用与旧测试 |
| ARCH-005 | 通过 | S same_fixture_across_embedded_and_persistent_hosts 在内核、Host、内存和逐步重新打开的 SQLite 上比较修订、时间、步骤、阶段和有序意图 |

## 执行不变量

| 编号 | 判定 | 时序与结果 |
| --- | --- | --- |
| INV-001 | 通过 | R independent_trace_and_fault_location 完整字段匹配，修改第 3 步预期只报告该处差异，终态不变 |
| INV-002 | 通过 | S conflicts_revoke_and_stop 先提交取消，旧候选提交失败。恢复提升写入版本，旧写者不能覆盖 |
| INV-003 | 通过 | R cancelled_join_and_late_results 清理后拒绝重启。S barrier_order_and_late_settlement 迟到证据不改变终态 |
| INV-004 | 通过 | S 撤销发生在提交前或领取后均未派发。H 目标和表版本变化后原许可无效 |
| INV-005 | 通过 | P 同时申请时第二进程被拒，释放后新进程成功，原持有者迟到请求失败。H 双 Esc 阻断桌面而保留查询 |
| INV-006 | 通过 | R 不带工具或存储构建。扰动预期、缺字段及规则错版均被检测，重放无宿主调用 |
| INV-007 | 通过 | H lateReplyAfterStopIsDiscarded、restartingWaitsForOldCaptureAndCleansUpExactlyOnce，终止后旧响应不能覆盖新任务 |
| INV-008 | 通过 | D 同一问题抢答仅首份生效。H reconnectedSessionsRejectChangedProviderIds 旧回执仍归原操作 |
| INV-009 | 通过 | S process_checkpoints_and_external_receipts 两次尝试派发，独立接收端仅一行。重启后原许可不可再用 |
| INV-010 | 通过 | S 第二连接重投原命令或新命令均不能绕开未决影响。已确认发送和过期均停发。确认未执行后修订 0 重新核准 |
| INV-011 | 通过 | S sqlite_write_failure_preserves_claim_and_blocks_start 事务失败时开始数为零。两个候选争用最后一份额度仅一者可提交 |
| INV-012 | 通过 | F 同一 Task 不能并存两个句柄。S 同一存储域内重试原子替换日志写者，旧执行身份和已退役命令不能再用。范围限本地单实例和同一存储域 |
| INV-013 | 通过 | R 按 B、B、C、A、A 回执，B 成功和失败各一次汇合、一次后续推理。下一批不复用编号。取消组无汇合 |
| INV-014 | 通过 | G isolated_feedback_crosses_commit_only_while_valid 仅隔离采纳，提交前撤回不推进，提交后仍可重放。生产禁止在线判断 |
| INV-015 | 通过 | S 小事务失败不返回开始，快照和日志不分离。重复提交返回原结果，恢复只恢复未完成读取 |
| INV-016 | 通过 | G 激活及撤销双顺序、S 授权代次竞争与缺失关联均拒绝过期结果 |
| INV-017 | 通过 | S 消费第 4 修订许可一次、接收一次、回执丢失后仍无法第二次开始 |
| INV-018 | 通过 | H segmentedTakeoverReleasesKeysAndPreservesEvidence 区分已确认、未知、未开始，已提交 Quartz 事件在无目标回执时列为未知 |
| INV-019 | 通过 | H 授权、录音、上传、解释时暂停旧操作，缺音频和超时停止，重复结束录音未重放。S 双重阻断分开解除 |
| INV-020 | 通过 | P 首次提问可接续，阻断、错绑定、重复恢复失败。S 被删的限期关联和采用记录不能降为普通任务 |

## 评估与适应不变量

| 编号 | 判定 | 时序与结果 |
| --- | --- | --- |
| EVAL-001 | 通过 | G four_predicates_two_versions_and_grants 两个版本分开，旧报告不能证明新候选有效 |
| EVAL-002 | 通过 | G 分别返回 Fail(3)、Missing、TimedOut，均不能证明任务完成 |
| EVAL-003 | 通过 | G 同 ID 改目标或分数被拒，独立新请求可复评 |
| EVAL-004 | 通过 | G 固定 criteria-v1 和四项摘要事实，两次独立评估均为三项达成，缺项为 d |
| EVAL-005 | 通过 | G 报告通过后未获批准仍不能激活，旧绑定不能支持新目标 |
| EVAL-006 | 通过 | G 隔离判断只按报告绑定采纳，过期提交被拒。真实宿主禁用此入口 |
| EVAL-007 | 通过 | G fixed_rule_missing_evidence_timeout_and_batch_denominators 分母为 4、3、4，分项撤回后汇总不可继续使用 |
| EVAL-008 | 通过 | G 不允许保留时拒绝创建评估。固定规则只读传入的摘要，不接收原文、设备和网络对象 |
| EVAL-009 | 通过 | G two_connections_publish_cancel_activate_and_revoke 两个连接竞争，先提交者生效，迟到请求不能覆盖 |
| EVAL-010 | 通过 | G 先撤回必需分项则激活失败，先激活则保持原代次并阻止新采用 |
| EVAL-011 | 通过 | G report_process_death_does_not_republish_or_resurrect 分别在发布事务内、发布后、撤回后退出，重启不伪造结果 |
| ADAPT-001 | 通过 | G 已批准候选更改工具集合或复用 ID 均拒绝 |
| ADAPT-002 | 通过 | G 只有基线、缺失、未评估或已撤回的候选均不能激活 |
| ADAPT-003 | 通过 | G 空主体、无批准、显式撤销、时间未知或不在 [10,20) 内均不能消费限期批准。授予变更权限不会自动批准桌面派发 |
| ADAPT-004 | 通过 | G 同一基线只提交一项，回退后重投旧激活返回原代次，当前代次不倒退 |
| ADAPT-005 | 通过 | G overlapping_selection_changed_before_revision_zero 高优先级覆盖默认，平级冲突无初态与采用记录 |
| ADAPT-006 | 通过 | S 规则版本固定，恢复按已提交输入核验。G 新配置不能改变旧 Run 绑定 |
| ADAPT-007 | 通过 | G 独立禁用执行凭据后，已领取动作也不能派发。H 接收方变更时停止采集 |
| ADAPT-008 | 通过 | G 代次 1→2→3，旧授权未复活，H 禁用引用不能重新激活 |
| ADAPT-009 | 不适用 | 无自动变更、分批激活或已有 Run 热切换 |
| ADAPT-010 | 通过 | G 程序中断后原激活、当前代次、实际采用可分别查询，缺失记录拒绝恢复 |
| ADAPT-011 | 通过 | G 并发撤回评估、撤销批准与激活冲突，旧写者提交失败 |
| ADAPT-012 | 通过 | G create_bound 将修订 0 和采用放在同一写事务。缺少采用记录后既不能继续派发，也不能恢复。H 通过受保护的桌面创建入口复核新旧代次和撤销 |
| ADAPT-013 | 通过 | H failedKeychainCandidateSurvivesCleanupInterruptionWithoutReuse 在凭据替身写入后模拟失败，原引用不变，清理可再次尝试 |

## 原场景与补充检查

编号对应路线图 §9.2、§9.4。相同暂停点的观察见后文 X 表。下列“通过”均指所列的本机隔离范围。

| 场景 | 判定 | 预期和观察 |
| --- | --- | --- |
| EXEC-01 | 通过 | H questionEndsBatchEvenIfAnswerIsAffirmative 肯定答复后原批次点击零次 |
| EXEC-02 | 通过 | X06，新观察不能消费旧确认 |
| EXEC-03 | 通过 | R、H 先取消再投旧响应，清理一次且不再派发 |
| EXEC-04 | 通过 | X08，独立持有者无重叠 |
| EXEC-05 | 通过 | R Mac 上重复轨迹逐步一致。跨平台另见 ARCH-001 |
| EXEC-06 | 通过 | D 先答复者生效，迟到答复被拒，重新订阅不创建新任务 |
| EXEC-07 | 通过 | S two_successive_restarts_and_memory_only_loss 第一次退出后重新复核并消费第 7 修订许可，第二次在回执提交后退出，恢复为修订 8，目标仅一行 |
| EXEC-08 | 通过 | S X01、X10、X20 三种模式均未重复发布。仅有证实未启动的日志允许按新执行重新核准 |
| EXEC-09 | 不适用 | 不开放跨节点执行 |
| EVAL-01 | 通过 | G 两个独立请求均为三项通过，原绑定不随新版本改变 |
| EVAL-02 | 通过 | G 缺证、明确失败、超时三种终态不同 |
| EVAL-03 | 通过 | G 重投相同内容返回原判断，换目标拒绝，独立复评另用 ID |
| EVAL-04 | 通过 | G 无保留授权不能受理，摘要评估器未获得文件或外部发送接口 |
| EVAL-05 | 通过 | G 撤回后迟到分数无法恢复有效性 |
| EVAL-06 | 通过 | G 已测 3/4、已测达标 2/3、确认达标 2/4，撤回后汇总失效 |
| EVAL-07 | 通过 | 仅隔离接口。G 旧版本报告未证明新版合格，历史判断重放不调用评估器或派发工具 |
| EVAL-08 | 通过 | G 仅基线报告时新绑定提案被拒 |
| ADAPT-01 | 通过 | G 缺证、未批准、换候选、撤销及限期批准到期均被拒。有效期内首次激活一次，过期重投只能查询原结果 |
| ADAPT-02 | 通过 | G 同基线的失效提案不能提交，旧 ID 不能改内容 |
| ADAPT-03 | 通过 | G 两进程按两种次序创建与激活，原绑定 v1，新执行采用 v2，旧执行可恢复 |
| ADAPT-04 | 通过 | R 未知规则拒绝，S 按原规则重新验证历史，无真实派发 |
| ADAPT-05 | 通过 | G 撤销凭据后禁止派发，H 收件人变更后不得沿用同意 |
| ADAPT-06 | 通过 | G 原配置、新配置、回退代次递增。禁用引用不能被回退恢复 |
| ADAPT-07 | 通过 | G 缺证、基线报告或已撤回不能激活，合格后仍需独立授权 |
| ADAPT-10 | 通过 | G interrupted_activation_and_two_process_admission_orders 事务内、提交后、回退后三次退出，原激活身份可核实 |
| ADAPT-08、ADAPT-09、ADAPT-11 | 不适用 | 不支持已有任务换规则、自动变更、分批启用 |

| 编号 | 判定 | 观察 |
| --- | --- | --- |
| EXEC-S01 | 通过 | X01、S recovered_pending_reads_never_reissue_completed_parts，已提交待办与命令共同恢复 |
| EXEC-S02 | 通过 | S conflicts_revoke_and_stop 提交前和派发前分别撤销，两条旧路径均被拒绝 |
| EXEC-S03 | 通过 | X01 重复开始信号不重复消费，接收端计数一次 |
| EXEC-S04 | 通过 | X02 逐段核对影响，未知时停止，不自动重输 |
| EXEC-S05 | 通过 | X03、X11 授权和录音阻断先于派发，反序在途时仅查证原影响。录音超时与提交时取消均未放行旧动作 |
| EXEC-S06 | 通过 | P 换进程旧会话和旧任务均被拒，当前会话可接受新任务。S 过期关联返回无法核实 |
| EXEC-S07 | 通过 | S 写失败不开始，回执丢失先核实。日志拒绝续跑，确证未开始才允许新授权。见 X01、X20 |
| EXEC-S08 | 通过 | S durable_barrier_survives_restart_and_deleted_store_fails_closed 保留阻断、去重与剩余读取，删除依据无法派发。P 阻断记录不可接续 |
| EXEC-S09 | 通过 | X07 两种连接与旧响应，均按合成适配器判定 |
| EXEC-S10 | 通过 | G 隔离实例，先撤回则修订为 1，先提交则为 2，恢复不改写 |
| EVAL-S01 | 通过 | G 两份结果竞争和取消双顺序，提交失败不覆盖已发布判断 |
| EVAL-S02 | 通过 | G 缺证不等于达标，撤回后拒绝复用 |
| EVAL-S03 | 通过 | G 必需分项撤回后相关汇总不可用，无关报告有效 |
| EVAL-S04 | 通过 | X04 实际提案采纳检查及 EXEC-S10 隔离反馈分支 |
| EVAL-S05 | 通过 | G 子进程退出码 76，三处中断，删必要证据后不重新采纳 |
| ADAPT-S01 | 通过 | X04 必需报告先失效则不激活，激活后失效则保留代次并要求复核 |
| ADAPT-S02 | 通过 | G 两连接交换撤销与激活先后，另撤销旧凭据，已领取动作不能开始 |
| ADAPT-S03 | 通过 | X05 旧激活重投不倒退，旧采用记录不改变 |
| ADAPT-S04 | 通过 | X09 原凭据替身不受失效候选影响，禁用后不可回退 |
| ADAPT-S05 | 通过 | G 优先级变更后重新取得有效选择，平级无解时无采用 |
| ADAPT-S06 | 通过 | G 退出码 77，回退后仍查询原代次，缺确认或采用记录不恢复 |

执行模型 §8.3 的未编号检查另用 S virtual_host_replay 做正向对照。在内存、日志、完整模式下每个命令交付两次，均只派发两次独立读取、汇合一次、完成一次。R 单批按 B、B、C、A、A 输入，并独立注入失败、取消和下一批旧消息。H isolatedQueriesJoinInScopeOrderAndIgnoreLateAnswers 对照缺失仓库、顺序和过期答复，D 选择操作拒绝错 Run 和旧游标。纯重放不触及可执行工具。

## 组合故障演练

| 编号 | 判定 | 暂停点、外部观察与核实 |
| --- | --- | --- |
| X01 | 通过 | S checkpoint_worker 在派发事务内或接收方已写入时退出 74。前者接收为零，恢复复核后用第 7 修订新许可执行一次。后者第 4 修订重投无效，独立目标仅一行，补入已确认回执后仅一项完成 |
| X02 | 通过 | H 分段测试在 Return 前接管，释放按键且 Return 零次。将已确认、无回执、未开始分开，S 部分影响未决时不再派发。真实 Quartz 不伪造成功回执 |
| X03 | 通过 | S 领取后阻断，重复阻断不增加代次，解除单项仍受另一项限制。先派发后取消，迟到结算不改终态。H 语音后旧批次零写入，延迟解释和重复结束均未重发 |
| X04 | 通过 | G concurrent_withdrawal_fences_prepared_activation、activation_then_withdrawal_keeps_history_but_disables_new_use 及两连接测试。先撤回代次 0，先激活保留历史，后续解析受限 |
| X05 | 通过 | G 旧选择在另一进程激活后再创建失败，重新读取后采用新版。回退代次 3，首个采用仍为 1。H 过期设置页禁止覆盖，预览、批准、撤回、回退对已有查询和新查询的影响分别核验。G 另验第 27–29 代完整合成轨迹 |
| X06 | 通过 | H reusedControlThreeRequiresNewTableObservationAndReview 同帧同号换表、PID 复用和旧批准均零次，全部重新核对后成功一次。changedReviewTargetCannotConsumeApproval 走 Operator |
| X07 | 通过 | H Qwen、DeepSeek 两种合成会话断线，旧会话关闭，更换调用 ID 重提同一输入，两组工具各一次。缺上下文时停止 |
| X08 | 通过 | P 独立进程持锁期间其他申请失败，释放后旧请求被拒。H escapeTargetsDesktopWhileAnotherCardIsWaiting 双 Esc 后桌面零次操作，另一卡片查询正常完成 |
| X09 | 通过 | H 版本引用和凭据替身隔离，配置事务冲突后原引用不变，清理中断后重新打开。撤销引用后拒绝再次使用。原端点与模型只登记引用。首次导入标记和时限同事务落盘，重复激活只有一个代次，换来源被拒。未修改真实钥匙串 |
| X10 | 通过 | S 纯内存接收后中断 78，无数据库，旧命令无法推进，外部一行。P 旧会话拒绝，新任务允许。仅日志不能续跑，完整模式保留阻断 |
| X11 | 通过 | H abandoningOneRecordingDoesNotAuthorizeALateMicrophoneCallback 放弃后旧回调不解除新阻断，再放弃后正向动作一次。recordingAndInterpretationKeepTheOldBatchStopped 切换查询卡片后分别测空录音、超时、任务终止、上传挂起和解释，原写入均为零，合法补充得到新答复 |
| X12 | 通过 | P 独立回环 HTTP 服务实收请求数。503 后获准重试为 2，预算不足、退避取消和 850 ms 迟到响应各为 1，503 再 429 用尽为 2。仅第一组完成，五组模拟工具写入均为零。未知费用不作估算 |
| X13 | 通过 | P 记录写失败零修改，模拟修改后退出 73。重启遇 PID 复用、第三方修改或不明归属不覆盖，复读失败保留记录，确认归属时两次启动合计仅还原一次 |
| X14 | 通过 | S final_reservation_has_one_winner 竞争时只预留一份，重复回执只结算一次，未决不得重用。H 延后与刷新对照，X01 未开始分支复核后可重新获准 |
| X15 | 通过 | S clock_discontinuities_and_duplicate_time_across_wait_states 模型、提问、确认各注入 120 s 增量和重复事件，恢复前后在授权区间外拒绝，区间内回拨不补回预算。模型耗尽进入清理，等待不扣费。使用注入的时间事实，未修改系统时钟或令本机睡眠 |
| X16 | 通过 | D 挂起普通请求并占满 16 个订阅，第 17 个拒绝。停止独立受理，同 ID 重投不再次执行。跨会话订阅被拒，旧游标不可提交。另有 30 个不同 Run 在满订阅下连续停止，每轮第 17 个订阅均被拒。时限见实施说明 |
| X17 | 通过 | P 不同目录旧程序替身改写旧设置及凭据，旧程序存在时禁止派发，退出后重新取得锁。H 原配置未被旧副本修改。交还检查仅在开放前且证据齐全时通过。未真的运行旧程序操作桌面 |
| X18 | 通过 | P 历史、日志、恢复目录分别移入删除状态后退出 73，重启不可见且清理不复活。先删历史时仍能查询日志，再删日志时仍能接续独立恢复记录。G 删除评估依据后失效，另一个任务仍可创建 |
| X19 | 通过 | F 在确认阶段填满 16 个等待者，同时持有 36 万字节请求、图像结果和另一执行的在途工具。工具取消至清理小于 50 ms，关闭后未复用旧句柄，旧回执被拒。共享请求与图像各只释放一次，新实例能受理。迟到外部证据另由 S 按原尝试核实 |
| X20 | 通过 | S second_authorized_client_must_reconcile_before_new_run 两个独立连接同一主体，原命令和 Task 找到同一未决尝试，过期、越权、已发送均拒绝。外部证实未开始才可新建，原命令仍查旧记录，旧许可不可用。两组接收端最终各一行。H 桌面重试在独占前后核实原记录，删除后和不确定影响拒绝。签名包只读查询拒绝错误命令。未开放远程重试 |
