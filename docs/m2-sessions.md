# 会话日志 · macOS arm64

对应 [#23](https://github.com/PetrGuan/rho/issues/23) 和 [设计 §10](design-spec.md#s10)。这是 Chat Completions 支持的子集，不是 Pi 数据目录的替代品。

## 选择和权限

- 默认新建。`--no-session`、`-c/--continue`、`--session`、`--session-id`、`--list-sessions`、`--import-session` 互斥；前者不创建日志。默认用户目录不可用时可指定工作树外的 `--agent-dir`。已存在但权限不安全的存储不降级绕过检查。`--name/-n` 随下一条对话记录标题，不使用标题当文件名。
- 日志位于 `<用户目录>/sessions/<cwd 的 16 位十六进制 Wyhash>/<id>.jsonl`，父目录私有、文件新建模式 0600。检查实际 cwd 和头部 ID，不依赖哈希唯一性；不跟随链接。`--session-id` 区别于 Pi 的打开或创建：**只创建**。ID 为 1–128 个 ASCII 字母、数字、`-_.`，首尾限字母数字。
- `--list-sessions` 列出当前项目头部可识别的 Rho 日志，按修改时间倒序；`-c` 从最新一项开始，对已完整检查的可判定格式错误警告并跳过（父链损坏须另行通读排除工具操作）；空列表则新建。重复 JSON 键等导致索引扫描无法完成的错误不回退。展示列表会过滤不安全的文件。`-c` 依次查验候选的权限、锁和头部，遇到不安全或占用的候选即停止；成功选中后不再检查更旧的日志。头发现最多扫描 1 MiB，不代表余下记录正常。`--session` 先找完整 ID，再匹配唯一前缀；路径限本项目的 Rho 会话目录。明确文件和完整 ID 不受头扫描预算限制。占用、I/O 错误或工具结果未配齐时停止；显式选择不会回退。
- 所有历史内容都可能暴露给本次选择的模型。恢复时只重建最后条目的父链，重建当前 system 和工具，**不执行历史调用**，不沿用工具授权或服务地址。显式模型和思考等级优先于历史。历史不改变提供方；[切换远程服务的条件](m2-http.md)。导入前检查内容，尤其不要给陌生来源的会话开放 Shell 或写权限。

## 本地搜索

```sh
rho --list-sessions --named --search 'release "node cve"'
rho --list-sessions --recent --search 're:\bbrave\b'
rho --list-sessions --all-projects --search '启动'
```

不加筛选参数仍只做原有的头部发现。筛选时读本机 Rho 日志，不切换会话、不联网。当前项目仍每行一个 ID；显式 `--all-projects` 才遍历同一用户目录的其他项目，按行输出 JSON `cwd`、`id`、`name`，避免不同目录的同名 ID 混淆。**标题、目录和搜索参数可能敏感**，不要公开输出或命令历史。搜索不打印命中的消息。

- `--named` 先按最后一次 `session_info` 过滤，清空或全空白不算有名。每个词必须在单个字段命中，不同词可分别命中标题、ID、项目路径或消息正文。只对标题、路径允许按顺序跳字。双引号短语合并连续空白，不跳字；引号未闭合时按普通空白分词，保留引号。`re:` 单独使用，按字段做忽略大小写的 ICU 正则搜索，空或非法表达式报错而不返回全库。
- 与 [Pi 的会话搜索](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/session-selector-search.ts) 相比，普通查询使用 Unicode 简单折叠；正则使用系统 ICU 而非 JavaScript。标题连续命中、其他连续命中、跳字命中分别计 0、1、2 分，总分低的优先；同分按日志修改时间倒序，不再按模糊命中的跨度细排。`--recent` 或无关键词只保留最近顺序。消息字段来自全日志各分支的原始 user/assistant 文字（包括后来隐藏的原文），用空格连接；不含 thinking、工具、系统提示、图片或编辑补丁。
- 只读私有单链接普通文件，核对头部、项目桶、文件版本和权限。不会因搜索恢复或执行日志。查询最多 1024 字节、32 词；最多 4096 个项目桶、8192 份候选、合计 256 MiB 日志，每份正文至多 64 MiB。正则设置 ICU 栈与运算步数上限。超限不发布部分列表。

## 导入与兼容

`rho --import-session 路径` 只读打开一个显式指定的普通文件，打印副本 ID。不运行 Pi 的根目录搬迁脚本，不扫描原目录。先检查 cwd；缺失时可显式加 `--use-current-cwd` 将副本绑定当前项目，已存在的其他项目不可借此覆盖。重名加 `-1`、`-2` 等，发布仍要求目标不存在；已经在本项目正确位置的原生文件不复制。

参照 [Pi session-manager.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/session-manager.ts) 的 JSONL：首个有效值必须是 session 对象。无版本/v1 线性记录生成 ID 和父链，v2 的 hookMessage 转 custom；v3 保留正文原字节。副本头为 `version:3, format:"rho-v1"`。支持普通消息、模型和思考等级、标题、custom/custom_message、usage、label。未知类型、版本和不支持的模型内容不假装可恢复。支持已记录的 `context_edit`、`compaction` 和 `branch_summary`，可手动压缩，并在切换分支时明确请求摘要。自动压缩默认关闭。

扫描按 LF 分行，最后一条完整记录可无 LF；忽略语法损坏行，恢复时报告行号。只在下次成功写入时隔开旧末行，不截断它。拒绝重复 ID、缺失/前向/循环父项和没有配齐结果的可执行工具调用。单记录 32 MiB、最多 131072 个条目、ID 合计 8 MiB、内存历史与导入各限 64 MiB；显式打开通过偏移索引选取父链，不整文件读入内存。

### 分支上的上下文编辑

用 RPC 的 `get_entries` 查找原始条目 ID；`get_messages` 返回当前投影。退出持有日志的会话后，显式选择完整 ID 或本项目日志路径，传入一个 JSON 值。命令成功时只打印新编辑的 ID，不向提供方发请求，也不执行历史调用。

```sh
printf '%s\n' '{"content":"只保留结论"}' | rho --session SESSION_ID --context-edit ENTRY_ID
printf '%s\n' 'null' | rho --session SESSION_ID --context-edit ENTRY_ID
```

- 追加一条记录，不改写来源。`null` 隐藏；再次替换仍用**原始** ID，只有活动父链上最后一次编辑生效。可编辑用户、助手、工具结果和自定义消息的 `content`（字符串或该角色支持的块数组）；助手和工具结果的字符串转换成文本块。编辑不改模型、用量、工具结果详情等元数据。不能编辑系统指令、别的分支或已在保留区之前的内容。不可新造调用身份。写入前在独占锁内验证完整投影，失败不以原文替代；持久化结果未知时遵循下文故障规则。
- 这不是删除、脱敏或撤回。原始记录仍在日志、`get_entries`、旧分支、输出文件或已生成的摘要中。隐藏工具调用不会把它的结果配给更早的同名 ID；仅隐藏结果时，请求仍补缺失结果。恢复时先按原记录验证工具配对，编辑与摘要均不能掩盖未确认的调用。
- 仅最新 `compaction` 贡献摘要，再按 `firstKeptEntryId` 保留原条目和检查点后的内容；指向自身表示不保留旧条目。被保留的旧检查点 ID 仍可查询但不重复发送摘要。后续编辑可以指向保留区内的早期消息。v1 的 `firstKeptEntryIndex` 计入头行，迁移为条目 ID；边界之前有损坏条目无法确认下标时拒绝迁移，之后的坏尾保留。模型和等级来自完整活动父链，摘要以普通用户消息包装，记录中的 `systemMessage` 不能覆盖本次系统指令或工具。遇到无效边界、错误分支或无法核实的投影，拒绝恢复，不通过 `-c` 猜另一个会话。

### 手动压缩

会话空闲时，使用终端 `/compact [关注点]` 或 RPC `{"type":"compact","customInstructions":"保留测试结果"}`。**会把当前分支的部分内容提交给当前模型，可能产生一到两次费用。** 没有待总结的历史、刚完成压缩或忙碌时不发摘要请求。默认保留约 20,000 个 token 的近期上下文；`rho --set-settings '{"compaction":{"keepRecentTokens":4000}}'` 修改用户偏好（正整数）。这个估算不是供应商的 tokenizer。

- 从投影尾部按 UTF-16 长度除以四估算，图片按 1200 token；保留边界指向原条目，不是替换记录。只在同一模型且用量晚于最后的模型变更、编辑和压缩时采用已知用量，否则按当前系统与工具声明、可见消息重新估算。不会只因为尾部有标签或元数据就丢掉未发送的输入。与固定 Pi 有意不同：保留范围从标签等元数据开始而第一条可见消息是新输入时，保留该元数据 ID，但不把已结束的上一轮当作半轮再计费一次。
- 历史和半轮前缀需要时分两次生成；已存在的摘要只交给历史更新，没有新历史时直接沿用。摘要请求不带工具声明、推理块、图片数据或失败/取消的助手正文。以编辑后的调用 ID 和名称核对每个工具结果，即使同批结果逆序也保留对应的 ID 和错误标记；不发已失去配对的结果。工具结果仅取前约 2000 个 UTF-16 单位，保留完整码点；文件清单按可见调用、结果中的嵌套调用和已有非扩展摘要的记录合并。清单描述的是调用参数，不证明每项写入都成功。
- 只接受非空且正常结束的文本。若返回工具调用、截断、中止或失败，不执行工具也不提交检查点。正式写入前先重建并检查压缩后的投影；工作线程在保持文件独占锁的情况下完成写入与同步，不占用会话状态锁，核对文件后由所有者安装。已确认的追加不因稍后到达的取消而丢弃。原始日志不缩短。取消不能撤销已发出的请求或已开始的持久化，不自动重试。
- `python3 -B tests/compare_compaction.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 核对保留 ID、估算、文件清单、实际分段和请求次数。提示措辞与 Pi 不完全相同，当前 system 从本次启动重建；用量按已返回的两段汇总。

### 内存会话的检查点

`--no-session` 同样支持手动压缩和显式开启的自动策略。**压缩减少发往模型的内容，不释放原始历史的 64 MiB 预算。** 摘要、隐藏记录和被隐藏的消息仍在内存中，达到上限会报错，不改为写盘。会话退出后不可恢复。`get_entries` 保留原始次序、指向保留边界的 ID 和每次检查点；`get_messages` 只投影最新摘要和可见的保留区。`clone` 继承原始 ID；`fork` 到较早的条目时只使用当时已存在的编辑和检查点。摘要取消或失败不安装新检查点，不撤销已有的隐藏记录。模型调用前按最小合法摘要和文件清单检查容量；恢复还要为重建系统指令、工具声明和至少一个空回答留出空间。安装前用实际摘要大小复查。

`python3 -B tests/compare_memory.py zig-out/ReleaseSmall/bin/rho` 用实际回环进程对照内存与持久化的 64 组会话、128 次连续切点选择（103 次可提交，含普通和截断工具批次），逐条比较边界引用的源消息、投影和模型请求，并检查内存模式未创建会话文件。

[实测 `0bd3911`](measurements/m3-memory-macos-arm64.json) · [标准版与 headless](measurements/m3-memory-headless-macos-arm64.json) · [内存压缩样本](measurements/m3-memory-checkpoint-macos-arm64.json)。ReleaseSmall 773,552 B，headless 736,000 B。每个新 `--no-session --no-tools` RPC 进程依次发送四条 256 KiB 合成文本，保留量设为 1 token；预热 1 次、测 10 次。含两次本机回环摘要的 `compact` 应答 P50/P95 5.7896/5.9439 ms。可见消息 9 → 2，原始记录 9 → 10，未生成 JSONL。`vmmap` 的 physical footprint 中位数从约 8.08 MB 升至 12.48 MB（含分配器驻留，不是活跃分配量或峰值）。

## 自动压缩与超窗恢复

**默认关闭。** 可在用户设置中显式启用或通过空闲 RPC `set_auto_compaction` 临时切换。项目设置不能开启。摘要和恢复都会额外调用当前模型，可能计费。请按实际模型核对窗口和输出限制；以下是进程级配置，不是已核实的模型目录：

```sh
rho --set-settings '{"compaction":{"enabled":true,"contextWindow":128000,"reserveTokens":16384,"keepRecentTokens":20000,"maxTokens":8192}}'
```

- 窗口、预留和近期保留量的默认值同上，必须是正整数。启用时窗口必须大于两项保留量之和。`maxTokens` 默认不指定；显式设置后，普通请求按估算的输入长度和安全余量收窄输出上限（本地 `max_tokens`、OpenAI `max_completion_tokens`）。恢复判定仍用原始目标，不把裁剪后的限额当成用户目标。短窗口的固定安全余量不超过窗口一半，以免 4K 窗口只能输出一个 token。
- 新提示前检查旧投影，模型回答和配对工具结果全部提交后复查。上下文**大于**窗口减预留时才按阈值压缩。最近一次编辑、换模型或压缩之前的用量不作为锚点；自动模式按当次系统指令和工具声明计算 `usage.contextKey`（仅供估算，不用于认证）；不匹配或缺失时重估。只有明确的非零总量或完整输入和输出分项才作锚点；不完整的分项标记 `contextIncomplete:true`，没有可信实际用量就重估。旧记录一侧为零且总量等于另一侧时，可能是补出的总量，按不完整处理。新记录用 `contextIncomplete:false` 区分已核实的同形总量。禁用图片时按实际发送的占位文字估算，原图仍保留在日志中。用量覆盖图片时记录 `imageProjection`，模式不同或不明时重估。不会把跨模型丢弃的推理算成可以节省的空间。旧记录不触发重发。`stop` 即使输入加读缓存超过窗口也只压缩，不重新提问。
- 仅处理当前轮明确拒绝的 HTTP 400/413/422（完整 ≤8 KiB JSON 中 `error.code` 为 `context_length_exceeded`），或已确认 `length` 且报告的输出小于原始目标，或输出为零且输入加读缓存达到窗口的 99%。不从文本猜测错误，不把缺失输出当零，不保存 HTTP 错误正文。一次运行最多一次压缩后恢复；不对恢复失败再做普通退避重试。恢复成功、执行工具后产生的新请求仍可独立处理 429。
- 恢复前追加 `context_edit(null)`，一并隐藏该助手消息和配对的工具结果。原始记录、终止原因及用量保留。被截断的工具不执行。自动续轮的切点不能越过触发本次请求的输入或待续工具批次；不能把附件图片替换为摘要后当作原问题重发。恢复后的上下文估算值（含摘要包装）必须严格小于原值和窗口，否则返回 `ContextNotReduced`，不提交也不重发。恢复只重建本次系统指令和工具声明，新的插话等到正常轮次边界再处理。摘要失败、取消、没有可压缩内容均不自动重发，也不撤销已确认的隐藏记录。没有可总结内容时不发 `compaction_start`。写入开始后取消可能晚于提交，以[结束事件](rpc.md)和日志为准。压缩期间可显式排队，`willRetry:false` 不代表没有其他输入。
- `python3 -B tests/compare_recovery.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 对照 80 组输入、缓存、截断、阈值和实际发送的请求上限。估算沿用会话投影规则，不假设与供应商分词完全一致。

[实测 `fec915f`](measurements/m3-overflow-macos-arm64.json) · [标准版与 headless](measurements/m3-overflow-headless-macos-arm64.json) · [交错 A/B](measurements/m3-overflow-ab-macos-arm64.json)。macOS arm64，Zig 0.17.1。ReleaseSmall 756,864 B，headless 718,560 B，标准版恢复 1000 条到首次状态 P50/P95 9.5989/9.9394 ms。同机与 `c2b904d` 各交错 150 次，首次 `get_state` P50/P95 3.3036/3.8115 → 3.2900/3.6404 ms，PTY 首帧 4.3518/5.0207 → 4.3471/4.8872 ms。这里测默认策略下的热启动，不是压缩请求的端到端耗时。

### 离开分支的摘要

终端 `/tree-summary ID` 或 [RPC `rho_navigate_tree`](rpc.md#在当前日志内切换分支) 的 `summarize:true` 请求当前模型总结离开的一侧。默认 `/tree ID` 仍不发请求。只取旧叶到最近共同祖先之间的内容，排除共同祖先和目标分支。选 user 或自定义消息时，目标是它的父项；如果这条消息在离开的路径上，其投影仍属于摘要输入。它的原始文本仅返回草稿，不代为提交。

使用旧分支的当前投影，尊重隐藏、替换和检查点，不重新读取已压缩掉的旧正文。这一点比固定 Pi 的原始路径收集更保守。忽略工具结果正文、推理、错误与取消回答，图片以占位符表示。已配对结果中记录的嵌套调用只提供文件路径。按 Pi 的默认窗口回退值 128,000 减去 16,384 预留量，先扣除系统说明、固定提示和用户要求，再按实际序列化内容从最近消息向前选取；旧检查点也不例外。超出预算且没有一条可选时明确失败，不执行摘要请求，另有限制 8 MiB 的序列化预算；不是实际服务能力保证。无内容、选择当前非输入叶时不发请求。返回工具调用、空白、截断或失败不采用。检查点沿用单写者协议；`parentId` 指向实际目标，`fromId` 是离开前的叶 ID。可选标签与摘要一起同步，短写或同步失败时需检查日志，不能假设磁盘无变更。

`python3 -B tests/compare_branch.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 对照共享祖先、不同根、选中用户/自定义消息、隐藏和替换，共 64 组。实际传入模型的正文标记、写回父节点和草稿分别核对。[标准版实测 `8be57ca`](measurements/m3-branch-macos-arm64.json) · [终端与裁剪对照](measurements/m3-branch-headless-macos-arm64.json)：ReleaseSmall 标准版 738,592 B、headless 682,656 B。标准版首帧 P50/P95 4.6166/5.2307 ms，恢复 1000 条至首次 `get_state` 9.7523/10.6302 ms。均为本机启动和恢复样本，不包含真实模型耗时。

### 历史与模型请求

- 历史是已发生的事件。请求另做投影：自定义消息作为 user，系统指令折叠到请求开头，不截断工具配对。遇到下一条 user、assistant 或输入末尾，只为当前批次确实缺失的 ID 补 `No result provided`。它只可能来自调用方过滤后的请求视图；磁盘恢复仍拒绝未配齐的可执行批次。绝不把补出的结果写回或触发执行。跨模型的组合调用 ID 与结果引用一起映射；同批映射冲突报错。
- 仅 provider、api、model 三者相同才重放思考块。保留 `reasoning_content`、`reasoning`、`reasoning_text` 的来源，核对带空文本的 `reasoning_opaque` 或结构化 `reasoning_details`；不把思考或签名转成可见文本。实际响应型号不同时在 `responseModel` 单列。与 [Pi 的 Chat 适配器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/openai-completions.ts#L1309-L1319) 一致，只有推理而无正文、无工具调用的 assistant 留在日志，不发空 `content:null` 消息。与 Pi 的差异：相邻明细的 ID、签名或格式冲突时不拼接，独立字段和多组明细分别保留。支持这些字段不等于验证过具体云端适配器。
- `--block-images` 和 `images.blockImages` 只影响内联图片的请求投影。混合工具结果保留原顺序；允许发送时，Chat Completions 在整批工具结果后另加一条图片消息，以批内编号和映射后调用 ID 标明图片归属。只合并相邻图片产生的占位符，不去掉同文的真实输入。事件、历史、磁盘和显式文件操作不因此脱敏。空文件的 read 结果仍按原字节给出空字符串，不替换成 `(no tool output)`。

## 故障恢复

首条 user/assistant 前不建档。首次独占创建后写入头、配置、已有消息；之后追加新记录。历史调用的参数对象保留原数值文本；含物理换行或外围空白时另存 `argumentText` 并校验一致性。提交工具请求前，按整批结果所需的索引、ID 字节和内置工具的最大结果容量检查剩余额度。额度不足就拒绝整批，不保证抵御之后的外部 I/O 或内存分配失败。单写者持有非阻塞排他文件锁，写后 fsync 并检查身份和大小，再提交内存索引。不能防御恶意同用户进程，不保证断电零丢失。同步失败、关闭失败或短写可能留下部分甚至完整记录，**不要自动重试**。先核对文件尾部、目标文件和已执行命令，再显式打开核对过的日志或开始新会话。日志不是撤销机制。

## 验证

`zig build install replay test -Doptimize=ReleaseSmall -p zig-out/ReleaseSmall`。`python3 -B tests/compare_context.py /path/to/pinned-pi zig-out/ReleaseSmall/bin/rho` 将 256 组分支和压缩组合逐条与固定 Pi 的 `buildSessionProjection` 核对，同时检查原始条目和叶 ID。仅差分脚本需要能加载 TypeScript 的 Node 与已安装依赖的 Pi 检出。仅运行会话进程样本：`python3 -B tests/e2e.py zig-out/ReleaseSmall/bin/rho zig-out/ReleaseSmall/test/rho -k jsonl`。测试在隔离 HOME 内生成记录和本机 HTTP 请求，不读真实会话或密钥。`tests/bench.py` 的 `journal` 是两次脚本化回复和一次实际 read，`restore_1000` 是打开 1000 条合成消息到首个 RPC 状态响应，均包含进程启动。

[原始数据](measurements/m2-sessions-macos-arm64.json) · `712474b`，Apple M5 / macOS 27.3 arm64，Zig 0.17.1。每项每档预热 5 次、交错 50 次。ReleaseSmall 签名后 **516,320 B**（比引入日志前增加 56,480 B，包含 JSONL 索引、投影、迁移及写入检查），ReleaseFast 752,816 B；无新增随包动态库。ReleaseSmall 热启动 `--version` P50/P95 为 3.2792/3.6768 ms，空 RPC 状态 3.1464/3.3544 ms，带日志读工具重放 2.7756/3.0189 ms，恢复 1000 条到首个状态响应 9.4081/9.9606 ms。10 个空闲进程的单实例 physical footprint 中位数 1,736,704 B。未测冷启动、实际推理或断电恢复。

后续 [请求投影 `ef50038` 原始数据](measurements/m2-projection-macos-arm64.json)：同机同工具链，ReleaseSmall 570,896 B，ReleaseFast 851,408 B。ReleaseSmall `--version` P50/P95 3.3094/3.7740 ms，空 RPC 3.2680/3.7023 ms，两轮回环 HTTP 含一次 read 5.6676/6.1970 ms。

[分支投影 `030bf94`](measurements/m3-context-macos-arm64.json)：ReleaseSmall 661,840 B，ReleaseFast 968,032 B，ReleaseSmall 恢复 1000 条至首个 RPC 应答 P50/P95 9.6250/10.6553 ms。[管理命令 A/B](measurements/m3-context-edit-ab-macos-arm64.json)：临时 37,371,912 B 日志，首条 `omit` 加 190 条各 192 KiB 的 user；`printf null | /usr/bin/time -l rho --session trial --context-edit 0`，每次恢复同一合成输入，交错顺序，预热 5 次、每版 50 次。相较本 PR 初版 `77d2c35`，只构建编辑后投影，进程最大 RSS 中位数从 88,522,752 降至 47,611,904 B，含进程与同步写入的 P50 从 282.4716 降至 190.0858 ms。RSS 包含共享页，不等于私有内存。

[手动压缩 `70dff65`](measurements/m3-compact-macos-arm64.json) · [终端/headless](measurements/m3-compact-headless-macos-arm64.json)。ReleaseSmall 标准版 720,368 B、headless 681,376 B；标准版比 `1a9c002` 多 36,272 B（5.30%），`__text` 增加 20,672 B，包含规划、独立摘要请求、预览与提交，不新增直接链接库。标准版 1000 条恢复 P50/P95 9.4455/9.8538 ms，终端首帧 4.4578/5.6301 ms。首帧单独测量的 P95 高于前次记录；用相同两版二进制[三批交错对照](measurements/m3-compact-ab-macos-arm64.json)（各预热 5、实测 50 次），首帧 4.4432/5.1522 → 4.4607/5.3202 ms，首次 RPC 状态 3.3362/3.9441 → 3.3316/3.9831 ms。未测真实云端摘要延迟或费用。
