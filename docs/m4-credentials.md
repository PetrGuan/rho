# Rho 凭据存储

[#77](https://github.com/PetrGuan/rho/issues/77) 是 [#14](https://github.com/PetrGuan/rho/issues/14) 的存储层，不是一次登录、刷新或服务可用性检查。

```sh
rho auth list
rho auth list --agent-dir /path/to/private-rho-directory
```

`auth` 必须是第一个参数。`list` 只读 Rho 用户根下的 `auth.json`，不存在时输出 `[]`，不建文件。输出是 JSON 数组，每项只有 `providerId` 和 `type`，例如 `[{"providerId":"openai","type":"api_key"}]`。不把环境配置、模型目录、登录状态或已过期时间推断为权限。不给 `print-api-key`、`print-bearer-token` 或 `--credentials` 提供出口。`-p`、`--` 后面的文字和 RPC 提示仍是普通输入，不要把秘密交给模型。

目前仅识别 `openai`、`anthropic`、`google`、`github-copilot`、`openrouter` 五个存储标识。这个闭集防止意外把任意 JSON 键当成可输出的名称，不代表已经实现对应的供应商。`api_key` 项只有 `type`、`key`；`oauth` 项只有 `type`、`access`、`refresh` 和非负整数 `expires`。拒绝未知字段、重复键和非对象。`!` 命令或 `$` 引用可枚举类型，不能作为字面密钥使用，不会启动命令或展开环境。**当前版本的模型传输仍仅使用环境变量**，本次未把持久化记录接入请求。

文件最大 256 KiB，支持 UTF-8 BOM，单个 API 键不超过 4 KiB，单个 OAuth 字段不超过 16 KiB。用户根需私有（通常 `0700`），凭据是权限受限的**明文**文件（通常 `0600`），不在项目配置、会话或模型缓存内。拒绝链接、共享权限、ACL、非本地或忽略所有权的卷，并重新确认显式和默认的 Pi 排除路径。不会迁移或读取 Pi 用户凭据。还会检查 Pi 独立的 `auth.json` 链接；即使它指向尚不存在的 Rho 凭据文件，也不在该位置创建新凭据。解析和序列化使用单独的分配器，在归还底层内存前清零。不承诺防止同 UID 进程读取、文件系统快照、系统缓存和交换空间中的副本。请勿在工作目录中放置秘密文件或主动授权模型读取它们。

`read`、`grep` 对实际打开的文件检查设备号和 inode，包括默认、显式和被覆盖的 Rho/Pi 凭据路径。即使从 HOME 启动导致默认状态目录停用，或 `auth.json` 是指向其他文件的符号链接，也不允许把对应正文送入模型。这里只取目标身份，不把链接当作有效凭据。被 `--agent-dir` 覆盖、无法解析或访问的旧 `RHO_CODING_AGENT_DIR` 不阻止正常的项目访问。循环链接在模型文件排除检查中没有可比较的目标，不能当作存储读取许可。

单文件请求被拒绝时返回 `ProtectedCredential`，目录搜索跳过，不把描述符交给 `rg`。模型文件工具另行排除 `.rho-<32 位随机名>/data` 暂存文件的正文。`edit` 生成补丁前、指令和技能模板加载时也检查凭据身份。`write` 在创建父目录前检查悬空目标，不能把将来的凭据文件或它的父目录写成其他文件；`write` 和 `edit` 在暂存同步后复查发布位置，晚到的冲突不会撤销此前创建的空目录。这不是内容脱敏，不能保护任意副本、其他路径下的秘密、显式 `@file` 附件或已授权的任意 Shell 命令。

## Zig 宿主

- 在同一个解析后的 `Location.agent` 上共享一份 [Store](../src/auth/store.zig)。它和模型缓存使用[同一个修订读取器](../src/store/reader.zig)，不共享文件、缓冲区或读取代次。同一修订只需要一项在途加载，每个调用者可以撤销自己的等待。最后一个读者退出时才撤销仍在运行的共享读取，并等线程收回。
- `reload` 强制重读。换代时释放旧解析内存，只按值保留 `lastList()` 所需的**元数据**用于重载失败或取消后的提示；`list`、`readKey` 不会以旧成功结果冒充当前值。`readKey` 返回的独立副本必须 `deinit()`，不能打印或保存在会话。保持 Store 与路径地址有效，收回所有调用者后销毁。
- `modify` 在目录锁内重新解析完整内容再调用一次同步回调；回调不得保留借用、重入同一目录的锁或发起不可撤销的轮换。返回 `null` 或同类型同内容即保留，不是删除，也不中断同版读取。`delete` 是独立操作。锁定需要时可创建私有目录；无变化不创建或替换 `auth.json`。拒绝覆盖损坏的数据。在暂存同步和最终交换之间再次确认目录权限、身份和 Pi 排除；不确定的结果不得自动重试。

参照固定 Pi 的[共享重载](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/auth-storage.ts#L378-L440)、[修改与枚举](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/auth-storage.ts#L443-L495)、[运行时覆盖层](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/runtime-credentials.ts#L24-L62)、[损坏文件测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/auth-storage.test.ts#L667-L672)。不照搬环境/命令执行、凭据输出或跟随符号链接。

```sh
zig build install test -Doptimize=ReleaseSmall
python3 -B tests/compare_credentials.py /path/to/pinned-pi zig-out/bin/rho
```

差分只比较临时合成文件中的元数据，不调用 `read` 解析命令。锁争用、取消、损坏和恢复、重复读取隔离以及无变化/删除语义另用 Zig 与进程测试验证。

## 实测 · `6a97aa9`

Apple M5、macOS arm64 27.3，Zig 0.17.1。[标准版](measurements/m4-credentials-macos-arm64.json) ReleaseSmall 1,016,016 B（相对 `94dde31` 增加 672 B）、ReleaseFast 1,625,536 B；[headless](measurements/m4-credentials-headless-macos-arm64.json) ReleaseSmall 959,200 B（增加 864 B）。不同写入策略共用一份原子发布实现，只在同步检查点调用各自的策略。

[`auth list` 专项](measurements/m4-credentials-loop-macos-arm64.json)从进程启动到退出并读完 stdout，预热 5 次、测量 50 次，另用 `/usr/bin/time -lp` 各测 5 次。目录不存在时 P50/P95 为 3.5631/3.8107 ms，峰值 physical footprint 中位数 1,835,416 B；8,779 B 合成文件（3 项 API key、2 项 OAuth）为 3.9346/4.1493 ms、1,884,568 B。这不是冷盘、登录、刷新或网络延迟。

[同机交错各 150 次](measurements/m4-credentials-ab-macos-arm64.json)，首次 `get_state` P50/P95 为 3.2988/3.5707 → 3.3254/3.5610 ms，PTY 首帧 4.3314/4.6115 → 4.3905/4.6557 ms。普通启动不解析凭据文件。