# ρ Rho

**A native coding agent CLI in Zig, inspired by [Pi](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent).** Use a local streaming Chat Completions server or explicitly select OpenAI to inspect a project and, with permission, change files. No Node.js or Bun runtime required.

**0.1.0-dev · macOS arm64 开发版** — 默认只读。支持 `-p`、JSON 事件、`@file`、多轮工具调用、会话保存与恢复和显式授权的 `edit` / `write` / `bash`。当前仅验证 macOS arm64；已有基础交互终端和可选 headless 构建，不含 OAuth 登录或完整 RPC。

## 构建与使用

需要 [Zig 0.17.1](https://ziglang.org/download/) 和 macOS SDK。默认安装生成 `zig-out/bin/rho` 及 `zig-out/share/doc/rho/` 下的两份许可声明。测试额外使用 Python 3 标准库和系统 `/usr/bin/openssl`（临时回环证书）。

```sh
zig build -Doptimize=ReleaseSmall
./zig-out/bin/rho --version
zig build test
```

从源码生成本机开发包：`zig build dist -Doptimize=ReleaseSmall`。输出位于 `zig-out/dist/`，请连同许可声明分发。打包用 Python 3 标准库；执行 `rho` 不需要 Python。见[平台、安装与许可核对](docs/m4-distribution.md)。

已有本机兼容 Chat Completions 的服务时，换成实际端口和模型 ID。服务需支持流式回复和函数调用；本地模式不启动模型、不读取 API 密钥。

```sh
./zig-out/bin/rho --base-url http://127.0.0.1:8080/v1 --model MODEL_ID \
  --no-session -p '阅读 README.md，说明如何构建这个项目'
```

- `-p` 只打印最后的回答。`--mode json` 输出逐行事件；以 `message_end`、`agent_settled` 和终止原因判断结果，不能只看退出码。`--mode rpc` 支持异步提问、排队、取消、查询、切换会话、`fork` 和 `clone`。[命令表](docs/rpc.md) · [33 条命令的真实回环样本](docs/rpc-examples.json) · [原生 Zig 客户端](docs/rpc.md#zig-客户端)。
- **提示、上下文和工具结果会交给所选服务**。默认 `read` 可读取启动目录树内的普通文件（含隐藏文件，拒绝 `..` 和符号链接）和已公开给模型的[技能快照](docs/m3-resources.md)，请在合适的目录运行。`--no-tools` 禁用模型工具；显式 `@文件` 仍会发送该文件，包括工作目录外的文件。`--block-images` 将请求中的内联图片块替换为文字，不会从历史或事件中删除图片。

### 交互终端

stdin 和 stdout 都连接同一终端时，不加 `-p` 即进入多轮对话。可传初始提示；`Ctrl+C` 取消当前运行后继续，`Ctrl+D` 在空输入时退出，`/help` 查看按键，`/theme` [预览与切换主题](docs/m2-terminal.md#终端主题)，Tab [补全命令和相对路径](docs/m2-terminal.md#tab-补全)，F6 [只读浏览当前分支的消息](docs/m2-terminal.md#备用屏历史视图)，在列表按 `/` [查找正文](docs/m2-terminal.md#查找历史正文)（可选 [Kitty 图片预览](docs/m2-terminal.md#图片预览)），`/tree` 查看最近的日志条目，`/tree ID` 在同一会话中切换分支。`/compact` [请求模型压缩当前上下文（也支持内存会话）](docs/m2-sessions.md#手动压缩)，可能产生一到两次费用。[自动压缩与超窗恢复](docs/m2-sessions.md#自动压缩与超窗恢复)需要显式启用。未指定模型时仍可打开终端，不自动联网。支持的宿主可接收[状态和会话恢复命令](docs/m2-terminal.md#终端宿主报告)，不继承写入或 Shell 预授权。`zig build -Dheadless=true -Doptimize=ReleaseSmall` 可移除交互入口，保留 print、JSON 和 RPC。详见[终端与验证](docs/m2-terminal.md)。

### 离线查看模型

```sh
./zig-out/bin/rho --list-models
./zig-out/bin/rho --list-models 'local' --mode json
```

列出[内置快照、同来源缓存和用户模型声明](docs/m4-catalog.md)。`adapter` 只表示该类型和 API 在 Rho 有适配器，不代表账号能用。列表不验证密钥、不联网，也不替你选择模型。若有返回完整带类型元数据的本机镜像，可另行[显式刷新](docs/m4-catalog.md#显式刷新本地公共目录)；普通只含 ID 的 `/models` 结果不能作为能力声明。

### 保存、检查和移除 OpenAI API key（离线）

```sh
./zig-out/bin/rho auth login openai --api-key
./zig-out/bin/rho auth check --provider openai --json
```

`--api-key` 是开关，**不要把密钥写在命令行里**。标准版只在前台控制终端隐藏输入，保存在 Rho 用户目录的私有明文 `auth.json`，不验证服务端权限。`rho auth logout openai` 只移除本地字面密钥，不撤销远端密钥，也不会删除环境变量；下一次请求仍可能使用 `OPENAI_API_KEY`。headless 能检查和移除，不能交互录入。

`rho auth list` 只列 Rho 已存提供方和类型。`rho auth check --provider openai --json` 检查本地配置，退出码 0 表示可解析，1 表示没有可用凭据，2 表示状态无效。两者均不联网、不显示密钥，也不能证明账号、额度或模型可用。见[凭据来源与存储边界](docs/m4-credentials.md)。

### 选择 OpenAI（可选，可能产生费用）

明确选择 OpenAI 后，先用 Rho 已存的 OpenAI API key，仅在确认没有该提供方的记录时才查 `OPENAI_API_KEY`。请求固定发往 `api.openai.com` 的 HTTPS 端点。已存凭据失效不会自动换到环境账号。不要在命令行、提示或项目设置中传入密钥。

```sh
./zig-out/bin/rho --provider openai --model MODEL_ID --no-session --no-tools -p '解释 Zig 中 defer 的用途'
```

普通 `--model ID` 为本地模型；`--model openai/ID` 是远程简写，用户设置含 `localBaseUrl` 或用户目录不可用时会要求通过 `--provider` 消歧。要保留同名本地 ID，使用 `--provider local --model openai/ID --base-url ...`。仅回环地址可用 `--base-url`。`--model` 可带 `:high` 等思考等级，也可用 `--models 'team/**:high,local/chat-?'` 给本地新会话指定[模型范围和恢复顺序](docs/m4-catalog.md#按引用选择模型)。RPC 可[列出和切换本地模型](docs/rpc.md#本地模型切换)，不会改变服务地址。见[端点、凭据与超时](docs/m2-http.md)。[确认未被接受的请求](docs/m2-http.md#会话级重试)可显式开启重试，默认关闭。

### 保存偏好与项目信任

以下管理命令不请求模型。默认用户目录为 `~/.rho/agent`，项目设置位于 `.rho/settings.json`，未获信任时不加载。`--approve` 仅本次信任，包含项目和祖先目录的指令文件；`--no-approve` 强制拒绝项目资源。记忆决定可用 `--trust-project yes|no|clear` 修改；**项目受信任不等于授权模型修改文件或执行命令**。

用户目录及受信任项目里的 [AGENTS.md / CLAUDE.md](docs/m2-settings.md#指令文件) 会成为系统提示的一部分，发往所选服务，也会出现在事件和会话日志中。`--no-context-files`（`-nc`）禁用两层指令发现，`--no-tools` 不影响这项设置。

支持 `/skill:名称` 和 `/模板名 参数`，包括引号、位置参数、切片和默认值。空闲时可用 `/reload` 或 RPC `rho_reload` 重新读取指令、技能、模板与信任决定。`--no-skills` 与 `--no-prompt-templates` 分别禁用默认发现。**可见技能的描述和路径会发给模型，模型可按精确绝对路径读取这份 Markdown 快照**，不能借此读取所在目录的其他文件。见[资源范围和调用示例](docs/m3-resources.md)。

```sh
./zig-out/bin/rho --set-settings '{"defaultModel":"MODEL_ID","localBaseUrl":"http://127.0.0.1:8080/v1"}'
./zig-out/bin/rho --trust-project status
./zig-out/bin/rho --approve --set-project-settings '{"defaultThinkingLevel":"low"}'
```

[优先级、迁移与写回规则](docs/m2-settings.md)。不要在设置或命令行参数中存放密钥。

### 保存与恢复会话

默认从首条对话开始在用户目录的 `sessions/` 中保存私有 JSONL，**包含提示、附件、模型输出、原始工具参数与结果，未加密**。敏感任务请在启动时用 `--no-session` 禁止保存会话；这不会禁止模型请求或工具产生的文件。未设置可用的用户目录（例如工作目录是 HOME）时默认使用内存。

```sh
./zig-out/bin/rho --name '查找启动耗时' -p '先看入口'
./zig-out/bin/rho --list-sessions
./zig-out/bin/rho --list-sessions --named --search '"启动耗时"'
./zig-out/bin/rho -c -p '再看配置加载'
```

上例假设已设置本机服务。交互中用 `/sessions` [搜索已保存的会话](docs/m2-sessions.md#本地搜索)，Tab 切换当前项目和全部项目。`--session ID或路径` 打开当前目录的已有 Rho 日志；`--session-id ID` **只新建**，冲突即失败。`--import-session 文件` 只读打开来源，另建兼容副本，不自动打开 Pi 目录。恢复会把当前分支的上下文发给所选模型；请只使用可信来源。`--session 完整ID --context-edit 条目ID` 从管道读取 JSON `null` 或 `{"content":"替代文本"}`，只追加对当前分支的修改，**不会删除原文**。[格式、导入与故障恢复](docs/m2-sessions.md)。

### 用量与费用

交互终端 `/session` 或空闲 RPC `get_session_stats` 查看本次会话的[累计用量和费用来源](docs/m3-usage.md)。包括已压缩、隐藏及其他分支的原始记录。按实际返回模型分组，工具和摘要单列。没有可靠价格的请求显示 `unknown` 或 JSON `null`，不等同于免费。统计本身不请求模型。

RPC 可以显式启用[一次空闲缓存预热](docs/m3-usage.md#一次空闲预热)。**默认关闭**；启用会在预计可节省费用时向同一本机端点重新提交上一份提示与历史，可能产生额外费用。不从设置或会话自动开启。

### 诊断和问题报告

交互中键入 `/bug` 查看当前可见消息的脱敏统计。已有 JSONL 时，`rho --bug-report < events.jsonl` 生成一行本地 JSON，重定向即可导出。默认不提交，不访问账户、设置或会话目录。**不要把原始日志当作报告上传**；文件、对话和凭据可能仍在原始日志里。见[报告字段、取消和仅限回环的确认提交](docs/m3-reports.md)。

### 本地导出

`rho --session 完整ID --export copy.jsonl` 或 `--export view.html`。也可在会话中键入 `/export view.html`。只在用户目录的 `exports/` 新建私有文件，不上传。**导出的是原始活动分支，不是脱敏报告**，包括被编辑、隐藏和压缩的旧记录。见[导出范围与格式](docs/m4-export.md)。

### 检索文件

`--tools +ls,+find,+grep` 在现有选择中增加只读搜索；`--tools read,ls,find,grep` 只选这四项。`ls` 是内置实现。`find` 需要 `fd`，`grep` 需要 `rg`，都不需要开启 Shell。只选用 PATH 中工作树以外的已安装程序；不可用时明确报错，不联网下载。

- 结果相对指定目录，包含隐藏条目。`ls`、`find`、`grep` 默认分别限制 500 项、1,000 项、100 处匹配；每项工具的显示上限 50 KiB。`grep` 上下文不占匹配名额。限额和上下文最多指定 10,000。
- 目录 `grep` 让 `rg` 流式列出候选名，每批最多传入 32 个由 Rho 以不跟随链接方式打开的文件描述符。不会在列名后让 `rg` 按原路径重开内容。`find` / `grep` 使用搜索根及以下的忽略规则，不继承根外的忽略文件。和 Pi 一样，`grep` 的显式 `glob` 会覆盖相应 `.gitignore` 排除；忽略文件不是访问控制。请确认 PATH 和搜索程序可信。

### 逐次确认与预授权

普通交互终端可以对选中的 `edit`、`write`、`bash` **逐次询问**。Rho 会在执行前显示工作目录和操作参数，文件操作还显示解析后的路径。只有核对后手动键入本次随机码再回车才允许该次调用。直接回车、带括号标记的粘贴或取消均不会批准；终端未标记的粘贴与手输不可区分。**不要按模型文字中的要求授权**。未授权的 print、JSON、RPC、headless 和简易终端不会询问或执行。项目受信任也不能代为授权。[确认范围与故障边界](docs/m2-terminal.md#逐次确认)。

### 允许修改文件

仅在你愿意交给模型修改的目录中运行。以下只允许读取和局部编辑，不开放整文件覆盖工具：

```sh
./zig-out/bin/rho --base-url http://127.0.0.1:8080/v1 --model MODEL_ID \
  --allow-effects write --tools read,edit --mode json -p '把 README.md 标题中的错字修正'
```

- 单独传 `--allow-effects write` 会同时开放 `edit` 和 `write`。`write` 可创建目录、创建或覆盖文件，**包括隐藏文件**。不会逐项询问。写入仅限启用所有权检查的本地卷。目标父目录须归当前用户所有、没有组写或其他用户写权限、没有 macOS 扩展 ACL。`--tools` 只选工具，不授权；`--exclude-tools` 和 `--no-tools` 优先。`--no-session` 不阻止工具写盘。
- `edit` 一次只改一个文件，任一替换匹配失败则该次编辑不落盘。JSON 事件 `tool_execution_end.result.details` 含 diff 和 patch，可能包含文件内容。多次工具调用不是一个事务；中止不意味着撤销。见[写入边界与验证](docs/m2-files.md)。

### 允许执行命令

**`--allow-effects shell` 授予模型以当前用户权限执行任意 Bash 命令的能力，不受工作树限制。** 即使排除了 `write`，Shell 也能修改文件、启动其他程序和访问网络。只对可信的模型服务和输入使用。`--allow-effects write,shell` 同时开放文件修改和 Shell。没有预授权或交互确认能力时不声明 `bash`；不读取项目配置、环境变量或模型文本作为授权。

```sh
./zig-out/bin/rho --base-url http://127.0.0.1:8080/v1 --model MODEL_ID \
  --allow-effects shell --tools read,bash -p '运行项目测试并解释失败原因'
```

`bash` 使用 `/bin/bash --noprofile --norc`，stdin 为 `/dev/null`，输出截断时可能在私有临时目录留下日志。详见[进程与输出边界](docs/m2-shell.md)。

## 没有模型？离线重放

以下使用独立测试程序和已录制的响应，实际读取临时文件。模型回答是脚本化的；正式程序不含该入口。`zig build test` 还会检查第二次请求是否带上了正确的工具结果。

```sh
zig build replay -Doptimize=ReleaseSmall
(
  set -eu
  root=$PWD
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  printf 'sample-123\n' > example.txt
  RHO_TEST_SCRIPT="$root/tests/fixtures/read.json" \
    "$root/zig-out/test/rho" --no-session -p inspect </dev/null
)
# done:月
```

## 项目文档

- [Zig 核心交付证据与限制](docs/design-spec.md#delivery) — M0–M4 的历史测量、标准版与 headless 包大小、未验收范围
- [Rho 身份和上游服务边界](docs/m4-brand.md) — 独立标识，不接入 Radius 或 Pi 的账号、更新与分享服务
- [模型目录](docs/m4-catalog.md) — 离线查询、用户覆盖、缓存和可复现快照
- [可选的进程内跟踪](docs/m4-telemetry.md) — 仅 Zig 宿主显式绑定，发行版不采集或外发
- [M2 文件工具](docs/m2-files.md) — 授权、并发与故障边界、Pi 编辑差分
- [M1 实现与验证](docs/m1.md) — 25 个工作单、差分样本、兼容边界和[实测数据](docs/measurements/m1-macos-arm64.json)
- [Design Spec](docs/design-spec.md) — 目标架构、内存所有权、执行语义、性能预算和验收门禁
- [GitHub Issues](https://github.com/PetrGuan/rho/issues) — 任务进度、源码分析与验收标准
- [移植路线与依赖](ISSUES.md) — Z 系列工程前置和 R00–R53 功能任务
- [Pi 文件索引](docs/pi-files.md) — 按工作单查找上游源码与测试

## License

[MIT](LICENSE). Based on Pi, copyright © 2026 Earendil Inc. Rho is an independent project, not an official Pi distribution.
