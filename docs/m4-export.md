# 只在本机导出会话

[范围 #41](https://github.com/PetrGuan/rho/issues/41) · [导出保真和安全展示 #115](https://github.com/PetrGuan/rho/issues/115)

**不是脱敏功能。** 导出选择当前叶到根的原始父链，再按从根到叶的顺序写出。可能包含旧系统提示、密钥、用户输入、工具参数、文件内容、错误、被隐藏和已压缩的消息。不会自动带上其他分支，但选中记录本身可能已经含有其他分支的摘要或引用。要生成不带对话文字的诊断，使用[问题报告](m3-reports.md)。

## 使用方式

```sh
rho --list-sessions
rho --session 完整ID --export transcript.jsonl
rho --session 完整ID --export transcript-view.jsonl --export-presentation
rho --session 完整ID --export transcript.html
```

- 离线命令只打开当前项目里指定的 Rho 原生日志（完整 ID 或精确会话路径），不使用 `-c` 或前缀回退，不加载模型、项目资源或扩展。使用共享读锁，可同时导出同一份日志；另有活动写入者则返回 `SessionBusy`。日志有损坏记录时拒绝不完整导出。Pi 数据需先[显式导入](m2-sessions.md)，不支持把任意输入路径当作受管日志。
- 会话运行时，交互终端输入 `/export`、`/export page.html`、`/export branch.jsonl`；或 RPC `{"type":"export_html","outputPath":"page.html"}`、`{"type":"rho_export_jsonl","presentation":true}`。可导出内存会话。即使资源重载失败也可在退出前导出，不恢复旧资源权限或发送模型请求。空闲时使用单个可取消任务，Ctrl+C 或 RPC `abort` 可中止，原日志和活动叶不变。临时导航没有写入日志时，**用当前进程导出**，新进程只能看到磁盘的最后叶。
- `outputPath` 和命令参数只允许**文件名**，不是任意路径。主体为 1–128 个 ASCII 字母、数字、点、连字符或下划线，首尾必须是字母或数字，后缀为小写 `.html` 或 `.jsonl`。交互或 RPC 省略名字时生成随机名，交互默认 HTML。成功会给出绝对路径。
- 只在[用户目录](m2-settings.md)下的私有 `exports/`（0700）创建新文件（0600，受 umask 限制）。即使使用 `--no-session`，显式要求生成的导出文件仍会保留。没有可用用户目录、目的地已存在、包含链接或目录权限不安全时拒绝，不能用此命令写入工作目录。各次操作独立暂存、同步、独占发布。发布后的取消不能撤销成功；断管或结果不明先检查目录，不要盲目重试。选中条目的累计输入和输出各限 64 MiB，单条 JSONL 记录 32 MiB。
- `/share` 在交互命令行明确拒绝。**不上传、不打开浏览器，不调用 `gh` 或分享服务**。普通 RPC `prompt` 和 `-p` 中的斜线文字仍是提示，不执行本地管理动作。导出命令不授权模型写入。

## 实测

`efe4402`，macOS arm64、Zig 0.17.1。[标准版](measurements/m4-export-macos-arm64.json) ReleaseSmall 941,584 B（比 `d7ed373` 多 17,856 B，+1.93%），ReleaseFast 1,493,568 B；[headless](measurements/m4-export-headless-macos-arm64.json) 884,336 B。[同机交错各 150 次](measurements/m4-export-ab-macos-arm64.json)，首次 `get_state` P50/P95 3.3881/3.8487 → 3.4228/3.9158 ms，PTY 首帧 4.5002/4.9387 → 4.5425/5.0658 ms。

[20,000 层样本](measurements/m4-export-loop-macos-arm64.json)每条用户消息为一个“月”，源日志 2,157,961 B。每种格式先跑 5 次再测 50 次，从启动到退出，含文件同步；另用 `/usr/bin/time -lp` 各测 5 次。JSONL 导出 P50/P95 41.6951/42.7308 ms，峰值 physical footprint 中位数 12,911,024 B；HTML 70.5621/73.3710 ms，12,419,504 B。另用不持久化的本机 WKWebView 加载 HTML：20,000 个 `details`、无嵌套；首末 ID 为 `0`、`19999`，末条文字为“月”。测试端切换末条 `open` 时，该条目高度从 44.25 增至 100.25 CSS px。没有在导出文件内加入脚本，未测其他浏览器。

## 两种格式

- JSONL v3：新导出时间、原会话 ID 和 cwd。磁盘保留选中记录原有 ID、父链、工具参数和数字写法；内存使用 `get_entries` 的稳定 ID；工具参数有实际换行或首尾空白时，内存与磁盘均保留 `argumentText`，避免再次导入时改变原始参数。最后一条后有 LF。`--export-presentation` 或 RPC `presentation:true` 只在 JSONL 副本末尾附加 `customType:"rho.presentation"`，以最后一个导出 ID 为父，给出查看器名称、原条目数和消息行数。不复制当前运行时的额外提示、工具权限或账号状态。
- HTML：只展示所选路径，按父链顺序排成**不嵌套的**可展开条目，直接显示文本和工具结果，不执行渲染器。保留 CJK；HTML 特殊字符转义，终端和方向控制符替换为可见占位。Markdown、ANSI 链接和代码都是纯文字；不生成链接、图片、脚本或动态属性。图片和推理块用占位替代，不是无损备份。只使用固定样式和浏览器原生 `details`，没有内嵌脚本、外部资产或 Pi HTML vendor 代码，见[许可核对](m4-distribution.md)。

与 [Pi 分支 JSONL](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/session-export.ts#L9-L45)、[整树 HTML](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/index.ts#L241-L321)、[ANSI 转换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/ansi-to-html.ts#L202-L274)和[分享](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/modes/interactive/session-share.ts#L25-L108)的差异是刻意的：不自动带出旁支，限制输出目录，只支持本地静态展示。`python3 -B tests/compare_export.py <固定 Pi 检出> zig-out/ReleaseSmall/bin/rho` 在 64 组临时会话上比较原始分支、验证附加展示记录没有改变原链，并核对 HTML 的 ID 顺序。`tests/export_cases.py` 另验 20,000 层、特殊字符、并行、写入失败和取消。
