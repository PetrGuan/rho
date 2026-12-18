# Rho · Pi CLI 移植工作单

基线：[earendil-works/pi @ fae621042](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e)。仅覆盖 CLI 和它的 7 个仓内依赖，不含 Pi Roam、P2、Chord、Durable、Env 或 Evals。R 编号是稳定的规划 ID，不是 GitHub 编号。本文保留初始拆分，最新验收条件、子任务及进度以 [GitHub Issues](https://github.com/PetrGuan/rho/issues) 为准。

[逐文件索引](docs/pi-files.md) 按工作单列出上游文件、行数、声明、引用它的测试。每个文件只列一个主责单，跨单改动按下面的行为边界分配；例如 `agent-loop.ts` 同时涉及 R06–08。索引是静态分析，不是逐行人工审阅或运行验证。

## Zig 核心交付路线

以 [Design Spec](docs/design-spec.md) 为 Rho 的设计基线。Z 系列是跨功能的工程前置、集成与验收任务，不替换原有 R 系列，也不重新编号。R 系列的父 Issue 为 `R 编号 + 1`，例如 R19 对应 [#20](https://github.com/PetrGuan/rho/issues/20)。子任务以 GitHub 原生关联为准。先做 M0 和 M1，不需要等全部 R 系列完成。

**从 [Z00 总表 #143](https://github.com/PetrGuan/rho/issues/143) 开始。** 第一批可并行做 Z01 和 R00；R00 的样本确认后做 Z02。下表的前置指验收前需要的工作，不是必须串行编写的源码依赖。

| 阶段 | Zig 工作单 | 验收前置 |
|---|---|---|
| M0 | [Z01 工具链与构建入口](https://github.com/PetrGuan/rho/issues/144) | 无 |
| M0 | [Z02 固定 Pi 对照样本](https://github.com/PetrGuan/rho/issues/145) | R00、R00.1 |
| M0 | [Z03 速度、体积与内存基准](https://github.com/PetrGuan/rho/issues/146) | Z01 |
| M0 | [Z04 所有权、代次与资源上限](https://github.com/PetrGuan/rho/issues/147) | Z01 |
| M1 | [Z05 单写者事件循环与背压](https://github.com/PetrGuan/rho/issues/148) | Z04、R05 |
| M1 | [Z06 增量消息编解码边界](https://github.com/PetrGuan/rho/issues/149) | Z04、R05 |
| M1 | [Z07 故障注入与分配失败](https://github.com/PetrGuan/rho/issues/150) | Z05、Z06 |
| M1 出口 | [Z08 CLI → 假模型 → read → 最终回答](https://github.com/PetrGuan/rho/issues/151) | Z02、Z03、Z07、下列 M1 功能切片 |
| M2 | [Z09 macOS 系统传输与回环验收](https://github.com/PetrGuan/rho/issues/152) | Z08、R10、R11 |
| M2 | [Z10 信任与工具授权](https://github.com/PetrGuan/rho/issues/153) | Z08、R02、R03 |
| M2 | [Z11 会话竞争、短写和只读导入](https://github.com/PetrGuan/rho/issues/154) | Z08、R22、R24 |
| M3 | [Z12 headless 与跨模式验收](https://github.com/PetrGuan/rho/issues/155) | Z09–11、R21、R26、R53 |
| 按需 | [Z13 Zig / C 热点替换准入](https://github.com/PetrGuan/rho/issues/156) | Z03、Z08；没有热点不引入 C |

## 分阶段验收

1. **M0 参照物**：先做 R00。明确 Rho 自有配置目录、支持平台、默认模型来源、哪些 Pi 格式需要双向兼容，尤其不要让 Rho 意外改写用户的 Pi 数据。
2. **M1 离线闭环**：R01、04、05、06、08、09、15、19、20。用假模型执行 `rho --no-session -p` → read → 工具结果 → 最终回答；断流、截断、无权限同样要能复现。不需要联网、登录或 TUI。
3. **M2 可实际使用**：R02、03、10、11、13、14、16–18、22、24、29。先交付单一模型协议、默认工具、会话与基础交互；R29 的完整终端体验随 R27–28 补齐。首条协议为 OpenAI Chat Completions，不代表 GitHub Copilot 已支持。副作用授权见 [§13](docs/design-spec.md#s13)。
4. **M3 自动化和长任务**：R07、21、23、25、26、33、39、44、52、53。重点验证管道、会话切换、中止与恢复。
5. **M4 按需求选取**：其余 UI、平台、供应商、扩展及发行。大范围工作以跟踪单管理，按协议、平台或插件继续拆子单，不把所有供应商塞进一个 PR。R42 只做取舍记录。

**完成条件**：先精读该单涉及的上游函数、调用方及对应测试，记录与 Pi 有意不同的行为。逐条用离线 fixture 或终端实测验收，保留命令、退出码与关键事件。测试参照默认在 `packages/coding-agent/test/`，省略 `.test.ts`；`包名:` 改用对应包的 `test/`。依赖列是交付前置条件，不是源码 import 图。移植保留上游 MIT 版权，另查第三方文件的独立许可。不得使用真实用户会话、凭据或真实付费请求作为默认测试输入。

## 工作单

| ID | 标题 | 依赖 | 验收条件 | 上游测试参照 |
|---|---|---|---|---|
| R00 | 锁定对照版本和差分样本 | — | 固定基线、许可证和范围；用隔离 HOME、临时目录和假模型记录成功、工具失败、截断、取消的输出与事件，归一化时间和随机 ID。 | ai:faux-provider、suite/harness.ts |
| R01 | CLI 参数和模式选择 | 00 | `--help`、`--version` 不触发登录；RPC、JSON 优先于 `-p`，任一标准流非 TTY 时默认 print；非法组合非零退出。 | args、stdout-cleanliness |
| R02 | 配置分层与迁移 | 01 | 明确用户、项目、CLI 的覆盖顺序；错误指出来源；迁移只写 Rho 目录，失败不损坏原文件。 | settings-manager、config-value-migration |
| R03 | 项目信任决策 | 02 | 未信任项目不得借配置执行命令或加载可执行扩展；临时与持久决定分开；无 TTY 不阻塞等输入。 | project-trust-saved-decision、trust-manager |
| R04 | 初始输入和系统提示 | 01 | 区分管道、位置参数、`@文件`、缺失文件；按启用工具和工作目录组装提示，不把 RPC stdin 当文本读完。 | initial-message、system-prompt、tool-system-prompt-contributions |
| R05 | 消息、模型和事件契约 | 00 | 文本、思考、工具、结果、usage 和终止原因可往返；保留自定义消息到模型转换边界；终态只发布一次。 | ai:event-stream、agent:agent-loop |
| R06 | 单轮与多轮 Agent 循环 | 05 | 对照 `agent-loop.ts:172–340`；正常、错误、取消均闭合事件；`finishTurn` 在工具结果之后、`turn_end` 之前；continue 不重复插入 user。 | agent:agent-loop:1231,1396,2135 |
| R07 | 排队、插话与取消 | 06 | 分别验证 steering、follow-up 的 all 和 one-at-a-time；准备下一轮时到达的消息不遗漏；`action:end` 不消费后续队列。 | agent:agent、agent:agent-loop:815,1703、suite/agent-session-queue |
| R08 | 工具调度与批次终止 | 06,09 | 对照 `agent-loop.ts:488–683`；length 截断整批零执行；任一串行工具使整批串行；并发结束按完成顺序通知、按声明顺序回填；取消仍给每个 ID 一项结果。 | agent:agent-loop:509,721,920,1003,1034,1855 |
| R09 | 工具参数校验及错误定位 | 05 | 区分缺失、null、类型不符与强制转换；拒绝未知工具和无效参数，错误带字段路径，无副作用。对照 schema 一致性用例决定复用库的边界。 | schema:conformance、schema:coerce、agent:agent-tool-typebox |
| R10 | 流式传输与取消 | 05 | 分块 UTF-8、跨包 SSE、错误体、断流、超时和取消有确定终态；日志脱敏；不自动重放工具副作用。 | ai:event-stream、http-dispatcher |
| R11 | OpenAI Chat Completions | 10,08 | 从录制分片还原交错调用、reasoning、usage 和 finish_reason；缺结束原因按适配器约定报错；验证空工具列表和工具回传。 | ai:openai-completions-empty-tools、ai:openai-completions-raw-stop-reason |
| R12 | 模型目录、别名与兼容项 | 05 | 对照内置目录、缓存、用户覆盖和离线过期行为；可重复生成，区分生成物与手写代码；不把目录项当成已验证协议。 | model-catalog-protocol、models-store |
| R13 | 认证来源和命令 | 03 | 先覆盖环境变量与本地凭据的优先级、缺失和退出；登录、刷新、注销按提供方拆单；日志、JSON 输出和测试样本不得泄漏密钥。 | auth-check、auth-storage、runtime-credentials |
| R14 | 模型选择及运行时绑定 | 02,05 | 精确 ID、带 provider 的 ID、范围匹配、不可用模型提示、thinking 选择可复现；切换时清理旧请求选项。 | model-resolver、provider-composer-routing、model-runtime-auth-options |
| R15 | 读取、路径和输出上限 | 08 | 1 起始 offset、limit、EOF、空文件、超长首行、UTF-8 边界；头截断以 2000 行与 50 KiB 先到者为准；告知续读位置。 | read-streaming、read-line-range-display、truncate-surrogates |
| R16 | 写入和批量精确编辑 | 15 | 同一文件写操作排队；所有替换匹配原文；缺失、重复、重叠整批不改；保留 BOM 和未触碰区域的混合换行；对照模糊匹配及旧参数行为。 | edit-tool-diff-before-write、edit-tool-legacy-input、file-mutation-queue |
| R17 | Shell 执行和进程清理 | 08,15 | 合并输出、保留尾部、报告退出码和完整输出位置；验证超时后子进程仍持有管道、取消、跨字节分块及临时文件失败。PowerShell 另验。 | shell-kill-process-tree、exec-utf8-chunks、output-file-failures、powershell-tool |
| R18 | grep、find、ls | 15 | 验证隐藏文件、忽略规则、空结果、不可访问路径、数量上限；已取消请求不能启动子进程；由工具选择开关控制。 | grep-operations、find-abort-before-spawn、grep-abort-before-spawn、tools |
| R19 | 组装最小 AgentSession | 04,06,08 | 先支持注入假模型、内存历史和工具；统一 prompt 入口，校验事件边界；重复 prompt 和运行中调用遵循明确规则；不依赖 TUI。 | suite/agent-session-prompt、suite/agent-session-boundaries、agent-session-concurrent |
| R20 | `-p` 文本与退出行为 | 19,15 | 只写最后一条助手消息的文本，不夹杂中间回复或工具日志；错误、取消和截断退出 1；截断保留已有文本；释放资源并刷完 stdout。 | print-mode、stdout-cleanliness、flush-stdout |
| R21 | JSON 事件流 | 20 | 有 header 时先发；绑定扩展前订阅；`message_update` 不传累计快照，保留 usage 和工具 ID/name；慢消费者不丢行，诊断只走 stderr。 | suite/print-mode-session-start-events、stdout-cleanliness |
| R22 | 会话文件和恢复 | 19 | 区分 `--no-session`、`-c`、指定 ID/路径和新建；按 cwd 查找；非会话文件不得覆盖；对照旧版迁移与最后一行损坏行为。 | session-file-invalid、session-manager/load-entries、session-manager/migration |
| R23 | 分支、树和上下文投影 | 22 | 验证 parentId 路径、fork、标签与分支切换；上下文编辑只影响所在分支的模型视图，原日志不被改写；最后一次编辑生效。 | session-context-edit、session-manager/tree-traversal、agent-session-branching |
| R24 | 会话运行时生命周期 | 19,22 | 取消或目标预检失败保留旧会话；拆除后工厂失败显式报错；替换时解绑旧监听，事件不重复，释放操作只执行一次。 | suite/agent-session-runtime、agent-session-runtime-events、rpc-replacement-diagnostics |
| R25 | 压缩与分支摘要 | 23,24 | 覆盖自动阈值、手动压缩、工具配对、连续压缩和取消；失败不提交无效摘要，不回滚已提交的失败隐藏条目；排队消息不丢；仅最新摘要参与后续投影。 | compaction、compaction-nested-calls、agent-session-auto-compaction-queue、session-context-edit |
| R26 | RPC 传输及基础命令 | 21,24,07 | 仅 LF 分帧，兼容 CRLF、末行无 LF 和字符串内 U+2028；prompt 预检失败、started、handled、queued 各只应答一次；响应不等于运行结束。 | rpc-jsonl、rpc-prompt-response-semantics、rpc-client-process-exit |
| R27 | 终端生命周期与差分渲染 | 00 | 对照主屏、备用屏、resize、挂起恢复、CJK/emoji 宽度、色彩与覆盖层；正常及异常退出都恢复终端。 | tui:exit-restore、tui:tui-render、tui:regression-overlay-cjk-boundary |
| R28 | 输入、编辑历史与补全 | 27 | 验证拆包按键、粘贴、多行、撤销、快捷键冲突、路径与斜杠补全；光标不切开组合字形。 | tui:stdin-buffer、tui:editor、tui:autocomplete、keybindings |
| R29 | 交互式对话和工具显示 | 19,20 | 先验收连续两次提问共享上下文、取消后能继续；完整视图另依赖 R27–28，验证流式更新、工具结果折叠、长会话滚动与窄屏。 | interactive-tui、chat-viewport、tool-execution-component |
| R30 | 主题与富文本 | 27 | 深浅主题、系统切换、Markdown、代码高亮和差异视图在窄屏不破坏布局；终端样式不泄漏。 | theme-controller、theme-detection、tui:markdown、diff |
| R31 | 选择器和设置界面 | 29,23,14 | 模型、会话、树和设置选择器都可搜索、取消和恢复焦点；切换失败不改变当前选择。 | session-selector-search、model-selector、tree-selector、settings-selector |
| R32 | 图片、剪贴板及原生平台 | 04,27 | 按平台拆分复制/粘贴和渲染；验证方向、尺寸、格式、禁图模式及不支持终端降级；不搬运预编译 Node 模块。 | clipboard-image、image-processing、block-images、tui:terminal-image |
| R33 | AGENTS.md、Skills 和模板 | 03,04,19 | 验证项目与用户资源发现顺序、冲突、模板参数、技能调用和重载；不受信任资源遵从 R03。 | resource-loader、skills、prompt-templates、frontmatter |
| R34 | 扩展契约和执行方式决策 | 19,03 | Zig 核心先实现语言无关的事件契约；TS 兼容仅预留可选进程宿主，默认不加载。验证拒绝、异常与失效处理。 | extensions-discovery、extensions-runner、extensions-input-event |
| R35 | 包来源、安装与更新 | 34 | 区分本地、git、npm 来源与项目作用域；失败不得破坏当前安装；默认不安装或执行 TS 包。 | package-manager、package-manager-ssh、package-command-paths |
| R36 | MCP 跟踪单 | 03,08,13,24 | 分拆配置、stdio、HTTP、授权、工具映射、资源、刷新与清理；先用本地假服务验证取消和输出上限，不连接真实账户。 | mcp:stdio、mcp:streamable-http、mcp:output-limit、suite/agent-session-mcp |
| R37 | Code Mode 和工具发现决策 | 08,34 | 分开评审工具查找、排序、声明生成和运行时隔离；无隔离时不退化为宿主直接执行；验证取消后 worker 释放。 | codemode:ranking、codemode:sandbox、codemode:worker-lifetime、codemode-worker-admission |
| R38 | 本地模型扩展 | 14,34 | 对照模型种类、服务可用性和请求失败提示；本地模型不可用时不静默发送到远程。 | llama-extension、llama-model-kind、llama-ui |
| R39 | 诊断、崩溃与问题报告 | 20 | 诊断不污染协议；报告可预览和脱敏；不向 Pi 上传 Rho 日志；区分离线与用户主动提交。 | crash-log、bug-report、agent-session-runtime-diagnostics |
| R40 | JSONL、HTML 导出和分享边界 | 22,23 | 深树、CJK、嵌入脚本和特殊链接安全导出；本地导出不触发上传；单独核实 vendor 许可。 | export-jsonl-share、export-html-deep-tree、export-html-xss |
| R41 | 发行、平台和许可证清单 | 00 | 用固定 Zig 工具链先验收 macOS arm64；记录其他平台状态、Bun/Node 专用部分的替代或省略；核对实际分发的第三方声明。 | package-distribution、restore-sandbox-env |
| R42 | 品牌与专有服务取舍 | 00 | 清点 Pi 品牌图、彩蛋、公告与 Radius 服务依赖，记录替换、排除或需授权项；不默认复用上游品牌与服务地址。 | easter-egg-radius、radius |
| R43 | 可观测性边界 | 05 | 默认不外发；内存记录能验证嵌套调用关系、错误与取消；不记录密钥、完整提示或文件内容。 | telemetry:conformance、telemetry:propagation |
| R44 | 用量、费用与缓存 | 05,19 | 区分输入、输出、命中、写入和未知价格；重放会话不重复计费；预热与正常调用分别统计。 | usage-totals、cache-stats、cache-warmer |
| R45 | OpenAI Responses / Codex / Azure | 10,13,14 | 分成三项协议回放；分别验证 reasoning 回传、请求端点、授权和工具回传，不复用 Chat Completions 的终止规则。 | ai:openai-codex-stream、ai:azure-openai-responses-reasoning-replay |
| R46 | Anthropic Messages | 10,13,14 | 对照内容块、thinking 签名、工具名映射、错误结果和 SSE 终止，跨轮次重放不丢块。 | ai:anthropic-sse-parsing、ai:anthropic-tool-name-normalization |
| R47 | Google / Vertex | 10,13,14 | 分开验证模型接口、工具签名、思考等级、错误与停止原因；跨轮重放保留必需签名。 | ai:google-thinking-signature、ai:google-stream-errors |
| R48 | GitHub Copilot | 10,13,14 | 按模型确认实际调用协议再依赖 R11、45 或 46；用假授权服务验证登录与过期，不借用 Pi 的凭据。 | ai:github-copilot-oauth、ai:github-copilot-anthropic、ai:github-copilot-request-size-overflow |
| R49 | 其余供应商兼容矩阵 | 12,14 | 按协议与供应商逐项拆分；每项列出认证、模型映射、工具约束和至少一条离线回放，未验证项目明确标注。 | ai:bedrock-stream-state、ai:mistral-tool-schema、ai:cloudflare-stream |
| R50 | 非文本模型及分类器 | 14,32 | 分类器和图像生成分别决策；声明能力与实际协议一致，不支持时明确报错。 | model-runtime-classifiers、model-runtime-images |
| R51 | Agent 代理流 | 05,10 | 区分本地与可序列化选项；对照增量重建、终态、断开和取消；与 CLI RPC 分开。 | agent:proxy |
| R52 | 重试、溢出和中止边界 | 07,24,10 | 对照可重试模型错误、等待中取消、溢出压缩及次数上限；既有工具结果不因重试再次执行；发布对应的开始/结束事件。 | agent-session-retry、suite/agent-session-retry-events |
| R53 | RPC 命令覆盖与客户端 | 26,23 | 按命令列出请求、响应和事件样本；覆盖 clear queue、clone、会话切换、UI 请求取消及子进程异常退出；未支持命令有明确失败响应。 | rpc-client-clear-queue、rpc-client-clone、rpc-client-process-exit、rpc |
