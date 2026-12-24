# M2 · macOS Bash

[授权示例](../README.md#允许执行命令) · [#18](https://github.com/PetrGuan/rho/issues/18) · [#81](https://github.com/PetrGuan/rho/issues/81) · [#82](https://github.com/PetrGuan/rho/issues/82) · [#153](https://github.com/PetrGuan/rho/issues/153)

本开发版的非交互调用只接受启动命令行上的 `--allow-effects shell`，可与 `write` 组合。`--tools bash` 不授权，排除项优先。只在授权项目和当前运行内有效；子调用及钩子改写后均复核。**Shell 可以做任何当前用户可以做的事**；工作目录是起点，不是沙箱。只继承 PATH、HOME、TMPDIR、USER、LOGNAME、LANG、LC_ALL、LC_CTYPE、TERM（若存在），不传供应商凭据、BASH_ENV、协议输入和无关描述符。环境筛选不能阻止命令自行读取文件或访问网络。

- [`child.zig`](../src/platform/child.zig)：`posix_spawn` 从已核验的目录句柄启动独立会话，用一条管道接收 stdout 和 stderr，避免两者互相堵塞。`waitid(WNOWAIT)` 观察退出，保留 PID 直到最后一次进程组操作完成，`waitpid` 回收。信号以 128 + 信号编号表示。可选 `timeout` 单位秒，正数，上限 2147483.647 秒。未指定时没有命令总超时，但观察到 shell 本身退出后，最多再等 2 秒收集后台输出。命令最长 128 KiB。
- Shell 已退出而管道仍打开时，每段迟到输出重置 100 ms 空闲宽限。超过总超时或取消时尽力停止并终止同一进程组；和 Pi 不同，空闲超限也会停止该组并明确报告 `inherited`。已关闭管道的后台任务、离开原进程组的后代不承诺回收。清理后写端仍然存活时报告 `ProcessOutcomeUnknown` 并停止本轮的后续副作用。已确认的 shell 退出码和输出是否关闭是两件事，不把未知状态当作成功，不重发命令。
- [`command_output.zig`](../src/tools/command_output.zig)：模型最多看尾部 2,000 行或 50 KiB；JSON `tool_execution_end.result.structuredContent` 可取至多 1 MiB 的解码正文（超出保留头尾，省略标记计入上限）。`tool_execution_update` 是可合并的预览，不能用来拼接完整输出。命令执行完毕后再结算日志，失败不改变已取得的退出码。
- 触发显示截断才尝试在当前用户私有临时目录创建 `0600` 随机日志，保留原字节，每次最多 64 MiB。关闭和身份检查成功才返回 `details.fullOutputPath`；保存失败给出 `fullOutputError`，仍提供可用的内存内容。日志可能包含敏感信息，使用后请自行删除。`--no-session` 不阻止工具本身产生副作用。

Pi `fae621042`：[bash.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/bash.ts#L119-L206)、[child-process.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/utils/child-process.ts#L54-L137)、[output-accumulator.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/output-accumulator.ts#L63-L221)。`zig build test` 使用临时目录、本机 HTTP 和独立重放子进程。

`structuredContent.shell_exit_ms` 与 `output_closed_ms` 是相对启动的单调时钟观测值，不是内核精确时间。前者只记录进入清理前观察到的退出，后者可包含清理耗时。没观察到时省略，不用 0 代替。输出回调失败仍须回收并确认管道关闭，无法确认时优先报告 `ProcessOutcomeUnknown`。`exit_code` 是已回收进程的状态，不能取代 `reason`。

## 独立的 Windows x64 宿主接口（未实机验收）

`zig build build-windows-shell -Doptimize=ReleaseSmall` 仅交叉编译 `zig-out/test/rho-windows-shell.exe`，不执行，不进入发行包。不是 Windows CLI。`rho_windows_shell.run` 仅供已完成授权的宿主工作线程使用；显式传入可信的 PowerShell 程序和工作目录绝对路径，不搜索 PATH，不继承宿主凭据环境，标准输入为 NUL。命令作为单个 `-Command` 参数交付。Shell 仍有当前用户权限，Job 不是沙箱。

创建进程时同时指定继承句柄表和 Job，系统不支持则拒绝启动，不退回按 PID 枚举。宿主须传入进程级 `inheritance_lock`，所有会继承任意句柄的其他启动路径必须共用它；做不到时不得启用此模块。锁只覆盖创建可继承句柄到关闭父端副本，冲突返回 `SpawnBusy`，未启动命令。

stdout/stderr 共用管道。与 macOS 共用空闲、超时和取消策略；Windows 还终止 Job 内已关闭输出的后台进程。确认活动进程数为零、根进程退出和管道 EOF 才返回结果；未知状态禁止重试。接收端 `push` 必须有界、不可阻塞。宿主可使用 `Accumulator(File)`，以每次调用的 arena 保存解码尾部和结构化头尾；`File` 提供 `open/write/publish/discard`，只有安全关闭后才返回完整原字节文件路径。`run` 成功后调用 `finish(true)`，失败时只 `deinit`，不发布文件。非 UTF-8 输出按替换字符解码，宿主须自行确认 PowerShell 及外部程序的输出编码。

输出只能结算一次。`finish` 再次调用不重新发布日志，也不能把未确认 EOF 的输出改为完整；结算后的 `push` 返回 `OutputAlreadyFinished`。写日志失败不阻止继续收集内存尾部。解码或分配错误导致收集本身失败时丢弃暂存，后续 `finish` 保留原错误。

## 分平台手动验收

在 macOS arm64 上用 `zig build build-shell-units -Doptimize=ReleaseSmall` 一次编译以下两个单元程序。此步骤不运行程序，也不改变发行包。各自在隔离的可写目录中执行，不需要模型、账户或网络；只运行自己从可信源码构建的文件。

| 平台 | 手动运行 | 记录退出码 |
|---|---|---|
| macOS arm64 | `env -i HOME=/var/empty PATH=/usr/bin:/bin ./rho-macos-shell` | `echo $?` |
| Windows 10/11 x64，安装系统 Windows PowerShell | `.\rho-windows-shell.exe` | `$LASTEXITCODE` |

文件位于 `zig-out/test/`，分别复制到目标机器。保存源码提交、操作系统版本、架构、构建档、完整单元输出和退出码。两端都应退出 0，不能以交叉编译或单边结果代替另一端运行记录。

- 两端分别用 Bash 和 PowerShell 合并 stdout/stderr，期望 `outerr` 和退出码 7。另让根进程以 9 退出，保留持管道的休眠后代。正常宽限到期应为 `inherited`；另外两次只在操作系统报告根进程已退出，且非阻塞读取或 `PeekNamedPipe` 确认空管道仍有写端后，分别把截止时间收紧到退出后 40 ms 或发出取消。断言 `timeout` / `aborted`、原退出码 9、单次触发以及最终 EOF。没有后代的对照组必须正常退出且不触发探针。测试钩子不伪造进程退出、时钟或管道事件。
- 两端均用内存日志替身覆盖跨字节 UTF-8、创建/写入/关闭失败、重复结算和不完整输出。macOS 另核对模型提示与结构化结果。替身不能证明真实文件系统的 ACL 或落盘行为，Windows 也不据此获得 CLI 支持。

## macOS 历史测量

[PR #160](https://github.com/PetrGuan/rho/pull/160) 的产品提交 `815cbbb`，Zig 0.17.1、Apple M5、macOS arm64 27.3。[共同场景原始测量](measurements/m2-shell-macos-arm64.json) 由 `python3 -B tests/bench.py zig-out/ReleaseSmall zig-out/ReleaseFast` 生成（退出 0）：ReleaseSmall 安装程序 387,024 B，较文件工具版本增加 18,656 B。热启动 P50 3.2369 ms，RPC 首次 `get_state` P50 3.2188 ms。它们不是模型推理或子命令耗时。四个构建档的 `zig build install replay test` 在启用可选 APFS 测试时分别通过 69 项 Zig 和 37 项进程测试。
