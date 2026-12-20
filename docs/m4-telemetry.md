# 可选的进程内跟踪

[#44](https://github.com/PetrGuan/rho/issues/44) · [#118](https://github.com/PetrGuan/rho/issues/118)。正式 CLI 没有订阅者，编译时关闭；没有选项、环境变量、磁盘日志、RPC 命令或外发服务可以启用它。Zig 宿主也默认使用空句柄。跟踪只回答“哪些操作属于同一次运行，在哪结束”，不取代[会话统计与账单](m3-usage.md)。

## Zig 宿主

在构造 `Session` 时传 `.trace = memory.context()`，或传已开始的父 span。一个记录器可供多个会话使用。`src/telemetry.zig` 的最小用法（假定已有空闲的 `session` 和 `input`）：

```zig
const trace = @import("telemetry.zig");
var records: [64]trace.Record = undefined;
var blocks: [256]trace.Block = undefined;
var memory = trace.Memory.init(&records, &blocks);
defer memory.deinit();
const prior = session.trace;
session.trace = memory.context();
defer session.trace = prior;
_ = try session.prompt(input);
var rows: [64]trace.Record = undefined;
var parts: [256]trace.Block = undefined;
const snapshot = try memory.snapshot(&rows, &parts);
```

`Memory` 独占传入的两个缓冲区，首次使用后不要移动。借用覆盖所有工作线程和回调，`join` 后才能解除绑定、销毁或重用；快照必须使用另外的缓冲区。`snapshot` 在同一个锁内复制两个有效前缀，容量不足返回 `NoSpaceLeft`，不截断。业务路径不为观测分配内存，不等待可用槽，不调用用户代码。槽满后不回收旧槽，增加 `dropped` 并丢弃本次记录；被丢弃 span 的后代也不再创建，不能误挂在其他祖先上。快照可以包含进行中的记录（`status` 和 `durationMs` 为空）。

- `id` 从 1 起只在本记录器内有效，`parent=0` 为根。`Session` 在已有所有权的工作线程上建立 `run`，退出前还原父句柄。每次执行的 `tool` 在校验之前建立，传到工作线程的 `Context.trace`；结果钩子内的同步子调用再以它为父。工具取消取自该调用的终态，不从收取结果时其他兄弟项的取消状态反推。已结算的源不能新开子项或再写入。没有线程局部“当前请求”，没有远程传播、链接或从外部反序列化的身份。
- `setup` 只在提供方确有独立可用性检查时出现，失败不会为了观测再调用一次或合成回答。`request` 包含投影、实际凭据解析、发送与解码；`summary`、`warm` 是独立请求，不等于检查点或预热写入成功。手动触发时不虚构一轮用户提问。`run` 还包括预检、工具、重试和收尾；子请求失败后恢复成功，不会抹掉此前尝试。
- 使用进程单调时钟，单位毫秒，`firstMs` 是从请求开始到首个规范化 `message_start` 的时间差，不等待可见文字。只有返回值、没有流事件的结果或启动前失败不造首包。结束块在工具槽位排序前按 `contentIndex` 采样。直接量出解码器已按索引累积的原始增量的 UTF-16 单元数，截断时也不拿补出的 `{}` 替代。
- 模型请求完成后只采最后一次累计报告。直接返回的最终回答以自身用量为准，即使此前有 `start`，或取消使得回答最终没有提交。`meter` 缺失不是免费，`total` 使用与会话统计相同的口径。流结果不确定时记录 `uncertain`，不把临时价格当完整费用；父级运行和工具不重复计入模型用量。`poll` 是内存接口上的计量规则，`pending` / `deferred` 没有计数，未实现延迟模型的网络轮询。
- 记录中没有字节切片或任意文本，不保留模型名、会话名、响应 ID、工具名、路径、参数、正文、错误信息、提示、凭据或上下文哈希。字符数、计量和时序仍可透露活动特征；由宿主管理快照。回放程序测试专用的快照描述符与可含原文的旧回放记录分开，均不进入发行版。

## 实测

`6210413`，macOS arm64、Zig 0.17.1。[标准版](measurements/m4-telemetry-macos-arm64.json) ReleaseSmall 941,184 B、ReleaseFast 1,493,568 B；[headless](measurements/m4-telemetry-headless-macos-arm64.json) 883,824 B。相对 `ede88ba` 的 ReleaseSmall 分别少 400 B、512 B。[交错各 150 次](measurements/m4-telemetry-ab-macos-arm64.json)首次 `get_state` P50/P95 3.3998/3.7947 → 3.4194/3.6852 ms，PTY 首帧 4.4986/5.0443 → 4.5002/5.0820 ms；不能据此断言启动更快。这些是编译时关闭跟踪的正式程序，不是开启内存采集的成本。

仅裁掉记录器操作仍会在每个任务里留下句柄。`99d8177` 的 headless 为 900,272 B，`otool -l` 显示 `__TEXT` 文件尺寸 721,048 B。把不使用的句柄编译为零字节后降至 720,680 B，`__DATA_CONST` 起点从 737,280 移到 720,896，省下一个 16 KiB 对齐页。此收益取决于链接布局，不是每次删除 368 B 都能省一页。

## 核对

参照固定 Pi 的[模型观察点](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/telemetry.ts#L121-L210)、[初始化失败](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/lazy.ts#L63-L93)、[内存结算](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/telemetry/src/memory.ts#L213-L277)、[空实现](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/telemetry/src/noop.ts#L4-L37)和[交错父子关系](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/telemetry/test/propagation.test.ts#L33-L72)。Rho 不按模型名聚合，也不照搬截短错误文本、动态标签、任意指标和分布式适配器。

```sh
zig build test replay -Doptimize=ReleaseSmall
python3 -B tests/compare_trace.py /path/to/pinned-pi zig-out/test/rho
```

差分使用 Node 的 TypeScript 载入能力运行固定源码，不调用模型。相同的合成片段一边生成 Pi 观察事件，一边经 Rho SSE 解码，比较首事件是否存在、状态、块索引与长度、四类 token 和费用。失败、撤销、并发、满容量、工具嵌套和未完成轮询另以 Zig 与进程测试验证。