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
