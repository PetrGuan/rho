# ρ Rho

**A native coding agent for the terminal, inspired by [Pi](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent).** Rho’s Zig core is designed for fast startup, low memory use, and a small binary. The same core will power interactive terminal sessions and headless automation over JSON and RPC, without requiring Node.js or Bun.

> **Design stage · 设计阶段** — No runnable release yet. 目前尚无可运行版本，性能指标是设计目标，不是实测成绩。

Rho 是一个面向终端的原生 AI 编程助手。目标是让你在终端里阅读代码、编辑文件和运行命令，也能让脚本和其他应用通过 JSON 或 RPC 驱动独立的 Agent 进程。

- **Zig 核心**：优先支持 macOS arm64。系统接口可通过 C ABI 接入；只有实测证明有收益时，才用 C 优化局部热点。
- **Pi 兼容范围**：优先对齐 Pi CLI 的核心行为、会话格式和自动化协议，不要求安装 Pi，也不承诺直接运行现有 TypeScript 扩展。
- **[首个里程碑](https://github.com/PetrGuan/rho/issues/151)**：让 `rho --no-session -p` 在离线环境中完成一次完整对话。模拟模型请求读取临时文件，接收工具结果，再给出最终回答。

## 项目文档

- [Design Spec](docs/design-spec.md) — 架构、内存所有权、执行语义、性能预算和验收门禁
- [GitHub Issues](https://github.com/PetrGuan/rho/issues) — 任务进度、源码分析与验收标准
- [移植路线与依赖](ISSUES.md) — Z 系列工程前置和 R00–R53 功能任务
- [Pi 文件索引](docs/pi-files.md) — 按工作单查找上游源码与测试

## License

[MIT](LICENSE). Based on Pi, copyright © 2026 Earendil Inc. Rho is an independent project, not an official Pi distribution.
