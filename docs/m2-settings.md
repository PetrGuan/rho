# M2 · 设置与项目信任

[配置 #3](https://github.com/PetrGuan/rho/issues/3) · [并发写回 #71](https://github.com/PetrGuan/rho/issues/71) · [信任 #4](https://github.com/PetrGuan/rho/issues/4) · [引导 #72](https://github.com/PetrGuan/rho/issues/72) · [对照源 #132](https://github.com/PetrGuan/rho/issues/132)

## 用户级与项目级

用户目录优先级是 `--agent-dir`、`RHO_CODING_AGENT_DIR`、`~/.rho/agent`。使用独立的用户私有目录（`0700`）和文件（`0600`），不跟随链接或复用 Pi 目录。不要把该目录放进工作树；在 HOME 本身启动时默认不加载位于树内的用户层，可指定外部目录。启动树与当前、默认用户状态目录或 Pi 状态目录重叠时，拒绝建立 `edit` / `write` 授权，以免模型留下下一次启动才生效的用户级决定。此限制不能约束显式授权的 Shell。未设置 HOME 时也不能通过模型文件工具修改 `.pi` 或 `.rho/agent` 路径。只读取缺省值不建档。

`settings.json` 接受 UTF-8 JSON 对象（可带 BOM），上限 8 MiB。程序依次应用内置默认值、用户层、经信任的 `<cwd>/.rho/settings.json`、CLI。运行时的可用字段以 [config.zig](../src/config.zig) 的 `View.apply` 和 [cli.zig](../src/cli.zig) 的工具选择逻辑为准，不是下方五份 Pi schema 的全集。

| 字段 | 规则 |
|---|---|
| `defaultProvider`、`defaultModel` | 用户可指定 `local` 或 `openai` 和确切型号，不猜测。CLI `--model` 优先；项目不能选择提供方或远程型号。详见[传输](m2-http.md)。 |
| `localBaseUrl` | 只取用户层的明确回环地址或 CLI `--base-url`。项目不能把请求转向其他端点。 |
| `defaultThinkingLevel` | `off`（默认）、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`。 |
| `defaultTools` | 名称数组整体替换；纯 `+名称` / `-名称` 数组按顺序修改上一层。CLI 排除优先。选择不会授予写入或执行命令的权限。 |
| `images.blockImages` | 为 `true` 或直接给出 `--block-images` 时，请求里的图片块替换成文字。项目层只能进一步限制。不会从日志、事件、RPC 或工具原始数据中移除图片。 |
| `images.autoResize` | 用户层布尔值，默认开启。关闭只跳过缩放，BMP 仍转 PNG。修改后需重启。 |
| `theme`、`terminal.trueColor` | [终端主题](m2-terminal.md#终端主题)与真彩色开关。启动、写设置与 `/reload` 共用检查；不影响请求和工具权限。 |
| `prompts`、`skills` | 分层资源路径与过滤，见[配置与空闲重载](m3-resources.md#配置与空闲重载)。 |
| `enableSkillCommands` | 默认 `true`。设为 `false` 后不枚举或展开 `/skill:名称`，项目不能重新开启用户关闭的命令；不影响[模型端发现](m3-resources.md)。 |
| `steeringMode`、`followUpMode` | `one-at-a-time`（默认）或 `all`。 |
| `defaultProjectTrust` | 仅用户层：`ask`（默认，无确认通道时拒绝）、`always` 或 `never`。 |

`--set-settings` 和 `--set-project-settings` 是独立管理操作。参数是变更部分的 JSON，不是展开后的整份配置。锁定目录后重读、校验、递归合并显式键，数组整体替换，再由[同卷原子替换](m2-files.md)提交。已有未知字段保留不代表已生效；请勿在参数或设置中放密钥。`queueMode`、`websockets`、`showCacheMissNotices`、旧 `skills` 对象和 `retry.maxDelayMs` 只在内存迁移，显式保存时才写回当前层。损坏或权限不安全的状态不会用默认值覆盖。旧 `skills` 对象含不能无损映射的额外字段时会拒绝迁移，而不是把字段删掉。

`--approve` 只信任本次启动的项目资源；`--no-approve` 优先拒绝。通过 `--trust-project yes|no|clear` 单独修改用户 `trust.json` 中当前工作目录的决定。按规范路径寻找最近的祖先决定，`clear` 恢复继承；`status` 只显示记忆决定。临时覆盖不保存，项目设置不能记录自己的信任；即使受信任也不执行配置命令、不安装包或启动 JS 扩展。内部信任钩子按顺序取第一个明确投票，只有 `remember` 才写回；没有 UI 时不读取 stdin 求证。此决定和 `--allow-effects` 完全分开。

## 指令文件

`rho` 在启动时读取一次。按用户目录在前、获准的祖先从外到内、当前目录最后的顺序，把来源路径和内容放入 `<project_context>`，位于系统追加提示之后。内联 `--system-prompt` 不会关闭指令。启动新进程恢复会话时重新决定信任、重新读取；不会使用日志里的旧系统提示。`--no-context-files` / `-nc` 禁止发现两层指令，可以随终端恢复命令保留，不继承临时 `--approve`。管理操作不读取指令。

- 每层只取一个普通文件，顺序是 `AGENTS.override.md`、`AGENTS.md`、`AGENTS.MD`、`CLAUDE.md`、`CLAUDE.MD`。忽略开头的 UTF-8 BOM。原文件合计最多 1 MiB（含 BOM）。**路径与内容会进入模型请求、事件和未加密的原始会话，不要放密钥。**
- 用户层不依赖项目的决定。未授权时不探测项目指令。`--approve` 或用户的 `defaultProjectTrust:always` 允许按固定名称向上查找，普通仓库根不是终点。若使用 `--trust-project yes` 的记忆决定，只读到该决定所在目录，不反向授信父目录。`--no-approve` 拒绝项目层。不在用户状态目录及其子目录发现项目指令，按实际目录身份核对，包含 macOS 数据卷别名。若 `--agent-dir` 覆盖了环境变量，后者指向的合格私有状态目录也只排除、不加载；失效路径和共享目录不作为备用状态。指令发现范围不改变已有的项目设置（例如禁用图片）。遇到非本人或 root 所有、组或其他人可写、有扩展 ACL 或无法确认权限的目录停止上溯；只从本地、实行所有权的可写卷加载，最多固定 128 个目录（含用户目录）。
- 不运行 Git。只有嵌套工作树的 `.git` 文件指向已获准祖先的 `.git/worktrees/<名称>`、有 HEAD 和指回主 `.git` 的 `commondir` 时，才遮蔽主仓库同名的指令。不同名称、无副本、同级工作树、普通仓库、`.bare` 布局和子模块正常继承。遮蔽比较逻辑目录和所选文件名；另按实际文件身份去重，用户层优先，否则保留最近的来源。不同文件即使内容相同也保留。
- 比 Pi 更保守：拒绝硬链接和不能确认安全的目标。只允许一步文件链接，目标必须直接位于已固定的目录中。禁止二次链接和形如 `subdir/../` 的路径。允许同一组指令名，用户目录、当前目录和记忆授权范围内也可使用非隐藏 `.md` 文件。项目链接不能选择用户状态目录内的文件。以已固定的目录句柄打开解析后的普通文件，不直接读链接；校验所有者、权限、ACL 和身份。坏编码、超限或目标不可确认时不发请求，修复后重试或用 `-nc`。这不扩大 `read`、`edit` 或 `write` 的范围。

[Pi 发现与去重](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/resource-loader.ts#L214-L309) · [系统提示渲染](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/system-prompt.ts#L92-L101)。`python3 -B tests/compare_instructions.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 用合成目录和回环服务核对 64 份实际指令段落。

[实测 `e5a385c`](measurements/m3-instructions-macos-arm64.json) · [标准版与 headless](measurements/m3-instructions-headless-macos-arm64.json) · [默认启动交错 A/B](measurements/m3-instructions-ab-macos-arm64.json)。ReleaseSmall 标准版 791,904 B、headless 737,616 B。同机对照 `38d1f4f`，每版各 150 次，首次 `get_state` P50/P95 3.3979/3.8515 → 3.4354/3.8264 ms，PTY 首帧 4.4920/5.0356 → 4.5296/4.9910 ms。没有指令文件的热启动样本，不包含读满 1 MiB 的成本。

## Pi 上游对照，不是 Rho 运行时依赖

固定 [Pi `fae621042`](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent) 的以下定义是上游真源。`https://pi.dev/schemas/` 是 **Pi 的 `$id` 前缀**，不是 Rho 地址。[generate-schemas.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/scripts/generate-schemas.ts#L33-L151) 和 [generate-references.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/scripts/generate-references.ts#L160-L197) 分别从源定义生成机器可读文件与字段说明，不能把生成文档作为第二套独立默认值。

| Pi 产物 | 从 `packages/coding-agent/` 起的输入 |
|---|---|
| `schemas/settings.schema.json` | `src/core/settings-schema.ts`、`src/core/settings-defaults.ts` |
| `schemas/keybindings.schema.json` | `src/core/keybindings-schema.ts` |
| `schemas/mcp.schema.json` | `src/core/mcp-config-schema.ts` |
| `schemas/models.schema.json`、`docs/models-configuration.md` | `src/core/model-config.ts`、`src/core/pi-ai-schemas.ts`、`../ai/src/providers/{model-schema,compat-schema}.ts` |
| `schemas/theme.schema.json` | `src/modes/interactive/theme/theme-schema.ts` |

可选核对：`python3 -B tests/check_config.py /path/to/pi`。需要固定 SHA 的干净检出、已安装依赖和支持直接载入 TypeScript 及 `registerHooks` 的 Node。脚本不写入上游；两次独立进程重新生成并与已提交的 6 份输出逐字节比较，检查本地 `$ref` 缺失、未使用定义以及引用点的 `default`、`deprecated`、`description`。`zig build test` 不需要 Node。

[PR #162](https://github.com/PetrGuan/rho/pull/162) 产品提交 `fec12f5`，Apple M5、macOS 27.3、Zig 0.17.1。四档 `zig build install replay test` 开启 APFS 选测，分别 75 项 Zig 和 57 项进程测试通过。`tests/check_config.py` 的两次渲染与固定检出完全相同。`python3 -B tests/bench.py` 退出 0，[原始测量](measurements/m2-settings-macos-arm64.json)中 ReleaseSmall 为 459,840 B、热启动 P50 3.3531 ms、RPC 首次 `get_state` P50 3.1721 ms。
