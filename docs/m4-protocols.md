# 原生提供方协议模块

Zig 模块 `rho_protocols` 使用 [Rho 消息类型](../src/protocol/message.zig) 和调用方提供的请求 arena。端点选择、网络连接、凭据和实际工具权限仍归宿主，不会因模块存在而把这些 API 标为 CLI 可用。离线样本见 [responses_test.zig](../src/providers/responses_test.zig)；`zig build build-unit` 仅编译单元二进制。

## Responses

向 [Decoder](../src/providers/responses.zig) 的 `feed` 逐条交付 JSON 事件，返回 `true` 即终止读取。仅将 `finish()` 返回的 `toolUse` 消息交给工具调度器。单事件至多 8 MiB，全流累计 32 MiB JSON、131072 个事件、256 个输出槽。模型、提供方和自定义工具参数映射随请求保持有效。

- EOF、`[DONE]`、`final_answer`、参数可解析、参数 `done` 都不是响应完成。只有完整的响应终态和每个调用各自的 `output_item.done` 才可放行。比 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/openai-responses-shared.ts#L545) 更严格：工具必须提供索引，身份冲突、重复槽位和无效函数参数直接失败，不猜测。文本允许没有索引。流解析错误后不可继续使用该解码器。
- `incomplete.max_output_tokens` 映射为 `length`，其他截断、拒绝和失败保留原因并返回错误消息，不公开可执行调用。输入用量扣除缓存读写。重放使用 `call_id|item_id`，`replayCall` 只为同模型保留匹配类型的 `fc_` / `ctc_`，函数和自定义工具都带 `completed`，结果按 `call_id` 对应。

## Codex

[codex.run](../src/providers/codex.zig) 接收宿主传输：`open` 根据 `Attempt` 发送完整请求或续接请求；`next` 交付一个完整 WebSocket 消息或任意 SSE 分块，`null` 表示 EOF。宿主须遵守 `Wait` 的取消和单调时钟截止，打开失败自行清理，成功打开的 reader 由模块在每次尝试结束时关闭。无需额外定时器或信号订阅。SSE 在 EOF 冲刷没有尾空行的事件；已有完整终态时不等 socket 关闭。

仅 `auto` 模式可在首事件前因传输中断、握手或空闲超时回退 SSE。连接数受限一次重连、续接点丢失一次改用完整输入，二者独立。与 [Pi 的传输选择](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/ai/src/api/openai-codex-responses.ts#L310-L394) 相比，显式 WebSocket 不切 SSE；内部重试的拒绝事件不对外重复发布。进入首个回调前即锁定传输，回调异常、取消、普通 API 拒绝和开始后的失败均不重发。`response.done` 按内层状态收尾，保留 `end_turn`。
