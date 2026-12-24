# SSE 参考规格与 Rattle 评估

[#158](https://github.com/PetrGuan/rho/issues/158) 的研究结论：**保留 Zig，暂不启动 Rattle 工具链移植或证明实验。** 先把可独立复核的规格和反例固定在单元套件里。新增的[整串解码器](../src/protocol/sse_reference_test.zig)是可执行的 Zig 规格，不是 Rattle 实现或 AnTT 证明；不进入发行程序。

## 观察结果

输入为有限字节串 `B`，分块可为空，按序连接必须等于 `B`。从空状态开始，依次 `feed`，首次错误即停；无错误时 `end`，再次 `end` 不增加事件。观察值为 **有序的 `(name, data)` 序列和首个错误类别**。顺序、重复次数、空事件与无事件均可区分；出错前交付的前缀不能撤回。忽略分块次数、回调发生在哪个分块、内存布局和耗时。假设分配成功、接收者不拒收、不重入。分配失败和业务回调错误是另一层契约。

1. 以字节扫描，CRLF 是一个分隔符，单 CR、单 LF 也是。先按整行计算本事件累计字节（不含分隔符，含注释、未知字段和前缀）。超过 `N = 8 MiB` 即 `LimitExceeded`；未超限的完整行再校验 UTF-8，失败为 `InvalidUtf8`。空行重置额度。这里不包含上层的整次响应限制。
2. 第一个冒号前是区分大小写的字段名；没有冒号则值为空，冒号后仅去掉一个前导 ASCII 空格。`event` 取最后一次值，`data` 按出现顺序以 LF 拼接，空值也占一项。其他行忽略。
3. 空行或 EOF 结算。只要有 `data` 或最终事件名非空就交付一次，然后清空两字段。没有尾空行时先处理未结束的行。无名和显式空名在 Rho 中都为 `""`。`[DONE]` 是普通数据；分帧完成不等于模型成功，也不允许据此执行工具。

**可供后续证明的归纳不变量**：处理任意字节前缀后，已交付序列对应所有已结算事件；未结算字段对应完整行，行缓冲恰为未完行，计数等于未结算非分隔字节数。跨块只需另记末尾 CR 是否可以吸收下一个 LF，空块不能清掉该标记。对下一字节分为普通字节、CR、可吸收 LF 和独立 LF 四类，再单独处理 EOF。错误分支只比较已经交付的前缀和错误类别，不要求失败后的缓存相同。

## 差异和复现

对照 [Pi `fae621042` 的 SSE 解码器](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/utils/sse.ts) 和 [Rho Framer](../src/protocol/wire.zig)。Pi 的 `TextDecoder` 会去掉流首 BOM、替换非法 UTF-8；Rho 保留 BOM 字节，首行 `BOM + data` 不是已知字段，并拒绝非法行。Pi 还保留原始行和可空事件名，不在这一层施加 Rho 的事件额度。对照不把这些有意差异判成同一结果。

`zig build build-unit -Doptimize=ReleaseSmall` 只编译。手动执行 `zig build unit -Doptimize=ReleaseSmall` 时，短样本枚举有序双切点并插入空块，保留原有逐字节与固定种子分片用例。大样本把两行合计做成 N−1、N、N+1，最后一字节故意非法，验证超限优先且保留先前的 `ok`。最短重复尾事件样本为 ASCII `data`（十六进制 `64 61 74 61`）：正常结果为一次 `("", "")`，错误变体再交付一次，应被比较器拒绝为 `ExtraEvent`。没有声称这些样本已经运行或穷尽任意分块。

## 为什么停止在规格阶段

固定 [Rattle `3237c1496` 构建要求](https://github.com/anthropics/rattle/blob/3237c1496bb7566637d2bacf51c67d8c984d4e56/rattle/README.md)：仅 x86-64 Linux、AVX2，引导需要约 32 GiB 内存和 4–6 小时（上游估计，不是本机测量）。当前交付目标是 macOS arm64。没有在独立 Linux 环境构建，没有证明检查结果、公理清单或两种实现的同机基准；不使用 `--unproved` 替代。

即使将来单独批准实验，也应只证明上面的纯分帧关系，保留固定源码、构建与证明命令、退出码、`*.verdict.axioms`、峰值内存和耗时，并重放相同反例。按[信任边界](https://github.com/anthropics/rattle/blob/3237c1496bb7566637d2bacf51c67d8c984d4e56/rattle/docs/THREAT_MODEL.md)，证明针对 MIR，仍信任前端和模型，外部函数契约会引入公理，资源耗尽也可能中止。有限差分不能把参考实现的证明转移到 Zig、libcurl、网络取消或工具执行。没有这些证据，不改变默认构建、运行依赖或平台承诺。
