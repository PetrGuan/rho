# 登录交互的生命周期 · Zig 宿主

[#134](https://github.com/PetrGuan/rho/issues/134) 解决如何启动一次交互、取得唯一结果和停止等待。它不注册真实供应商，不借用 Pi 的客户端、商标、页面、令牌或服务。标准和 headless CLI 不带这个测试宿主；`auth list`、`auth check`、模型请求和空闲 RPC 都不因此打开监听端口。

## 谁加载，谁提交

固定 Pi 通过[变量路径](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/oauth/load.ts#L4-L53)相对模块 URL 解析 `.ts`/`.js`，独立包在[运行时安装](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/bun/runtime-setup.ts#L1-L10)时[静态登记](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/bun-oauth.ts#L13-L26)。[首次使用](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/helpers.ts#L34-L61)不等于导入，也不等于创建回调服务器。

Rho 用[同一 `Entry`](../src/auth/login.zig) 表达预登记的 `registered` 和在首次登录时由可信宿主解析的 `lazy`。不从项目路径、JSON、模型参数或环境动态装载代码。把 `entry.flow()` 传给 [`Runtime.loginWith`](m4-credentials.md#凭据提交与可用性同步--78)，不要并发直接调用底层回调。一个 `Owner` 的同一提供方串行使用一份地址稳定的 `Entry`。成功解析后复用适配器，不复用回调端口或授权状态。宿主持有各回调及其上下文直到最后一次使用结束；一次登录返回的凭据由适配器持有到 `loginWith` 返回，再由适配器清理。加载、通知、交换、轮询都要响应取消并限制耗时；没有后台遗留的交换线程。是否已保存以 `Receipt` 为准，不以浏览器页面或回调返回值为准。

## 回调与手工输入

[Redirect.run](../src/auth/redirect.zig) 只在显式调用时启动。`browser` 仅监听 IPv4 回环，端口 0 由系统分配；指定端口忙则报错，不另选。`manual` 只读终端，先独占绑定已登记的非零回环端口，等待期间不监听、不接受连接，以免其他服务收到浏览器回跳。`either` 同时等两者。`notify` 只借用本轮 URI 和随机的 128 位 `state`，由适配器构造可信授权地址。Rho 不自动打开浏览器，不代提供方实现注册、PKCE 或令牌交换。

- 一个 `poll` 循环管理前台终端和最多四个回环连接。每个请求最多 8 KiB，固定 `GET /callback`、HTTP/1.1、对应 `Host`、无正文。错路径、状态缺失或不符、重复代码等不取得本轮授权；带正确状态的拒绝结束本轮。浏览器回复固定、不可缓存，不回显参数、提供方错误正文或凭据。
- 手工输入要求主线程、同一前台控制终端，不依赖 `TERM` 或 ANSI。通知阶段 `Window.remaining` 和 `Window.wait` 见到提前输入只会中止，不接受为回跳地址。只接收对应完整回跳地址，包括本轮状态，不接受裸码。输入不回显、不记历史。Ctrl+C、Ctrl+D、Escape 或终端丢失会中止；已提交但无效的输入会结束本轮。每轮等待返回就绪后，在分派浏览器回调前先非阻塞读取终端。此时已排队的完整手工行或取消优先。合规但尚未结束的半行不阻塞浏览器；空格等非法字符无需等回车就会结束本轮。即使 `poll` 只报告网络就绪也要读取：进程被挂起时，内核可能先记录网络事件，随后才有手工输入排队。不会从 RPC 管道读取登录信息。
- 收到首个有效结果后，先恢复终端、关监听和所有备用连接，再调用一次 `complete`。浏览器胜出时只保留用于答复的那个连接；稍后的连接被关闭，而非像 Pi 那样持续监听并回 409。页面只代表收到授权，不能证明本地存储成功。中止或超时不再发布晚到的结果，也不重发操作；这不能撤销已发送给服务端的交换。

对照 Pi [回调服务器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/oauth/callback-server.ts#L52-L152)、[输入竞争](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/oauth/callback-server.ts#L243-L271)、[登录选择](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-login.ts#L36-L103)及[终端收尾](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-terminal.ts#L32-L78)。

## 设备授权

[Device.run](../src/auth/login.zig) 使用毫秒和单调时钟。适配器传入剩余有效期，不允许无限等待。默认先等再轮询，也可明确允许立即首查。间隔缺省 5 秒，最低 1 秒；`pending` 保持间隔，`slow_down` 按服务端正间隔，缺失或为零则增加 5 秒。与[固定 Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/oauth/device-code.ts#L46-L98)相比，Rho 不因减速指示而缩短已有等待。每次从上次操作结束重新计时，等待中至多每 50 ms 检查取消；轮询错误不重发，只有显式的待定或减速才继续。同步回调须遵守传入的 `Window`，不能强行打断不协作的宿主代码。

## 独立账号适配器 · `rho_accounts`

[#202](https://github.com/PetrGuan/rho/issues/202)–[#210](https://github.com/PetrGuan/rho/issues/210) 在 [原生接口](../src/accounts.zig) 上实现[供应商登录与刷新策略](../src/auth/account_flow.zig)。**不包含任何真实客户端注册、内置授权端点或新的 CLI 登录命令。** 这不是线上账号可用性声明。可信宿主只在已获准使用自己的应用注册时设置 `Registration.enabled`，并提供稳定账号标识、允许的模型、应用 ID、所需设备或验证域。未启用、缺少必需配置或方法不符均在提示和服务请求之前拒绝。禁止从工作区、Pi 或环境中的其他授权来源推断注册。

| 类型 | `Account.login` 入口与约束 | 可用路由与续期 |
|---|---|---|
| `chatgpt` | `browser`；宿主提供独立注册及设备 UUID。要求同一次状态检查通过的回调携带签发的 `client_id`，用该 ID 交换。 | 仅 `chatgpt_responses`，不能当通用 API key。每次响应必须有 `chatgpt.tokens.use.direct`；续期使用已签发 ID，替换授权范围，拒绝未轮换的刷新值。 |
| `codex` | `browser` 或显式 `device`，不自动切换。设备授权先等待，最多 15 分钟；仅轮询阶段把 403/404 视作待定，授权后只交换一次。 | 仅 `codex_responses`，不投递到 Chat Completions、Azure 或 ChatGPT。 |
| `anthropic` / `anthropic_key` | 前者选 `browser` 或 `manual`，手工输入必须有已登记的固定端口和完整回跳地址；后者仅 `api_key`。 | 都只接受 `anthropic_messages` 且各有独立模型列表。OAuth 用 bearer，续期不传登录的 URI、授权码或 scope；字面密钥用 API key 头，不续期。 |
| `google_ultra` | `browser`；宿主展示链接后立即展示服务条款，再处理匹配状态的回调。 | 仅 `google_ultra`，不使用普通 Google key 或 Vertex。仅明确的 nonce 拒绝或时钟拒绝允许各纠正一次，保留有效 nonce；传输故障不重发。 |
| `copilot` | `device`；公开域填写 `github.com`，企业域填独立的小写主机名。验证地址必须是同域 HTTPS。先等再轮询，按 `slow_down` 延长间隔。 | GitHub 身份只用于签发短期 Copilot 凭据。聊天、分类和目录只使用未过期的短期凭据；目录是登录提交后的独立调用，限流不重试也不撤销登录。 |
| `openrouter` / `openrouter_key` | 前者由独立应用通过 `browser`、`manual` 或 `either` 换取一次签发的长期密钥，后者仅 `api_key`。手工输入仍需完整回跳地址，竞争时仅首次认领能触发交换。 | 两种来源按不同账号目录保存为长期 key，不伪造刷新令牌。签发来源的 `renew` 仅在队列内检查本地状态；字面密钥不续期。`openrouter_chat`、`openrouter_images`、`openrouter_catalog` 共享该来源的 bearer，不写入目录或计费数据。 |
| `kimi_coding` | `device`；只在轮询中接受 `pending`、`slow_down`，直接接收完整令牌。 | `kimi_coding` 使用 bearer。续期必须返回刷新值；只有确定未消耗凭据的 429 或 `rate_limited` 才在时限内等待至少 1 秒后重试一次。与 Pi 不同，未知结果或 5xx 不重发。 |
| `meta` | `device`；用 `meta_identity` 单独请求 `meta_issue`。需设置或缺少模型密钥时，`meta_setup_notice` 由宿主展示可信设置入口，不回显错误正文。 | 续期位置只保存设备身份，`meta_model` 只收未过期的模型 API key。到期时重签一次，不重新登录。 |
| `xai` | `device`；验证域由注册提供，普通和完整链接都必须是同域 HTTPS。宿主用 `device_notice.preferred()` 优先展示完整链接；缺少或零间隔时等 5 秒再查。 | `xai` 使用 bearer。刷新响应省略刷新值时保留原值，空值不视为省略；仅 xAI 缺省有效期为 1 小时。 |

设备流程均要求宿主配置验证域。`rate_limited` 的参数是毫秒；仅在服务明确拒绝、旧授权尚未使用时才可返回它。续期失效授权或结果不明时停止自动交换，保留核对标记，不改用其他账号。对于 `meta`，不得把身份作为模型密钥返回；宿主须给出短期密钥的 Unix 到期毫秒值。

宿主通过 `Account.open` 传入工作区以外的独立用户目录，每个注册与账号复用一个句柄。`Host.exchange` 负责展示、PKCE、服务请求和已验证的账号身份；按 `Action` 区分授权、轮询、交换及续期，返回 `Reply`。允许使用的时钟为单调毫秒（等待）和 Unix 毫秒（凭据到期）；服务端时间纠正只用于当前请求。宿主必须遵守 `Window`、限制响应大小、使用传入的私有 arena 或同寿命内存，不得记录或在普通 JSON 中序列化授权参数。`Host.send` 只在 `dispatch` 回调中借用授权，须核对注册、目标 HTTPS 来源和模型，禁止跨源转发；不要在回调中重入账号操作。`sync_local` 只做本地可用性同步，不拉取远程目录。

账号文件位于 `.rho-account-<注册与账号摘要>/auth.json`，沿用[私有明文、锁与轮换回执](m4-credentials.md)。摘要区分提供方、账号、应用、设备和域名。该目录的凭据与锁文件受普通文件工具的路径保护，不约束显式授权的 shell。OAuth 持久化访问值、续期值、到期时间、客户端 ID、范围与可选 nonce；Copilot 的续期位置保存 GitHub 身份，字面 key 独立存储。`renew` 仅在过期后交换，结果不确定时转入人工核对，`recover` 只处理既有回执。`unsynchronized` 先检查 `storage`，已提交时用 `resync`，不要重做登录。`logout` 只删除该目录中的目标凭据，不撤销服务端身份、不修改环境或项目。`close` 停止等待并排空在途操作，所有调用方返回后才可 `deinit`。离线样本见 [账号隔离与设备流程](../src/auth/accounts_test.zig)、[回跳与续期](../src/auth/account_flow.zig)及[并发队列](../src/auth/runtime_test.zig)。

## 离线验收

```sh
zig build install login-probe unit -j2
python3 -B tests/check_login.py zig-out/test/rho-login-test zig-out/bin/rho
python3 -B tests/compare_login.py /path/to/pinned-pi zig-out/test/rho-login-test
```

`zig build test` 也运行前一个进程检查。非发行探针只接收合成适配器，既不写用户文件，也不发令牌请求。回跳状态只在临时进程间的私有描述符上传递。检查在进程退出前验证端口、备用连接和真实 PTY 的恢复；`lsof` 只核对测试子进程的监听。差分用替身核对上游两种模块入口，在本机回环对照浏览器和手工输入的获胜方，并在模拟时钟下对照设备轮询时序。

## 实测 · `501fbdd`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[独立 ReleaseSmall 探针](measurements/m4-login-loop-macos-arm64.json) 361,920 B，每轮新进程，预热 5 次、实测 50 次。启动至回调就绪 P50/P95 为 1.9766/2.1444 ms，回环请求至收到本地收尾结果为 0.2047/0.2357 ms。另一次等待中和结束后的 physical footprint 都是 1,245,184 B。不含浏览器进程、用户操作、真实授权、令牌请求或文件提交。

[标准版](measurements/m4-login-macos-arm64.json) ReleaseSmall 1,034,416 B、ReleaseFast 1,641,936 B；[headless](measurements/m4-login-headless-macos-arm64.json) ReleaseSmall 977,696 B。与 `2ec3ccd` 大小相同，headless 的程序哈希不变。[交错各 150 次](measurements/m4-login-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.3750/3.6163 → 3.3828/3.7500 ms；PTY 首帧 4.4943/4.8791 → 4.4870/4.8496 ms。
