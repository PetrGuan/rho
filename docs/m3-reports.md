# M3 · 本地问题报告

[诊断与报告 #40](https://github.com/PetrGuan/rho/issues/40) · [隐私与确认 #114](https://github.com/PetrGuan/rho/issues/114)

## 先离线查看

交互终端空闲时键入 `/bug`。只统计当前可见消息，不执行模型、工具或模板，不发送、不写文件。此命令不接收描述文字；在 RPC 和 `-p` 里发送 `/bug` **仍是普通提示**。

已有 Rho JSONL 会话或 `--mode json` 的事件文件时，可以单独运行下面的命令。`--bug-report` 必须是第一个参数；它在加载配置、用户目录和模型之前处理输入。只读 stdin，双终端时不等待输入。stdout 是一行 JSON；提示和失败只走 stderr。

```sh
rho --bug-report < events.jsonl
# 要保留预览，在私有目录新建一个文件，不要重定向到原日志：
(umask 077; set -C; rho --bug-report < events.jsonl > report.json)
```

原始日志可能包含提示、文件、命令输出或密钥，切勿当作 `report.json` 发送。另行运行报告命令，不会改变原进程的结果；如果使用 Shell 管道，请自行保留原进程退出状态。

## 报告能说明什么

`rho-report-v1` 只输出固定版本、构建平台与 headless 标记，用户、助手和工具结果的数量，是否曾看到 `requestOutcomeUnknown:true`，以及按来源、严重性和公开错误类别合并的次数。不是把任意 JSON 删除几个敏感键后再发送。**所有输入文本**，包括 URL、查询、配置、ID、路径、栈、自由文本、提示及工具结果，均不原样复制，也不输出其哈希。不能明确分类的错误归 `other`；同来源、同级别的不同未知错误也会合并。数量与错误类别本身仍可能敏感，请检查预览。

- 会话统计 `message` 物理记录（包括其他分支和隐藏记录）；事件输入统计 `message_end`，不再算增量、`turn_end` 或 `agent_end` 快照。不要拼接同一会话的事件与日志来计算消息数。报告不是计费依据。没有看到未知结果标记并不能证明请求成功。
- 支持 `diagnostic`（`source`、`severity`、`code`）、`error` / `warning` / `info`、助手内 `diagnostics`、失败的 RPC 应答、压缩和分支摘要错误，以及以 `rho: ` 开头的单行诊断。运行时依旧按类型和原始消息对重复的绑定诊断去重，只写 stderr。
- 支持由宿主明确传入的单行 `{"type":"crash","kind":"fatal_error"}`、`uncaught_exception` 和 `terminal_lost`；`rho: TerminalLost` 也归为终端丢失警告，而非程序崩溃。不会收集系统崩溃转储、安装信号栈回溯钩子、自动记录或清除崩溃文件。未输入的崩溃不会出现在报告里。
- 一行一个 JSON 对象，LF 或 CRLF，允许最后一行无 LF；不认识的事件忽略，非法 JSON 拒绝整次生成。输入上限 64 MiB、单行 32 MiB、131072 条非空记录；每个 JSON 对象也受深度与扫描上限约束。逐行处理，不重建会话，不修改源文件。

## 实测

`827f1f6`，macOS arm64、Zig 0.17.1。[标准版](measurements/m3-reports-macos-arm64.json) ReleaseSmall 865,520 B（比 `c0d6f87` 多 18,208 B，+2.15%），ReleaseFast 1,345,824 B；[headless](measurements/m3-reports-headless-macos-arm64.json) 811,152 B。与主线[交错各 150 次](measurements/m3-reports-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.4692/3.8526 → 3.4785/3.7441 ms，PTY 首帧 4.5576/4.9680 → 4.5737/4.9930 ms。

[离线报告](measurements/m3-reports-loop-macos-arm64.json)：每条消息含 700 B 文本，每 8 条有 1 条受限错误。文件预先打开作 stdin，从启进程到退出，各预热 5 次再测 50 次。1,000 条（810,140 B）P50/P95 7.4034/7.7149 ms，10,000 条（8,111,390 B）42.6627/43.3690 ms。各另测 5 次 `/usr/bin/time -lp`，两组 peak memory footprint 中位数均为 1,933,720 B。长单行另受该行解析内存影响，不是所有日志的峰值上限；不含网络提交或冷盘。

## 可选：交给自己控制的本机接收器

没有默认收件方，不连接 Pi、Radius、GitHub 或模型服务。若没有自己信任的接收器，停在本地预览即可。示例端口 `8910` 必须替换为实际端口。

```sh
rho --bug-report --submit 8910 < events.jsonl
# 检查 stdout 的完整 JSON 以及 stderr 的地址；取消就停在这里。
# 仅在决定发送时，用上一步给出的 64 位十六进制摘要，并再次输入原始文件：
rho --bug-report --submit 8910 --confirm DIGEST < events.jsonl
```

第一步只预览，零请求。第二步重新生成，相同目标和同一份脱敏字节才会发送。摘要是 `SHA256(URL + LF + stdout)`，包含最后的 LF；用作内容核对，不是接收方身份验证或一次性凭据。不要把之前的 `report.json` 当作原始输入。每次显式确认都是一次独立提交。

固定向 `http://127.0.0.1:PORT/rho/reports` POST `application/json`，不用代理、登录信息或自定义地址，不跟随跳转，不自动重试。接收器必须返回 `204 No Content` 才算确认；只表示本机接收器确认，不证明存储或转发。连接限时 1 秒，总限时 5 秒。发送后取消、断流或未确认时可能已收到，先查接收器。接收器由用户提供，Rho 不控制其后续行为。

与 [Pi 的报告收集](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/bug-report.ts#L19-L224)、[崩溃记录](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/crash-log.ts#L112-L163) 和[交互提交](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/bug-report.ts#L50-L187) 不同：不附加会话、不让模型写摘要、不打包 ZIP、不接入上游提交服务。`python3 -B tests/compare_reports.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 用 64 组合成数据核对助手数量、错误和中止次数、崩溃类别及嵌套敏感值排除，不要求两个报告的完整字段相同。
