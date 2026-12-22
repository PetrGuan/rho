# Rho RPC · JSONL

`rho --mode rpc [--no-session] --model MODEL --base-url http://127.0.0.1:PORT/v1`。调用方必须保持 stdin 开放；每次写入一条 UTF-8 JSON 和 LF 并刷新。stdout 只发逐行协议，stderr 是诊断。先启动读取者再发命令；持续排空输出，不能等命令结束再读。EOF 处理未终止的最后一行，然后取消 UI 等待和活动请求，清理工具并退出。

```json
{"id":"p","type":"prompt","message":"inspect example.txt"}
{"id":"p","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}
{"type":"agent_start"}
```

第一行为输入，余下是返回起点。`started` 是启动确认，不表示模型或工具成功。跟踪到 `agent_settled`，再查询原始记录或发下一条命令。`queued` 表示输入已排队；`handled` 表示输入钩子接管，不启动新的 run。以独立字符串 `id` 关联响应，不把无 ID 的事件自动归入最后发出的请求。`agent_end` 不是结算。若进程异常退出或未得到预期响应，结果可能未知，不能自动重发。

```json
{"id":"s","type":"get_state"}
{"id":"later","type":"prompt","streamingBehavior":"followUp","message":"summarize"}
{"id":"a","type":"abort"}
{"id":"e","type":"get_entries"}
```

控制命令与事件共用一个输出者。单个运行线程同步交付一个借用事件，命令线程读完事件后才释放；慢消费者不会积压整段输出。RPC 管道写入连续约 5 秒没有进展会失败。在单个大响应的短写间仍读取控制输入，`abort` 或 EOF 可先取消当前工作，命令应答仍按完整帧发送。`turn_end` 写出后最多先派发 256 条已读安全命令再决定是否续轮；越过该上限的按后续派发时状态处理。普通 `agent_end` 后不再给旧 run 排队；自动压缩期间仍可显式排队。切换目标先做字段和路径预检；已持锁文件（包括同一文件的大小写别名）返回 `SessionBusy`，尚未建档的 ID 仍可作唯一前缀查询。切换本身按 FIFO 处理；其后紧接的 `abort` 即使切换失败也可先中止旧 run，但不跨越可能启动下一次运行的提问。普通预读上限 256 条或 8 MiB；另留一条及 8 KiB 控制容量，背压期间连预留也耗尽时取消当前运行并发出诊断，不丢弃队列或重发请求。输入记录上限 8 MiB；坏 JSON、坏 UTF-8 或超长记录单独返回 `command:"parse"` 失败。未知/不支持的命令保留原 `id` 与 `command`。例外是 `id` 和命令名连同错误应答预留量都无法放进协议帧时：返回不回显 ID 的 `Invalid id`，不执行命令，控制指令预读也遵守这一限制。`extension_ui_response` 是按 UI 请求 ID 关联的回执，不再答复；确认框接口只供宿主接入，正式程序目前不加载扩展，**不会从 RPC 获取副作用授权**。

## Zig 客户端

`build.zig` 导出 `rho_rpc` 源模块（macOS，Zig 0.17.1，链接 libc）。也可在宿主构建里直接以 `src/rpc_client.zig` 为模块根。它和 [独立测试驱动](../tests/client_probe.zig) 不装入 CLI。没有额外后台线程或 JavaScript 运行时。示例中的 `executable` 和 `cwd` 都是可信绝对路径；`environment` 是显式 `NAME=value` 列表，默认空，不把宿主的凭据或终端令牌隐式传给子进程。启动前按 CLI 语法检查参数，拒绝切换到非 RPC 模式、管理操作和位置提示。默认丢弃子进程 stderr，可传调用方拥有并排空的独立 `stderr` 文件描述符。不要在别处回收这个子进程或忽略 SIGCHLD。

```zig
const rpc = @import("rho_rpc");
var client = try rpc.Client.spawn(gpa, .{
    .executable = executable, .cwd = cwd,
    .args = &.{ "--no-session", "--model", "m", "--base-url", "http://127.0.0.1:8080/v1" },
});
errdefer _ = client.close() catch {};
const disposition = try client.promptAndWait("inspect", listener, rpc.prompt_timeout_ms);
_ = disposition; // started 已收到 agent_settled；操作结果仍要看事件
_ = try client.send(.{ .type = .get_state }, handler, rpc.command_timeout_ms);
while (client.pendingCount() != 0) if (!try client.step(100)) break;
const status = try client.close();
_ = status; // 真实 code 或 signal，不从管道 EOF 推断
```

- 单一宿主线程拥有客户端。`send` 返回自动生成的数字票号，`Handler.complete` 回调同一票号和 `Outcome`（成功或失败应答、等待超时、通道错误、进程退出等）。返回错误表示尚未登记。最多 256 个普通未决请求，命令单条 8 MiB、总待写 8 MiB 加一个 LF；为 `abort` 和 UI 回执分别预留一帧及 8 KiB，仍按 FIFO 写出。响应单行上限 64 MiB，深度 128、JSON token 数最多 131072。长树请改用扁平 `get_entries`。宿主持续调用 `step` 推进读、写、事件和单调时钟截止。`false` 表示通道已终止；已接受的等待项只完成一次。退出码可用 `exitStatus` 查询；`close` 结束剩余等待、释放内存并有界回收，无法核实时返回错误。
- `subscribe` 返回订阅 ID，`unsubscribe` 在下一次事件生效。每次对快照分派，回调上下文至少存活至本次分派结束。`Listener.notify` 得到 `Event`，`ui_id` 非空表示独立 UI 请求；确认请求可用 `answer(id, true/false/null)` 回答或取消。所有应答和事件切片只借用到回调结束，若需保留请复制。回调不得阻塞或重入 `send`、`step`、`promptAndWait`、`close`。
- `promptAndWait` 先订阅再发出 prompt，流式交付事件，不累计整个历史。默认建议命令超时 30 秒、整次等待 60 秒。`handled` 和 `queued` 不等待运行事件。拒绝时 `Listener.rejected` 可在回调中取得服务端返回的原因。只有已收到 `agent_start` 和 `agent_settled` 才结束 `started` 的等待；`agent_end` 不算。手动发出 prompt/steer/follow_up 或一次运行状态不明后，后续事件归属不能确定，请自行跟踪事件，不能继续混用 `promptAndWait`。
- **超时只表示等不到结果**，不是取消或未执行的证据。不重发，迟到或重复的应答不当作事件。已发完整帧的单次超时不影响其他等待项；半帧超时必须关闭命令流，不能把下一条命令拼到半条 JSON 后面。子进程 stdin 断开，未发送完整的请求报写失败；仍按原截止时间等待已完整发送的应答。写方向关闭后继续 `step` 才能接收收尾事件；没有应答在等待时，保留到 EOF、确认退出或断写后约 1 秒。仅忽略半帧 EOF 对应的一条无 ID `parse` 失败。坏协议终止连接，不靠重新发送恢复。`close` 先送 EOF，之后才逐级请求结束，不能撤销外部操作。

`zig build client-probe -Doptimize=ReleaseSmall -p zig-out/ClientOnly` 构建独立测试驱动；指定 `--client-probe zig-out/ClientOnly/test/rho-client-test` 可用 `tests/e2e.py` 的 `-k test_client_` 单独验证。`c3837dc` 上 `otool -L` 只列 libSystem，驱动含测试代码共 260,208 B，不是库的增量体积。[同期 CLI 样本](measurements/m3-client-macos-arm64.json) ReleaseSmall 684,096 B，启动至首次 RPC 状态响应 P50/P95 3.5300/4.2921 ms。该测量来自 Python 宿主，非 Zig 客户端吞吐测量。

## 可选的缓存预热事件

只有直接启用[一次空闲预热](m3-usage.md#一次空闲预热)的进程才会出现 `get_state.cacheWarming`。`state` 为 `inactive`、`scheduled`（附 `nextInMs`）或 `refreshing`。计时和刷新均不算正在生成助手消息。`cache_warm_start` 表示尝试开始，不等于已发送；成功后 `entry_appended.entry` 是 `type:"usage", kind:"cache_warm"`，然后 `cache_warm_end.success:true`。失败或取消只发结束事件（`success:false`，含错误和可用的未知结果标志），不附模型响应或工具事件。用 `abort` 取消计时或正在进行的刷新；`abort_retry` 只控制正常请求的退避。接收者要在 `agent_settled` 后继续读事件，不能把独立的刷新当成之前命令的第二次应答。原生客户端将刷新事件和相应的用量 `entry_appended` 交给会话订阅者，不转给 `promptAndWait` 的单次监听器。

切换会话先验证目标，预检失败不取消旧预热。取消正在准备或传输的预热时，最多保留一条已通过本地校验的前台命令；收回旧任务后才继续，不重放输入钩子或重新按前缀选择会话。期间仍可查询状态，新的竞争命令返回 `Busy`，显式 `abort` 也中止等待中的命令。落盘同步由工作线程执行；发布期间仍能读取状态和原投影，`get_entries`、新提问和切换可返回 `Busy`。`abort` 应答等待任务结束；已确认的追加即使遇到晚到的取消也会发布。

使用[虚拟路由](m4-virtual.md)的 Zig 宿主会在 `get_state.model` 保留 `api:"rho-virtual"` 的用户选择，实际请求及助手消息则命名物理模型。`entry_appended` 可包含 `type:"custom"` 的分支路由状态；它不是提示或工具请求。正式 CLI 不接受注册指令。`--no-session` 的 `get_entries` 和本地导出现在也保留 `model_change` 和 `thinking_level_change`，包括普通字面型号。`get_messages` 不包含它们。按条目 `type` 和 `id` 读取，不要把消息位置当作原始序号。

## 本地模型切换

```jsonl
{"id":"models","type":"get_available_models"}
{"id":"choose","type":"set_model","provider":"local","modelId":"team/chat-a"}
{"id":"next","type":"cycle_model"}
```

Rho 的可选列表是[启动时限定的范围](m4-catalog.md#本地模型范围)，不是在线账号查询。没有本地端点或使用 OpenAI 时返回空列表，不允许动态切换。绑定本地端点后，提供 `--models` 时只列出其成员；未提供时至多列启动参数或设置指定的本地默认型号。返回最小模型标识，不含地址、请求头、凭据或未经核实的能力。

`set_model` 逐字匹配 `provider` 和 `modelId`，不解释冒号或通配符。选择当前型号不变更等级。`cycle_model` 向前循环；当前型号在范围外时选首项，空列表或当前位置是唯一成员时返回 `data:null`。只在空闲且没有待回答问题或排队输入时切换。先校验应答预算和会话，再切换；切换不发模型请求，不改全局设置。切换后的等级按显式 `--thinking`、范围内等级、启动配置的默认值依次选择，不把上一个型号临时改过的等级带过去。`--block-images` 和工具授权不变，已排定的旧预热取消，预热权限不跟随新型号。下一次提问重新声明系统信息和工具，并按原有记录机制保存模型变更。已保存的历史和用量不重写。

与 Pi 的[命令入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/rpc/rpc-mode.ts#L488-L509)和[模型切换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L2764-L2851)相比，Rho 不跨提供方，切换本身不立即追加日志。`new_session` 用启动默认值；磁盘分支与已存会话仍按启动时的显式型号、已存选择或原配置恢复。跨提供方恢复许可只属于启动时直接指定的提供方与型号。切到其他本地模型后不能沿用该许可导航到 OpenAI 分支，也不能先恢复这个分支再切到未获许可的型号。按整条活动父链判断，不因后来的本地请求、拒绝、编辑或压缩而解除。使用 OpenAI 生成或继承上述历史的压缩记录和分支摘要携带 `rhoOpenAIHistory:true`，即使只生成摘要而未提问、或复制时没有原分支也保留限制。旧日志中没有来源标记的摘要无法反推出已丢失的来源。

## 命令矩阵

[33 条命令的请求与实际输出](rpc-examples.json)来自正式程序和本机假服务。每一项 `stdin` 是一次输入，`stdout` 是按到达顺序记录的响应及事件。按命令查阅，不是可任意重排的会话脚本；重建顺序见 [rpc_matrix.py](../tests/rpc_matrix.py)。样本保留原始调用 ID、父链、工具和用量，只规范化临时路径、时间和随机会话头 ID。`invalid` 单列未知命令和语法错误。目前 31 项支持或部分支持、2 项明确拒绝；不含 Rho 扩展和反向 UI 回执。

```sh
python3 -B tests/check_rpc.py /path/to/pinned-pi
python3 -B tests/rpc_matrix.py zig-out/bin/rho  # 输出当前样本，人工核对差异
```

更新任一命令时，同步核对命令联合、成功响应、服务端、客户端、下表和样本。`zig build test` 逐条比较实际输出。`get_entries` 样本含被隐藏或压缩的原文，`get_messages` 则是投影；`clear_queue` 样本分别列出排队的两种输入。`clone` 在生成过程中另核对来源日志字节未变。UI 请求取消、未回答时 EOF、慢读和子进程 exit 43 分别由 [RPC 进程测试](../tests/rpc_cases.py) 和 [客户端测试](../tests/client_cases.py) 注入，不伪装成真实扩展已启用。

参照 [Pi RpcCommand](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/rpc/rpc-types.ts#L20)、[派发](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/rpc/rpc-mode.ts#L401)、[客户端](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/rpc/rpc-client.ts#L203)。表中字段不含公用的 `type`、`id?`；“否”统一返回 `success:false`，无对应副作用。

| 名称 | 支持 | 请求字段 | 返回 data 与影响 |
|---|---|---|---|
| `prompt` | 是 | message, images?, streamingBehavior? | disposition；忙时须指定 steer / followUp |
| `steer` | 是 | message, images? | disposition；加入插话队列 |
| `follow_up` | 是 | message, images? | disposition；工具和插话之后交付 |
| `abort` | 是 | — | 等待当前操作停止；不撤销已发生的副作用 |
| `clear_queue` | 是 | — | steering / followUp；清除未取走的文本和图片 |
| `new_session` | 部分 | parentSession? | cancelled；先结算旧 run 再重绑，不支持 parentSession |
| `get_state` | 是 | — | sessionId、sessionFile?、sessionName?、已选模型、等级、运行和排队状态 |
| `set_model` | 部分 | provider, modelId | 精确选择启动范围内的本地模型，返回 id、provider、api |
| `cycle_model` | 部分 | — | 下一个本地 model、thinkingLevel、isScoped；没有切换目标时为 null |
| `get_available_models` | 部分 | — | models；已绑定本地端点的可选范围，不查询远程账号 |
| `set_thinking_level` | 是 | level | 空闲时修改，随下一次提问保存 |
| `cycle_thinking_level` | 是 | — | level；按 CLI 等级轮换 |
| `get_available_thinking_levels` | 是 | — | levels；本地协议可传的等级，不证明后端支持 |
| `set_steering_mode` | 是 | mode | all / one-at-a-time，当前进程 |
| `set_follow_up_mode` | 是 | mode | all / one-at-a-time，当前进程 |
| `compact` | 部分 | customInstructions? | 空闲时手动生成摘要；返回 summary、firstKeptEntryId、tokensBefore、estimatedTokensAfter、usage、details |
| `set_auto_compaction` | 部分 | enabled | 空闲时切换本进程的自动压缩，不修改设置 |
| `set_auto_retry` | 部分 | enabled | 空闲时启用或关闭本进程的安全重试，不修改用户设置 |
| `abort_retry` | 是 | — | 仅中止正在等待的重试，不取消已经启动的请求 |
| `bash` | 否 | command, excludeFromContext? | — |
| `abort_bash` | 否 | — | — |
| `get_session_stats` | 部分 | — | 空闲时按整份原始记录计量；费用未知为 null，包含按模型分组、预热小计和缓存未命中估算，见[用量与费用](m3-usage.md) |
| `export_html` | 部分 | outputPath? | 只将原始活动分支导出至私有 exports/；仅接受 .html 文件名，返回 path |
| `switch_session` | 部分 | sessionPath | cancelled；只打开同项目已有 Rho 日志，不从内存模式切换到磁盘 |
| `fork` | 是 | entryId、position? | cancelled、text?；默认 before 仅用户消息，返回待编辑的原文；Rho 扩展 at 保留所选条目 |
| `clone` | 是 | — | cancelled；以当前叶节点为目标的 at，复制活动父链 |
| `get_fork_messages` | 是 | — | messages：全部原始 user 的 entryId、text（跳过空文本） |
| `get_entries` | 是 | since? | entries、leafId；按物理日志顺序，含非活动分支，since 不含自身，未知 ID 报错 |
| `get_tree` | 是 | — | tree、leafId；空闲时按父链返回全部原始条目、解析后的标签和子节点 |
| `get_last_assistant_text` | 是 | — | text 或 null；跳过没有文本的失败、取消和工具消息 |
| `set_session_name` | 是 | name | 空闲时更新标题；已有文件立即追加，未建档时随第一条对话保存 |
| `get_messages` | 是 | — | messages；[活动分支的消息投影](m2-sessions.md#分支上的上下文编辑)，含有效的上下文替换、compactionSummary、branchSummary，不是原始日志 |
| `get_commands` | 是 | — | commands；模板和 `skill:名称` 的描述、来源与作用域，无注册命令时为空 |

### 手动摘要

`compact` 的 `customInstructions` 可选，使用[当前模型请求摘要](m2-sessions.md#手动压缩)，可能计费。接受后发 `compaction_start`，完成时先发 `compaction_end`（`reason:"manual"`、`willRetry:false`、成功带 `result`，失败带 `errorMessage` 和已知的 `usage`（如有），请求结果不明时带 `requestOutcomeUnknown`），再按命令 ID 应答。期间可用 `get_state` 查询 `isCompacting`，`abort` 请求中止，等待实际结果期间仍可查询状态；开始落盘后可能已确认提交，以 `compaction_end` 为准。已有待处理的 abort 时再次请求会返回 `AlreadyAborting`。有排队输入时不启动手动压缩，不丢弃队列。`--no-session` 的[检查点保留在内存](m2-sessions.md#内存会话的检查点)，不减少原始记录占用的空间。

[自动压缩与超窗恢复](m2-sessions.md#自动压缩与超窗恢复)默认关闭。`set_auto_compaction` 只修改本进程的策略，接受布尔值 `enabled`。`get_state` 返回 `autoCompactionEnabled` 和 `isCompacting`。自动压缩使用 `reason:"threshold"` 或 `"overflow"`，`compaction_end.willRetry:true` 才表示继续中断的轮次；`false` 不排除另有已排队输入或工具自然续轮。与 [Pi 的恢复上限分支](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L3294-L3314)一致，再次超窗时会单独发一个失败的 `compaction_end`，不再启动压缩；不要按开始/结束事件数量判断空闲。检查点写入到安装之间，`get_entries` 和 `get_fork_messages` 返回 `Busy`，状态查询和取消仍可用。已完成回答后，若在 `compaction_end` 时更改队列模式等导致下一批输入超限，不回滚检查点，不发送该批；队列保留，原回答正常结算，`agent_settled.errorMessage` 为 `Queued input retained: HistoryLimitExceeded`。仍以 `agent_settled` 结算。

### 在当前日志内切换分支

`get_tree` 空闲时返回 `tree`（根节点数组）和 `leafId`。节点包含原始 `entry`、`children` 及当前有效的 `label`、`labelTimestamp`。根按日志顺序，子节点按 UTC 时间、同一时间按写入顺序排列；无有效时间的子节点排在最后。读取预算同 `get_entries`。深树采用迭代输出；客户端若有 JSON 嵌套上限，请用扁平的 `get_entries` 和 `parentId`。

Rho 的扩展命令不计入 Pi 的 33 条。`export_html` 与 `rho_export_jsonl` 分别接受可选 `outputPath` 文件名，后者可用 `presentation:true` 增加展示记录。成功返回 `data:{path}`（绝对路径）。仅空闲且无队列、无待答问题时启动；`get_state.isExporting:true` 期间可以 `abort`。保持 stdin 开放直至收到应答；EOF 可以取消仍未提交的导出。资源需要重载时仍可导出当前原始分支，目的目录仍须重新验证。`$EXPORT_FILE` 表示测试用户私有目录下的 `exports/sample.html`。见[本地导出边界](m4-export.md)。

下例在同一份日志内移动：

```json
{"id":"go","type":"rho_navigate_tree","entryId":"ENTRY_ID","label":"checkpoint"}
```

返回 `cancelled:false` 和可选 `editorText`。仅实际有日志、无运行、无排队消息和待答问题时可用。选 user 或自定义消息会返回原始文本、把叶移到父节点；其他条目保留所选节点。不会代发草稿，不会重放工具。导航占用运行位，工作线程按记录检查取消；期间可用 `get_state` 查看旧投影的状态（`isNavigating:true`），或 `abort` 中止。取消在提交前生效时，导航命令返回 `cancelled:true,aborted:true`，不写标签。下一条追加接到新叶；未追加就退出则恢复到日志原来的末条记录。可选 `label` 将标签变更追加在新叶，标记的是所选条目，空串删除标记。普通导航未提供 `label` 时不写盘。选择较早的分支可能恢复后来被隐藏的内容；发送前请检查 `get_messages`。不从目标分支切换服务端或授予工具权限。内存会话请使用 `fork`。

**可选的离开分支摘要**：`{"type":"rho_navigate_tree","entryId":"ENTRY_ID","summarize":true}` 会在切换前用当前模型总结离开的路径，可能产生一次费用。只有 `summarize:true` 才允许传 `customInstructions`，`replaceInstructions:true` 用非空的自定义说明替代默认关注点，不替换系统安全指令。选择用户消息时，摘要附在其父节点上，原文仍作为 `editorText` 返回。生成成功后会写入摘要，即使未提供 `label` 也一样；未传 `label` 时不写标签记录。若同时提供非空 `label`，标记的是生成的摘要；空字符串清除原目标上的标签。没有离开的可见内容就不请求模型。导航成功应答按 JSON 编码后的请求 ID、草稿、摘要条目和外层字段一起检查 8 MiB 限额，超过返回 `NavigationReplyTooLarge`，不提交标签或切换分支。若生成后才超限，已发生的模型调用仍可能收费。

收到 `branch_summary_start` 后可用 `abort` 中止。生成期间 `isNavigating` 和 `isCompacting` 均为 true。`branch_summary_end` 带 `aborted`，以及成功时的 `generated`、失败时的 `errorMessage` 和可用的用量、未知结果提示。实际叶改变后、命令应答前发 `session_tree`，此时新投影已安装。成功时 `summaryEntry` 是新写入的原始摘要记录。失败或提交前取消不会安装新分支；已确认的写入不能撤销。见[分支摘要范围](m2-sessions.md#离开分支的摘要)。

`set_session_name` 仅在空闲时接受非空标题，去空白后上限 4096 字节。已建档时追加 `session_info`；未建档时等待首次对话，纯内存模式只更新状态。标题对整个会话生效，不是条目标签。

[树导航实测 `dbb2e4d`](measurements/m3-tree-macos-arm64.json) · [首帧和两档就绪时间](measurements/m3-tree-headless-macos-arm64.json)。ReleaseSmall 标准版 684,256 B、headless 645,296 B。Apple M5、macOS arm64、Zig 0.17.1，预热 5 次、各 50 次，标准版首帧 P50/P95 4.4646/4.8558 ms，首次 `get_state` 标准版 3.4428/3.6980 ms、headless 3.3712/3.5535 ms。标准版带 1000 条记录启动到状态应答 9.6945/10.1848 ms。`tests/tree_cases.py` 另验证 3000 层单链输出，不等于任意客户端都支持此嵌套深度。

### 从历史分出新会话

```json
{"type":"get_fork_messages","id":"pick"}
{"type":"fork","entryId":"USER_ENTRY_ID","id":"before"}
```

取 `messages` 中的 `entryId`，不是会话 ID。`fork` 默认 **不包含** 选中的用户消息，返回 `{"cancelled":false,"text":"原始文本"}`，不自动发送。图片不转成文本。`position:"at"` 是 Rho 的扩展，保留指定条目；`clone` 是在活动叶上执行 at。两者成功只返回 `{"cancelled":false}`，新会话信息用 `get_state` 读取。`get_fork_messages` 列出所有分支上的原始用户文本，包括后来被编辑、隐藏或压缩的内容。**选择较早条目不会带上其后的隐藏记录。** 请在继续对话前核对 `get_messages`。

- 仅在空闲时分出会话；活动运行、确认请求或仍有排队输入时返回 `Busy`；请先消费或显式清空队列。切开工具批次会失败，包括已记录结果的 `length` 批次。宿主否决返回 `cancelled:true`，不切换、不建档。拒绝尚未写过对话的磁盘源 `UnsavedSession`；目标前缀尚无对话时，先在内存保留设置等原始条目，第一条新对话才建档。`--no-session` 一直在内存操作，复制的消息保留条目 ID，新尾部获得新会话的 ID 前缀。
- 持久化分支的 `parentSession` 是来源路径。只复制所选父链；按最后一次全局标签修改重建仍适用的书签，并重接父项与指向原标签的保留边界。复制上限 64 MiB，延迟建档时前缀与新对话批次分别计入上限，同步成功后才确认。空闲时 `get_fork_messages` 只按候选 ID 和文本合计限制 64 MiB，不受无关工具结果大小限制。为免阻塞取消，运行期间若要读超过 256 条或 1 MiB 用户记录（内存模式历史超过 1 MiB），先返回 `Busy`。发布前验证完整投影和模型选择，发布后加锁核对字节再切换。`SessionStageWriteFailed` 表示未发布即写入失败；`ForkPublishedButNotOpened` 表示副本已发布但未确认接管，请先检查会话目录；发布后的绑定失败也不删除副本。系统和工具仍由本次进程重建。

`python3 -B tests/compare_fork.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 比较 64 组原始树、父链、标签、保留边界和投影。`tests/bench.py` 的 `clone_1000` 从向已就绪的 RPC 写入命令计时到收到完整应答，另核对副本正文和来源路径。[实测样本 `44f2ca7`](measurements/m3-fork-macos-arm64.json)：Apple M5、macOS arm64、Zig 0.17.1，交错各 50 次。ReleaseSmall 664,832 B，启动并恢复 1000 条至首次 `get_state` P50/P95 9.4893/9.8605 ms，随后单独复制耗时 4.6808/4.9010 ms；ReleaseFast 1,000,864 B，复制 2.8693/3.1023 ms。

### 资源重载

`{"id":"refresh","type":"rho_reload"}` 是 Rho 扩展，ID 上限 4096 字节。空闲时重新读取[资源与信任](m3-resources.md#配置与空闲重载)，返回 `data:{count,warnings}`；`count` 为可列出的命令数。活动运行、排队、切换、确认未完成时返回 `Busy`。实际重载失败后 `get_state.resourceReloadRequired:true`，旧资源失效；`get_messages`、`get_entries`、状态与清队等仍可用，新提问和切换返回 `ResourceReloadRequired`。修正配置后可重新发起重载。不会自动重复已发出的操作。

## 运行和轮次边界

[技能与模板](m3-resources.md)在输入处理后、提问或入队前展开一次。`prompt`、`steer`、`follow_up` 还接受 Rho 扩展字段 `expandPromptTemplates:false` 同时禁用两种展开。`queue_update` 与 `clear_queue` 处理的是准备好的文本，恢复时不要作为新命令再次展开。`get_commands` 不返回文件正文。提交前校验含附件、时间戳在内的用户消息事件。入队前为两条队列（含正在预检、可能归还的条目）留足整个 `queue_update` 和原生客户端最长 `req_<u64>` ID 的 `clear_queue` 应答空间；清除前再按实际请求 ID 检查完整应答。若超过 8 MiB 或解析额度，返回 `LimitExceeded`，不改变队列。

[安全重试策略](m2-http.md#会话级重试)默认关闭。`set_auto_retry` 修改本进程的策略，不保存。重试时 `agent_end.willRetry:true` 后有 `auto_retry_start`（attempt、maxAttempts、delayMs、errorMessage）和失败隐藏记录的 `entry_appended`。等待期可用 `get_state` 的 `isRetrying:true` 或 `abort_retry`。下一次尝试重新发 `agent_start`，没有新的 prompt 应答；`auto_retry_end` 报告最终 success、attempt 和可选 finalError。恢复轮可以继续工具调用，必须仍以 `agent_settled` 为准。

运行位在输入及提供方预检前占用；此时拒绝导航和无策略的第二次提问。预检期间 `get_state` 报 `isPreflighting:true`，可查询和 `abort`；预检异常只产生失败应答，不发 `started`，之后的显式命令仍可用。排队输入在交付时逐条预检，拒绝时保留未提交项，可 `clear_queue`。忙时接受的插话不混进当前提示；预览不出队，提交成功才移除。取消不会撤销已执行命令。

原生宿主仅可在 `message_end` 前替换助手正文，不能据此修改工具身份或执行参数。与 Pi 先通知公开监听器、再落盘的顺序不同：Rho 先给最终值建立持有副本并提交，再发布 `message_end`。因此收到该事件时可查到同一版本，替换不改写先前的预览增量。所有工具结果先回填，`finishTurn` 再决策，`turn_end` 通知完成后才追加本轮延迟的自定义文本。显式结束保留未消费的队列。

嵌套调用仅在受信任的同步结果钩子中可用，沿用本次运行的工具集合、权限复查、取消和验证。单层子 ID 不重复，最多嵌套 4 层，每次运行最多 256 项；并行组内不接受需要单独执行的子工具。子结果 usage 只在直接父结果收尾时合入一次，记录随本次调用回收，不跨 run 复用。计数超出可持久化整数范围时显式标记 `overflowed`；不据此估算价格。没有默认启用的第三方扩展宿主。

`get_entries` 可能包含敏感信息，单次读取的日志正文预算 64 MiB；内存模式按首次创建该消息的会话 ID 与序号生成稳定条目 ID。切换先允许宿主取消并验证新会话及目录，再中止并等旧请求结算、解绑、关闭日志、安装和绑定目标。预检失败不影响原会话；拆除后绑定失败给出错误并退出，不假装旧实例仍然有效。模型服务地址、权限和配置来自本次启动。已回滚的内存历史额度失败通过 `agent_settled.error` 报告，可继续查询或新建会话；工具副作用或日志持久化结果不明时停止。见[会话边界](m2-sessions.md)。

离线验证：`python3 -B tests/e2e.py zig-out/Debug/bin/rho zig-out/Debug/test/rho -k rpc`；`python3 -B tests/check_rpc.py <固定 Pi 检出>` 核对三处命令表。样本只使用隔离目录、脚本化钩子和回环 SSE。

[macOS arm64 实测](measurements/m2-rpc-macos-arm64.json) · Apple M5 / Zig 0.17.1，源码 `3b676a5`。`tests/bench.py` 每项交错预热 5 次、实测 50 次。ReleaseSmall 签名后 552,992 B（比仅有会话日志时新增 36,672 B，含命令分派、快照和事件交接）；首次 `get_state` P50/P95 3.1777/3.3592 ms，恢复 1000 条记录到首次响应 9.1905/9.6599 ms。10 个空闲实例单进程 physical footprint 中位数 1,769,472 B。未测冷启动和真实模型推理。

[会话边界补齐后 `9a84222`](measurements/m2-boundaries-macos-arm64.json)：同机同工具链，ReleaseSmall 587,632 B；首次 `get_state` P50/P95 3.1717/3.4258 ms，恢复 1000 条 9.0962/9.3983 ms。10 个空闲实例单进程 physical footprint 中位数为 1,753,088 B。
