# M2 · 非交互式文件修改

[返回使用示例](../README.md#允许修改文件) · [需求 #17](https://github.com/PetrGuan/rho/issues/17) · [工具规则](design-spec.md#s9) · [权限边界](design-spec.md#s13)

这是 macOS arm64 开发版的一部分，不是完整 M2。只接通了 `-p` 和 JSON 模式的文件修改。另见[后续接入的 Shell](m2-shell.md)。项目配置另见[设置与项目信任](m2-settings.md)。本切片没有交互确认、可写的会话存储或外部授权宿主；[授权总单 #153](https://github.com/PetrGuan/rho/issues/153) 仍有前置工作。

## 用户能授权什么

- 默认只声明 `read`。直接启动参数 `--allow-effects write` 才能授权本进程修改启动目录下的普通文件，**含隐藏文件、脚本和项目配置**，也能覆盖已有内容。不是 OS 沙箱。`--tools read,edit` 可再排除整文件写入；`--no-tools` 或 `--exclude-tools` 优先。工具列表支持精确名称、独立的 `*` 及 `--tools` 的 `+名称,-名称` 修饰。没有授权时不读 stdin 询问。
- [CLI](../src/cli.zig) 不把授权放入恢复参数。[Runner](../src/tools/runner.zig) 为每次运行绑定启动目录、授权对象和启动时允许的工具。工具必须同时满足原始权限和实时权限，不能把旧调用转交给另一份授权或另一个项目。直接调用和子调用在钩子改写后、每组启动前重新检查。撤权不回滚已开始执行的调用。模型给出的工具名、输入文本、项目文件和 `@file` 都不是写入许可。
- 截断请求不执行。整批预检时，一个调用的结构、参数或授权未通过（包括 `read` 路径越界），该批修改都不启动。**运行时错误则不同**：一个 `edit` 中所有替换要么一起生效，要么都不生效；不同调用并非跨文件事务。前一项因内容不匹配而失败，不会撤销其他调用或阻止已经排队的后续写入。需要读取修改结果时在下一轮 `read`，同批读取可能并发。

## 与 Pi 的对应和差异

基线：[Pi `fae621042`](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools)（MIT）。

| 工作单 | 上游 → Rho | 边界 |
|---|---|---|
| [#67](https://github.com/PetrGuan/rho/issues/67) | [path-utils.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/path-utils.ts#L31-L105) → [path.zig](../src/platform/path.zig) | `read` / `edit` 只有未找到才试 NFD、弯引号、Unicode 空格和 AM/PM 变体。`write` 始终按原拼写。`~/` 和本机 `file://` 仍须在授权树内；不接受远程主机、编码的 `/`、NUL、`..` 或符号链接。显式 `@file` 不做模糊查找。 |
| [#68](https://github.com/PetrGuan/rho/issues/68) | [file-mutation-queue.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/file-mutation-queue.ts#L17-L89) → [mutation_queue.zig](../src/tools/mutation_queue.zig) | 按模型声明的槽位而非分片到达顺序登记。工作线程解析所有候选的词法键和真实路径键，等同一文件或有父子关系的目标处理完才选择路径；兄弟文件仍可并行。别名仅作排队键，绝不按 `realpath` 结果打开。按大小写折叠和 NFD 保守串行，大小写敏感卷上也可能多等。 |
| [#69](https://github.com/PetrGuan/rho/issues/69) | [edit.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/edit.ts#L102-L227)、[edit-diff.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/edit-diff.ts#L343-L407) → [edit.zig](../src/tools/edit.zig)、[diff.zig](../src/tools/diff.zig) | 对外只声明 `path` 和 `edits` 数组。兼容单对象、对象或数组的 JSON 字符串和顶层 `oldText` / `newText`；并存时追加，坏字段不丢弃。保留原始调用参数，替换数量发回模型，行号、显示 diff 和统一补丁保留在事件及内存消息中。 |
| [#17](https://github.com/PetrGuan/rho/issues/17) | [write.ts](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/tools/write.ts#L62-L88) → [mutation.zig](../src/tools/mutation.zig)、[replace.zig](../src/platform/replace.zig) | 不原地截断。新建目录、文件的初始模式为 `0700`、`0600`，受 umask 约束。已有目标必须可读写、属当前用户、单硬链接、没有特殊权限或文件标志。替换保留模式位，使用系统 `fcopyfile` 复制 ACL 和扩展属性；文件 inode 会变化。 |

`edit` 在去掉 UTF-8 BOM、统一为 LF 的同一份原文上匹配。任一替换需要模糊匹配时，使用同一份 NFKC、标点和行尾空白规范化的文本，只重建触及的行。已精确命中的范围按原文边界映射，若组合字符跨越切点等情况使映射不可靠，返回 `UnstableEditBoundary`，不改用另一处看似等价的匹配。**这些行上的其他兼容字符和行尾空白也可能变化**。其余区域按原始字节拼接，保留 BOM 和混合换行。模糊归一化后有歧义也拒绝。Rho 还拒绝自重叠匹配（如 `aaa` 中的 `aa`）。线性前缀匹配避免重复文本上的二次扫描。非 ASCII 规范化按需加载系统 CoreFoundation。

文件编辑输入、输出和工具参数分别受 8 MiB 限制，文本须为有效 UTF-8 且不含 NUL。单次最多 256 项替换；每次唯一性搜索按所查视图的完整字节数计费，合计最多 256 MiB（`EditScanLimitExceeded`，请缩小批次）。编码后的编辑详情上限 256 KiB，**在写入前**报错，不截断参数或补丁。补丁针对去 BOM 的 LF 视图，不是原始字节的备份。按替换跨度生成带四行上下文的块，不做全文件最短 diff；大段替换内部的相同行、重复行对齐可能不同于 jsdiff。

## 中止和并发

读写都从核对过身份的启动目录描述符逐段 `openat`，不跟随链接。使用 `O_SEARCH` 打开目录，按已知路径读取不要求列举目录。写入前按目录描述符用 `fstatfs` 核对挂载标志，只接受执行所有权检查的本地卷；启用了“忽略所有权”的外置卷即使显示本人所有也会被拒绝。**创建目录项或发布文件的父目录须归当前用户所有、没有组写或其他用户写权限、没有 macOS 扩展 ACL。** `0700` 也可能有继承的 ACL；经临时目录再改名可能丢失只对直接子文件生效的访问规则。不能确认时拒绝，不修改用户的权限或 ACL。

已有文件用非阻塞排他锁；在同一父目录下创建随机的 `0700` 暂存目录，按该目录的描述符独占创建 `data`，检查写入、同步和关闭结果，再复查目录、设备、inode、链接数、长度及时间戳。新目标使用 `RENAME_EXCL`，已有目标用 `RENAME_SWAP`，核对交换出的旧文件后才删除。只要底层操作还没结束，就不释放路径队列。

清理时重新检查暂存目录及其父目录的权限和身份，只在固定的私有暂存目录中删除核验过的普通文件。父目录只允许移除空目录，不递归删除。它不能隔离同一用户权限下主动篡改暂存区的进程，也不保证跨进程事务或断电持久性。已打开的旧描述符不会随路径切换。取消、异常退出或后续输出失败不保证撤销，已建的空目录可能保留。

若报告 `WriteOutcomeUnknown`（无法确认结果）、`AppliedButCleanupFailed`（已发布，清理失败）或 `StagingCleanupFailed`（未发布，清理失败），先核对目标和旁边的 `.rho-*` 暂存目录，不要直接重放。即使 JSON 输出中断，主线程也先等工作线程退出，并优先报告不能确认的写入。

## 离线验证

```sh
zig fmt --check build.zig src
# 可选集成检查：预先将一次性 APFS 镜像以 -owners off 挂载，测试不会自行挂载或调整卷权限。
# export RHO_TEST_NOOWNERS_APFS=/path/to/disposable-image-mount
for mode in Debug ReleaseSafe ReleaseSmall ReleaseFast; do
  zig build install replay test -Doptimize="$mode" -p "zig-out/$mode" --summary all || exit 1
done
# 可选：使用固定版本 Pi 的干净检出、锁文件依赖（diff 8.0.4）及能直接加载 TS 的 Node。
python3 -B tests/compare_edit.py /path/to/pi zig-out/ReleaseSmall/test/rho
# 干净代码提交上的交错计时，含两个新文件操作样本。
python3 -B tests/bench.py zig-out/ReleaseSmall zig-out/ReleaseFast > zig-out/m2-files.json
```

[进程测试](../tests/e2e.py) 用临时 HOME、脚本化模型和本机 HTTP 服务，检查实际磁盘字节、拒绝路径、工具结果回传、原始参数、事件和终态。[编辑差分](../tests/compare_edit.py) 调用上游的匹配、换行恢复和 diff 函数，对照 Rho 真实子进程，不使用用户会话或推理服务。

[PR #159](https://github.com/PetrGuan/rho/pull/159) 审查后的产品代码 `45cd8e7c6d778a73e03fd6fea0a523bf213a1d4f`，Zig 0.17.1，Apple M5，macOS 27.3 / SDK 27.2。上述命令均退出 0。在非 root 账号、启用可选 APFS 检查时，四档分别 **65 项 Zig 测试、29 项进程测试通过**。未提供测试卷时跳过其中 1 项：在关闭所有权检查的卷上写 `file` 和 `nested/file` 均须拒绝，不得留下中间目录或暂存条目。Pi 源码采用干净的固定 SHA 检出，依赖取自 Pi 1.10.0 安装，已核对 diff 8.0.4。21 个固定样本加 1,000 组固定种子组合中，1,016 组写入字节、行号、diff、patch 一致，5 组拒绝原因对应。这不是任意输入等价的证明。

## 性能记录

[原始指标](measurements/m2-files-macos-arm64.json) · 下表时间为毫秒 P50 / P95，每档预热 5 次、交错测量 50 次，样本全部符合预期。前两个文件操作场景使用独立重放程序、真实临时文件，计时从创建子进程到退出，包含 JSON 输出；不含模型推理。冷启动未测。

| 指标 | ReleaseSmall | ReleaseFast |
|---|---:|---:|
| `write` 新建文件 → 同批 `edit`，校验落盘内容 | 2.9783 / 3.1591 | 2.8439 / 3.1428 |
| `edit` 在 512 KiB 重复字节中查找仅尾字节不同的 8 KiB 串，预期拒绝 | 4.7451 / 5.0279 | 3.9469 / 4.2238 |
| `--version` | 3.1520 / 3.4941 | 3.1880 / 3.5504 |
| RPC `get_state` | 2.9978 / 4.0081 | 3.0180 / 4.0362 |
| 本机 HTTP 两轮和一次 `read` | 5.3718 / 6.0071 | 5.3842 / 5.9675 |
| 10 个空闲实例各自 physical footprint 中位数（字节） | 1,703,936 | 1,736,704 |
| 去签名副本 / 临时签名安装程序（字节） | 367,518 / 368,368 | 503,926 / 505,040 |

与 [M1](m1.md#性能基线与决策) 相比，ReleaseSmall 增加 38,608 字节（11.7%），其中 `__text` 增加 32,964 字节；不增加随包动态库。上表 RPC P95 高于 M1 历史样本，因此另用同机重建的 `fbd77a9` 与候选版本做 [ReleaseSmall 交错对照](measurements/m2-files-ab-macos-arm64.json)，同样预热 5 次、各测 50 次，沿用 [bench.py](../tests/bench.py) 的四个共同场景。RPC P95 为 3.2601 / 3.3485 ms，`--version` P50 为 3.0899 / 3.0992 ms。两轮原始记录都保留，不据一次波动断言性能变化。
