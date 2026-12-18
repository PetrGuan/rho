# ρ Rho

Rho is an independent native coding agent CLI designed around Zig and the observable behavior of [Pi](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent). **Design stage — no runnable release yet.**

Rho 用 Zig 实现核心，优先优化启动时间、运行开销和发行体积，首验 macOS arm64。系统接口可经 C ABI 接入；只有在剖析和同功能对照证明有收益后，才用 C 替换局部热点。

兼容目标是 Pi CLI 的主要行为、数据和自动化协议，不包括 Pi Roam 或桌面客户端。默认运行不需要 Node.js 或 Bun，不承诺直接执行 TypeScript 扩展。

第一个里程碑是离线验证 `rho --no-session -p`：假模型请求读取临时文件，接收工具结果，再输出最终回答。对照测试不依赖真实 API 密钥或用户的 Pi 数据。

- [Design Spec](docs/design-spec.md) — 架构、内存所有权、执行语义、性能预算和验收门禁
- [GitHub Issues](https://github.com/PetrGuan/rho/issues) — 任务进度、源码分析与验收标准
- [移植路线与依赖](ISSUES.md) — Z 系列工程前置和 R00–R53 功能任务
- [Pi 文件索引](docs/pi-files.md) — 按工作单查找上游源码与测试

## License

[MIT](LICENSE). Based on Pi, copyright © 2026 Earendil Inc. Rho is an independent project, not an official Pi distribution.
