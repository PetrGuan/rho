# 模型目录：离线查询、生成与缓存

## 查看目录

```sh
rho --list-models
rho --provider openai --list-models 'luna classifier' --mode json
rho --agent-dir /path/to/private-agent-dir --provider local --list-models
```

`--list-models [FILTER]` 是一次性离线查询，不读 stdin、凭据、项目文件、对话和 `settings.json`，不发请求，不建目录。只展示已注册的 `local` 和 `openai`。不同于 Pi 的可用列表，它列出目录元数据，**不是账号授权结果**。按 provider、ID 字节序、类型排列。过滤词按 ASCII 空白分隔，每个词都须命中 provider、ID、名称、类型或 API 的子串之一；ASCII 不区分大小写。过滤串至多 128 B，不用匹配结果决定付费路由。

文本是带列名的制表符表格，`--mode json` 返回一个对象，含 `providers`、`models` 和未注册的用户 provider 数 `unsupportedProviders`。`adapter` 只检查类型与已实现的协议；当前为 `chat` + `openai-completions`。内置条目声明的 Responses 和 Decisions 不会被悄悄重写成 Chat Completions。`--model` 仍按[原有显式路由](m2-http.md)，这份清单不授予网络访问、不应用价格或请求选项。兼容字段只是元数据，不对外暴露缓存 URL、请求头、etag、来源标识、任意扩展对象或错误原文。

## 按引用选择模型

```sh
rho --provider local --models team/model:small --model team/model:small:high --mode rpc
rho --provider local --models team/model:small --model team/custom:high --thinking low --mode rpc
```

第一条以[下方示例](#三层与有效期)的目录为准，选择 `team/model:small` 和 `high`。第二条使用自定义 `team/custom:high`，思考等级 `low`；不会把 `:high` 从未知 ID 中擅自删除。`get_state` 可以离线查看启动选择；实际提问仍需要对应端点和凭据。

- 普通 `--model ID` 沿用[原有字面路由](m2-http.md)，不读外部目录。只有直接 `--model` 末尾是有效等级，或使用 `--models`，才启用[目录解析](../src/models/select.zig)。设置和恢复记录里的模型名始终按字面使用。`--list-models` 的搜索过滤不会成为路由。
- 先检查完整聊天 ID，再从最后一个冒号向左逐个尝试合法等级 `off`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`。保留斜杠和无效后缀；外层有效等级优先。列出的 ID 命中时，显式 `--thinking` 覆盖等级。已选提供方下未命中的直接 `--model` 允许回退成自定义 ID 并提示，只有没给显式等级时才移除末尾一个合法等级。目录解析不把已知非聊天项或未支持的协议隐式改成 Chat Completions。
- `--models` 接受 1–32 个以逗号分隔的精确目录引用或本地通配模式，可带提供方及思考等级，总长至多 8 KiB。与 Pi 统一折叠大小写不同，未限定提供方时先在全部候选中认精确拼写，再比较 ASCII 大小写；同一提供方有多个不同大小写的候选且没有精确拼写时拒绝。仅为**本地新会话**选择首项（包括 `--continue` 但没有旧日志时），显式 `--model` 优先。继续、恢复、`switch_session` 和磁盘分支复制保留已有选择，日志未给出时回到原配置，不套用首项的型号或等级。目录在启动时取一次快照，`rho_reload` 不改变选择或可切换范围。
- 不因范围、模型名近似、缓存或已存账号自动开启付费路由。`--models` 不授权跨提供方选择；有歧义时按稳定顺序列出候选。纯 [Zig 解析器](../src/models/resolve.zig)可由宿主传入已配置提供方集合，只有多个命中时才用它消歧。宿主给出本次运行的密钥时必须标记 `inline_key`，此时完全忽略已配置集合。CLI 不接受明文密钥参数，不读取账号来猜测提供方。

参照固定 Pi 的[候选与前缀](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-resolver.ts#L120-L259)、[自定义回退与显式等级](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-resolver.ts#L442-L525)、[继续会话](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-resolver.ts#L544-L583)和[回归用例](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/model-resolver.test.ts#L478-L690)。`zig build store-probe` 后运行 `python3 -B tests/compare_resolve.py /path/to/pinned-pi zig-out/test/rho-store-test`，只用合成目录和布尔标志。

Zig 宿主还可登记[虚拟模型](m4-virtual.md)。它只选择单次物理请求，不向 CLI 目录添加可执行脚本，也不能用会话记录注册路由器。

### 本地模型范围

交互中 `/model` 显示当前 ID，`/model ` 后按 Tab 在本次 `--models` 本地范围内搜索。按 ↑/↓ 浏览后 Enter 填入高亮项；没有浏览时 Enter 优先保留直接输入的 `owner/repository[:tag]`，Tab 明确填入候选。再次回车才切换。只允许配置好回环端点的本地模型，必须匹配范围内完整 ID。这是本地的请求目标选择，不是加载、下载或服务探活；不改变端点，不回退到远程。

原生宿主可用 [`rho_local_models`](../src/local_models.zig) 对接异步搜索和加载。按用户查询分配票据；旧搜索结果以及关闭后的回调无效。同一查询刷新按浏览过的 ID 保持位置，目标消失或未浏览时选首个匹配；只有最新加载返回同一 ID 的已加载聊天模型才更新活动项。固定量化标签按不区分大小写的完整名称匹配，未固定时只接受同一仓库；区分 preset 主模型和 draft。`probeTemplate` 只允许探查已加载或休眠的聊天模型。与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/extensions/llama/ui.ts#L234) 不同，内置 CLI 使用启动目录快照，不自动查询 Hugging Face。

```sh
rho --mode rpc --base-url http://127.0.0.1:8080/v1 --models 'team/**:high,local/chat-?,small-[1-4]:off'
```

[匹配器](../src/models/scope.zig)先检查完整目录 ID（包括 `name[1m]` 等），没有精确命中再把模式同时与 `id` 和 `local/id` 匹配。只包含本机已适配的聊天项。按命令行顺序展开，同一模式内按目录 ID 字节序；同一模型第一次出现时确定位置和等级。请给 Shell 参数加引号，避免文件名展开。

- `*` 在一个斜杠分段内匹配零个或多个字符，`?` 匹配一个 Unicode 标量，`**` 整段跨层。`team/**` 要求有斜杠，匹配 `team/chat` 等后代，不含 `team` 本身；要同时选中两者用 `team,team/**`。支持 ASCII 字符组和范围（如 `[a-c]`、`[!4]`）。除非显式写出 `.`，通配不匹配以点开头的分段。ASCII 不区分大小写。没有 Shell、正则、扩展 glob、花括号或按名称猜测。每个通配表达式本体最多 256 B；按模式与候选长度乘积累计限制工作量，超过 64 Mi 单位则拒绝。
- 任一项无匹配或超限时拒绝整个范围。展开后最多 1,024 个模型、ID 合计 1 MiB。范围不选端点、提供方或付费默认型号，不能用通配模式开启远程。`--model` 可单独指定范围外的初始型号；[RPC 切换](rpc.md#本地模型切换)只能选择允许的范围成员。

对照固定 Pi 的[范围展开](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-resolver.ts#L332-L416)、[字面方括号测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/model-resolver.test.ts#L429-L475)和[顺序循环](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L2806-L2851)。`python3 -B tests/compare_scope.py /path/to/pinned-pi zig-out/bin/rho` 在隔离目录比较同一批本地 ID、等级和前向循环，不发模型请求。

### 切换实测 · `149e080`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[已就绪的 ReleaseSmall RPC 进程](measurements/m4-model-scope-loop-macos-arm64.json)载入 1,024 个本地型号与 256 KiB 用户指令。预热 5 轮后测量 50 轮，每轮列出范围一次，再循环 10 次。计入管道和 JSONL，`get_available_models` 50 次 P50/P95 为 0.4417/0.4948 ms，`cycle_model` 500 次为 0.0488/0.0634 ms；第 50、550 次切换后的 physical footprint 为 4,341,760 / 4,358,144 B。没有提问或网络请求。

[标准版](measurements/m4-model-scope-macos-arm64.json) ReleaseSmall 1,086,672 B（相对 `9fa4da9` 增加 17,664 B），ReleaseFast 1,707,600 B；[headless](measurements/m4-model-scope-headless-macos-arm64.json) ReleaseSmall 1,012,800 B（增加 17,696 B）。[交错各 150 次](measurements/m4-model-scope-ab-macos-arm64.json)，首次 RPC `get_state` P50/P95 3.4779/3.7840 → 3.5034/3.9464 ms，PTY 首帧 4.6335/5.0352 → 4.6700/5.1302 ms。

### 引用解析实测 · `f32e4e6`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[ReleaseSmall 交错测试](measurements/m4-model-resolution-loop-macos-arm64.json)使用同一个 52,174 B、1,024 项的私有合成目录。从启动到 RPC `get_state`、EOF 和退出，各预热 5 次、实测 50 次。字面 `--model` 配显式 `--thinking`、等级后缀、32 个精确范围引用三种方式选中同一模型，P50/P95 分别为 3.9672/4.6952、4.9576/5.2112、5.2274/5.6460 ms；另各测 5 次，峰值 physical footprint 中位数为 1,966,488 / 3,293,616 / 3,293,616 B。没有模型请求。

[标准版](measurements/m4-model-resolution-macos-arm64.json) ReleaseSmall 1,069,008 B（相对 `484f203` 增加 16,976 B），ReleaseFast 1,691,184 B；[headless](measurements/m4-model-resolution-headless-macos-arm64.json) ReleaseSmall 995,104 B（增加 640 B）。[同机交错各 150 次](measurements/m4-model-resolution-ab-macos-arm64.json)，首次 RPC `get_state` P50/P95 3.4382/3.8540 → 3.4681/3.8248 ms，PTY 首帧 4.6085/5.1003 → 4.6380/5.0686 ms。

## 三层与有效期

1. 内置 OpenAI 快照来自 `@earendil-works/pi-ai` 1.10.0 的 43 条已发布元数据。`local` 没有假定的模型名。目录键含 provider、类型和完整 ID（可含 `/`、`:`），同 ID 的聊天、图片和分类器独立。
2. `models-store.json` 是公共目录的增量，不是账号专用列表。缓存带 `source` 时必须与固定 OpenAI 基地址或本次显式 `--base-url` 逐字相同；否则 `other_source`，不展示该层。未给 `source` 的条目按公共数据处理。OpenAI 只使用 `lastModified` **严格晚于**内置时间的增量，缺失或不够新时为 `superseded`。没有内置时间的本地目录可恢复旧缓存。上次检查不足 4 小时、时间不在未来且有 `lastModified` 时为 `fresh`；否则 `stale`，仍显示可恢复的条目，不刷新。`missing` 与 `cachedModels: 0` 不等价。时间为 Unix 毫秒。
3. 用户目录内的 `models.json` 只接受元数据，文件须为私有普通文件（例如 `0600`）。`models` 中同键的新定义整项替换；未给出类型视为 `chat`。API 优先取条目、聊天的 provider 默认值、同键旧值，最后才给新聊天条目默认 `openai-completions`；不为新图片或分类器猜 API。`modelOverrides`、`imageModelOverrides`、`classifierModelOverrides` 最后分别按类型修改已有条目，不新建；`cost` 四项基础费率和聊天 `compat` 按字段合并，未提供的价格不等于免费。`origin` 区分 `builtin`、`cache`、`user`，`overridden` 标记覆盖。

```json
{"providers":{"local":{"api":"openai-completions","models":[{"id":"team/model:small","name":"本地模型","contextWindow":32768,"maxTokens":4096}],"modelOverrides":{"team/model:small":{"compat":{"supportsStore":false}}}}}}
```

每个 provider 合成后至多 1,024 条。只支持上例的声明方式及 `input`、图片 `output`、聊天 `reasoning`、`cost`、`compat` 和分类型覆盖。`compat` 允许的布尔值和 `maxTokensField` 见 [Compat](../src/models/compose.zig)。未知 API 可作为目录数据展示，但已知的其他类型 API 不能混用。包含 `baseUrl`、`apiKey`、`headers`、OAuth、命令或其他不支持字段的用户声明不生效，不执行命令。某个 provider 的缓存错误仅舍弃该缓存层，用户声明错误则不返回该 provider 的半成品。选中范围内存在问题时退出 1 并给固定诊断；`unsupportedProviders` 总是统计整个配置。只要是整库加载失败（例如锁冲突、超限、重复 provider）、顶层配置损坏、目录不安全、读取中换版或 JSON 帧超限，就不输出混合清单。一次清单只读同一份缓存修订。管道无进展约 5 秒报错，取消或断管时可能已输出部分字节，应同时检查退出状态。清单及诊断由可取消的独立写入任务输出，返回前收回；不切换继承管道上的阻塞标志（其他进程可能共享同一写端），也不接管启动器的闹钟。

### 内置数据从哪里来

[Pi OpenAI 分片入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/providers/openai.models.ts#L1-L14) 引用的生成 JSON 未提交到固定源码树。开发脚本核对发布包的 schema、原始清单时间和固定分片 SHA-256，调用下述 Zig 工具在临时目录内分组、校验和逐字节核对，再投影到 [openai.generated.zon](../src/models/openai.generated.zon)。只保留列表字段，不复制传输端点、认证、分阶定价或运行代码。ZON 编译进程序，普通启动不解析外部模型表。这里使用发布清单时间，不是下述无时间戳公开输入的基准时间。

```sh
zig build install catalog -Doptimize=ReleaseSmall
python3 -I -S -B scripts/model_snapshot.py /path/to/pi-ai-1.10.0 zig-out/tools/rho-catalog | cmp - src/models/openai.generated.zon
python3 -B tests/compare_inventory.py /path/to/pinned-pi zig-out/bin/rho zig-out/tools/rho-catalog
```

差分对照固定 [Pi 缓存恢复](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/remote-catalog-provider.ts#L111-L149)、[用户模型合成](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/provider-composer.ts#L731-L768)和[分类型覆盖](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/provider-composer.ts#L215-L291)，仅在测试时用 Node 加载固定 TypeScript。需要上述发布包位于该检出的 `node_modules/@earendil-works/pi-ai`。没有连接上游目录服务。

## 显式刷新本地公共目录

```sh
rho --refresh-models --base-url http://127.0.0.1:8080/v1
rho --list-models --base-url http://127.0.0.1:8080/v1 --mode json
```

只有第一条命令授权这次 GET 和更新用户的 `models-store.json`；`--refresh-models` 必须是第一项，`--base-url URL` 必填，其后可追加 `--agent-dir DIR`，不接受其他选项。成功无输出。第二条只读目录，用相同的 URL 字符串选择缓存来源。普通启动、`--list-models` 和资源重载都不联网查目录。不接入 Pi 目录服务，不从项目或缓存决定请求地址。

镜像协议是**带类型的公共元数据**，不是普通 OpenAI 仅有 ID 的列表。在明确指定的回环 HTTP(S) 基址后附加 `/models?types=chat%2Cimage%2Cclassifier`，只发一次 GET，连接 1 秒、总计 4 秒，无代理、凭据、跳转或自动重试。只允许 `local`，`localhost` 连接到 `127.0.0.1`。`200` 的 JSON 正文是数组或仅含 `models` 数组的对象，例如：

```json
{"models":[{"type":"chat","id":"example","name":"Example","api":"openai-completions","input":["text"],"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0},"reasoning":false,"contextWindow":8192,"maxTokens":2048}]}
```

`provider` 和 `baseUrl` 可省略，提供时必须与当前 provider 和显式基址相同。列表项必须包含完整类型和基础计费字段；不猜测服务协议或费率，明确的 0 才是免费。没有声明类型的旧本地缓存仍可读。拒绝请求头、动态授权及不支持的扩展元数据。最多 1,024 项，响应、规范化后条目及整个缓存各受 8 MiB 与 JSON 预算约束。模型元数据和 URL 以明文保存在用户私有目录，不要把密钥放入 URL、标识或名称。

只有原始来源完全一致、存在非空列表、有效修改时间字段和单个合法带引号 ETag，才带 `If-None-Match`。`304` 必须对应本次发出的验证器，响应若带 ETag，去掉 `W/` 前缀后须逐字节相同。只更新 `checkedAt`。不能形成有效目录的缓存不提供验证器，也不能让宿主跳过检查。完整响应中缺省 `Last-Modified` 记为 0；已知修改时间不能倒退。不同于上游，错误、短正文、拒绝和非法目录不替换旧条目，也不推进检查时间。每个 provider 使用一个缓存项，显式改换来源会替换该 provider 的旧数据，不合并账号目录。

### 分代与取消

Zig 宿主在一个 `Store` 上共享 [Runtime](../src/models/refresh.zig)。先恢复该 provider 对应来源的缓存状态和条目数，再询问宿主是否已配置；失败时旧数据仍可读取，缺少配置不会取网络数据。宿主可在 `force=false` 时使用四小时窗口跳过新鲜的同来源检查；CLI 的显式刷新总是强制检查。只处理公共元数据；不代管凭据、不发起 OAuth 轮换，不把可用性当成某个账号的授权列表。

每个 provider 单独分代，宿主回调在锁外执行，只借用参数直到返回。后发请求不等待前一次的慢认证或慢网络，过期回调不能记录结果或错误。`Superseded`（已有更新一代）与 `Aborted`（调用方撤销）分开；不强杀不可取消的宿主回调。同一 provider 最多有两个尚未退出的调用（包括被取代但卡住的旧回调），再提交返回 `CatalogBusy`，不取代已受理的请求；回调退出且缓冲区释放后才归还名额。已经进入发布的写入先收尾，下一代才能读取基线。跨进程在目录锁内比对该 provider 的原始条目，并核对已有用户目录身份；内容冲突返回 `CatalogChanged`，不覆盖已发布数据。不同 provider 的并发写入保留，不在持锁时调用镜像。已同步发布不因迟到的取消回滚。交换和清理状态见下方替换边界。

对照 [Pi 的两阶段刷新与按代发布](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/models.ts#L546-L663)、[公开增量协议](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/remote-catalog-provider.ts#L81-L191)和[旧请求迟到用例](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/remote-catalog-provider.test.ts#L246-L286)。`python3 -B tests/compare_refresh.py /path/to/pinned-pi zig-out/bin/rho` 用模拟 fetch 执行 Pi 路径、回环服务器执行 Rho，比较类型参数、条件请求、修改时间、验证器和分类型数据。服务路径、身份、来源及本地时钟不作等同。

## 离线生成

[#133](https://github.com/PetrGuan/rho/issues/133) 是 [#13](https://github.com/PetrGuan/rho/issues/13) 的构建步骤。目录记录名称、类型和模型元数据，不证明当前账号有权访问、不选择请求协议、不提供凭据，也不把 `baseUrl` 交给传输层。**生成文件不是用户设置或会话日志。**

```sh
zig build catalog -Doptimize=ReleaseSmall
tool="$PWD/zig-out/tools/rho-catalog"
# 在自己控制的生成目录内操作，显式列出所需的 provider。
cd /path/to/build-directory
"$tool" validate-only models.all.json alpha beta
"$tool" generate models.all.json alpha beta
"$tool" check models.rho.jsonl alpha beta
```

`rho-catalog` 是独立的 Zig 开发工具，不随 `zig build install`、`dist` 或 headless 包分发。只接受明确提供的本地公开数据，正常成功无输出。只在 `generate` 时写当前目录下的固定文件 `models.rho.jsonl`。`validate-only` 在内存中完成分组、字段和哈希检查，不打开现有输出。`check` 只读现有快照，与调用者提供的完整 provider 集合比对。不运行 Pi、不下载数据，也不读取用户模型配置。

## 输入和格式

公开输入为 JSON 对象，键是 provider，值是带明确 `type` 的模型数组。参数顺序不影响生成内容；只为选中的 provider 生成分片，不为未选中的列表构建完整模型树。按 API 分组，组内保持原始条目次序，同一 provider 下以 `type:id` 唯一标识；`chat`、`image`、`classifier` 的同名项互不替代。同类型同 ID 即使跨 API 也拒绝。

- 校验 provider、API、ID、名称、`baseUrl` 字符串、输入模态、四项非负有限费率。聊天需要 `reasoning` 布尔值、`contextWindow`、`maxTokens`；分类需要上下文长度；图片输出须包含 `image`，其他类型不得声明输出模态。上下文和 token 上限为正整数，最大 2⁵³−1。provider 和 API 为 1–128 个 ASCII 字符，字母开头，后续可含数字、点、下划线、短横线。
- 不接受模型顶层 `headers`、`apiKey` 或 `auth`。其他扩展元数据和 URL 作为数据保留；这不是脱敏程序，不要输入凭据、私有配置或不宜分享的数据。不会解释或执行兼容项，也不随仓库引入 Pi 服务配置。
- 原始文件与最终快照分别至多 8 MiB，顶层最多 256 个 provider，嵌套深度至多 128。每一选中列表及其分组结果独立遵守 131072 个 JSON 扫描 token 上限。保留输入数字写法，不承诺任意等价浮点表示经 JavaScript 重排后仍逐字节一致。

快照是单个 UTF-8 JSONL。首行含 `format: "rho-catalog-v1"` 及 schema 6 清单，公开目录无发布时间，固定 `1970-01-01T00:00:00.000Z`，不能拿这个值判断缓存新鲜度。后面每行一个 provider，按 **provider 名称** 排序。`files` 按带 `.json` 的文件名排序，可能与行序不同。每个 SHA-256 覆盖对应的原始行和终止 LF。`structureHash` 对 provider → `type:id` → API 映射的紧凑 JSON 求值，内部键按 UTF-16 排序。清单能检测缺项和不一致，**不能验证发布者身份**。

## 替换边界

Pi 的[离线生成器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/scripts/hydrate-model-catalog.ts#L32-L82)会先删除旧目录，再改名。Rho 把逻辑分片放在同一个文件里，复用[暂存与发布](m2-files.md)，原快照需要能通过完整校验。已有同名非快照、损坏文件、符号链接和硬链接拒绝覆盖；内容相同且版本稳定时原地保留。目录必须适合受控暂存，不向 Pi 或 Rho 用户数据目录生成。沿实际目录向上核对身份，包括 Data 卷别名；同级的 `.state` 不影响该固定文件。短写或明确拒绝交换时保留旧快照，已经打开的读者仍可读原版本；交换后清理失败会报告已发布并提示检查同级 `.rho-*`，不能确认交换结果时先检查现场，不自动重试。按主命令约定，TERM、HUP、INT 的退出码分别为 143、129、1；收到信号不等于已经撤销发布。不保证跨文件事务或断电零丢失。

## 运行时缓存

[#76](https://github.com/PetrGuan/rho/issues/76) 的 `src/models/store.zig` 由 Zig 宿主调用。`models-store.json` 只存获取过的模型列表，不等于用户声明 `models.json`，也不是上面的生成文件。缓存本身不会发请求、触发认证、选择端点或采用模型。首个使用者显式创建 `Store.init(gpa, location)`，同一用户根的并发消费者传同一个 `*Store`。`location` 来自 `Location.agent`，不是项目目录；宿主提供线程安全分配器，保持路径和 Store 地址稳定，所有调用者退出后 `deinit`。不存在进程全局的路径表，独立 Store 之间只共享磁盘协议。

- `read(arena, provider, cancel)` 先重新验证用户根与文件版本（设备、inode、长度、mtime、ctime）。文件不存在或没有该 provider 返回 `null`，与显式 `models: []` 不同。修订未变时复用原始字节和索引，每个读者只在自己的 arena 中解析并校验所需的条目。修改返回值不会写回缓存；某个 provider 的语义错误也不阻止读取其他合法条目。损坏的顶层 JSON、重复 provider、权限失败、锁超时等直接返回错误，不拿旧成功值掩盖。
- 一个 Store 同时只保留一个修订。并发读者等待同一个读取任务；每人用独立的取消标记，最后一人离开时才停止未完成的读取，收回线程再释放缓冲区。新修订等待旧借用归还，不把旧文件内容发到新版本下。锁等待每 10 ms 检查取消，目录锁约 1 秒无进展返回 `StateBusy`。取消不强行中断正在执行的系统调用或 JSON 解析。
- `update(provider, bytes, cancel)` 接受一个 provider 的 JSON 对象，传 `null` 则删除该项。先验证新值，再在用户目录锁内重读最新全表，保留其他 provider 的未知字段和数字写法。剥去外层 JSON 空白后逐字节相同的条目不换版。等待锁后重开目录，核对目录身份、私有权限以及默认和显式的 Pi 路径。离线生成和运行时写缓存都在暂存同步完成后、交换之前再次检查各自的写入范围。缺少 `HOME` 时无法排除默认 Pi 目录，`generate` 和缓存读写均返回 `NoHome`，即使明确指定了缓存目录。整表发布前还要核对 8 MiB、131072 个 JSON token 和深度 128 上限。没有在本地缓存上推算或合并新版本。与设置相同，用户目录为私有目录，拒绝共享文件、链接和 ACL；不照搬 Pi 保留组可写 `0660` 的行为。写入结果不明不能自动重复。
- 条目字段限 `models` 和可选的 `checkedAt`、`lastModified`、`etag`、`source`。模型字段沿用离线校验，旧缓存未给出类型时只在读取副本中补上 `chat`。不根据这些时间戳猜测模型是否可用。`source` 只能约束复用，不能选择网络目标；`etag` 仅可按[显式刷新](#显式刷新本地公共目录)的验证器规则使用。

参照 Pi [存储接口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/models-store.ts#L3-L31)、[合并读取和更新](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/models-store.ts#L52-L141)、[争用与取消用例](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/models-store.test.ts#L68-L148)。`zig build test` 同时跑 Zig 并发测试及独立进程读写检查。也可用 `zig build store-probe` 后运行 `python3 -B tests/check_model_store.py zig-out/test/rho-store-test /path/to/pinned-pi`，在临时目录与固定 Pi `FileModelsStore` 比对。测试驱动不安装到正式包。

## 实测

### 显式刷新 · `e4bad5f`

macOS arm64、Zig 0.17.1。[标准版](measurements/m4-refresh-macos-arm64.json) ReleaseSmall 1,015,344 B（相对 `8c4deb3` 增加 3.71%）、ReleaseFast 1,592,592 B；[headless](measurements/m4-refresh-headless-macos-arm64.json) 958,336 B（增加 3.94%）。[交错各 150 次](measurements/m4-refresh-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.4175/3.7633 → 3.4447/3.7994 ms，PTY 首帧 4.5640/5.0522 → 4.5853/5.0700 ms。

[回环测量](measurements/m4-refresh-loop-macos-arm64.json)从进程创建到退出，含加载旧缓存、GET、检查与同步。交替测两种操作，分别预热 5 次、测量 50 次；另外各测 5 次 `/usr/bin/time -lp`。1,024 个模型、215,052 B 完整应答的 P50/P95 为 26.4910/27.1990 ms，峰值 physical footprint 中位数 9,208,312 B。条件请求收到 `304` 时为 25.1441/25.9039 ms、8,405,496 B。`304` 节省传输正文，但仍要验证和写回检查时间。以上并非线上延迟。

### 离线清单 · `fcf18c2`

macOS arm64，Zig 0.17.1。[标准版](measurements/m4-inventory-macos-arm64.json) ReleaseSmall 979,024 B（比 `b0c15de` 多 4.03%），ReleaseFast 1,559,728 B；[headless](measurements/m4-inventory-headless-macos-arm64.json) 921,984 B（多 4.32%）。内置数据按 API 组共享类型、输入模态和兼容表，查询与更新复用分片索引；只有写入才保留原键序。单个空闲 RPC 的 physical footprint 为 1,884,160 B。

[清单专项](measurements/m4-inventory-loop-macos-arm64.json)从进程创建到退出并读完 JSON，另在计时之外解析核对数量和适配器标记。预热 5 次后测 50 次，另各跑 5 次 `/usr/bin/time -lp`。内置 43 条 P50/P95 5.0219/5.5560 ms，峰值 physical footprint 中位数 1,917,336 B；加上私有缓存 1,024 条（文件 280,598 B）时 15.1055/20.2107 ms，6,947,248 B。使用热文件缓存，不是首次联网或冷启动时延。

[同机交错各 150 次](measurements/m4-inventory-ab-macos-arm64.json)，首次 `get_state` P50/P95 4.5426/5.4307 → 4.5899/5.8096 ms，PTY 首帧 5.8728/6.9602 → 5.9498/6.8631 ms。`--version` P50 5.0373 → 5.0430 ms，这一批两版均未达到 5 ms 挑战目标；标准版单独一批为 3.6705 ms。不能把两次运行间的差异解释成代码提速。

### 运行时缓存 · `53f7fa1`

[缓存测量](measurements/m4-model-store-loop-macos-arm64.json)使用已经启动的独立测试进程。文件 257,399 B，32 个 provider、每个 32 个模型。每轮先原子换入相同内容的新 inode，读取一个 provider，再从同一修订读取另一个。预热 5 轮后测 50 轮，计时包含管道和 JSON 编解码，不含换文件。新修订 P50/P95 为 1.5017/1.5617 ms，命中为 0.2490/0.2685 ms。每轮检查读取代次与条目内容。第 5、55 轮结束时测试进程的 physical footprint 分别为 1,802,240 和 1,818,624 B。这不是冷盘读或模型请求耗时。

macOS arm64、Zig 0.17.1。[标准版](measurements/m4-model-store-macos-arm64.json) ReleaseSmall 941,136 B、ReleaseFast 1,493,568 B；[headless](measurements/m4-model-store-headless-macos-arm64.json) 883,776 B。两版 ReleaseSmall 比 `eb418d5` 各少 48 B。[各 150 次交错测量](measurements/m4-model-store-ab-macos-arm64.json)首次 `get_state` P50/P95 3.4816/4.0844 → 3.4940/3.9834 ms，PTY 首帧 4.6699/5.2025 → 4.6854/5.2130 ms。正式 CLI 启动时不扫描缓存。

### 离线生成 · `cf680cf`

macOS arm64、Zig 0.17.1。独立 ReleaseSmall 工具 161,256 B。与 `ca55a8d` 的[正式程序](measurements/m4-catalog-macos-arm64.json)和 [headless](measurements/m4-catalog-headless-macos-arm64.json) 逐字节相同；[交错启动样本](measurements/m4-catalog-ab-macos-arm64.json)只是同一文件的运行波动。归档中只有许可声明改变。

[开发工具测量](measurements/m4-catalog-loop-macos-arm64.json)用 4 个 provider、各 256 条混合类型模型，输入 247,249 B、快照 264,616 B。各预热 5 次后从进程创建至退出测 50 次，另用 `/usr/bin/time -lp` 各跑 5 次。`validate-only` P50/P95 7.8036/8.1632 ms，`check` 4.7120/4.8983 ms。交替使用不同数据强制每次校验旧版、同步并交换，`generate` 11.2544/11.6878 ms，峰值 physical footprint 中位数 4,489,576 B。这是热文件缓存的本地生成成本，不是首次目录联网刷新延迟。

## 对照

固定 Pi 的[结构摘要与条目](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/scripts/model-data.ts#L115-L199)、[分片和清单校验](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/scripts/model-data.ts#L207-L294)、[按 API 分组](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/scripts/model-data.ts#L301-L329)、[生成验收](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/test/model-data-validation.test.ts#L86-L153)。

```sh
python3 -B tests/check_catalog.py zig-out/tools/rho-catalog
python3 -B tests/compare_catalog.py /path/to/pinned-pi zig-out/tools/rho-catalog
```

`zig build test` 包含前者，使用隔离临时目录和合成模型。macOS 下用文件大小限额制造短写，再用 `/usr/bin/sandbox-exec` 只拒绝换出旧快照，核对文件字节、inode、时间及暂存清理。`zig build test` 还构建一个不安装的测试入口，在输入关闭后用同步信号验证三个命令的 TERM 和 HUP 退出码。后者用 Node 在临时包根目录运行上游生成、校验代码，逐字节比较合成分片，比较清单各字段。不测线上目录是否最新。

## 本地 llama.cpp 路由服务

`rho_local_models` 的 [`service.Service`](../src/models/llama.zig) 只接受带端口的回环服务器根地址（不带 `/v1`）。宿主提供不跟随重定向、不用代理的传输。目录先使用同地址缓存；禁网不发请求，联网刷新失败或取消时由宿主保留旧目录。`GET /models` 不触发下载或加载；仅有未加载候选时才查询路由器 `/props`。自动加载不可用时不列未加载项；已加载与休眠的聊天模型才探测 `autoload=false` 的模板，纯分类模型不探测也不能聊天。窗口按运行值、启动参数、缓存、训练值回退。

显式 `start(.download)` 和 `start(.load)` 分别提交一次；`poll` 仅查询进度，使用独立的短期 arena。宿主控制轮询间隔、取消与总截止，不能因响应丢失重发变更。只有观察到下载状态转为可用，或服务明确确认本次下载完成且目录出现目标，才报告下载完成；单纯接受请求不算完成。下载完成后重新刷新目录，只有加载完成的票据交给 `Selector.finishLoad`。`infer` 只向同一本地服务发送匹配的聊天请求，失败直接返回，不转到其他模型。与 Pi 不同，不自动开 SSE 观察器或下载仓库；目录、任务和返回内容的 arena 由宿主管理。见[离线服务用例](../src/models/llama_test.zig)。
