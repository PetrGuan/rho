# 虚拟模型与实际请求 · Zig 宿主

[#80](https://github.com/PetrGuan/rho/issues/80) 是[模型选择](m4-catalog.md#按引用选择模型)与提供方之间的单次决策。只在显式登记适配器的 Zig 宿主或独立离线回放中启用；标准和 headless CLI 不实现动态插件加载，没有路由脚本参数。`models.json`、模型目录、RPC 或旧会话都不能登记路由器。普通字面型号不因此变成虚拟模型。

## 接入边界

- [Session](../src/session.zig) 的 `model` 保存选择和思考等级。宿主将其 `virtual` 设为 `true`，并给 `router` 赋予地址稳定的 [Router](../src/models/virtual.zig)。当前仅允许同一 `local` 传输上的一份虚拟定义；与付费提供方、动态 RPC 选型和空闲预热分开。宿主用 `Router.validate()` 校验并固定不超过 128 个候选，直到所有操作和回调结束。`id` 不能与路由器重名，目标还须是可用的物理模型，不允许递归路由。
- `route` 是可信宿主函数，取得只读的当前可见消息、用户选择、原因、可识别的最近成功回答 `previous`、被重试的失败回答 `failed`、分支状态和取消标志。只在回调期间借用，不能重入或修改会话。候选 ID 和可选 JSON 状态须借用稳定内存或用本次提供的 arena 分配。回调必须检查取消并自行限制等待；不能用回调执行不可重试的外部操作。它没有指定新地址、密钥或请求头的接口。
- `retry` 优先于 `user` 和 `continuation`。明确拒绝后的重试和超窗压缩后的重试收到原失败回答，即使这条回答已从投影隐藏。最后一次助手回答之后有实际用户输入（包括插话或后续消息）才是 `user`；只有工具结果或宿主自定义消息是 `continuation`。摘要用独立的 `direct` 决策，不读写路由状态；历史和半轮两段共用一次决定。
- 校验结果后，用物理条目的 ID、窗口、输出上限、图片能力和思考上限构造本次请求。已禁图时不能重新开启。提供方预检、取键和发送只见物理型号。宿主的 `prepareNext` 是同步准备钩子，不在钩子里等待网络；与 RPC 并用时，用 `Session.commits` 保护对 `model` 的赋值，型号字符串保持稳定。钩子返回后，本轮先复核新选择，再提交和消费排队输入。字面选择重新执行可取消的提供方预检；若被拒，RPC 的 `agent_settled.error` 保留原因，未提交的输入仍在队列。仅靠排队输入继续时，无论是否开启自动压缩，内部通知先让 RPC 可读，型号预检完成后才领取仍在的输入；若已清空则不发 `turn_start` 或请求。存储或输出故障不当作模型拒绝。虚拟选择仍在实际选路后检查物理目标。若物理窗口要求预压缩，则先保留本次决定，压缩后重建投影及工具声明，不重新路由、重复写状态或额外取排队输入。自动压缩仍须显式启用，其保留和预留值必须适合实际窗口。

## 记录与恢复

- 成功选择仍显示在 `get_state.model`。持久化的 `model_change` 使用 `rhoVirtual:true` 标识虚拟选择，物理回答不把它改写成后端型号。下一条 `model_change` 可以结束该选择。内存模式同样保留选择记录，分叉和 JSONL 导出不会把物理回答误当作选择。即使分叉止于提问，尚无助手回答，也能区分同名的本地字面型号和虚拟选择，并保留此前的 OpenAI 来源。没有匹配的登记时，Rho 不把已保存的虚拟 ID 直接发给服务；已存的字面型号也不会仅因登记了同名路由器而自动改变类型。需要重新明确选择；虚拟选择也不能取得跨提供方历史许可。
- 正常响应记录物理 `model` 和实际 `thinkingLevel`。`responseModel` 仍可表示服务返回的更具体别名，费用按[原有规则](m3-usage.md)统计。上下文窗口取当前投影中最近成功回答对应的物理条目；无法确认时保留选择的初始窗口。路由失败没有真实请求，错误消息标识 `rho-virtual`，不制造用量或请求跟踪，不丢弃上次成功的物理窗口。
- [分支状态](../src/store/route_state.zig)是 `customType:"rho.virtual-model-state"` 的 `custom` 记录，按活动父链、提供方和虚拟 ID 查找。`state` 可省略，统一为单行后相同 JSON 字节不重复发布；上限 16 KiB，另外受协议嵌套和记录限制。它不是模型消息，不能当作待执行工作。状态提交后通过 `entry_appended` 公开，不因后续请求失败回滚。仅以宿主自定义消息开头、尚未建档时，先在请求内暂存状态，随首个助手记录一同提交。内存批次在消费用户输入和队列前，为选择记录、一份最大状态和候选中最大的必要回答元数据预留容量。已经选定目标的预压缩只需为重建系统消息和这次物理回答保留后续空间，不再预留第二份状态。原始记录、事件和本地导出**可见状态原文**，宿主不得写入密钥或其他秘密。

## 固定行为与离线验证

参照 Pi [选择与状态](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/virtual-models.ts#L35-L167)、[目标核验](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/model-runtime.ts#L1072-L1108)、[路由及压缩后重投影](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L903-L954)、[摘要](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/core/agent-session.ts#L632-L663)及[多轮测试](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/test/suite/virtual-models.test.ts#L80-L290)。Rho 的作用域更窄：不跨传输、不因已存账号自动选路，物理思考能力只支持连续上限。回放脚本和探针不是发行接口。

```sh
zig build install replay unit -j2
python3 -B tests/e2e.py zig-out/bin/rho zig-out/test/rho -k test_virtual_
python3 -B tests/compare_virtual.py /path/to/pinned-pi zig-out/test/rho
```

固定 Pi `fae621042` 对照 32 组选择、160 次决策和 64 项分支状态一致；Rho 回放记录了 192 次物理请求，包含共用直接决定的两段摘要。另用 [Zig 宿主测试](../src/models/virtual_test.zig)和 [RPC 进程测试](../tests/virtual_cases.py)检查分叉、导出再导入、队列认领前取消、基础设施故障与容量边界。这些是合成样本，不代表账号或远程模型可用。

## 实测 · `54a5738`

Apple M5、macOS arm64 27.3、Zig 0.17.1。[同一 ReleaseSmall 回放程序](measurements/m4-virtual-loop-macos-arm64.json)启动两个已就绪的 RPC 进程，交错使用全新的内存会话、相同物理型号和合成 SSE 回答。各预热 5 次、测 50 次，从发送 `prompt` 计至 `agent_settled`，含 JSONL 事件，不含重置和 `vmmap`。字面选择 P50/P95 为 0.2434/0.2572 ms；虚拟选择加一次状态发布为 0.2704/0.2828 ms。末次 physical footprint 分别为 1,769,472 和 1,851,392 B。差值包括额外事件及跨进程交付，并非纯路由函数耗时。

[标准版](measurements/m4-virtual-macos-arm64.json) ReleaseSmall 1,105,280 B，相对 `5c6042c` 增加 18,608 B（1.71%）；10 秒空闲 physical footprint 中位数 1,867,776 B。ReleaseFast 1,724,016 B。[Headless](measurements/m4-virtual-headless-macos-arm64.json) ReleaseSmall 1,031,584 B。正式程序包含选择记录、恢复校验和续轮边界处理，不含回放路由器。[与主线交错各 3 × 50 次](measurements/m4-virtual-ab-macos-arm64.json)，首次 RPC `get_state` P50/P95 为 3.8399/4.2300 → 3.8815/4.3596 ms，PTY 首帧 5.2015/5.7217 → 5.2455/5.7530 ms。
