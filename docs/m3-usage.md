# M3 · 会话用量与费用

[用量、费用与缓存 #45](https://github.com/PetrGuan/rho/issues/45) · [聚合与来源 #140](https://github.com/PetrGuan/rho/issues/140)

## 读取统计

交互终端键入 `/session` 查看合计。RPC 在空闲、无待处理输入或问题时发送 `{"type":"get_session_stats"}`，用 `data` 读取[完整结果](rpc-examples.json)。这是一次只读查询；不会执行工具、请求模型、切换模型、修改日志或发起预热。

- `sessionId`、已有文件的 `sessionFile`、`userMessages`、`assistantMessages`、`toolCalls`、`toolResults`、`totalMessages`。按**整份原始日志**统计，包括各分支、隐藏的尝试、压缩舍弃的内容和系统消息。工具调用指收到的声明，不等于执行次数。`totalMessages` 与固定 Pi 一样只数 `type:"message"`（含 `role:"custom"`），不数独立的 `custom_message`、`context_edit`、检查点和用量记录。`--no-session` 按对应的原始内存条目统计。不能用当前 `get_messages` 或多次事件快照求和。
- 恢复和切换只重建视图，不增加用量。fork、clone 的副本也包含继承的记录；本命令不跨会话结算，不能把多份副本相加当作账单。未保存的失败摘要只有终止事件里的已知用量，不在日志合计内。统计是记录所示的用量，不是外部账户对账。
- `tokens` 的 `input`、`output`、`cacheRead`、`cacheWrite` 相加得到已分类总数。每一部分的 `total` 取它与 `totalTokens` 中较大的值；先逐次核算再合并，不会用另一段不完整的分项覆盖仅有总数的摘要请求。合计可能大于可分配的分项之和。可能提供的 `reasoning`、`imageOutput` 是输出子集，`cacheWrite1h` 是写缓存子集，不再累加到总数。保留缺失和显式 0 的区别；Chat Completions 与 Pi 一样在有用量但未报告推理时填 0。超出可持久化的整数范围时饱和并标 `overflowed`。
- `cost` 是记录中最可信的总额，不把分项再加一次。**未知为 `null`，已知免费为 0**。无计量条目时合计从 0 起算；助手、摘要缺少价格或价格无效时不会把其余已知部分报成完整总价。未标用量的普通工具不视作模型计费项。`totalFromProvider` 仅当存在用量且所有部分都标明供应方报告时为 true。估算、混合或缺失均为 false。数值按上游双精度契约处理，不作货币转换。
- `costBreakdown` 按已知金额降序、未知在后；全零项不列出。助手优先使用 `responseModel`，缺失时取 `model`。`key` 是显示文字；请用 `provider` 和 `model` 区分同名项，不要拆 `/`。工具和两种摘要进入 `Tools/summaries`，嵌套工具只计父结果已经合并的用量。独立 `usage` 按所标模型计量，不进入模型上下文。存在 `kind:"cache_warm"` 时另列 `cacheWarm` 和 `nonWarm`，两者均为总数的子集，不是附加费用。当前仅核算已有预热条目，[主动预热 #119](https://github.com/PetrGuan/rho/issues/119) 单独验收。
- `contextUsage` 仅针对当前模型的可见上下文，使用[压缩估算](m2-sessions.md#自动压缩与超窗恢复)，不是累计用量。`contextWindow` 是配置窗口（默认 128000），不是供应商能力证明。最近压缩之后尚无可用的新测量时，`tokens`、`percent` 为 null。无模型时省略整个字段。

控制线程把查询交给单个可取消的只读任务。查询期间 `get_state.isReadingStats` 为 true，可用 RPC `abort` 或终端 Ctrl+C 取消；收回任务前切换、提问和再次查询返回 `Busy`。单次管道关闭 stdin 仍等待已受理的只读应答。已知损坏记录拒绝不完整统计，读取前后验证同一个日志。磁盘按偏移逐条读取需要检查的助手、工具、摘要及用量记录，合计至多 64 MiB。最多 1024 个分组、1 MiB 分组键；超限返回错误，不输出半份统计。

## 实测

`a3477ce`，macOS arm64、Zig 0.17.1。[标准版](measurements/m3-usage-macos-arm64.json) ReleaseSmall 904,224 B（对 `fc8974d` +38,704 B，+4.47%），ReleaseFast 1,411,488 B；[headless](measurements/m3-usage-headless-macos-arm64.json) 848,864 B。与主线[交错各 150 次](measurements/m3-usage-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.4421/3.7849 → 3.4855/3.8247 ms，PTY 首帧 4.5710/5.0662 → 4.5929/5.0613 ms。

[已恢复会话的查询](measurements/m3-usage-loop-macos-arm64.json)：用户和助手交替，8 个实际响应模型。RPC 预热 5 次再测 50 次，从发送 `get_session_stats` 到客户端解析完整应答。1,000 条 P50/P95 2.6668/2.7883 ms，10,000 条 26.3693/26.9829 ms。代价是保留更多计量字段：10,000 条恢复后、首次查询前，交错各 3 次 `vmmap` physical footprint 中位数约 16.2 → 16.9 MiB，预热后及测完 50 次仍约 16.9 MiB。不含网络与冷盘，不推断更长会话的内存上限。

## 费用来源

恢复保留 `usage.cost` 的可用分项、总额和来源。当前没有为任意本机模型推测单价。显式本机 Chat Completions 服务若返回完整的 OpenRouter 兼容计费字段，按其报告记录：`cost` 必须是有限非负数，`is_byok` 必须为布尔。为 true 时再加 `cost_details.upstream_inference_cost`；仅当该值明确为 null，才取上游 prompt 和 completions 两项之和。`server_tool_cost` 已在外层总额内。完整累计帧替换前值而不重复计入；新的主要用量数字没有对应价格时不沿用旧价。

这只是本机服务的声明，不代表第三方账单已核实。不根据模型名或返回内容选择路由；固定 OpenAI 端点不采用这个本机扩展。在线 OpenRouter 目录和服务仍见 [#127](https://github.com/PetrGuan/rho/issues/127)。

[Pi 会话统计](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L4451-L4550) · [合并与分组](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/usage-totals.ts#L31-L102) · [报告金额](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/utils/openrouter-cost.ts#L30-L56)。`python3 -B tests/compare_usage.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 对照 64 组合成会话及 48 组本机计费字段；使用 Node 的 TypeScript 支持、Pi 依赖与已生成的目录数据，不请求在线目录。差分不比较窗口估计和 Pi 未知价格填零行为。
