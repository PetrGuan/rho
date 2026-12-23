# 从源码生成 macOS arm64 开发包

[发行 #42](https://github.com/PetrGuan/rho/issues/42) · [入口 #116](https://github.com/PetrGuan/rho/issues/116) · [再分发 #139](https://github.com/PetrGuan/rho/issues/139) · [设计 §3](design-spec.md#s3)

## 安装和打包

首验主机为 Apple Silicon Mac，使用 macOS SDK 和 [Zig 0.17.1](../.zigversion)。从可信检出构建到**新的、自己控制的前缀**，不要用管理员权限覆盖现有安装。

```sh
zig build install -Doptimize=ReleaseSmall -p zig-out/standard
zig build dist -Doptimize=ReleaseSmall
zig build dist -Doptimize=ReleaseSmall -Dheadless=true
```

- `install`（也是默认步骤）只装 `bin/rho`、`share/doc/rho/LICENSE`、`share/doc/rho/THIRD_PARTY_NOTICES`。把前缀的 `bin` 加入 PATH 即可，运行时不用读文档目录。再分发时必须保留两份声明。
- `dist` 输出 `zig-out/dist/rho-版本-macos-arm64.tar.gz`，无交互版加 `-headless`。归档在同名顶层目录下放同样三项。用 `/usr/bin/tar -tzf 文件名` 预览，在新的空目录内解压。先核实来源和校验和，再执行 `bin/rho --version`。不要将含测试程序的整个 `zig-out/` 打包。
- [打包脚本](../scripts/package.py) 只在构建端使用 Python 3 标准库，输入来自 Zig 构建图，固定文件名、权限、属主字段和时间，不遍历工作区。相同输入、同机独立重打包核对字节。Zig 可能在已有生成文件的目录中重跑脚本；仅复用身份稳定、内容逐字节相同的普通文件，遇到链接、截断或不同内容则失败。可指定新的 `--cache-dir` 排查缓存问题，无需删除已有文件。不承诺跨 SDK、压缩库版本或不同 CPU 生成相同机器码和压缩字节。
- **开发包不是公证发行版**。链接器 ad hoc 签名用于本机执行，不证明发布者身份；没有 Developer ID、公证、托管更新、远程版本检查或系统安装器。更新时从已确认的 [PetrGuan/rho](https://github.com/PetrGuan/rho) 源码重新构建到另一个前缀、验证后切换 PATH。不要向 Pi 的发布渠道查询 Rho，不执行上游的全局包管理命令。

| 目标 | 当前证据与边界 |
|---|---|
| macOS arm64 标准 / headless | `dist` 仅允许原生目标的 ReleaseSmall。开发与功能检查还跑标准 Debug、ReleaseSafe、ReleaseFast；另测 ReleaseSmall headless。当前实测机 macOS 27.3；原生目标随构建主机选择，具体最低版本看各自的 `otool -l` 中 `LC_BUILD_VERSION`。未证明可在更早系统或其他芯片上运行。 |
| macOS x86_64、Linux arm64/x86_64、Windows | 未验收，不产出这些标签的包。目录与 ACL、原子替换、控制终端和子进程等都有平台假设，不能以能交叉编译代替实测。Windows 进程树及 PowerShell 仍见 [#18](https://github.com/PetrGuan/rho/issues/18)。 |

## 开发包实测

`ecdfe22`，Apple M5、macOS 27.3、SDK 27.2、Zig 0.17.1。两版均为单架构 arm64，`minos` 是 27.3，`codesign --verify --strict` 通过。[原始归档核对与 SHA-256](measurements/m4-distribution-archives-macos-arm64.json)。安装字节按三份文件的长度之和，不含文件系统块、系统库和开发工具。

| ReleaseSmall | 可执行文件 | 含许可的安装 | `.tar.gz` |
|---|---:|---:|---:|
| 标准版 | 923,728 B | 927,880 B | 464,797 B |
| headless | 882,816 B | 886,968 B | 435,856 B |

[构建对比](measurements/m4-distribution-macos-arm64.json)中的标准 ReleaseFast 可执行文件 1,460,736 B，恢复 1,000 条 P50/P95 为 7.7101/8.1387 ms，ReleaseSmall 为 9.5828/10.2957 ms；这里优先较小的分发体积。[标准与 headless 就绪时间](measurements/m4-distribution-headless-macos-arm64.json)另列。相对 `133ed85`，**可执行文件哈希未变**；[交错启动样本](measurements/m4-distribution-ab-macos-arm64.json)只用于观察同一二进制的波动，不作速度改进声明。没有上传或签发正式版本。

## 入口和资产取舍

| Pi `fae621042` | Rho |
|---|---|
| [npm 包的 bin、库入口、RPC 子路径与复制资源](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/package.json#L8-L38)、[Node 入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/cli.ts#L1-L6)、[RPC 入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/rpc-entry.ts#L1-L13) | `src/main.zig` 一个可执行文件，`--mode rpc` 共用入口。不安装 `dist/bundle/*.js`、Node 库、类型文件或 Pi 的环境标识；[Zig RPC 客户端](rpc.md#zig-客户端) 作为源码模块提供，不发行独立 ABI、测试驱动或运行时。 |
| [Bun 入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/bun/cli.ts#L1-L4)、[沙箱环境恢复](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/bun/restore-sandbox-env.ts#L19-L36)、[预注册模块](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/bun/runtime-setup.ts#L1-L12) | 无 Bun `process.env` 故障处理；不读 `/proc/self/environ` 恢复环境。不嵌入 OAuth、Bedrock、QuickJS WASM、图像处理 worker 或 Photon；没有沙箱不退化为直接执行。 |
| [安装类型和更新命令](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/config.ts#L79-L195)、[版本服务](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/utils/version-check.ts#L51-L91)、[更新日志重写](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/utils/changelog.ts#L69-L113)、[Windows 隔离已加载插件](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/utils/windows-self-update.ts#L26-L78) | 不推断 npm、pnpm、Yarn 或 Bun 的安装位置，不使用上游更新目标，不处置已加载的 Windows 动态库。版本、包名及 HTTP 身份由 [Rho 自己的定义](../src/identity.zig) 生成。 |
| 内置主题、PNG、HTML 模板、打包脚本及 vendor 资源 | 不随包复制。[品牌边界](m4-brand.md)；用户自己提供的指令、技能、模板和会话属于运行时输入，不是启动依赖。 |

## 许可与依赖清单

### 实际采用

- **移植与行为对照**：Pi，`Copyright (c) 2026 Earendil Inc.`，MIT。保留出处与许可；[LICENSE](../LICENSE) 和[固定版本的原文](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/LICENSE) 一致。[THIRD_PARTY_NOTICES](../THIRD_PARTY_NOTICES) 列出移植范围。离线测试的合成对照数据只在源码中，链接到上游文件不代表分发该文件。
- **标准版主题**：使用 Pi 内置深浅主题的强调色与[Oklab 亮度转换](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/tui/src/oklab.ts#L1-L39)。后者另有 `Copyright (c) 2021 Björn Ottosson`，随包保留上游 MIT 声明，打包测试逐字核对（空白规范化）。不随包复制 Pi 主题文件。
- **编入可执行文件**：Zig 标准库和编译器提供的运行时代码，随包声明包含固定工具链 `LICENSE`（`Copyright (c) Zig contributors`，MIT/Expat）。不分发编译器、SDK 或整套 libc。Rho 自有 Zig 工具参数校验、JSONL 解析和系统桥接没有复制 TypeBox 或 MCP SDK 实现。
- **系统提供，不复制**：`otool -L` 直接依赖 `libSystem.B.dylib`、`libcurl.4.dylib`。`src/platform/system.h` 是调用系统 API 的头文件入口，不包含第三方 C 实现。`src/platform/unicode.zig` 和 `src/attachments.zig` 按需打开系统 CoreFoundation、ImageIO；标准版还可用系统 `libicucore.A.dylib` 的 Unicode 属性查询（编辑器远跳）与简单大小写折叠（历史查找），不复制 ICU 数据或代码。Shell 工具依赖 `/bin/bash`。`find`、`grep` 选用外部 `fd`、`rg`，不随包分发或下载。Python、OpenSSL 测试工具、Node 与固定 Pi 差分依赖不进入包。

### 核对过但未采用的上游独立许可

| 对象 | 已核对的版本与声明 |
|---|---|
| [TypeBox 声明](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/schema/THIRD_PARTY_NOTICES/typebox-LICENSE) / [Pi 配置模式桥](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/pi-ai-schemas.ts) | MIT，`Copyright (c) 2017-2026 Haydn Paterson`。另有[测试数据](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/schema/test/fixtures/json-schema-test-suite/LICENSE) `Copyright (c) 2012 Julian Berman`，不复制。 |
| [MCP TypeScript SDK 声明](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/mcp/THIRD_PARTY_NOTICES/modelcontextprotocol-typescript-sdk.txt) / [配置入口](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/mcp-servers.ts) | MIT，`Copyright (c) 2024 Anthropic, PBC`。协议行为与复制实现是两件事。 |
| [marked.min.js](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/vendor/marked.min.js#L1-L6) | Marked 18.0.11，MIT，`Copyright (c) 2018-2026, MarkedJS` 和 `Copyright (c) 2011-2018, Christopher Jeffrey`。 |
| [marked-cjk-friendly.min.js](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/vendor/marked-cjk-friendly.min.js#L1-L5) | 0.1.2，MIT，`Copyright (c) 2024 Tatsunori Uchino, and authors and contributors of original packages`。 |
| [highlight.min.js](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/vendor/highlight.min.js#L1-L5) | 文件头为 11.9.0（git `f47103d4f1`）、BSD-3-Clause，不是包依赖中的 10.7.3。头部版权方字段为 `undefined`，不能用它代替许可。按[内嵌提交](https://github.com/highlightjs/highlight.js/blob/f47103d4f1ac1592c56904574d1fbf5bf2475605/LICENSE)与 [11.9.0 标签所指提交](https://github.com/highlightjs/highlight.js/blob/15d3b627fa7c99cb98d7b6760a6fbdbfd519d1a0/LICENSE)核对完整条款，两者均为 `Copyright (c) 2006, Ivan Sagalaev.`，许可文件 SHA-256 均为 `6c081431591d9df696c82dc598fe1423765b8a299b200ed00b281afd0f64c490`。 |

若以后复制这些代码，必须在相应分发物内保留各自的版权和完整条款，不能用 Pi 的 MIT 声明替代。[Pi HTML 导出会内联脚本](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/export-html/index.ts#L141-L180)，即使没有 JS 文件落盘，生成的 HTML 也需单独检查。此表不是对未来新增依赖的授权。

## 验收

在干净的、已提交的检出中执行：

```sh
python3 -B tests/check_distribution.py /path/to/pinned-pi
```

使用本地固定 Pi Git 对象核对声明。分别检查 `git archive HEAD` 的许可、两个新安装前缀、两份开发包的文件表与字节、独立重打包、系统 tar 实际解压、架构、最低系统、签名和动态依赖。负例拒绝 Debug 与跨目标打包，模拟写入限额失败且不留下截断归档，并验证打包脚本不覆盖已有的生成目标。这里的独占发布针对构建缓存内的脚本输出，Zig 安装步骤仍可替换前缀内的同名文件。解压结果设为只读，在非仓库的空目录、隔离 HOME、空 PATH 下测试版本、帮助、终端、RPC、可选命令缺失以及回环两轮 read。验证结果只适用于对应版本和构建环境。
