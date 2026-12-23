# Rho 凭据存储

[#77](https://github.com/PetrGuan/rho/issues/77) 是 [#14](https://github.com/PetrGuan/rho/issues/14) 的存储层，不是一次登录、刷新或服务可用性检查。

原生 MCP 宿主另用私有 `mcp-auth.json`，不与模型提供方的 `auth.json` 混用，也不出现在 `rho auth list` 中。见 [MCP 会话与授权](m4-mcp.md)。

```sh
rho auth list
rho auth list --agent-dir /path/to/private-rho-directory
rho auth check --provider openai
rho auth check --json --provider openai --no-refresh --agent-dir /path/to/private-rho-directory
```

`auth` 必须是第一个参数。`list` 只读 Rho 用户根下的 `auth.json`，不存在时输出 `[]`，不建文件。输出是 JSON 数组，每项只有 `providerId` 和 `type`，例如 `[{"providerId":"openai","type":"api_key"}]`。不把环境配置、模型目录、登录状态或已过期时间推断为权限。不给 `print-api-key`、`print-bearer-token` 或 `--credentials` 提供出口。`-p`、`--` 后面的文字和 RPC 提示仍是普通输入，不要把秘密交给模型。

目前仅识别 `openai`、`anthropic`、`google`、`github-copilot`、`openrouter` 五个存储标识。这个闭集防止意外把任意 JSON 键当成可输出的名称，不代表已经实现对应的供应商。`api_key` 项只有 `type`、`key`；`oauth` 项只有 `type`、`access`、`refresh` 和非负整数 `expires`。拒绝未知字段、重复键和非对象。`!` 命令或 `$` 引用可枚举类型，不能作为字面密钥使用，不会启动命令或展开环境。目前实际模型请求只支持 OpenAI 字面 API key；本地服务不附加凭据。

## 保存与注销 OpenAI API key · [#201](https://github.com/PetrGuan/rho/issues/201)

```sh
rho auth login openai --api-key [--agent-dir DIR]
rho auth logout openai [--agent-dir DIR]
```

`--api-key` 是必需的无值开关，避免把订阅账号登录误当成 API key 设置。用户在标准版的同一前台控制终端输入一行密钥并按 Enter，输入不回显，不进编辑历史。Ctrl+C、Ctrl+D、挂断或五分钟超时中止；不接受管道、文件和附加参数。headless 不提供输入提示。登录会替换当前字面密钥，**文件是权限受限的明文，不是钥匙串**。注销只删除本地已存的 OpenAI 字面密钥，缺失也成功。不会在服务端撤销密钥，不删除环境变量、模型配置或其他提供方。API key 没有 OAuth 刷新步骤，两条命令都不联网、不读取项目配置或刷新模型目录。

[命令](../src/auth/command.zig)在提示前取得旧值，提示时不持文件锁。恢复终端后按提供方加锁，在目录锁内重读并比较目标原值，再合并其他提供方的最新记录。同一账号未变时不换文件。拒绝把 OAuth、命令、变量引用或未核对的轮换当作字面密钥处理。写后复查当前值；已提交但复查、清理或输出失败与发布结果不明分开报告。退出非零或丢失回执不保证未写入，请先核对本地状态，不要盲目重复登录或注销。注销后运行 `auth check`，有环境凭据时仍可能返回 `ready`。

对照固定 Pi 的[登录](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-login.ts#L36-L103)、[隐藏输入](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-terminal.ts#L32-L78)、[注销](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-logout.ts#L21-L72)和[提交后同步](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-runtime.ts#L891-L912)。`tests/compare_key_commands.py` 用脚本终端调用上游命令，用真实临时 PTY 调用 Rho，只比较状态、提示次数和合成记录选择，不输出凭据。其他账号路径见 [#14 的提供方拆分](https://github.com/PetrGuan/rho/issues/14#issuecomment-7933664113)。

## OpenAI 离线检查与请求

`auth check` 只接受明确的 `--provider openai`、可选 `--agent-dir`、`--json` 和 `--no-refresh`。总是离线，不加载设置、模型目录、项目资源、会话或登录模块，不触发刷新。既不从模型 ID 猜账号，也不检查账号权限或账单。文本输出一行 `ready`（退出 0）、`not_ready`（1）或 `invalid`（2）；JSON 额外给出固定 `provider`，可用时包括 `authType`、`source`，不可用时含原因 `reason`。非法调用是命令错误，不是一次检查。

[来源选择](../src/auth/openai.zig)与[固定 HTTPS 传输](m2-http.md)共用。Zig 宿主可提供仅限当前进程的 `runtime` 覆盖；CLI 不接收密钥参数。之后的顺序：

1. 已存的 `openai` 项（`stored`）。不支持的 OAuth、命令和变量引用返回 `credential_not_available`，不是未配置。不执行或展开。格式损坏、权限不合格、待核对轮换、用户状态不可确认等返回 `invalid_state`。这些情况一律不尝试其他来源。
2. 仅确认没有该项时才检查 `OPENAI_API_KEY`（`environment`）；缺失或空值返回 `credentials_not_configured`。字面值最长 4 KiB，只接受 ASCII 字母、数字和 `-._~+/=`。不要在 `models.json` 或项目设置中存密钥。即使使用环境变量，也要能确认用户目录边界；可在项目外指定一个私有 `--agent-dir`。

单个传输实例首次成功解析时固定来源与键指纹。普通调用、工具续轮、重试和摘要都重新解析；来源或键变化会阻止继续发送历史。观察到待核对的轮换标记后，即使标记文件消失，本传输也不会用环境键继续；请核实账号、处理待核对状态并重启。检查不能撤销已在途的请求，不跨进程绑定账号。存储读取返回独立副本，在传输返回或准备失败时清零；不保证擦除调用方环境或系统库内部的副本。

对照固定 Pi 的[认证解析](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/resolve.ts#L28-L94)、[环境键](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/helpers.ts#L4-L32)及[离线检查](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/auth-check.ts#L22-L56)。Rho 不提供输出密钥的选项。`tests/compare_openai_auth.py` 只比较字面值、环境和缺失项；不可解析、取消、权限、切换账号和 TLS 头部由隔离进程测试覆盖。

```sh
python3 -B tests/compare_openai_auth.py /path/to/pinned-pi zig-out/bin/rho
python3 -B tests/compare_key_commands.py /path/to/pinned-pi zig-out/bin/rho
```

## 存储与隔离

文件最大 256 KiB，支持 UTF-8 BOM，单个 API 键不超过 4 KiB，单个 OAuth 字段不超过 16 KiB。用户根需私有（通常 `0700`），凭据是权限受限的**明文**文件（通常 `0600`），不在项目配置、会话或模型缓存内。拒绝链接、共享权限、ACL、非本地或忽略所有权的卷，并重新确认显式和默认的 Pi 排除路径。不会迁移或读取 Pi 用户凭据。还会检查 Pi 独立的 `auth.json` 链接；即使它指向尚不存在的 Rho 凭据文件，也不在该位置创建新凭据。解析和序列化使用单独的分配器，在归还底层内存前清零。不承诺防止同 UID 进程读取、文件系统快照、系统缓存和交换空间中的副本。请勿在工作目录中放置秘密文件或主动授权模型读取它们。

`read`、`grep` 对实际打开的文件检查设备号和 inode，包括默认、显式和被覆盖的 Rho/Pi 凭据路径。即使从 HOME 启动导致默认状态目录停用，或 `auth.json` 是指向其他文件的符号链接，也不允许把对应正文送入模型。这里只取目标身份，不把链接当作有效凭据。被 `--agent-dir` 覆盖、无法解析或访问的旧 `RHO_CODING_AGENT_DIR` 不阻止正常的项目访问。循环链接在模型文件排除检查中没有可比较的目标，不能当作存储读取许可。

单文件请求被拒绝时返回 `ProtectedCredential`，目录搜索跳过，不把描述符交给 `rg`。模型文件工具另行排除 `.rho-<32 位随机名>/data` 暂存文件的正文。`edit` 生成补丁前、指令和技能模板加载时也检查凭据身份。`write` 在创建父目录前检查悬空目标，不能把将来的凭据文件或它的父目录写成其他文件；`write` 和 `edit` 在暂存同步后复查发布位置，晚到的冲突不会撤销此前创建的空目录。这不是内容脱敏，不能保护任意副本、其他路径下的秘密、显式 `@file` 附件或已授权的任意 Shell 命令。

## Zig 宿主

- 在同一个解析后的 `Location.agent` 上共享一份 [Store](../src/auth/store.zig)。它和模型缓存使用[同一个修订读取器](../src/store/reader.zig)，不共享文件、缓冲区或读取代次。同一修订只需要一项在途加载，每个调用者可以撤销自己的等待。最后一个读者退出时才撤销仍在运行的共享读取，并等线程收回。
- `reload` 强制重读。换代时释放旧解析内存，只按值保留 `lastList()` 所需的**元数据**用于重载失败或取消后的提示；`list`、`readKey` 不会以旧成功结果冒充当前值。`readKey` 在借用修订前后核对提供方标记。发现待核对状态时拒绝借出；没有其他读者就立即淘汰旧秘密，否则等最后一个读者归还，不打断其他提供方。`readKey` 返回的独立副本必须 `deinit()`，不能打印或保存在会话。保持 Store 与路径地址有效，收回所有调用者后销毁。
- `modify` 在目录锁内重新解析完整内容再调用一次同步回调；回调不得保留借用、重入同一目录的锁或发起不可撤销的轮换。返回 `null` 或同类型同内容即保留，不是删除，也不中断同版读取。`delete` 是独立操作。锁定需要时可创建私有目录；无变化不创建或替换 `auth.json`。拒绝覆盖损坏的数据。在暂存同步和最终交换之间再次确认目录权限、身份和 Pi 排除；不确定的结果不得自动重试。

参照固定 Pi 的[共享重载](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/auth-storage.ts#L378-L440)、[修改与枚举](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/auth-storage.ts#L443-L495)、[运行时覆盖层](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/runtime-credentials.ts#L24-L62)、[损坏文件测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/auth-storage.test.ts#L667-L672)。不照搬环境/命令执行、凭据输出或跟随符号链接。

```sh
zig build install test -Doptimize=ReleaseSmall
python3 -B tests/compare_credentials.py /path/to/pinned-pi zig-out/bin/rho
```

差分只比较临时合成文件中的元数据，不调用 `read` 解析命令。锁争用、取消、损坏和恢复、重复读取隔离以及无变化/删除语义另用 Zig 与进程测试验证。

## 凭据提交与可用性同步 · [#78](https://github.com/PetrGuan/rho/issues/78)

[Zig 宿主接口](../src/auth/runtime.zig)区分持久化和当前运行时的本地模型可用性。[登录等待与收尾](m4-login.md)可接入该宿主接口；并非真实提供方的 OAuth 注册或登录命令。每个解析后的用户根只创建一个 `Owner{ .storage = .file(&store) }`。`owner.replace(local)` 取得一份 `Runtime`；会话如果仍用同一份服务就复用它。换绑时再 `replace`，不等待旧轮换，但旧句柄不能启动新操作或发布新结果。所有变更都经同一 Owner，不用原始 Store 绕过同步。

- `loginWith` 在宿主询问之前排队，`change` 接受已经准备好的 `.login`、`.logout` 或 `.rotate`。同一提供方从交互到本地同步按受理顺序串行，不同提供方可以并发，不在调度锁内运行宿主代码。文件的实际修改仍共用目录锁。取消登录询问不抹去原先的可用性视图。每个调用者用一个独占、可写的取消标记；撤换、退出或新的扫描也可停止这个标记。在途调用连同等待者最多 32 个，同一提供方最多两次未返回的独立扫描，超限返回 `CredentialBusy`，不取消已有操作。
- `Local.inspect` 只重新组合该提供方的本地状态，不联网、不更改凭据、不自行发布。报告是否有存储记录、是否已配置和可用模型数，不能拿这些元数据代替请求时的授权。`view` 为 `null` 表示尚未确认，不等于零个模型。新操作使旧扫描失效，过期的成功和失败都不能改变后来的视图。`refresh` 只重新检查，不重复写入。文件后端在检查前后核对 `auth.json` 和该提供方锁文件的修订、实际凭据类型与封锁状态。检查期间的外部写入（包括同文件其他提供方的更新）可能使本次候选返回 `CredentialChanged`，需要重新检查；不跨宿主回调持锁，也不自动推送其他进程的更改。
- `Receipt` 不带凭据。`not_started` 未进入执行，`not_committed` 没有本地提交，`unknown` 不能确认文件交换结果，`rotation_unsaved` 不能确认已保存替换令牌。`unsynchronized` 必须看 `storage`：`committed` 已落盘，`unchanged` 未修改；取消、清理或本地加载失败的原因单列。`synchronized` 同样区分提交与无变化。同步失败不回滚，不自动重复登录、注销或轮换。
- `rotate` 在锁内重读，仅当前仍是 OAuth 且 `expires <= expires_by` 时才调用一次受信任的 `Rotation.request`。所有修改先锁定提供方再锁目录；交换期间只持有提供方锁。写回时重新取得目录锁、核对该提供方的原值、合并其他提供方的最新修改。交换前等锁约 1 秒超时，且可以取消。交换后仅重试加锁，文件锁忙时先释放目录锁，最多尝试 300 次、间隔 10 ms。持续争用时转入私有的延迟写回，不重发交换。开始交换后提供方可能已消耗旧令牌，不传递模型请求的取消；返回的新值仍要校验、安全暂存并确认交换。首次退出信号不放弃这段写回。回调必须自带有限时限，不能重入存储、调度或退出流程。调用者负责保护回调返回的内存，直到操作返回。**文件系统故障、提供方未给出确定结果或进程被强制终止仍可能丢失轮换结果。**
- 每个参与修改的提供方在用户目录保留一个私有 [`.auth-<provider>.lock`](../src/auth/lane.zig)。**它可能含有明文新凭据**，模型工具和自动加载的指令、技能、模板按 `auth.json` 同等保护，包括从锁文件指向项目的链接。不要删除、复制或改写（有进程可能正等这个 inode）。空文件是正常状态。交换之前先写入并同步 112 B 记录，包含随机操作 ID、前驱和刷新令牌指纹、校验值。延迟回执追加在这条记录后，不覆盖它；仅同一操作 ID 和前驱的回执能解释该意图。意图短写或派发前复查失败时尚未请求提供方，核实锁文件身份后清理并同步；不能确认清理时继续要求核对。缺锁时原子重建的隔离标记另用 `0x01`，不表示当前令牌已送给提供方。若意图无法校验，即使其后拼接了可识别的回执，也不能用回执或当前账号猜测哪个令牌被消耗。此时或只见到没有操作标识的旧 NUL 时，**该 Store 在剩余生命周期内禁用该提供方的 OAuth**，即使随后注销也不自动解除。仍可显式注销、使用可核实的 API key 或操作其他提供方。确认账号状态、处理残留并重新创建存储后才可再次登录 OAuth。
- `deferred` 表示已把新值保存到该私有文件，但还没有合并入 `auth.json`。仅显式 `.recover` 在锁内核对记录完整性、提供方和原凭据指纹，合并时保留其他提供方的新值，不调用交换回调。若目标仍是旧值才替换，已经是新值只清标记，第三种值拒绝。摘要检查意外损坏，不验证发布者。延迟记录不用于授权；`refresh` 也不会自动执行写回。
- 未确认的结果在当前 Owner 和文件锁两处阻止再次轮换，后续操作可返回 `review_required`。请先核实账号，再通过宿主显式注销或换用新的凭据；不要重复提交旧刷新令牌。另一进程完成恢复后，显式 `refresh` 会在提供方锁内重新核对标记与当前凭据；再次 `.recover` 见到已核实的空标记只做本地同步。缺失的锁文件不是已恢复的证据。显式登录或注销先独占发布缺失的待核对标记，确认修改后才清除。存储实例在内存中按需保留交换和未决事件的指纹，不因注销或换号逐出。每个提供方最多 1,024 项，轮换前预留容量，不足时不发起新交换。已验证的提供方回复也要登记，不因本地写入失败而忘记；登记不代表已持久化。若提供方沿用原刷新令牌且推迟了写回，在确认恢复之前还核对新访问令牌与到期时间；仅还原旧空锁不能证明新值已保存。确认新值后只拒绝已知旧值，不阻止另一进程正常续期。首次观察到损坏记录也记住前驱，不以旧空锁放行；损坏本身不是另一次交换，不抹掉已知的后继。完整记录同时绑定前驱、旧刷新令牌与新值，在解析 `auth.json` 前独立登记；即使当前文件损坏、已删除或换号也保留前驱。[核对历史](../src/auth/history.zig)按实际前后关系判断，不依赖观察顺序；同一输入出现冲突后继或不同输入声称同一后继时停止该提供方的 OAuth 操作。记录头损坏时拒绝恢复；若其余正文、提供方与校验均可确认，仍可通过明确的换凭据或注销清除标记。完全无法识别的文件不直接截断：显式注销仍可提交删除，回执报告已提交但标记需要人工核查。发生溢出则该实例拒绝此提供方的 OAuth 值；不以旧空锁或旧延迟记录重新激活未决令牌。该记忆不跨进程重启；不是跨设备或跨进程的防回滚机制。请勿在运行中替换用户状态文件、只恢复部分状态或用历史备份重新激活旧账号。`StagingCleanupFailed` 表示发布前暂存清理失败，`.rho-*/data` 可能含新凭据，应按秘密处理；`AppliedButCleanupFailed` 表示已发布但清理旧文件未完成，仍清除轮换标记。`AppliedButMarkerFailed` 或 `AppliedButCleanupAndMarkerFailed` 表示已提交但标记清除不能确认，后者还需要核查暂存区。
- `owner.close()` 拒绝新调用，停止并等待所有已受理调用，包括先前已换下的运行时。宿主负责调度线程；保持 Owner、存储、借用路径和相关回调上下文地址稳定，停止派发并 join 调用者后才 `deinit`。不能用退出超时推断已提交或未提交。

固定 Pi 的[局部可用性发布](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-runtime.ts#L395-L446)、[串行与提交后同步](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-runtime.ts#L588-L674)、[锁内轮换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/auth/resolve.ts#L106-L152)、[退出](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session-runtime.ts#L451-L468)、[同步测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/model-runtime-credential-sync.test.ts#L63-L134)和[撤换测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/suite/regressions/11692-dispose-waits-for-oauth-refresh.test.ts#L173-L264)。差分使用固定源码的 `ModelRuntime` 构造器和两个合成提供方，不登记内置提供方；只比较提交与本地检查结果。Rho 对同步失败的视图取未确认值，Pi 的错误对象可能带凭据，不能直接打印。

```sh
zig build unit store-probe -Doptimize=ReleaseSmall
python3 -B tests/check_model_store.py zig-out/test/rho-store-test
python3 -B tests/compare_auth_sync.py /path/to/pinned-pi zig-out/test/rho-store-test
```

## OpenAI 密钥命令实测 · `08a20f0`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[标准版 ReleaseSmall](measurements/m4-key-commands-loop-macos-arm64.json) 在真实临时控制终端就绪后，从送入合成密钥到收到成功提示，P50/P95 为 1.7437/1.9147 ms。另起进程注销，从启动到退出并读完输出为 6.7559/7.3858 ms。两项各预热 5 次、测量 50 次，包含本地提交和复查，不含用户输入等待或网络。

[标准版](measurements/m4-key-commands-macos-arm64.json) ReleaseSmall 1,052,032 B（相对 `d66755f` 增加 17,616 B），ReleaseFast 1,658,352 B；[headless](measurements/m4-key-commands-headless-macos-arm64.json) ReleaseSmall 994,464 B（增加 16,768 B）。[交错各 150 次](measurements/m4-key-commands-ab-macos-arm64.json)，首次 RPC `get_state` P50/P95 为 3.4073/3.7492 → 3.4362/3.7348 ms，PTY 首帧 4.5428/5.0321 → 4.5505/5.0269 ms。

## OpenAI 离线检查实测 · `a040951`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[ReleaseSmall 的 `auth check --provider openai --json`](measurements/m4-openai-auth-loop-macos-arm64.json) 从进程启动到退出并读完输出：临时私有目录下只有环境键时 P50/P95 为 3.9314/4.1303 ms；另有已存键时为 4.2277/4.3846 ms。各预热 5 次、测量 50 次，另用 `/usr/bin/time -lp` 各测 5 次，峰值 physical footprint 中位数为 1,835,416 和 1,851,800 B。未访问服务端。

[标准版](measurements/m4-openai-auth-macos-arm64.json) ReleaseSmall 1,034,416 B（相对 `f7613db` 增加 17,680 B），ReleaseFast 1,641,936 B；[headless](measurements/m4-openai-auth-headless-macos-arm64.json) ReleaseSmall 977,696 B（增加 17,936 B）。只读传输只需确认轮换标记为空，不解析轮换回执。[交错各 150 次](measurements/m4-openai-auth-ab-macos-arm64.json)，首次 RPC `get_state` P50/P95 为 3.2946/3.5848 → 3.3175/3.6073 ms，PTY 首帧 4.3392/4.6218 → 4.3422/4.8219 ms。

## 凭据同步实测 · `45d3447`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[独立 ReleaseSmall 测试宿主](measurements/m4-credential-sync-loop-macos-arm64.json)已启动后依次执行写入合成 API 记录、仅重新检查、注销。每步含管道、JSON 编解码、实际文件操作与本地单模型视图检查；5 轮预热、50 轮实测，各步 P50/P95 分别为 1.8522/2.1970、0.5669/0.5980、1.8576/1.9140 ms。第 5、55 轮后 physical footprint 分别为 1,441,792 和 1,540,096 B。未计登录交互、真实 OAuth 或服务端时间；探针不随包分发。

[标准版](measurements/m4-credential-sync-macos-arm64.json) ReleaseSmall 1,016,736 B（相对 `17c9613` 增加 720 B）、ReleaseFast 1,625,536 B；[headless](measurements/m4-credential-sync-headless-macos-arm64.json) ReleaseSmall 959,760 B（增加 560 B）。[同机交错各 150 次](measurements/m4-credential-sync-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.3396/3.5849 → 3.3175/3.6045 ms，PTY 首帧 4.3764/4.6661 → 4.3879/4.7760 ms。

## 实测 · `6a97aa9`

Apple M5、macOS arm64 27.3，Zig 0.17.1。[标准版](measurements/m4-credentials-macos-arm64.json) ReleaseSmall 1,016,016 B（相对 `94dde31` 增加 672 B）、ReleaseFast 1,625,536 B；[headless](measurements/m4-credentials-headless-macos-arm64.json) ReleaseSmall 959,200 B（增加 864 B）。不同写入策略共用一份原子发布实现，只在同步检查点调用各自的策略。

[`auth list` 专项](measurements/m4-credentials-loop-macos-arm64.json)从进程启动到退出并读完 stdout，预热 5 次、测量 50 次，另用 `/usr/bin/time -lp` 各测 5 次。目录不存在时 P50/P95 为 3.5631/3.8107 ms，峰值 physical footprint 中位数 1,835,416 B；8,779 B 合成文件（3 项 API key、2 项 OAuth）为 3.9346/4.1493 ms、1,884,568 B。这不是冷盘、登录、刷新或网络延迟。

[同机交错各 150 次](measurements/m4-credentials-ab-macos-arm64.json)，首次 `get_state` P50/P95 为 3.2988/3.5707 → 3.3254/3.5610 ms，PTY 首帧 4.3314/4.6115 → 4.3905/4.6557 ms。普通启动不解析凭据文件。