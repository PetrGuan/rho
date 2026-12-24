# MCP 会话与授权

[#37](https://github.com/PetrGuan/rho/issues/37) 由原生 Zig 模块 `rho_mcp` 提供：连接与重建 #110、授权刷新和清理 #111、工具映射和输出限制 #138，配置与资源读取见下文。这是 [MCP 分阶段接入](design-spec.md#s12) 的宿主接口，不是 CLI 启动开关。默认命令不读取 MCP 配置、不启动服务器、不登录，也不自动把工具暴露给模型。

`Client.config` 与传输绑定在整个客户端生命周期不变。`versions` 指定宿主能处理的版本，`tools`、`resources`、`prompts` 只可缩小服务端能力，禁用项在开连接前拒绝。宿主把 initialize 和 discover 的结果交给客户端，均须含 `capabilities` 对象；有状态连接还须返回支持的 `protocolVersion`。只有校验通过才发送 `.initialized`：传输将它作为无 ID 的 `notifications/initialized` 通知，成功写入返回 `.result = "{}"`，不等远端响应。无状态发现不发送此通知。重连重新取交集。

资源列表、模板和分页通过 `request` 读取；`readText` 只接受与请求 URI 相符的文本，沿用 20 KiB 中间截断，不跟随链接、不打开本地路径，也不自动送给模型。二进制或多个不同 URI 的响应需由宿主显式处理。离线样本采用进程内假通道，并非真实服务器互通验收。

## 连接

原生宿主向 [Client](../src/mcp.zig) 提供可信 `Transport`，负责进程或 HTTP 连接、端点绑定、协议帧、请求 ID、响应校验、取消和截止时间。`Channel.send` 必须可并发使用，在读取时限制尺寸，返回的成功结果由本次请求 arena 持有；不能把请求中的令牌交给其他目标或写入日志。宿主在 `Client` 使用期间不得替换绑定，`close` 在请求线程之外调用，等待所有请求收尾后才能 `deinit`。

- 自动模式先 `initialize`，明确拒绝才在原连接 `server/discover`。仅当 stdio 的发现也明确被拒或连接已断开时，才重启一次，改走无状态发现。遇到静默超时不重启，显式协议绝不自动更换。参考 [Pi client](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/mcp/src/client.ts#L371)。
- 按 [Pi runtime](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/coding-agent/src/extensions/mcp/runtime.ts#L295) 区分只读和工具调用。只读方法的 HTTP 408、429、5xx（501 除外）最多再试一次；`tools/call` 超时或普通连接错误不重发。只有明确未执行的会话失效（包括有状态请求实际携带会话 ID 时的 HTTP 404）允许换连接再试一次。迟到的失效不能移除新连接，旧连接最后一项请求退出后才关闭。

## 工具名与结果

在连接前用 [`tools.Names.init`](../src/mcp/tools.zig) 一次传入所有服务器名，拒绝 `-` 与 `_` 归一化后的重复命名空间。按发现顺序 `add`，保留先注册的短名，过长或冲突时追加服务器名和原工具名的稳定哈希，最多 64 字符；若哈希名也冲突则拒绝注册。`Client.callTool` 检查宿主绑定的服务器名，将模型侧 ID 还原为原工具名调用。宿主保持名称表和客户端绑定有效，返回结果由请求 arena 持有。

仅 MCP 使用 [Pi 的中间截断规则](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/mcp/src/output-limit.ts#L28)。合并文本超过 20 KiB 时保留首尾各至多 10 KiB，提示、码点数和可选保存路径另计，图片随后原样保留。保存由宿主负责；失败只提示未保存，不回显内部错误或虚假路径。当前映射只接受文本与图片块，不改变 `read` 的上限。

## 授权

`auth.Store.init` 使用 Rho 的用户目录、服务器名和精确 URL；后两项共同区分账户命名空间。可信宿主将明确登录取得的授权交给 `Store.set`，传 `null` 表示注销。HTTP 的 `authorization` 提供有时间限制的轮换回调，不用于 stdio。凭据文件是私有明文，最多 1 MiB、128 项，使用与模型凭据相同的临时内存清零、私有目录检查和原子文件替换机制。不要把它提交到仓库或附在问题报告中。

- 401 时与发出请求所用账户、版本和权限范围比对。等锁后重读，其他调用者已更新同一账户则复用；账户改变或 `insufficient_scope` 直接要求授权。只允许一次认证重试。与 [Pi](https://github.com/earendil-works/pi/blob/fae62104252ec8ff765fcac8ee16b9692033d66e/packages/mcp/src/oauth/auth-provider.ts#L66) 不同，当前用用户目录中一个 `.auth-mcp.lock` 串行保护整份文件；等待者可单独取消，最多等待 15 秒。
- 发起轮换前先按最大合法应答预留文件字节和 JSON 解析额度，再持久化待核对标记。轮换一旦开始，关闭连接或调用者取消都不会中断返回值的保存。新授权未返回 refresh 字段时保留旧值；范围按区分大小写的集合比较，不因顺序改变而失效。范围改变、返回同一失效访问令牌或轮换结果不确定时不重用，需显式重新登录。`close` 等待所有这些操作结束。凭据及原始授权响应不进入诊断。

[离线用例](../src/mcp/client_test.zig) 使用进程内假传输和临时私有目录，覆盖重试次数、并发旧连接、协商拒绝与超时、并发 401 和退出保存。[授权用例](../src/mcp/authorization.zig) 另验账户替换和范围变化。`zig build build-unit` 只编译单元二进制；`zig build unit` 才执行。
