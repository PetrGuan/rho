# Rho 身份和专有服务边界

[取舍 #43](https://github.com/PetrGuan/rho/issues/43) · [默认排除验收 #117](https://github.com/PetrGuan/rho/issues/117) · [固定 Pi `fae621042` 的 R42 文件清单](https://github.com/PetrGuan/rho/blob/c64d7911c44f78abf1933c0b5a02c5b7b38afaeb/docs/pi-files.md?plain=1#L709-L726)

Rho 是独立项目。保留上游代码归属、MIT 许可、行为对照及明确的格式兼容；这些不代表品牌、商标、账号、客户端注册或在线服务授权。`rho --version` 与 HTTP `User-Agent: rho/版本号` 由 [同一处](../src/identity.zig) 生成。这个请求头不附加机器、账号、目录、会话、平台或终端信息，**不代表模型请求正文已脱敏**。正式请求的目的地见[传输边界](m2-http.md)与[仅限本机的报告提交](m3-reports.md)。

## 上游选择与替代

下列路径是核对对象，不是随包资源。

| 上游入口 | Rho 的决定 |
|---|---|
| [Pi 半块图标及文字回退](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/pi-logo.ts#L19-L40)、[可点击标头](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L1187-L1241) | **替代**为 `ρ Rho` 文字和本机运行状态；不复制图案、配色、动画或点击入口。 |
| [Earendil 公告和 clankolas.png](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/earendil-announcement.ts#L7-L50)、[命令分派](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L3574-L3587) | **排除**公告文字、博客、图片、加载缓存和 `/dementedelves`，不附带资源占位文件。 |
| [Armin、Pi 与 Radius 的延迟入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/easter-egg-3d.lazy.ts#L8-L36)、[交互回退及注册邀请](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L7360-L7384) | **排除** `armin.ts`、`easter-egg-3d.ts`、`easter-egg-radius.ts` 及 `/arminsayshi`、`/radius`、自动介绍和登录回调。该版 Pi 自己也[关闭了 Radius 介绍](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L435-L437)，不能靠一次启动没看到动画推断已移除。 |
| [登录选择器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/radius-login-selector.ts#L12-L67)、[合作方样式](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/components/provider-brand.ts#L13-L25) | **排除**专属入口、闪烁样式、服务推荐和引导定时器。普通提供方不依赖 Radius 登录。 |
| [Radius 目录与刷新](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers/radius.ts#L26-L105)、[配置网关](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers/radius-config.ts#L188-L203)、[OAuth](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/oauth/radius.ts#L54-L70) | **排除**内置 `radius.models.ts`、动态目录、默认网关、环境覆盖、登录和刷新、`pi-messages`、`pi-decision`、`pi-image`。不注册 `radius` 提供方。不读取该服务的环境令牌用于 Rho 网络请求。 |
| [信用池和 MCP 地址](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/radius.ts#L5-L35)、[MCP 计划](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/radius-mcp.ts#L18-L44)、[用户确认与写入](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L6768-L6801) | **排除**订阅标签、推测或创建 Radius MCP 名称、替换 OAuth、写全局 `mcp.json` 和随后的重载。上游先规划再征求确认；Rho 两步都不启用。一般 MCP 支持见 [#37](https://github.com/PetrGuan/rho/issues/37)。 |
| [客户端身份](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/client-identity.ts#L5-L27)、[更新检查](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/utils/version-check.ts#L5)、[分享查看器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/config.ts#L617-L623)、[报告提交](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/bug-report-upload.ts#L12-L26) | **替代或省略**。不冒用 Pi 归属或复用其服务地址。需要应用注册的 OAuth 方案须由 Rho 独立取得授权，尤其不能使用 Pi 专属的 Google 桌面应用注册。当前不自动联网检查更新，不提供托管分享。 |

保留一个通用约束供[模型目录](https://github.com/PetrGuan/rho/issues/13)验收：账号限制的目录一旦可用，应按来源和账号隔离、以新快照**替换**旧条目，不能把已撤销项从内置表补回。这里没有实现或验证账号目录。普通本地模型 ID 由用户指定；名称与某个服务相同不代表会选择那个服务。未注册的斜线指令仍可能作为普通文字发送给所选模型，**不要把凭据输入对话**。

## 离线复核

`zig build test` 中的 `tests/identity_cases.py` 和 `tests/terminal_cases.py` 使用隔离 HOME、合成状态、真实 PTY 和回环服务。另可直接执行：

```sh
zig build install replay -Doptimize=ReleaseSmall -p zig-out/ReleaseSmall
python3 -B tests/e2e.py zig-out/ReleaseSmall/bin/rho zig-out/ReleaseSmall/test/rho \
  -k test_identity_ -k test_pty_identity_
zig build install -Dheadless=true -Doptimize=ReleaseSmall -p zig-out/Headless
python3 -B tests/compare_modes.py zig-out/ReleaseSmall/bin/rho zig-out/Headless/bin/rho
```

测试分别覆盖无服务配置时不建文件、给出指向本机监听器的上游环境选项时没有连接、用户和项目及模拟 Pi 目录的 `mcp.json` 字节和身份不变、普通模型会话保存与重开、没有品牌图片的终端启动。TLS 探针和报告回环也检查请求头。`compare_modes.py` 只在剥离调试信息的两个 ReleaseSmall 产物上检查标记，避免构建目录名误报。它只是针对已知入口的回归保护，不是对所有网络行为的证明。显式授权的 Shell 和用户自己的服务不在此承诺之内。
