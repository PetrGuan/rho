# M3 · 会话用量与费用

[用量、费用与缓存 #45](https://github.com/PetrGuan/rho/issues/45) · [聚合与来源 #140](https://github.com/PetrGuan/rho/issues/140)

## 读取统计

交互终端键入 `/session` 查看合计。RPC 在空闲、无待处理输入或问题时发送 `{"type":"get_session_stats"}`，用 `data` 读取[完整结果](rpc-examples.json)。这是一次只读查询；不会执行工具、请求模型、切换模型、修改日志或发起预热。

- `sessionId`、已有文件的 `sessionFile`、`userMessages`、`assistantMessages`、`toolCalls`、`toolResults`、`totalMessages`。按**整份原始日志**统计，包括各分支、隐藏的尝试、压缩舍弃的内容和系统消息。工具调用指收到的声明，不等于执行次数。`totalMessages` 与固定 Pi 一样只数 `type:"message"`（含 `role:"custom"`），不数独立的 `custom_message`、`context_edit`、检查点和用量记录。`--no-session` 按对应的原始内存条目统计。不能用当前 `get_messages` 或多次事件快照求和。
- 恢复和切换只重建视图，不增加用量。fork、clone 的副本也包含继承的记录；本命令不跨会话结算，不能把多份副本相加当作账单。未保存的失败摘要只有终止事件里的已知用量，不在日志合计内。统计是记录所示的用量，不是外部账户对账。
- `tokens` 的 `input`、`output`、`cacheRead`、`cacheWrite` 相加得到已分类总数。每一部分的 `total` 取它与 `totalTokens` 中较大的值；先逐次核算再合并，不会用另一段不完整的分项覆盖仅有总数的摘要请求。合计可能大于可分配的分项之和。可能提供的 `reasoning`、`imageOutput` 是输出子集，`cacheWrite1h` 是写缓存子集，不再累加到总数。保留缺失和显式 0 的区别；Chat Completions 与 Pi 一样在有用量但未报告推理时填 0。超出可持久化的整数范围时饱和并标 `overflowed`。
- `cost` 是记录中最可信的总额，不把分项再加一次。**未知为 `null`，已知免费为 0**。无计量条目时合计从 0 起算；助手、摘要缺少价格或价格无效时不会把其余已知部分报成完整总价。未标用量的普通工具不视作模型计费项。`totalFromProvider` 仅当存在用量且所有部分都标明供应方报告时为 true。估算、混合或缺失均为 false。数值按上游双精度契约处理，不作货币转换。
- `costBreakdown` 按已知金额降序、未知在后；全零项不列出。助手优先使用 `responseModel`，缺失时取 `model`。`key` 是显示文字；请用 `provider` 和 `model` 区分同名项，不要拆 `/`。工具和两种摘要进入 `Tools/summaries`，嵌套工具只计父结果已经合并的用量。独立 `usage` 按所标模型计量，不进入模型上下文。存在 `kind:"cache_warm"` 时另列 `cacheWarm` 和 `nonWarm`，两者均为总数的子集，不是附加费用。也会统计导入的预热条目；恢复不会启动其旧定时器。
- `contextUsage` 仅针对当前模型的可见上下文，使用[压缩估算](m2-sessions.md#自动压缩与超窗恢复)，不是累计用量。`contextWindow` 是配置窗口（默认 128000），不是供应商能力证明。最近压缩之后尚无可用的新测量时，`tokens`、`percent` 为 null。无模型时省略整个字段。

控制线程把查询交给单个可取消的只读任务。查询期间 `get_state.isReadingStats` 为 true，可用 RPC `abort` 或终端 Ctrl+C 取消；收回任务前切换、提问和再次查询返回 `Busy`。单次管道关闭 stdin 仍等待已受理的只读应答。已知损坏记录拒绝不完整统计，读取前后验证同一个日志。磁盘按偏移逐条读取需要检查的助手、工具、摘要及用量记录，合计至多 64 MiB。最多 1024 个分组、1 MiB 分组键；超限返回错误，不输出半份统计。

## 缓存未命中估算

`/session` 在可能重复付费时单列提示。RPC `get_session_stats.cacheWaste` 仅在有未命中时出现，包含 `missCount`、`missedTokens`、`missedCost` 和 `lastMiss`。**这是根据记录估计的重叠量，不是额外的账单**，不会再加到 `cost`，也不会触发预热或写日志。

- 与 [Pi 的扫描](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/cache-stats.ts#L56-L163) 一样按物理顺序比较助手请求，包含不同分支。取前后提示 token 数的较小者，减去本次读缓存量，严格超过 1024 才计。只有本段曾报告缓存活动时才推断未命中；提示量为 0 时不推进参考点。压缩和分支摘要重置比较起点，模型变化不重置。成功的 `cache_warm` 更新参考点但自身不算未命中；其他独立用量和工具不更新它。与 Pi 不同，仅成功发出预热、始终没有非零读写缓存计数时，不能推断本机服务支持缓存，也不会据此报告未命中。
- `lastMiss.idleMs` 来自前一参考点至本次的记录时间差，优先取消息时间，否则取条目的 ISO UTC 时间，倒序按 0 处理；`modelChanged` 比较供应商和实际响应模型，预热后不会因所选别名与响应 ID 不同就报切换。时间或模型无法确认时省略对应字段。没有校验两份提示逐字相同；编辑、分支改道、服务端缓存粒度等都可能影响结果。
- 若当前记录提供分项价格，使用普通输入和写缓存的加权单价，减去读缓存单价，差值最低为 0。没有读取量、缺少所需分项或金额溢出时，相关估价和累计估价为 `null`。与 Pi 的目录回退不同，不用本次启动的费率猜历史价格。`tests/compare_cache.py` 覆盖 100 组普通消息、独立用量、预热、压缩、分支摘要、别名与噪声边界。

## 一次空闲预热

**默认关闭，可能额外收费。** 仅限 `--mode rpc` 明确给出本机 `--model` 和回环 `--base-url`。`--cache-warming` 只在本次进程生效，不采纳持久设置、项目选项或会话授权。只有确认本机服务支持前缀缓存、单 token 输出限制且价格已知时才开启。示例数字是假设的每百万 token 美元价格，不是内置目录。

```sh
rho --mode rpc --model MODEL --base-url http://127.0.0.1:8080/v1 \
  --cache-warming '{"ttlMs":300000,"input":5,"output":25,"cacheRead":0.5,"cacheWrite":6.25}'
```

- 需同时给出四种费率（有限非负，至多 1,000,000）和缓存寿命 `10000 < ttlMs < 2000000`。只考虑正常请求的 `stop` 回答和可用的提示用量。按 15% 空闲续问概率估算：丢失缓存的增量为写缓存（写费率为零时用普通输入）减读缓存；预热成本为读该提示加一个输出 token。预计净节省至少 0.05 美元才安排。这些费率仅用于决策，不替换实际账单。服务端行为无法由本机验证。
- 相对原请求开始时间，等待 TTL 的 90%，至少提前 10 秒；只允许消耗预留时间的一半，且不超过 30 分钟空闲上限。例：5 分钟 TTL 在第 270 秒计划刷新，第 285 秒之后即放弃。在决策前后、发送前及连接完成后再判定。原生宿主可提供决策钩子，不自动加载扩展。没有流式期间的并发预热，不循环续费。
- 用原请求的可见前缀、源条目身份、代次、模型和实际请求字节核对，重建时只改 `max_tokens` 为 1，不包含触发本次预热的助手回答。会再次发送原来的历史、附件和工具声明；返回的内容不展示也不执行。只做一次独立传输，不使用普通重试、续轮或超窗恢复。新提示、通过预检的会话切换、资源重载和 `abort` 会取消旧候选，写入开始后的取消可能太晚；已发送的请求即使取消也可能收费。迟到或失败不写预热条目。成功只追加独立用量，优先用 `responseModel`，不改变选择或上下文。持久化失败仍遵循[日志写入规则](m2-sessions.md)，不会自动补写或重发。
- [RPC 事件](rpc.md#可选的缓存预热事件) · [上游计时与决策](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/cache-warming.ts#L43-L108) · [调度与取消](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/cache-warmer.ts#L194-L295) · [前缀身份](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/sdk.ts#L362-L381)。`tests/compare_warming.py` 核对 64 次空闲决策及计时范围，Zig 假钟与本机回环另验边界和真实请求体。

## 实测

### 缓存未命中

`c950483`，macOS arm64、Zig 0.17.1。[标准版](measurements/m3-cache-macos-arm64.json) ReleaseSmall 923,728 B（对 `7bc2cec` +880 B），ReleaseFast 1,460,736 B；[headless](measurements/m3-cache-headless-macos-arm64.json) 882,816 B（+16,256 B）。默认关闭预热时[交错各 150 次](measurements/m3-cache-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.4057/3.8515 → 3.4187/3.8576 ms，PTY 首帧 4.5285/5.2503 → 4.5622/5.0447 ms。

[查询压力样本](measurements/m3-cache-loop-macos-arm64.json)：已恢复的会话，用户与助手交替，8 个实际响应模型，首轮后的每次助手用量均可推断未命中。各预热查询 5 次，实测 50 次。1,000 条查询 P50/P95 2.8646/2.9561 ms，10,000 条 27.6185/28.0155 ms；后者核对 4,999 次未命中及单列估价，预跑后与实测结束时 physical footprint 均约 16.9 MiB。样本与下方初次计量实测不同，不作同场耗时差分。

### 空闲预热

`df1a705`，macOS arm64、Zig 0.17.1。[标准版](measurements/m3-warm-macos-arm64.json) ReleaseSmall 922,848 B（对 `6c0218e` +18,624 B，+2.06%），ReleaseFast 1,444,320 B；[headless](measurements/m3-warm-headless-macos-arm64.json) 866,560 B。默认关闭时[交错各 150 次](measurements/m3-warm-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.3832/3.7825 → 3.3948/3.7652 ms，PTY 首帧 4.5242/5.0312 → 4.5173/5.0381 ms。

[本机回环](measurements/m3-warm-loop-macos-arm64.json)：单进程 `--no-session`，每次新会话。预跑 5 次后测 50 次，目标延迟 120 ms，服务端收到普通与预热请求的间隔 P50/P95 122.4784/123.2749 ms；收到预热请求至客户端解析结束事件 0.4908/0.6602 ms。另将测试进程 `SIGSTOP` 约 6.01 秒，超过 5.5 秒截止时间，`SIGCONT` 后只见原始 1 次请求，0 次刷新。未测实际休眠、远程缓存命中或真实价格。

### 会话统计

`a3477ce`，macOS arm64、Zig 0.17.1。[标准版](measurements/m3-usage-macos-arm64.json) ReleaseSmall 904,224 B（对 `fc8974d` +38,704 B，+4.47%），ReleaseFast 1,411,488 B；[headless](measurements/m3-usage-headless-macos-arm64.json) 848,864 B。与主线[交错各 150 次](measurements/m3-usage-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.4421/3.7849 → 3.4855/3.8247 ms，PTY 首帧 4.5710/5.0662 → 4.5929/5.0613 ms。

[已恢复会话的查询](measurements/m3-usage-loop-macos-arm64.json)：用户和助手交替，8 个实际响应模型。RPC 预热 5 次再测 50 次，从发送 `get_session_stats` 到客户端解析完整应答。1,000 条 P50/P95 2.6668/2.7883 ms，10,000 条 26.3693/26.9829 ms。代价是保留更多计量字段：10,000 条恢复后、首次查询前，交错各 3 次 `vmmap` physical footprint 中位数约 16.2 → 16.9 MiB，预热后及测完 50 次仍约 16.9 MiB。不含网络与冷盘，不推断更长会话的内存上限。

## 费用来源

恢复保留 `usage.cost` 的可用分项、总额和来源。当前没有为任意本机模型推测单价。显式本机 Chat Completions 服务若返回完整的 OpenRouter 兼容计费字段，按其报告记录：`cost` 必须是有限非负数，`is_byok` 必须为布尔。为 true 时再加 `cost_details.upstream_inference_cost`；仅当该值明确为 null，才取上游 prompt 和 completions 两项之和。`server_tool_cost` 已在外层总额内。完整累计帧替换前值而不重复计入；新的主要用量数字没有对应价格时不沿用旧价。

这只是本机服务的声明，不代表第三方账单已核实。不根据模型名或返回内容选择路由；固定 OpenAI 端点不采用这个本机扩展。在线 OpenRouter 目录和服务仍见 [#127](https://github.com/PetrGuan/rho/issues/127)。

[Pi 会话统计](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L4451-L4550) · [合并与分组](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/usage-totals.ts#L31-L102) · [报告金额](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/utils/openrouter-cost.ts#L30-L56)。`python3 -B tests/compare_usage.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 对照 64 组合成会话及 48 组本机计费字段；使用 Node 的 TypeScript 支持、Pi 依赖与已生成的目录数据，不请求在线目录。差分不比较窗口估计和 Pi 未知价格填零行为。
