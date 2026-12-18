# ρ Rho

An independent Rust port of the [Pi coding agent CLI](https://github.com/earendil-works/pi/tree/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent), in the planning stage. **There is no runnable release yet.**

Rho 的目标是用 Rust 实现 Pi CLI 的可观察行为，而不是照搬 TypeScript 的目录结构。范围包括终端交互、工具调用、会话、模型适配和自动化接口，不包括 Pi Roam 或桌面客户端。

第一个里程碑是离线验证 `rho --no-session -p`：假模型请求读取临时文件，接收工具结果，再输出最终回答。对照测试不依赖真实 API 密钥或用户的 Pi 数据。

- [GitHub Issues](https://github.com/PetrGuan/rho/issues) — 任务进度、源码分析与验收标准
- [移植路线与依赖](ISSUES.md) — R00–R53 的初始拆分
- [Pi 文件索引](docs/pi-files.md) — 按工作单查找上游源码与测试

## License

[MIT](LICENSE). Based on Pi, copyright © 2026 Earendil Inc. Rho is an independent project, not an official Pi distribution.
