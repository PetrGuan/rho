# Chat Completions 传输 · macOS arm64

参照 [传输 #11](https://github.com/PetrGuan/rho/issues/11)、[Chat #12](https://github.com/PetrGuan/rho/issues/12)、[系统回环验收 #152](https://github.com/PetrGuan/rho/issues/152) 与 [设计 §8](design-spec.md#s8)。这不是 Responses、Codex 或 GitHub Copilot 登录入口。

另有供原生宿主使用的 [Responses 与 Codex 协议模块](m4-protocols.md)，不改变 CLI 的提供方选择或登录方式。

## 选择与费用边界

- 直接 `--model openai/ID` 或 `--provider openai --model ID` 选择 OpenAI，只使用 `https://api.openai.com/v1/chat/completions`。ID 由使用者选择，不根据可用密钥猜测。也可在用户设置指定 `{"defaultProvider":"openai","defaultModel":"ID"}`，这会让之后未指定其他模型的请求默认发送到远程。**远程服务会收到提示、系统信息、历史、允许发送的附件和工具结果，可能产生费用。**
- 如果用户已保存 `localBaseUrl` 或用户目录因隔离策略不可用，`openai/ID` 可能是旧脚本使用的本地名称，简写会报歧义，必须用 `--provider local --model openai/ID` 或 `--provider openai --model ID` 消歧。普通 `--model ID`、`--model local/ID` 和 `--base-url` 均指向 `local`，不附加任何账号凭据。显式 `--provider` 后模型名不能改路由；使用[目录引用或思考等级后缀](m4-catalog.md#按引用选择模型)时只解析同一提供方的名称。只允许 `http://` 或 `https://`、`127.0.0.1` 或 `localhost`、明确端口和简单路径；始终规范为 `127.0.0.1`，证书也须匹配此 IP。禁止重定向、自动代理、URL 里的账号/参数和跨提供方回退。OpenAI 与 `--base-url` 互斥，忽略 `OPENAI_BASE_URL`。
- 项目即使受信任，也不能选择网络目的地、开启远程提供方、覆盖远程型号或修改其默认思考等级。用户设置是独立的，日志不授予联网或工具权限。仅同一提供方继承已存思考等级。将含 OpenAI 历史的分支恢复到本地、从本地恢复到 OpenAI 或改用不同远程型号时要求直接给出 `--model`（[分支来源和本地切换限制](rpc.md#本地模型切换)）；明确指定会向本次目标发送既有历史，务必先核对来源。RPC 从启动到退出使用同一提供方。
- OpenAI 在预检和每次发送前核对[用户凭据与环境的优先级](m4-credentials.md#openai-离线检查与请求)。显式选择远程路由不能绕开不可用的用户状态目录。键不写入会话、请求 JSON、诊断或工具子进程的环境。用户明确授予的 Shell 拥有用户权限，不是防止读取其他进程或文件的沙箱。不要把秘密直接放进提示、附件或工具参数。目前不在真实传输中执行 OAuth 或自动登录。

## 时限和恢复

系统 libcurl，HTTP/1.1，每次使用独立的传输句柄，TLS 最低 1.2，系统信任与主机名校验均启用。没有新增打包动态库。关闭 `Expect: 100-continue` 的自动协商和跳转，不申请重发；HTTP 错误只按状态分类，不把错误正文当成 SSE。连接上限 5 秒；从开始到最终响应头、到达响应头后的读空闲、整个请求分别默认 60 / 60 / 300 秒。可用 `--header-timeout-ms`、`--idle-timeout-ms`、`--request-timeout-ms` 传入 1–3600000 毫秒。总期限包括同步回调耗时，回调受下游背压时不能强行抢占，系统等待每次最多 50 ms。完成须满足传输完整与协议终态，取消或断流不代表远程服务未处理请求，**不会重发结果未知的请求**。请求已发出却未取得完整模型终态时，文本模式保留错误原因并提醒核查；事件和历史在相应助手消息标记 `requestOutcomeUnknown:true`。

`curl_multi_perform` 只在当前请求工作线程同步回调，解码器和取消状态不逃逸，移除句柄与 join 完成后才允许交接。SSE 分片与工具批次在 [chat.zig](../src/providers/chat.zig) 解码，HTTP/TLS 在 [http.zig](../src/providers/http.zig)，历史投影见[会话说明](m2-sessions.md)。

## 会话级重试

默认关闭。只有用户设置 `rho --set-settings '{"retry":{"enabled":true,"maxRetries":3,"baseDelayMs":2000}}'` 或空闲 RPC 显式开启才允许再次请求；受信任项目也不能开启或放宽它。重试仍可能产生费用。传输层不重试。只处理普通模型轮次中已确认拒绝的 HTTP 429，或确认未发出任何请求的连接失败。已收到模型内容、HTTP 5xx、认证失败、超窗、截断、取消、断流、结果不明、工具或摘要失败均不走这个预算。[超窗恢复](m2-sessions.md#自动压缩与超窗恢复)是独立、默认关闭的策略。与 Pi 的差异：不从响应正文或可伪造的错误字符串猜测重试资格。

- 第一次请求不算重试。`maxRetries` 默认 3，范围 0–8；`baseDelayMs` 默认 2000，按次翻倍，受 `maxAgentDelayMs`（默认 60000）限制。HTTP `Retry-After` 与 `retry-after-ms` 是下限，不为迁就本地设置而缩短。无效或超过 `retry.provider.maxRetryDelayMs`（默认 60000，0 表示不设用户上限）时不重发。毫秒设置和服务端等待最多 1 小时。每次运行仍受整体轮数上限约束。
- 不重放老工具或重复添加提示。失败助手记录保留在 `get_entries`，追加 `context_edit(null)` 隐藏失败尝试后再等。无会话文件时仅在内存保留这两种视图。Ctrl+C、`abort`、`abort_retry` 均可在等待期取消，等待中的排队输入不会因此丢失。详见 [RPC 事件](rpc.md#运行和轮次边界)。

## 离线验收

`zig build test` 使用独立临时 HOME 和回环端点。额外的 `src/http_probe.zig` 仅为测试程序根，使用临时 CA、固定回环 HTTPS 和假键，不安装。正式二进制不含该路由，测试不需要云端凭据。覆盖已信任临时证书、拒绝自签名和 IP 不匹配、跨源 303/307、认证/限流/服务器错误、417、头/空闲/总期限、首片先于 EOF、取消切换、慢管道与未完整的 HTTP 实体。端点互操作只在本机模拟，未实测任何付费型号。

## 同机测量

`1504476` · Apple M5，macOS 27.3 arm64，Zig 0.17.1。`python3 -B tests/bench.py zig-out/ReleaseSmall zig-out/ReleaseFast` 的[样本](measurements/m2-http-macos-arm64.json)：签名后 589,216 / 884,944 B。ReleaseSmall 空 RPC 首次状态 P50/P95 3.2452/3.4367 ms；两轮回环含一次 read 到退出 5.6194/6.0890 ms。10 个空闲进程的单实例 physical footprint 中位数 1,736,704 B。

`python3 -B tests/bench_transport.py <上版 ReleaseSmall> <本版 ReleaseSmall>` 的[交错 A/B](measurements/m2-http-ab-macos-arm64.json)：每档预热 5 次，实测 50 次。两版均只直接链接系统 libSystem 和 libcurl，无新增运行时下载。旧档是同一工具链的 `9a84222` 构建。不是无网络库对比，也不是 TLS 握手基准。

| ReleaseSmall | 上版 | 本版 |
|---|---:|---:|
| 签名后字节 | 587,632 | 589,216 |
| `--version` P50/P95，ms | 3.4941 / 3.9509 | 3.4945 / 3.9342 |
| 创建进程到回环 HTTP 首条 `text_delta` P50/P95，ms | 5.0285 / 5.4534 | 4.9942 / 5.5444 |
| RPC 首轮后较首轮前 physical footprint 增量中位数（5 次，B） | 802,816 | 835,584 |

首轮内存还包含工作线程和历史，不把它归因于单一库。未测冷启动。

### 会话级重试的开销

`7c552ec` · [标准版](measurements/m3-retry-macos-arm64.json) · [终端和裁剪版](measurements/m3-retry-headless-macos-arm64.json)。ReleaseSmall 标准版 739,520 B，较 `a08514b` 增加 928 B；headless 700,736 B。标准版 10 个空闲 RPC 进程的单实例 physical footprint 中位数 1,818,624 B，恢复 1000 条至首次状态 P50/P95 9.9207/10.4958 ms。

[初版的单次测量](measurements/m3-retry-loaded-macos-arm64.json)时机器负载很高，不能用它估计重试代码的影响。另做了[同机交错 A/B](measurements/m3-retry-ab-macos-arm64.json)：每项每版 3 批，各预热 5 次、测 50 次，按次轮换顺序。`get_state` P50/P95 3.4205/3.9858 → 3.4345/3.7942 ms，PTY 首帧 4.4873/5.2626 → 4.5332/5.1349 ms。测的是默认关闭时的启动成本，不含服务端等待或冷启动。