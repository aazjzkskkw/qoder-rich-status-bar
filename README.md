# 多段状态栏 · qoder-rich-status-bar

在 Qoder CN 客户端里实时查看当前会话的一组紧凑状态（底部叠加条 / 对话内卡片 / 侧栏视图）。
在 `qoder-token-status` v0.5.6（MIT，作者 Roiyaru）基础上改写：保留原有的 3 段底栏与页面，并把底栏扩展为 10 个信息段，数据仍然全部来自本机只读统计，不联网。

底部叠加条样式（Windows）：

`● 运行中 · DeepSeek-Flash · max   6 轮 47 步   模型 3m40s · 工具 7m24s   204 tok/s   入 4.0M · 出 80K   缓存命中 92%   ◔ 17%   AI 用时 11m11s   积分 30.92   错误 1`

悬停任意段会在段上方弹出气泡说明；窗口变窄时自动等比缩小字号（低至 0.6 倍仍放不下才隐藏）。

## 信息段与数据口径

| 段 | 含义 | 来源与口径 |
| --- | --- | --- |
| `● 运行中 · 模型 · 思考强度` | 会话是否正在生成 + 当前模型 | `chat_session_active_turns` 有记录即运行中；模型显示名来自 BYOK 模型档案 / 内置文案；思考强度来自模型偏好或运行时配置 |
| `N 轮 M 步` | 用户提问次数 / 模型请求次数 | 会话转录 |
| `模型 X · 工具 Y` | 模型耗时与工具耗时 | 模型：各步响应耗时之和（本地估算）；工具：每个 `tool_use` 到对应 `tool_result` 的时间戳差之和 |
| `N tok/s` | 输出速度 | 输出 token 本地估算 ÷ 各步响应耗时之和 |
| `入 X · 出 Y` | 累计输入 / 输出 token | 已完成轮次按应用数据库 `turn_total_tokens` 真实值折算，进行中为本地估算 |
| `缓存命中 N%` | 缓存命中率 | 本地估算；转录带真实 usage 时用 `cache_read_input_tokens` |
| `◔ N%` | 上下文占用（悬停显示 tokens 与压缩次数） | 优先取应用数据库实时快照 `percentage` |
| `AI 用时 X` | 各轮墙钟用时之和 | 用户提问到最后一次回复；进行中轮次计到当前 |
| `积分 N` | 各步 credits 之和 | 转录中真实 `usage.credits` |
| `错误 N` | 工具错误次数 | `tool_result.is_error` 为真的次数（>0 时标红） |

## 入口

- **主界面底部中间（Windows）**：MCP 服务器启动时在 `127.0.0.1:47831` 提供只读 `/stats` 端点，并拉起透明、鼠标穿透的 WPF 叠加条停靠在 Qoder 主窗口底部居中，每 5 秒刷新；仅在显示具体会话时出现；不修改 Qoder 安装文件。
- 侧栏 **更多** → **多段状态栏** / 会话右侧应用菜单 → **会话多段状态** / 命令 `/rich-status`：沿用原插件的页面与内联卡片。

## 环境要求

- Qoder CN Desktop（Windows 10/11；在 0.6.11 上验证）。
- 叠加条用 Windows PowerShell 5.1 或 PowerShell 7 运行；`overlay/overlay.ps1` 必须保存为 **UTF-8 带 BOM**，否则 PowerShell 5.1 会按 ANSI 解析导致语法错误。
- Node ≥ 22（MCP 服务器使用内置 `node:sqlite`，运行在 Qoder 自带 Node 运行时上）。

## 已知限制

- 不提供首 token 耗时（TTFT）与流式实时 TPS：Qoder 转录只在每步完成时落盘，没有流式分块时间戳。
- 费用没有人民币/美元价格表；用 Qoder 自己的 credits 代替。
- 模型耗时、工具耗时为按时间戳的本地估算；工具并行时工具耗时为各调用耗时之和，可能大于墙钟时间。
- 若同时启用「Token 状态栏」(qoder-token-status) 插件，两条底部叠加条会重叠，建议只保留一个。

## 隐私与卸载

全程只读本机 `~/.qoder-cn` 会话转录与 Qoder 应用数据库（`main.sqlite`），不联网、不上传；唯一通信是 `127.0.0.1` 回环（叠加窗 ↔ 本地服务）。叠加条调试日志写到系统临时目录 `qoder-rich-status-overlay.log`。卸载 = 移除本插件。

## 许可

MIT。基于 https://github.com/Roiyaru/qoder-token-status 的 v0.5.6 改写。
