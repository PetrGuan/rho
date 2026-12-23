# 原生提供方协议模块

Zig 模块 `rho_protocols` 使用 [Rho 消息类型](../src/protocol/message.zig) 和调用方提供的请求 arena。端点选择、网络连接、凭据和实际工具权限仍归宿主，不会因模块存在而把这些 API 标为 CLI 可用。离线样本见 [responses_test.zig](../src/providers/responses_test.zig)；`zig build build-unit` 仅编译单元二进制。

## 其余供应商兼容矩阵 · #50

依据 [Pi 固定版本的提供方注册](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers) 与 [#50 的 35 个模型目录](https://github.com/PetrGuan/rho/issues/50)。[`compatibility.profile`](../src/providers/compatibility.zig) 列出注册的协议族；`codec` 核对宿主已选中的 `type`、`id` 和 `api`，不猜协议、不授予模型权限。模型 ID 沿用宿主目录，具体某个 ID 是否支持工具还须由宿主确认。**以下全部未联调**，不包含可直接启用的云端地址、密钥、公开目录下载、供应商限流保证或实时价格。

[逐项离线样本](../src/providers/compatibility_test.zig) 遍历每个供应商和声明的协议。表中相同代号共用同一组合成事件，保留各自的提供方标识；不对真实服务发送工具调用。

| 代号 | 模型 API、工具约束与离线回放 |
|---|---|
| C | `openai-completions`：分槽函数参数，`tool_calls` 终态，见 [Chat](../src/providers/chat_test.zig)。 |
| R | `openai-responses`：工具项和最终响应分别完成，见 [Responses](../src/providers/responses_test.zig)。复用解码器不意味着复用 OpenAI 账号或端点。 |
| A | `anthropic-messages`：工具块关闭、停止原因与 `message_stop` 都到达，见 [Messages](../src/providers/anthropic_test.zig)。 |
| G | `google-generative-ai`：候选函数调用与 STOP，签名规则按模型代际，见 [Gemini](../src/providers/multimodal_test.zig)。 |
| B | `bedrock-converse-stream`：宿主解帧；调用与结果按批次，strict 和缓存看模型能力，见 [Bedrock](../src/providers/multimodal_test.zig)。 |
| M | `mistral-conversations`：参数按调用隔离，strict 需显式启用，响应头截止不截断正文，见 [Mistral](../src/providers/mistral_test.zig)。 |
| I | `openrouter-images`、`openrouter-chat-images`：独立图像操作，不执行工具；分别回放无图、过滤和[有效图片](../src/providers/operations.zig)。 |
| S / W | `typesafe-system-one` / `cloudflare-workers-ai-system-one`：分类专用，矩阵仅有拒绝样本。此处没有原生分类编解码器，返回 `UnsupportedModelAdapter`，不转聊天。 |

| 提供方（同组每个 ID 分别回放） | 身份来源 | 协议与额外边界 |
|---|---|---|
| `amazon-bedrock` | 宿主 AWS 身份及签名 | B；二进制事件流由宿主解帧 |
| `mistral` | Mistral key | M |
| `openrouter` | 字面 key 或一次授权签发的长期 key | C、A、I、S；[账号目录、账单和原生原因](../src/providers/openrouter.zig)独立于映射 |
| `cloudflare-ai-gateway` | Cloudflare key、账号和网关 ID | C、A、R；[地址解析](../src/providers/cloudflare.zig)先于 HTTPS 发送 |
| `cloudflare-workers-ai` | Cloudflare key、账号 ID | C、W；无 Workers 专用绑定 |
| `kimi-coding` | Kimi key 或独立设备授权 | C |
| `meta` | 模型 API key 或设备身份换取的短期 key | R；设备身份不交给模型 |
| `xai` | xAI key 或设备授权 | R |
| `opencode`、`opencode-go` | OpenCode key | C、R、A、G、S；供应商附加头由宿主提供 |
| `vercel-ai-gateway` | 网关 key | A、S |
| `baseten` | Baseten key | C、S |
| `typesafe` | TypeSafe key | S；仅拒绝样本 |
| `fireworks` | Fireworks key | C、A |
| `minimax`、`minimax-cn` | 对应区域的 key | A |
| `huggingface` | Hugging Face token | C |
| `moonshotai`、`moonshotai-cn` | Moonshot key | C |
| `ant-ling`、`cerebras`、`deepseek`、`groq`、`nvidia`、`together` | 各自提供方 key | C |
| `qwen-token-plan`、`qwen-token-plan-cn`、`qwen-token-plan-individual`、`qwen-token-plan-individual-cn` | 各套餐及区域对应 key | C |
| `xiaomi`、`xiaomi-token-plan-ams`、`xiaomi-token-plan-cn`、`xiaomi-token-plan-sgp` | 对应产品及区域 key | C |
| `zai`、`zai-coding-cn` | 各自产品 key | C |

以上 key 由可信宿主按提供方选择，不由矩阵读取环境。设备流程见[独立注册说明](m4-login.md)。不同网关即使共用相同协议也不共享授权、会话或私有推理。`zig build build-unit -Doptimize=ReleaseSmall` 只编译这些回放，不执行。

## 模型调用与代理流

[`operations.Registry`](../src/providers/operations.zig) 按供应商分别创建，`replace` 整体替换声明（包括空列表），`list` 按模型类型过滤。`chat` 交付宿主已编码且带 `model` 的请求，`classify` 支持 Decisions 的布尔问题，`generateImages` 分开处理 OpenRouter 两种图像协议。三者先核对类型、ID 和协议，再调用宿主 `send`。不推断登录方式或共享凭据。当前只接受列出的 API，不支持的分类问题、适配器不回退到聊天。负用量、越界概率和非内联或格式不符的图片均拒绝。

[`proxy.run`](../src/providers/proxy.zig) 接管已打开的代理读取器，不是 CLI RPC。宿主负责请求、鉴权、取消时唤醒阻塞的读取和在 `close` 中注销监听。每个 `data: ` 行独立解析，最后一行不用换行。`update` 借用原事件与 partial，按连续 `contentIndex` 开块，独立保留交错的工具参数；与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/agent/src/proxy.ts#L182) 不同，不公开未校验的参数预览。只有 `done` 且结果为 `toolUse` 才交付可执行参数。终态直接返回最终消息，取消为 `aborted`，缺终态的 EOF 为 `error`。

[`proxy.send`](../src/providers/proxy.zig) 向宿主的 HTTPS 传输提交一次 `POST /api/stream`。只编码模型标识、已投影的 `context`（含 `messages`）与白名单 `Options`；本地 `Local` 中的取消、回调、传输及其认证状态不序列化。`headers` 只允许 `X-Title`、`Openai-Intent`、`Copilot-Vision-Request`、`X-Initiator`、`anthropic-version` 和 `anthropic-beta`。宿主负责检查响应状态、禁止跨源转发凭据、在打开失败时清理并在成功后交出读取器。输入和输出使用请求 arena，回调借用的数据必须在回调返回前复制。

### 非文本能力与失败通道

[`operations.Runtime.init`](../src/providers/operations.zig) 按 API 绑定宿主传输，认证在对应传输中处理。`replace` 只有在全部条目都有匹配绑定时才替换目录；不因注册聊天协议而获得分类或图片能力。分类图片和生成参考图都需要显式声明 `image_input`。直接图像 API 将参考图放入 `input_references`，聊天图像 API 将其放在用户内容中，只有后者支持 `image_with_text`。这两个标记变更后旧模型句柄不再有效。

`Runtime.classify` 和 `Runtime.generateImages` 将参数、类型、能力等派发前错误作为 Zig 错误返回；派发后返回 `Outcome`，失败区分传输、取消、供应商拒绝和响应解析错误，已解析的用量不因拒绝或输出无效而丢失。不能据此自动重发。原有低层 `Registry` 的直接调用仍返回 Zig 错误，不需要该兼容接口的宿主应使用 `Runtime`。相较 Pi，仅开放已经实现的协议，未知扩展 API 不回退到内置实现。

## Cloudflare 桌面接口

[`cloudflare.dispatch`](../src/providers/cloudflare.zig) 支持 `api.cloudflare.com` 和 `gateway.ai.cloudflare.com` 的 HTTPS 模型地址，不使用 Workers `AI` 对象或绑定，也不启用新的 CLI 登录入口。宿主提供账号和网关 ID，只有模板引用的值才必需。与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers/cloudflare-stream.ts#L6) 不同，缺失、未知或不合法的路径占位符在打开传输前即失败。解析不修改原模型，不把 ID 作为凭据。宿主负责鉴权与 TLS；已转义的目标路径及查询、请求方法、正文和返回分块均不重复编码。调用者负责关闭返回的读取器。

## Google 和 Vertex

[`google.native.prepare`](../src/providers/google_native.zig) 接受宿主选择的版本化 HTTPS 基址与授权类型，不读环境。Generative AI 仅用 Google key；Vertex 接受独立 Vertex key 或指定项目与位置的 ADC；Interactions 仅用独立 Ultra 注册。由宿主校验授权来源并派发。`Decoder` 消费完整空行分隔的 SSE，分块任意。候选协议中无文字的显式 STOP 仍是终态，空流、没有 finishReason、提示拦截和服务错误分别处理。Gemini 2.5 映射 token 预算，3 Pro/Flash 与 4+ 使用离散等级；传入等级应已按目录能力限制。

Interactions 独立编码 `input` 步骤与 `generation_config`，按索引拼接思考签名和工具参数。`step.stop`、EOF 或 `[DONE]` 均不能代替 `interaction.completed`。相较 Pi，当前不伪造跳过签名验证的标记；缺少已签名思考步骤的工具轮拒绝执行或重放。未支持的服务端步骤明确报错。见[三种接口的离线样本](../src/providers/multimodal_test.zig)。

[`google.request`](../src/providers/google.zig) 生成 `contents` 与合并的 `systemInstruction`。宿主负责选择服务、授权、工具声明和 SDK 分帧。`google.Part` 每个原生 part 单独累积，后续分片省略签名不抹掉旧值；只有 `thought: true` 标记思考。可见文本与 `textSignature` 独立保存，包括签名承载的空文本；同一提供方、同模型且格式有效才回放签名，跨模型不转移到工具调用上。

按 [Pi Google 共享转换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/google-shared.ts#L246) 识别含前缀和 `gemini-live-` 的模型。Gemini 2 在带图结果后插入独立图片轮次，Vertex（`vertex=true` 或 `provider=google-vertex`）等整批结果发完才放图片；3 及以后将图片嵌在对应的 `functionResponse.parts`。纯空白结果按无文字处理。和 Pi 的主要差异是使用 Rho 的请求侧图片校验、批次身份检查，不把坏图发给模型。3+ 两条候选路由都要求本轮首个工具签名，不续接其他模型尚未结束的工具轮。Interactions 要求 `step.start` 索引递增，已开始的步骤可交错接收增量。

## Bedrock Converse

[`bedrock.request`](../src/providers/bedrock.zig) 输出 JSON 请求和前缀标识；宿主处理 AWS 鉴权及二进制事件帧，`Decoder.feed` 接收单个解帧后的 JSON 对象，二进制字段按 base64 传递。`partial` 借用当前状态，不暴露解析器和未完成参数，`finish` 才输出可执行批次。工具 JSON 中的空属性名在历史中完整保留，只在 Bedrock 请求副本中递归移除。相邻结果集中在一条 user 消息，只有 Claude 把错误图片放在结果组后。可用 `supports_cache` 显式指定缓存能力，默认只向匹配的 Claude 型号发送缓存点。

普通推理签名和不透明分片分开处理；后者先按块拼接原始字节，落盘和请求中才以 base64 表示。`reasoningPrefix` 绑定模型、系统消息、工具定义、缓存策略及该回复之前的实际消息投影；回放不使用无匹配前缀的签名或密文。Kimi K3 和关闭推理回放的模型直接跳过推理。`bedrock.run` 只允许明确支持 strict 的模型为 `prefer` 工具在流前 `ValidationException` 限制时降级一次。与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/bedrock-converse-stream.ts#L1036) 不同，签名失效在请求侧处理，不依赖服务器识别旧前缀。见 [Google 和 Bedrock 离线样本](../src/providers/multimodal_test.zig)。

## Responses

`account_scope` 是宿主提供的稳定非秘密账号标识，不传入请求正文。未提供或切换账号时不重放密文与供应商项目 ID。自定义调用的 `customInputProperty` 随历史持久化，修改当前工具声明不会重新解释旧输入。

[`responses.routes.prepare`](../src/providers/responses_request.zig) 在发送前校验独立授权类型，生成 HTTPS 地址、请求正文与匹配的 `decoder` 选项。OpenAI API key 或 ChatGPT 专属路由使用 `/responses`；Codex 只接受其独立账号，补 `/codex/responses`，使用 `codex.run` 时传入 `decoder.route_key`。Azure 仅接受 Azure key 或 Entra，标准资源地址规范为 `/openai/v1/responses?api-version=v1`，正文模型依次取显式部署、映射、原 ID。宿主负责绑定可信来源、发送对应鉴权头和提供传输。相较 Pi，旧记录没有路由标识时不重放私有推理和项目 ID。加密推理优先取 `output_item.done`，只用最终响应中同 ID 的值补缺。

向 [Decoder](../src/providers/responses.zig) 的 `feed` 逐条交付 JSON 事件，返回 `true` 即终止读取。仅将 `finish()` 返回的 `toolUse` 消息交给工具调度器。单事件至多 8 MiB，全流累计 32 MiB JSON、131072 个事件、256 个输出槽。模型、提供方和自定义工具参数映射随请求保持有效。

- EOF、`[DONE]`、`final_answer`、参数可解析、参数 `done` 都不是响应完成。只有完整的响应终态和每个调用各自的 `output_item.done` 才可放行。比 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/openai-responses-shared.ts#L545) 更严格：工具必须提供索引，身份冲突、重复槽位和无效函数参数直接失败，不猜测。文本允许没有索引。流解析错误后不可继续使用该解码器。
- `incomplete.max_output_tokens` 映射为 `length`，其他截断、拒绝和失败保留原因并返回错误消息，不公开可执行调用。输入用量扣除缓存读写。重放使用 `call_id|item_id`，`replayCall` 只为同模型保留匹配类型的 `fc_` / `ctc_`，函数和自定义工具都带 `completed`，结果按 `call_id` 对应。

## Codex

[codex.run](../src/providers/codex.zig) 接收宿主传输：`open` 根据 `Attempt` 发送完整请求或续接请求；`next` 交付一个完整 WebSocket 消息或任意 SSE 分块，`null` 表示 EOF。宿主须遵守 `Wait` 的取消和单调时钟截止，打开失败自行清理，成功打开的 reader 由模块在每次尝试结束时关闭。无需额外定时器或信号订阅。SSE 在 EOF 冲刷没有尾空行的事件；已有完整终态时不等 socket 关闭。

仅 `auto` 模式可在首事件前因传输中断、握手或空闲超时回退 SSE。连接数受限一次重连、续接点丢失一次改用完整输入，二者独立。与 [Pi 的传输选择](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/openai-codex-responses.ts#L310-L394) 相比，显式 WebSocket 不切 SSE；内部重试的拒绝事件不对外重复发布。进入首个回调前即锁定传输，回调异常、取消、普通 API 拒绝和开始后的失败均不重发。`response.done` 按内层状态收尾，保留 `end_turn`。

## Anthropic Messages

`anthropic.Decoder` 接收任意分块的原生 SSE。`run` 支持 `Open.sse` 或原有宿主解码的 `accepted`，两者都只在接受流之前处理 strict 和线程回退。`message_start` 的初始用量和内容块的初值不会被缺失字段覆盖；文本、推理、签名和工具参数按索引拼接，`message_delta.stop_reason` 与 `message_stop` 缺一不可，EOF 或 `[DONE]` 不能放行调用。`Options.aliases` 是按模型提供的双向名称表，不猜测工具别名。`cache=true` 只给本次请求加顶层 `ephemeral` 自动缓存标记，不写回历史，也不改变续接前缀。

[anthropic.request](../src/providers/anthropic.zig) 将可见历史转为请求 JSON，不修改源消息。宿主负责供应商鉴权、版本和 beta 请求头及超时，只有端点支持时才启用 `mid_system`、`inline_tools` 或 `threads`。参照 [Pi 工具回放](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/anthropic-messages.ts#L1547-L1709)：

- 中途 system 更新先暂存，到下条有效 assistant 消息之前或末尾才输出。并行调用的 `tool_result` 集中在紧随 `tool_use` 的 user 消息开头。错误图片在原位置用文字标注，实际图片按调用分组放在全部结果之后，成功结果的图片仍在结果内。纯文字结果以换行连接。重复、缺失和无法对应的结果以及 ID 规范化冲突直接报错，不伪造成功。图片沿用 Rho 的请求侧转换；模型不支持图片或禁图时只发送文字。
- 仅当有初始活动工具且启用原生变更时，才在初始声明后追加延迟占位工具，并以 `tool_addition` / `tool_removal` 表达变化；否则提交当前活动工具。`strict` 按工具名选择 `prefer` 或 `require`。
- `anthropic.run` 只对开始前的 HTTP 400 `invalid_request_error` 且命中已知 strict 限制的拒绝降级一次；`require` 不降级。已接受的流只读一次，读失败、取消和宿主回调抛错不重发。宿主把最终消息分配在传入的结果 arena，不借用临时请求体。
- `Session` 限同一会话、端点和账户，结束后释放。可选线程续接先核对模型、工具、系统提示和历史前缀，使用前消费句柄，只有最新请求的正常回复可登记。缺回复 ID、实际回退模型、错误或截断均不登记。已知线程拒绝与 strict 降级分别限制次数。见[本地假传输用例](../src/providers/anthropic_test.zig)。

## Mistral Conversations

[`mistral.run`](../src/providers/mistral.zig) 把请求体交给宿主的 `open`，宿主负责端点、鉴权和 HTTP 状态。只在等待响应头时使用 `Wait` 的单调时钟截止时间（默认 60 秒），打开失败由宿主清理。读正文时只传取消信号，宿主可另设空闲超时。也可直接向 `Decoder.feed` 传任意 SSE 字节分块。

空字符串和空文本项不改变当前块。`partial` 只借出已生成内容，不包含工具解析缓冲；必须等 `finish` 成功且为 `toolUse` 才能执行。相较 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/mistral-conversations.ts#L551)，缺失终态、调用身份冲突或参数不完整时拒绝执行，不靠 `[DONE]` 猜测。只重放同模型的非隐藏思考，非原生工具 ID 成对映射。模型显式支持且工具选择 strict 才启用；不支持时 `prefer` 关闭、`require` 报错。见[合成流与假时钟用例](../src/providers/mistral_test.zig)。

## Copilot 与 OpenRouter 账号目录

[#49](https://github.com/PetrGuan/rho/issues/49) 的 [Copilot 授权派发](../src/accounts.zig) 由 `rho_accounts` 导出 `copilot` 和 `message` 类型。宿主给 `Host.copilot_host` 注册各协议的实现，`resolve` 每次根据当前短期授权返回账号、注册域、客户端、可信 HTTPS 基址、模型声明和权限元数据。快照仅借用到本次派发结束，不得把凭据写入元数据。账号不符、缺少适配器、目录不允许或授权过期均不发模型请求。宿主仍需核对服务来源和 TLS，不允许模型或项目指定鉴权地址。

普通聊天与 `copilot_summary` 共用同一解析流程。宿主在 `Target.conversation` 提供本次实际投影的历史与图片策略，`Grant.copilot_plan` 给出基址、协议与动态头。按模型声明分别进入 Chat Completions、Responses 或 Anthropic Messages，不按模型名称推断。仅分类补 `/v1`；目录使用当前账号基址和宿主 `send`，不依赖模型权限列表。见[模拟授权与多协议派发](../src/auth/accounts_test.zig)。不提供账号默认端点或真实云端权限承诺。

原生会话可把 `Account.sessionProvider()` 绑定到 `github-copilot` 模型。跨模型切换分支需在 `Session.explicit_route` 声明目标提供方与模型。普通轮传入变换后的历史及 `output_limit`，压缩和分支摘要仅传本次独立的 system 与 user 两条文本，不借用原始会话的图片标记。`CopilotHost.project` 在派发前按所选聊天协议编码，`copilot_plan.body` 就是应发送的正文；只在实际保留图片时发送视觉头，输出上限不得超过会话预算。`Grant.session` 非空时，Chat Completions 可使用 `completions_body` 和 `decoder`；其他协议按 `target.conversation` 编码，在 `decoder.arena` 中保存完整的 `answer`。只有普通轮可以直接交回 `toolUse`；会话先检查终态、唯一调用 ID 与完整 JSON 对象参数，再交既有工具权限与执行器。摘要不接受工具调用。

解析后会在提供方文件锁内复核版本和到期时间。宿主实际提交请求后调用 `Grant.submitted()`，及时释放锁并标记已发送；未调用时锁保留至回调返回。授权、锁和请求计划不得带出回调。只有明确拒绝且尚未开始响应时才使用 `RateLimited` 或 `ContextLengthExceeded` 触发会话恢复；传输结果不明不得重发。会话记录可识别 Copilot，但 CLI 的提供方白名单不变，不根据日志自动选用其他提供方。

与 Pi 的差异：工具能力只过滤聊天模型，分类器无需支持工具调用；账号报价中缺失或无效的单项沿用基础费率，显式零价仍生效。

[`copilot.Account`](../src/providers/copilot.zig) 接收宿主提取的模型 ID 列表或合成 `/models` 响应，不读登录文件。缺失列表不限制相应类型，显式空列表禁止该类型。`route` 保留聊天模型的协议，只给分类路由补 `/v1`。`headers` 根据最后一轮设置发起方，并检查可见历史的用户与工具图片；禁图时不发视觉标记。

[`openrouter.personalize`](../src/providers/openrouter.zig) 只覆盖聊天模型，宿主按 `userModelsUrl` 自行获取目录；没有账号时直接用原目录。与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers/openrouter-user-models.ts#L25) 不同，宿主负责超时和鉴权。`chat.Decoder` 按供应商 ID 或 HTTPS 主机识别 OpenRouter，保留原生终止原因；仅无可见输出的 `stop.MALFORMED_RESPONSE` 转成错误。`applyBill` 仅用完整的报告总价覆盖估计总价，BYOK 只加一次上游费用。以上均为离线接口，不代表真实账号权限。
