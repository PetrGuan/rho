# M2 · 交互终端

输入和输出均为 TTY、没有请求 `-p` / `--mode json` / `--mode rpc` 时，标准版进入交互模式；只要一端是管道仍默认 print。两端须指向同一设备。使用当前会话和工具策略，模型与工作目录显示在启动行；`--no-session` 不建档。`--allow-effects shell` 仍是不限工作树的授权。没有模型时可先进入编辑器；发请求前须通过提供方预检，不自动选择付费模型。

```sh
zig build -Doptimize=ReleaseSmall
./zig-out/bin/rho --model ID --base-url http://127.0.0.1:8080/v1
```

- Enter 发送，Alt+Enter、支持的 Shift+Enter 或 Ctrl+J 插入换行。括号粘贴内的换行不提交，CR 和 CRLF 规范为 LF。↑/↓ 按[视觉行](#编辑器的视觉行)移动，Ctrl+P/N 直接切换本次进程输入历史。Ctrl+_ 撤销（也识别支持增强按键协议的 Ctrl+-），Ctrl+A/E 到整份草稿开头/末尾，Ctrl+U/K 清除光标前/后的输入。历史和撤销各最多 64 份、8 MiB。仅保存在内存中。
- Ctrl+C 或 Escape 取消当前操作，空闲时清空草稿；Ctrl+D 在空行或运行中退出，其他时候删除后方字符。`/new` 换到新会话，`/quit` 退出。工作期间输的草稿保留，**等回答结束后再按 Enter 才发送**，不因误触开启下一轮。暂停会先中止活动工作，不回滚已发生的修改。
- `/sessions [--named] [--recent] [--all] [查询]` 按 Enter 异步[搜索保存的会话](m2-sessions.md#本地搜索)，如 `/sessions --named "node cve"`。用 `--` 结束选项。Tab 在本项目和全部项目间重新查询（等待中也可切换），↑/↓ 浏览前 256 条，Enter 显示所选标题和 ID，全部项目下另列目录，Esc 返回原查询。仅供查看，不把结果填入草稿或自动打开其他项目。编辑或切换范围会取消旧查询；旧任务即使迟到也不能替换新结果。没有跨查询缓存。
- `/tree` 列出当前日志最近 48 个可见条目的 ID、类型和父节点。默认跳过 `context_edit`，`*` 和父链接指向最近可见祖先；`/tree-all` 包括这些编辑，并标明 `[context omit: ID]` 或 `[context replace: ID]`，不打印替换内容。`/tree ID` 在同一日志内选分支；命令和 ID 间只消耗一个空格，ID 的其余空白不修剪。`/tree-summary ID` 另请求[离开分支的摘要](m2-sessions.md#离开分支的摘要)，可能计费。选中 user 或自定义消息时，原文返回输入框，下一次提问从它的父节点继续。图片不进入草稿，保留原来的 CRLF。Ctrl+C 可中止导航；等待期间直到草稿显示并排空积压输入前，普通按键和提交键不生效。普通 `/tree ID` 不会发送或删除历史。`/tree-summary ID` 会把离开的可见内容发送给模型，并把成功生成的摘要写入日志。请先检查草稿，尤其是命令和后来被隐藏的文本。移动到旧节点后，宿主的自动恢复命令会暂时撤下，下一次可恢复的日志提交后再登记。完整树和标签见 [RPC](rpc.md#在当前日志内切换分支)。
- 主屏使用终端原有回滚，文本增量只追加，工具显示运行/完成/失败。输入是单行视窗，多行内容用 `↵` 预览；保守截取视窗，光标由终端按实际显示位置恢复。非 ASCII 光标边界使用系统 CoreFoundation 组合字符范围。支持[显式 Tab 补全](#tab-补全)和[备用屏历史视图](#备用屏历史视图)，主屏没有行内图片或自动弹出的建议；真机 IME 和其他系统尚未验证。
- 单一前台所有者处理按键、控制串与事件。关闭、异常返回、libc `exit`、Ctrl+Z 或 SIGTSTP 共用幂等还原；SIGCONT 重新检查前台再进入。断开时不无限等待写入。没有进程能保证在 SIGKILL、硬件故障或不可捕获的崩溃后还原终端。`TERM=dumb` 不发送 ANSI 协商，`NO_COLOR` 关闭颜色。助手、工具与文件文本中的控制符不作为终端指令执行。

## 工具状态和压缩期间输入

同一会话的提问共享上下文，Ctrl+C 中止当前工作后可继续。ANSI 主屏按调用 ID 分开跟踪并行工具，单行替换最近一次进度，字节数是预览快照而非累计值。结束后仅保留折叠状态；完整正文按历史详情上限在 F6 → Enter 查看。不会把工具增量当成第二份结果，也不会重放工具。无 ANSI 时只输出开始和结束。

自动压缩和 `/compact` 期间，等 `: ` 草稿显示后按 **Ctrl+T** 排入插话，**Ctrl+F** 排入后续消息；Enter 不自动发送。仅接受已显示、不需复核、无折叠块的普通草稿或宿主输入，内置命令留待空闲。最多 256 项、共 8 MiB。自动重试只入已有会话队列，不另起请求，重试仍先使用原上下文；无重试则等工作结束，按顺序交给原生输入链，已接管的命令不再执行，首条未接管消息按原模式启动。取消、拒绝或交接失败后不自动重发；空草稿按 **Ctrl+R** 逐条恢复未发送输入供复核。退出丢弃未发送输入，不写入会话。与 Pi 不同，未加载 JS 扩展，只有显式宿主处理器能接管输入。

## 终端主题

```sh
rho --use-theme light/dark                 # 只影响本次交互
rho --theme ./iris.json --use-theme iris   # 加载文件，按其中的 name 选择
rho --set-settings '{"theme":"system"}'    # 单独保存偏好
```

- 默认 `system`。另有 `dark`、`light`、自定义名称，或用 `浅色名/深色名` 跟随终端外观。`--use-theme` 优先于项目和用户设置，重载仍有效，不写入文件或宿主恢复命令。设置限 256 字节，至多一个 `/`，两侧不能空。语法错误拒绝；配置的名称不可用时提示并退回 `system`。
- 仅在交互模式启动和 `/reload` 时读取主题快照，没有后台监视器。可重复的 `--theme PATH.json` 只加载文件，不选中、不写入宿主恢复命令。之后按文件名顺序读取用户目录 `themes/` 和已信任的 `.rho/themes/` 顶层非隐藏 `.json`；`--no-themes` 跳过这两个默认目录。内置名保留，其余同名时先加载者优先。复用 Markdown 资源的目录、单链接普通文件及凭据排除检查；显式文件最多 64 个，合计最多尝试解析 128 个文件、每个 64 KiB、总计 1 MiB。无效文件警告并跳过，不把主题内容交给模型。
- 按 [Pi 主题字段](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/theme/theme-schema.ts)校验完整 `colors`、`vars`（最多 128 个，拒绝循环及未声明引用）、`appearance`、`export` 和 `$schema`，不请求外部 schema。与 Pi 不同，名称还排除空白、控制字符、双引号、反斜杠和开头的 `-`。支持默认前景 `""`、索引 0–255、`#RGB`、`#RRGGBB`、`oklch()`、`okhsl()`。当前只渲染 `accent`；256 色模式按 RGB 距离映射到 xterm 色立方或灰阶，基础模式保留默认前景和 0–7 号索引，其余回退深浅主题强调色。重载后按名称重新解析选择；文件失效时用 `system`，修复后可再次 `/reload`。
- 在输入框键入 `/theme `（含空格）再按 Tab，用 ↑/↓ 预览，Esc 收起，Enter 或 Tab 只填入。也可直接键入 `/theme dark`，提示符预览颜色；未知名称预览 `system`。按 Esc 清稿取消，或按 Enter 确认。成功的选择只对本进程生效，后续 `/reload` 不覆盖它；无效选择不替换原主题。重载失败时保留已有配色，[资源权限仍失效](m3-resources.md#配置与空闲重载)。
- `terminal.trueColor` 为 `true` / `false` 时强制真彩色 / 256 色，`"auto"` 或未设时看 `COLORTERM`、`TERM` 和已知宿主，保守退到基础 ANSI。`NO_COLOR`、`TERM=dumb`、非交互和隐藏录入不查询颜色。颜色只用于标题、提示符和历史视图的标题行，不给模型正文、工具参数或授权码着色，不重放已滚走的输出。选中行仍反显，查找仍按整字形加下划线。
- 启动直接用可用颜色，不像 Pi 先灰度再等候。用 OSC 10 / 11 和 4 查询前景、背景和 16 个索引色。与键盘协商共用最后的 DA1：按应答顺序封口；收齐或等到 100 ms 可先用已有值，迟到数据继续补齐。调色板收齐 16 色才替换；未报的项保留，不根据超时清空。自动主题开启 `?2031`，收到 `?997` 外观通知后重新查询（即使深浅标志没变）；同时至多两批，更多变更合并。可能有应答的裸 Esc 最多按 150 ms 而不是通常的 35 ms 判别，在已有的轮询中检查。编码明确的 Escape 或 Ctrl+C 不必等。超出通常窗口的报告也可能是按 Esc 后新键入的文字（Ctrl+G 与 BEL 是同一字节）。遇到歧义应答时要求下文的 Ctrl+Y 复核，包括从空稿撤销后恢复的文字；正在录入的一次授权失效。判别期间不放行普通提问的下一条工作事件；已完成的切换分支等操作仍按原有规则交还草稿并隔离未收完的按键。已开始的操作不会回滚。剩余的命令行提问不会自动发送，需核对后手工重输。SIGINT 中断报告时只保留仍可匹配的前缀；不匹配时仅回放信号后的文字，仍有歧义的片段也需复核。终端没有为按键和报告提供独立信道。首字节或 ST 的 Esc 单独迟滞超过窗口时，活动运行会优先响应取消；完整颜色值仍可等待 ST 结束。旧批的 DA1 前不把应答当作新批，缺失边界时宁可保留回退色。挂起与退出取消通知，恢复后重新协商。
- 外观优先取实际背景与前景，再看通知、`COLORFGBG`、最后取深色。`system` 只求当前需要的强调色，不复刻 Pi 整套色阶：有背景且支持 256 色或真彩色时优先取完整调色板的第 5 号色，再尝试深浅主题的固定色，对比度达不到 4.5:1 时改用黑或白。没有背景时取索引 5。只在实际样式变化时更新，不因颜色应答重传图片。RGB 与 SGR 均由数值生成，不透传控制串。

固定 Pi 的[命令行参数](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli/args.ts#L243-L259)、[主题控制器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/theme/theme-controller.ts#L114-L249)、[外观判定](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/theme/system-theme.ts#L416-L432)、[应答解析](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/terminal-colors.ts#L48-L90)与[有序查询](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui.ts#L1938-L1967)。`python3 -B tests/compare_theme.py /path/to/pinned-pi zig-out/bin/rho` 对照两种色深下的自动选择和固定主题强调色；[PTY 用例](../tests/theme_cases.py)另验超时、迟到、预览、重载、撤销、焦点和清理，不等同于真实显示器校色。

## 备用屏历史视图

F6 → Enter 在消息详情按原文标记标题、粗体、行内代码、表格分隔符、链接文字、围栏代码的关键字/字符串/注释以及统一差异的增删行。不隐藏 Markdown 标记、不发 OSC 8、不解释消息中的 ANSI。先合并文本块再标记字节范围，按字形换行，每个物理行独立进入和关闭样式。调色板改变时重画可见文本，不重复上传图片。`NO_COLOR` 保留纯文本；主屏增量仍原样转义显示，不做语法推断。

主屏仍保留终端回滚。可完整显示的单行可打印 ASCII 草稿只移动光标时，用绝对列定位，不擦掉整行。宽度变化、主题变化、折叠粘贴、非 ASCII 内容、焦点交接和菜单切换都重新绘制。备用屏按物理行比较前后帧，遮挡解除时恢复底下的行，缩放或重新进入后不复用旧帧。

在空闲的主屏按 **F6** 查看当前分支的消息，再按 F6 或 Ctrl+C 返回原来的输入框。PageUp 也可直接进入并向前翻页。↑/↓ 逐条选择，PageUp/PageDown 翻页，Home/End 到两端，Enter 查看或收起所选消息，`?` 切换按键帮助，Esc 或 `q` 逐层返回。Ctrl+D 在视图中只返回主屏。运行、补全菜单和工具确认期间不能切入，`TERM=dumb` 与 headless 不使用备用屏。

- 这是只读浏览，不是 `/tree` 或第二个会话。索引来自当前消息投影，不含系统提示、已隐藏的内容、失效摘要或模型思考部分。`U` / `A` / `T` / `S` / `C` 表示用户、助手、工具结果、摘要、自定义消息。只展示工具名和结果正文，不展开调用参数、签名和原始 JSON。图片默认用 `[image]` 文本代替，可在详情里[显式启用受限 PNG 预览](#图片预览)。不解释来自日志或输出的图形控制串。**可见正文不是脱敏数据**。
- 每条在列表中占一行。详情最多显示 64 KiB，按字形裁切和重排，不改原文。屏幕范围最多 4,096 列 × 256 行，通常保留标题、底栏及最右一列；仅剩一两行时优先显示正文。翻页保留四行重叠，至少移动一行。分支和会话代次没变时，重新进入保留列表焦点和滚动位置；离开时关闭详情和帮助。不会把备用屏内容重播到主屏回滚区。
- 返回时先恢复原草稿和撤销，排空积压的输入后才显示主屏光标。积压的 Enter、Ctrl+C 和 Ctrl+D 不作用于刚恢复的编辑器。连续按 Esc 时也等最后一个 Esc 分类后再交回光标。
- 进入、收到缩放通知或视图类型改变时重画备用屏，普通选中项移动只更新变动行，关闭帮助时整行恢复下方内容。详情按字形估算列宽；备用屏内禁用自动折行，离开前重新开启，避免歧义宽度覆盖下一行。挂起先退回主屏并还原终端；继续后重新进入原视图。终端必须支持 ANSI 备用屏与光标定位。断管、模拟器故障或无法接收退出序列时不能保证显示状态恢复。

参考固定 Pi 的[重绑定与焦点](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/interactive-mode.ts#L1056-L1110)、[备用屏生命周期](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L356-L451)、[滚动](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L768-L815)和[变化行](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L1705-L1799)。`python3 -B tests/compare_view.py /path/to/pinned-pi zig-out/bin/rho` 比较 256 条记录、4 种正文高度、64 个滚动窗口的行内容；[真实 PTY 用例](../tests/transcript_cases.py)另查切换、缩放、覆盖和清理。没有把 Pi 的完整全屏编辑或鼠标选择算作已支持。

### 查找历史正文

F6 进入列表，再按 `/` 或支持增强键盘协议的 Ctrl+Shift+F。标题行显示结果序号、查询和 `|` 光标。Enter、↓ 或 Ctrl+G 到下一处，Shift+Enter、↑ 或 Ctrl+Shift+G 到上一处，两端循环。PageUp/PageDown 仍翻动列表。Esc 或 Ctrl+Shift+F 收起查找；在命中项按 Enter 可直接打开对应行。Ctrl+C 和 Ctrl+D 在查找时只返回列表，F6 直接返回主屏。若从查找框直接返回主屏，或查找后用 `q` 退出列表，下次提交需要[复核当前草稿](#从视图或菜单回到草稿)，避免把部分查询误发给模型。

- 查询最多 256 个 UTF-8 字节，独立编辑、粘贴和撤销。超限或无效粘贴被拒绝，仍可继续浏览原结果。粘贴中的换行和制表符视为空格，不当作按键。在查找框内 `?`、`q`、斜杠命令都是查找文字。查询不进入主屏草稿、输入历史、模型请求或会话日志。
- 按[固定 Pi 的字面匹配规则](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/alt-screen-search.ts#L103-L166)折叠连续空白，忽略 Unicode 简单大小写差异。匹配不重叠，不执行正则。选中项在命中附近显示摘录；有色终端加下划线，无色时有空间就用方括号标出。显示不切开字形。
- Rho 搜索当前历史视图的**单条消息详情文字**（每条最多 64 KiB）。可跨原文换行，不把屏宽造成的软折行当成空格，也不跨两条消息拼接。图片只查 `[image]` 文字，不查数据和未显示的元信息。最多保留最早 4,096 处命中，计数带 `+` 时请缩小查询。不是跨会话搜索。
- 查询以当前视口为起点，进一步输入后优先靠近上次选中的消息。查找与输入同一所有者，分批处理，查询变更时停止旧扫描；关闭后不保留可回调的后台任务。连续相同且没有按下标记的 Ctrl+Shift+F 不会反复切换焦点，可以用 Esc 收起。窄屏下标题以 `~` 表示扫描中、`-` 表示无匹配、`!` 表示输入被拒绝或功能不可用。

`python3 -B tests/compare_find.py /path/to/pinned-pi zig-out/bin/rho` 对照同一消息内的命中数与逐次选中位置。参考 Pi 的[导航和焦点恢复](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L541-L678)，另以[真实 PTY](../tests/find_cases.py)核对内容、控制串、缩放与取消。

### 历史查找实测 · `e4aef23`

Apple M5，macOS arm64 27.3、SDK 27.2，Zig 0.17.1 ReleaseSmall，80 × 24 PTY。每批预热 5 次，采样 50 次，共 3 批。[原始数据与输入哈希](measurements/m4-history-search-loop-macos-arm64.json)计按键到收完目标帧，含输入、布局与 PTY 读写，不含真实模拟器绘制：

- 已恢复 10,000 条合成消息，正文 840,012 B。在两条查询之间切换，等完整扫描结束 P50/P95 **6.7114/8.8216 ms**；在已有结果间切换 **0.1092/0.1185 ms**。查找前、110 次操作后与退出查找后，`vmmap` 的 physical footprint 中位数均约 15.9 MiB，包含会话本身，不能据此断言零分配。
- 同一条 65,346 B 中文消息，991 处命中。与本 PR 内逐次分割整条消息的 `37feb55` 交错测量，导航 P50/P95 从 **1.0665/1.1880** 降至 **0.0559/0.0611 ms**。只分割当前摘录需要的字形，不重复查找。普通列表移动一项的主线/候选 P95 为 0.0231/0.0197 ms。

[标准版](measurements/m4-history-search-macos-arm64.json) ReleaseSmall 1,160,528 B（比 `5b041cf` 增加 672 B，0.06%），ReleaseFast 1,839,200 B；[headless](measurements/m4-history-search-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，程序字节不变。[与主线交错各 150 次](measurements/m4-history-search-ab-macos-arm64.json)，候选 `--version`、首次 RPC、PTY 首帧 P50/P95 分别为 3.5748/4.1340、3.4325/3.9438、4.5323/5.1169 ms。未测冷盘。

### 图片预览

在支持 Kitty 图形协议的直连终端中，可以用 `RHO_TERMINAL_IMAGES=kitty rho --session ID` 启动。按 F6 选中消息，Enter 打开详情才会向终端传送图片。**只在信任终端及图片来源时启用**：终端会收到原始 PNG（可能含元数据），录屏、日志或远程宿主也可能记录。`--block-images` 只限制模型请求，不负责隐藏本地历史。取消这个环境变量即关闭预览。此选项不联网、不改原始会话、不读剪贴板。

- 只认结构化图片块；字面 `[image]`、文件和模型正文里的控制串不触发传送。列表始终是文字。每条详情最多 4 张，检查的 PNG 合计不超过 256 KiB Base64，按头部尺寸合计不超过 4,194,304 像素。超限、非 PNG 和不支持的终端仍显示文字标记。输出前重查完整 Base64、PNG 签名和尺寸，不在界面线程解压像素，也不承诺终端一定能解码。
- 仅在环境声明 Kitty、Ghostty 或 WezTerm 时使用；tmux、screen、Zellij、iTerm2 和未知宿主回退为文本。检测依赖 `TERM_PROGRAM` 或专用 `TERM`，单独继承 `KITTY_WINDOW_ID` 不算。不会探测远端或启动外部命令。与[固定 Pi 的备用屏](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L362-L370)相同，iTerm2 下不发 OSC 1337 图片。Rho 没有能注入旧图形序列的组件入口。
- 按 [9 × 18 像素单元、最多 60 × 30 格](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/image.ts#L93-L123)估算。真实字体可能导致比例偏差。每张图单独占行，[按可见区域裁切](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/terminal-image.ts#L534-L595)，帮助层覆盖的行也排除在外。先移除旧位置，再清行和写文字，[最后放置图片](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/tui-alt-screen.ts#L1760-L1794)。滚动期间仍可见的图只改位置；完全不可见、全绘、切回主屏和挂起时按本次分配的 ID 释放，不发全局删除。写图时若连续一秒没有写入进展，或输出受阻时有输入、挂起或中断请求，放弃本次图形传输，按 ID 清理并重画文字详情。重新打开后才再次尝试图片。若终端连清理或文字也持续无法接收，仍会限时退出。异常退出尽力清理，已断开的设备无法保证恢复。与 Pi 不同，不保留离屏缓存，全部重画时重新上传。

`python3 -B tests/compare_graphics.py /path/to/pinned-pi zig-out/bin/rho` 对照固定 Pi 的图片尺寸和可见范围；[PTY 用例](../tests/graphics_cases.py)重建上传数据、占用行和按 ID 清理的结果，不等同于真实模拟器截图。

### 图片预览实测 · `ed610c7`

Apple M5、macOS arm64 27.3、SDK 27.2，Zig 0.17.1 ReleaseSmall。80 × 14 PTY，256 × 256 合成 PNG（Base64 87,840 B），同一张图在详情里占 30 行。每批新进程，预热 5 次、采集 50 次，共 3 批，按交错顺序测到 PTY 收完同步帧。解析和核对上传内容在计时区外。[原始样本及哈希](measurements/m4-history-graphics-loop-macos-arm64.json)：

| 动作 | 帧大小 | P50 / P95 |
|---|---:|---:|
| 收到 SIGWINCH，全绘重新上传 | 88,352–88,354 B | 1.5265 / 1.7682 ms |
| 在图中滚动一行，复用已有上传 | 253–255 B | 0.0260 / 0.0491 ms |

两行是不同操作，不是旧版和新版的速度比。这里含 PTY 读写，不含终端解码和绘制。显示前、110 个动作后和返回编辑器后，三个进程的 physical footprint 中位数分别为 3,163,136、3,179,520、3,179,520 B；不是峰值或终端自身的内存。另在 80 × 24、10,000 条纯文字下，两版移动一项都只更新 3 行、108–109 B。时延波动较大，不据此推断纯文字加速。

[标准版](measurements/m4-history-graphics-macos-arm64.json) ReleaseSmall 1,159,856 B（相对 `c52e7c3` 增加 16,304 B，1.43%），ReleaseFast 1,822,784 B；[headless](measurements/m4-history-graphics-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，程序字节不变。[与主线交错各 150 次](measurements/m4-history-graphics-ab-macos-arm64.json)，候选版 `--version`、首次 RPC 和空项目 PTY 首帧 P50/P95 分别为 4.3068/5.9294、4.0640/5.6703、5.2416/7.1960 ms；同轮主线为 4.2865/5.7003、4.0572/5.5797、5.3093/7.0675 ms。未测冷盘。

### 历史视图实测 · `3f22275`

Apple M5，macOS arm64 27.3、SDK 27.2，Zig 0.17.1 ReleaseSmall。80 × 24，无颜色；恢复 5,000 轮合成问答，共 10,000 条短 ASCII 消息。每组 3 个新进程，每个动作分别预热 5 次、采集 50 次，交错方向和动作次序。[原始样本、输入哈希和每帧字节数](measurements/m4-history-view-loop-macos-arm64.json)：

| 动作 | 布局与差分 P50 / P95 | PTY 端到端 P50 / P95 | 重绘行数 / 发送字节 |
|---|---:|---:|---:|
| 在可见列表移动一项 | 0.459 / 0.542 µs | 14.209 / 18.834 µs | 3 行 / 108–109 B |
| 翻页 | 2.125 / 2.208 µs | 54.750 / 61.292 µs | 23 行 / 620–621 B |

布局栏用独立临时构建，只把 `transcript.zig` 的终端换成固定尺寸、统计字节的输出端，计 `View.input` 到 `View.paint`，含预览排版和格式化，不含控制符过滤或系统写入。PTY 栏测安装版按键到读到同步刷新结束，两者逐帧字节数一致。没有计入真实模拟器绘制或模型延迟。会话已恢复后，3 次首次 F6 到完整帧分别为 0.249、0.271、0.265 ms；打开前、110 个动作后、返回时的 `vmmap` physical footprint 均约 16.8 MiB（含这份历史，非空实例；采样精度不能证明没有新增分配）。

[标准版](measurements/m4-history-view-macos-arm64.json) ReleaseSmall 1,143,552 B（相对 `eb61f84` 增加 18,944 B，1.68%），ReleaseFast 1,822,784 B；[headless](measurements/m4-history-view-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，大小不变，因共享历史过滤代码而哈希不同。[与主线交错各 150 次](measurements/m4-history-view-ab-macos-arm64.json)，候选版 `--version`、首次 RPC 和空项目 PTY 首帧 P50/P95 分别为 3.6116/4.1737、3.4362/3.9203、4.5678/5.1650 ms。未测冷盘。

## 从视图或菜单回到草稿

传统终端常用一个 Esc 字节开头表示组合键。如果它迟迟等不到后续字节，Rho 把它当作单独的 Esc，关闭历史视图或补全菜单。之后的第一个按键仍可能是拆包的后半段：

- 紧接的裸回车、换行、退格、`[13u`、`[A`、`OF` 等按键尾部和终端应答不会改稿或提交。跨界粘贴只消耗到结束标记。以 `[`、`O` 或 `]` 开头的普通文字等到能排除这些序列后才回显。裸 Ctrl+C、Ctrl+D、Ctrl+Z 此时不清稿、不退出、不挂起；需要时重新按键。独立编码的按键及系统信号不受此限制。
- `b`、`f` 等字符既可能是新输入也可能是 Option 快捷键。Rho 保留文字。如果编辑了以斜杠或折叠块开头的草稿，或者可能新增或露出命令前缀（包括空稿上的 `/`），**Enter 只显示将要执行的操作，核对后按 Ctrl+Y 确认**。长按 Enter 无法确认；确认或按 Ctrl+C 取消前，即使撤销或切换历史也要重新核对。歧义撤销或历史键也要复核恢复后的草稿。请等预览和光标出现后再按 Ctrl+Y；如果提前按住了这个键，先松开并移动一下光标，再重新按下。
- Kitty 标记的自动重复不能确认、切换视图或选中补全，返回草稿后须重新按下才可重复。传统终端不能区分长按和重新按键。退出历史视图或用 Esc 关闭补全菜单时先松开修饰键，剩下的键仍可能重复。因此，返回后若编辑了原本以斜杠或折叠块开头的草稿，或者连续退过多个层级后提交非空草稿，也需要复核。若连按 F6 开关视图、通过外部 SIGINT 返回，或返回时丢弃了未标明按下事件的积压 Enter 或文字，下次 Enter 先复核当时的草稿，包括刚召回的历史；看到 `Ctrl+Y to confirm` 提示后才可用 Ctrl+Y 提交。返回后，视图中最后一次导航、退出或交接时被拦截的编辑键若连续重复（同编码、未标明按下事件），不会操作草稿或退出，直到按下其他键，或终端明确报告对应键已松开或重新按下。交接中 Ctrl 与其他修饰键同时按下时，先松开其他修饰键可能改变编码，仍会拦截同一 Ctrl 操作。若无法确定是否已经清稿，会在提交前复核。对可能仍按住的 Esc 前缀组合键，主屏会稍候区分重复键和新的 Esc；若后续普通文字与组合键不匹配，先清稿再插入。要结束会话可输入 `/quit`。

## 选择器与本次设置

- `/tree ` 后输入 ID 片段或角色（例如 `user`）再按 Tab。列出最近 256 个匹配项，隐藏上下文编辑，箭头指向过滤后可见的最近祖先，`*` 标记当前分支上最近的匹配项。用 ↑/↓ 选择，Enter 或 Tab 填入原始 ID，Enter 预览后 Ctrl+Y 确认。仅限空闲时使用，不会中止正在生成的回答。带控制字符、引号或反斜线的 ID 不生成候选；仍可手动指定。
- `/settings` 按 Enter，或 `/settings 关键词` 按 Tab，按名称或值筛选。`*` 表示当前值。选中后先填入草稿，Enter 预览后 Ctrl+Y 应用。支持 `steer one|all`、`follow-up one|all`、`retry on|off`、`compaction on|off`。检查失败不更改设置；不写入设置文件，不授予工具权限。主题仍由 `/theme` 选择。
- `/model 查询` 按 Tab 搜索已配置的本地模型；`/sessions 查询` 按 Enter 搜索已保存的会话。切换范围时用项目目录和完整 ID 找回选中项；若不在新结果内，须先重新选择，Enter 不会套用原来的行号。会话浏览保持只读，不新增删除、重命名或跨项目打开操作。Esc 关闭选择器并保留原查询。

## Tab 补全

`Shift+Tab` 在已显示的菜单中反向选择，不填入、不提交，也不切换会话范围。没有菜单或仍在等待结果时忽略。即使保留手工输入的模型仓库名，确认前也重新检查请求编号、取消状态、编辑版本、光标位置与草稿内容。

标准版在支持控制序列的终端、空闲编辑时响应 Tab。以 `/` 开头的命令名匹配内置命令、当前模板和启用的技能；`/skill:name` 也可用技能名的开头查找。内置同名项优先。保留光标后的正文，若带现有参数将不能命中某内置命令，则不列出它。命令即使只有一条也先显示候选。文件名按当前工作目录和光标前的相对路径补全，例如 `./src/ed`、`@notes`、`"two words/fi`。只补路径文字，**Tab 不会附加文件、读候选正文、发送提示或执行工具**。文件名前的 `@` 是搜索触发符，选定文件后去掉它并留空格；目录以 `/` 结尾，可再按 Tab。含空白或常用中日韩标点的路径会加双引号。已有的右引号不会重复，目录光标留在引号内。

- 路径仅有一个匹配时直接填入。多项时以单行 `[当前位置/总数]` 显示当前项，↑/↓ 选择，Tab 或 Enter 填入，Escape 关闭。选定不提交命令，发送需要在回显后另按 Enter。无匹配、失败、关闭候选或插入时，同批到达的普通输入和括号粘贴仍保留，但积压的 Enter 不提交。[拆包按键的处理](#从视图或菜单回到草稿)与历史视图相同。Ctrl+P/N 仍直接进入历史，Ctrl+_ 可一次撤销补全。工作中、恢复交接或逐次工具授权期间不会启动补全。`TERM=dumb` 不显示候选。
- 移动光标、编辑或切换历史立即关闭原候选。每次请求独立编号，返回时和应用时都核对取消、输入版本、完整草稿及光标；即使移走又移回或撤销到原文，旧结果也不能复活。最多两个目录任务可在途，包括正在取消的任务。任务不持有编辑器、资源快照或模型请求。退出先恢复终端，再取消只读扫描，每个最多等 100 ms。若文件系统调用仍未返回，报告 `CompletionShutdownTimeout` 并以非零状态退出，不会误报已回收；此时任务独占它的内存与描述符，若在进程退出前返回则自行释放，不能再投递候选。
- 查询只在显式按键后启动。只扫描一个本地目录，不启动 fd 或 Shell。目录优先，再按 ASCII 折叠的字节序；仅支持前缀，不等价于 Pi 的递归、模糊 `@` 搜索。拒绝绝对路径、`..`、主目录展开、符号链接、特殊文件、受保护凭据和含控制字符的候选。`.` 开头的名字需显式输入点；`.git`、`.rho`、`.pi` 不参与。单次至多扫描 4,096 项、返回 256 项；超限不将半份列表当作唯一结果。首组件以 `@`、`!` 等触发字符开头时加 `./`，避免再按 Tab 时改查另一个目录。500 ms 是检查点之间的协作时限，不能中断正在执行的系统调用。建议只是当次名称快照，不授予日后访问权限。

参照固定 Pi 的[输入分派](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L812-L892)、[请求身份与确认](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L2402-L2450)、[前缀替换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/autocomplete.ts#L427-L517)和[目录匹配](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/autocomplete.ts#L618-L750)。`python3 -B tests/compare_completion.py /path/to/pinned-pi zig-out/test/rho` 对照实际插入内容和光标位置；[PTY 进程用例](../tests/completion_cases.py)另以两个独立屏障让旧结果最后返回。

### 补全实测 · `cf553d6`

Apple M5，macOS arm64 27.3，Zig 0.17.1。上面的固定 Pi 对照中，16 个斜杠命令和 48 个目录/文件补全的插入结果与光标位置相同。另用正式程序和假端点确认只发送路径文字，不夹带文件正文。

[标准 ReleaseSmall 同机交错各 3 × 50 次](measurements/m4-completion-loop-macos-arm64.json)：80 × 24 PTY，256 个文件，已回显固定前缀。从按 Tab 到收到唯一匹配的完整路径，PR 内定时查询版 `6988a77` P50/P95 为 2.3200/2.3308 ms，改为工作线程关闭私有管道唤醒后为 **0.1532/0.1997 ms**。每批另计末次 physical footprint，三批中位数为 2,031,616 → 2,097,152 B。不含真实终端绘制、冷盘或网络卷等待。

[标准版](measurements/m4-completion-macos-arm64.json) ReleaseSmall 1,124,608 B（相对 `8660e60` 增加 17,824 B，1.61%），ReleaseFast 1,789,952 B；[headless](measurements/m4-completion-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，程序哈希不变。[与主线交错各 150 次](measurements/m4-completion-ab-macos-arm64.json)，PTY 首帧 P50/P95 为 4.5745/5.0950 → 4.6060/5.0324 ms，首次 RPC 为 3.4322/3.7780 → 3.4443/3.7571 ms。

## 折叠长粘贴

只有括号粘贴会产生标记。规范换行后超过 10 行或 1,000 个 UTF-16 代码单元时，编辑器显示 `[paste #1 +11 lines]` 或 `[paste #1 1001 chars]`，整行容不下时缩为 `[+]` 或 `+`。左右移动、退格和 Delete 都把它当一个单位；上下移动不会落在标记中间。撤销和输入历史会恢复相应正文。单份草稿最多 256 个折叠块，8 MiB 限额按实际展开的 UTF-8 字节计，折叠不增加额度。

发送时只展开当前草稿拥有的块，不根据外观替换用户输入的同名字符串，也不递归展开粘贴里的标记。模型请求和会话日志拿到的是正文，**折叠不是脱敏**。如果展开后去除首尾空白以 `/` 开头，第一次 Enter 只展开到编辑器，保留原文但从 `/` 开始预览，丢弃积压的提交键。确认视窗两端的 `...` 表示该侧还有非空白内容；极窄时用 `<`、`>`，仅剩一列且两端均省略则用 `*`。移动、编辑和撤销不会把未显示的参数当作尾随空格。提示说明下一次 Enter 会执行内置命令、请求摘要、展开模板或技能，还是发送原文。**前导空白不影响内置命令，但会阻止模板和技能展开**；此时提示会明确说明将发送原文。重新编辑、撤销或从历史恢复后，再次停下确认。`/tree` 和 `/tree-summary` 另以转义的 JSON 字符串显示完整 ID，**引号内的尾随空格也属于 ID**。检查完整草稿后再按 Enter。普通粘贴不把换行当成提交，也不能用于确认工具授权。

参考 Pi 的[粘贴阈值](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L1211-L1267)、[提交与删除](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L1315-L1382)和[撤销恢复](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/test/editor.test.ts#L4339-L4371)。Rho 保留原有的制表符和正文，不将 CSI-u 文本解释为控制键，不自动为路径补空格。删除后不重编号，撤销副本共享不可变正文而独立保存位置。恢复日志中的文字不会凭外观重新折叠。

### 折叠粘贴实测 · `1b6250b`

Apple M5，macOS arm64 27.3，Zig 0.17.1。与 `35e97a0` 的标准 ReleaseSmall 交错比较，80 × 24 PTY，每批新进程先粘贴 2 MiB ASCII，再预热 5 次、采集 50 次，共 3 批。[每次 Ctrl+U 清稿、等空提示、撤销并等恢复](measurements/m4-paste-loop-macos-arm64.json)，P50/P95 为 0.0816/0.0968 → 0.0204/0.0251 ms。每批第 55 次后独立测 `vmmap`，physical footprint 中位数 8,339,456 → 6,225,920 B。新旧两版分别回显标记与原文的可见部分；此处不测初次接收、发送时展开、模型耗时或模拟器绘制。

[标准版](measurements/m4-paste-macos-arm64.json) ReleaseSmall 1,106,784 B（+880 B），ReleaseFast 1,757,120 B；[headless](measurements/m4-paste-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，体积不变但共享资源查找代码有改动。[同机交错各 150 次](measurements/m4-paste-ab-macos-arm64.json)，PTY 首帧 P50/P95 4.4366/4.9105 → 4.4681/4.8785 ms，首次 RPC 3.3295/3.6293 → 3.3153/3.6495 ms。

## 编辑器的视觉行

↑/↓ 按硬换行和当前可用列宽软换行。遇到空行、短行或跨越目标列的宽字形，光标停在可以到达的边界；下一行足够长时回到原目标列。左右移动、编辑、恢复草稿或列宽改变会重新确定目标。到首行再按 ↑ 先回到草稿开头，在开头按 ↑ 取历史；末行按 ↓ 先到末尾，在末尾再按 ↓ 取下一项或还原草稿。Ctrl+P/N 不经过这些步骤。与 Pi 不同，Rho 保留原有的历史末尾落点，退回草稿时恢复进入历史前的光标。历史与撤销副本不会被后续编辑改写。

主屏还是单行横向视窗，`↵` 是换行的预览，不占下一行的目标列。导航使用终端宽度减去 `> ` 和一列光标余量，至少一列。软换行只影响定位，不写入发送内容。参考 Pi 的[软换行](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L120-L211)、[列恢复](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/components/editor.ts#L1433-L1563)、[历史快捷键](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/test/editor-history-keybindings.test.ts#L14-L43)和[撤销快照](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/undo-stack.ts#L1-L29)。Rho 用显示单元而非 UTF-16 列号：系统 `wcwidth_l` 只用独立 UTF-8 locale，常见旗帜、带肤色或 ZWJ 的 emoji 按两列，制表符按预览的一格算。终端字体、歧义宽度、未知组合及 CJK 分词可能不同。因此绘制仍按每个非 ASCII 标量最多两列保守裁切，不在字形中间截断；单个字形放不下时用 `?` 预览，提交时保留原文。

[行布局](../src/tui/rows.zig)按需延伸到光标和目标行，编辑后保留不受本次换行影响的前缀。远距离跳转时只从换行或[系统 Unicode 属性](../src/platform/unicode.zig)确认的分隔点重新分段。不能确认时退回硬行开头，不猜测长组合或旗帜序列的边界；首次定位超长单行的软行号仍需测量前缀。

`python3 -B tests/compare_editor.py /path/to/pinned-pi zig-out/test/rho` 对照固定 Pi 编辑器和真实 PTY 提交的位置，128 组 ASCII 换行、编辑和移动，以及 64 组长粘贴插入、移动、删除和撤销后的提交正文一致。宽字形、历史、SIGWINCH 和极长字素另做本机用例，不以 ASCII 差分代替。

### 视觉行实测 · `c130166`

Apple M5，macOS arm64 27.3，Zig 0.17.1。[ReleaseSmall 交错测量](measurements/m4-editor-rows-loop-macos-arm64.json)比较本次开发中已支持跨行、但仍需全稿索引的 `16dac1a` 和当前实现。80 × 24 PTY，1,482,760 B 多行中文草稿。每个动作各 3 批，预热 5 次、采样 50 次。先在稿首插入一字节并等预览更新，再计时按键到 PTY 收到目标位置：Ctrl+E 跳至末尾 P50/P95 为 25.0574/27.1127 → 0.0232/0.0291 ms，↓ 到第二行 38.7139/39.9475 → 0.0173/0.0213 ms。差别来自跳过未访问的正文。不含粘贴、编辑复制或终端模拟器绘制时间，也不是与未实现跨行的旧主线比较。

[标准版](measurements/m4-editor-rows-macos-arm64.json) ReleaseSmall 1,105,904 B（相对 `51bab79` 增加 624 B），ReleaseFast 1,740,704 B；[headless](measurements/m4-editor-rows-headless-macos-arm64.json) ReleaseSmall 1,031,584 B，程序哈希不变。[与主线交错各 150 次](measurements/m4-editor-rows-ab-macos-arm64.json)，PTY 首帧 P50/P95 4.4508/4.8671 → 4.4729/4.8975 ms，首次 RPC `get_state` 3.3695/3.7380 → 3.4003/3.7250 ms。

## 逐次确认

输入与输出指向同一控制终端、支持控制序列且进程组在前台时，未提前授权的文件修改和 Bash 可以逐次询问。先检查工具选择、身份和项目范围，再检查整批参数、钩子改写和路径。问题显示最终命令或文件名、工作目录和完整参数，控制符和非 ASCII 字符用 JSON 转义。单个问题最多 16 KiB，放不下就拒绝，不展示截断内容让人盲批。无法安全开放写入的目录不提供文件修改；`TERM=dumb`、无 TTY、JSON、print 或 RPC 不会从 stdin 取确认。

**仅在核对操作后**手动输入 `Allow once: type` 后面的 8 位随机码再回车。不是输入给模型的消息，带括号标记的粘贴被拒绝；未标记的粘贴、自动化输入和手动输入在 TTY 字节流中没有可靠区别。请只在可信的终端和宿主中使用。直接回车或输错拒绝本次请求，可能继续模型对话。Ctrl+C 或 Escape 取消运行，Ctrl+D 取消并退出。一次批准只对当前参数和目标有效，下一次调用重新询问。批内有拒绝时不启动该批待执行的修改和命令。预授权 `--allow-effects` 仅跳过对应类别的询问，不跳过校验或覆盖 `--exclude-tools` / `--no-tools`。

文件授权针对执行时的路径，不是固定文件内容的快照。编辑的候选拼写在询问前确定，批准后不重新挑选别名。再次检查授权宿主、工具、作用域和已打开的项目，掉线或取消不再启动未决操作；不能撤销已经执行的命令或已发布的替换。**同意 Bash 是同意以你的身份运行完整命令，不受文件工具限制，不是沙箱。** 单次授权不是对派生进程的长期监控。不要把密钥交给不可信的工作目录、模型或命令。

## 终端宿主报告

仅在交互模式使用。支持 OSC 7501 的终端回应查询后，Rho 报告 `idle`、`working`、`blocked`、`done` 或 `error`；可用 `RHO_PROGRAM_STATUS=1` 强制、`=0` 禁用。仅确认对话框会带 `kind=permission`。可选消息是会话标题或固定提示，替换控制字符并在 2048 字节内按 Unicode 标量截断，绝不使用对话或命令正文。

终端提供 `OSC7577_TOKEN` 时，按 OSC 7577 约定发送带校验的恢复命令。令牌从环境取出并删除，不进入命令。仅在有可恢复日志时登记，不启动新进程。`--expect-model` 只验证原选择，不能代替跨提供方授权所需的 `--model`；含 OpenAI 历史的分支不登记自动恢复到本地的命令。包括当前可执行程序、用户目录、完整日志路径（防止已删除的短 ID 变成其他会话的前缀）、cwd、提供方和型号、适用的本地端点与原始工具限制拼写。不会传递写入/Shell 授权和单次项目信任；保留 `--no-approve`、`--block-images`、显式超时和合法的 `--thinking`。与 Pi 一样，恢复命令不保存自由文本 `--name`，标题从日志恢复；在下一次提问提交前断线，尚未写入的新标题不会带回。附加本次有效工具集合以外的排除项。每次可恢复的提交后更新 `--expect-model` 和 `--expect-leaf`。`toolUse` 先清除恢复入口，直到整批结果落盘并收到 `turn_end` 才重新登记。核对提供方、型号及当前叶节点，不能像显式 `--model` 那样覆盖后来追加的不同路由；即便两台本地服务使用同名模型，旧记录也不能把新追加的内容送回原端点。断线前若末次更新未送达，旧命令会拒绝恢复，需手动核对后选择。本地模型没有可用端点、命令超过 64 项或报文超过 2048 字节、参数含控制字符或有内联系统提示时，只发清除记录而非省略限制。主动退出或 `/new` 清除；SIGHUP/SIGTERM 不主动撤销已有登记，挂起后恢复时重新报告。若终止时正等待工具许可，登记已经清除。先还原终端再等工作线程收尾，不向已交还的终端补发命令。请核对日志，用 `--session` 手动打开；未配齐结果的工具不会自动恢复。命令和状态仅编码、并非加密；只在信任的宿主中使用。

## 构建和验收

`zig build -Dheadless=true -Doptimize=ReleaseSmall -p zig-out/Headless` 从同一源码裁掉交互入口；双 TTY 时必须明确传 `-p`、`--mode json` 或 `--mode rpc`。两版共用同一个 Session、传输、命令分派和离线样本。[RPC 矩阵](rpc.md)列明未支持命令。

`zig build test` 的 [PTY 样本](../tests/terminal_cases.py) 对真实进程验证多轮、读文件、控制符隔离、中止后再问、拆包和粘贴、CJK/组合字符、缩放、挂起与恢复、异常退出、断连和属性还原。另跑 `zig build test -Dheadless=true -Doptimize=ReleaseSmall`，验证无交互符号和键盘协商。`python3 -B tests/bench_terminal.py zig-out/ReleaseSmall/bin/rho zig-out/Headless/bin/rho` 测从创建 PTY 到首次可输入视窗，并交错测两档首次 RPC 响应。

### 标准版与 headless 的协议对照

```sh
zig build -Doptimize=ReleaseSmall -p zig-out/ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dheadless=true -p zig-out/Headless
python3 -B tests/compare_modes.py zig-out/ReleaseSmall/bin/rho zig-out/Headless/bin/rho
```

脚本对正式程序核对 `nm -u` 中的终端专用符号、`otool -L` 和交互资源标记，再分别运行 [33 条命令样本](rpc-examples.json)。对读成功、文件不存在、输出截断、缺少终态的 EOF 和主动取消，逐项比较两版 print、JSON、RPC 的请求、退出码、stdout 和 stderr。跨模式只比较同一次对话的模型请求和 JSON/RPC 的公共事件，不把三个模式的退出约定混为一谈。无回复的 UI 仅在测试构建可注入，须在两版各跑一次 `zig build test`。

`ccafc1f` 的[逐模式检查结果](measurements/m3-modes-macos-arm64.json)与[交错计时](measurements/m3-headless-macos-arm64.json)：Apple M5，macOS arm64，Zig 0.17.1，预热 5 次、各 50 次。标准版 684,096 B、headless 645,264 B（少 38,832 B）。首次 `get_state` P50/P95 分别为 3.4396/3.9324 和 3.4568/3.8816 ms；标准版 PTY 首帧 4.6718/4.9683 ms。两版只直接链接 libSystem 和系统 libcurl，headless 未导入本次检查的六个终端模式符号，仍使用 `isatty` 判断输入和输出。两版的 5 组 × 3 模式比较一致；另对工具失败、截断、EOF 结果未知和取消分别检查预期，不能用两版同时犯同样错误证明正确。

[终端及裁剪对照](measurements/m2-terminal-headless-macos-arm64.json) · [全套基础指标](measurements/m2-terminal-macos-arm64.json)，`d0d43be`，Apple M5，macOS arm64，Zig 0.17.1。ReleaseSmall 预热 5 次、测量 50 次，标准版 626,112 B，headless 589,264 B。包含创建伪终端、启动进程和收到可输入首帧的 P50/P95 为 **4.3629 / 5.0307 ms**。首次 `get_state` 标准版 3.3012 / 3.7251 ms，headless 3.3150 / 3.6786 ms。终端模拟器绘制、真机输入法、冷启动和真实模型耗时未计入。

逐次确认加入后 `f3d419d` 的[两档对照](measurements/m2-approval-headless-macos-arm64.json)和[标准版样本](measurements/m2-approval-macos-arm64.json)：ReleaseSmall 标准版 626,272 B，headless 606,400 B，标准版首帧 P50/P95 4.3823/4.8107 ms。授权策略和工具检查两档共用，headless 不带终端问答界面。首帧样本为未成为控制终端的独立 PTY，逐次授权另在设置了控制终端和前台进程组的 PTY 中测试。

终端报告 `53be6a3`：[标准版](measurements/m2-reports-macos-arm64.json) 643,664 B（+17,392 B），[headless](measurements/m2-reports-headless-macos-arm64.json) 606,080 B。单独测量首帧 P50/P95 6.3367/7.0049 ms，`--version` P50 5.4587 ms 未达 5 ms 挑战目标。为区分主机波动与代码影响，同一台机器用上版 `7785e03` 和本版的 ReleaseSmall 各交错测三批（每批预热 5 次、采样 50 次，每次交换先后，[原始 A/B](measurements/m2-reports-ab-macos-arm64.json)）：首帧 6.2957/7.7297 → 6.2506/7.4619 ms，`--version` P50 5.1768 → 5.1843 ms。两版在本次同场测试都超出启动目标，无明确证据表明增量由终端报告引起。

加入工具批次登记边界后，`97459f9` 的[标准版](measurements/m2-reports-final-macos-arm64.json) 643,584 B、[headless](measurements/m2-reports-final-headless-macos-arm64.json) 606,080 B。标准版 `--version` P50 3.3102 ms，首帧 P50/P95 4.2681/4.5356 ms。`get_state` 标准版 3.2404/3.5181 ms、headless 3.2290/3.4490 ms。这组单独样本不替代上面的同场对照。