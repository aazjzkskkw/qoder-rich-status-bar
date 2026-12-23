# 多段状态栏 · qoder-rich-status-bar

在 Qoder CN 客户端里实时查看当前会话的一组紧凑状态（底部叠加条 / 对话内卡片 / 侧栏视图）。
在 `qoder-token-status` v0.5.6（MIT，作者 Roiyaru）基础上改写：把底栏改为两行多段、可配置，数据仍然全部来自本机只读统计，不联网。

## 底栏样式（Windows，rich 模式，两行）

```
● 运行中  DeepSeek-Flash · max  ≡ 会话标题  📁 工作区  ⟂ 6 轮 86 步  ⚙
🕒 模型 7m53s · 工具 8m43s  ⚡ 209 tok/s  🗄 入 14.9M · 出 178K  缓存命中 98%  ◔ 22%  ⏳ AI 用时 15m08s  🏷 积分 48.11  ⚠ 错误 1
```

- 第 1 行：会话与状态（状态点+运行状态、模型、标题、工作区、轮次与步数、⚙ 设置）
- 第 2 行：性能与用量（模型/工具耗时、tok/s、输入/输出、缓存命中、上下文圆环、AI 用时、积分、错误数）
- 悬停任意段会在段上方弹出气泡说明；窗口变窄时自动等比缩小字号（低至 0.6 倍仍放不下才隐藏）。
- 带与主题一致的不透明底色，不会透出下方的原生页脚内容。

## 设置：模式切换与各段开关

**界面上**：在底栏上**右键**，或左键点第 1 行末尾的 **⚙**，弹出设置菜单（与 DSH 版类似）：

1. 模式三选一（带勾）：`多段状态栏（新版）` / `旧版 Token 状态栏`（单行 3 段，等同原 Token 状态栏插件的底栏）/ `关闭底栏（用原生）`
2. 13 个信息段开关（带勾，仅 rich 模式可点）：会话状态、当前模型、会话标题、工作区、轮次与步数、模型与工具耗时、输出速度 tok/s、输入/输出 Token、缓存命中率、上下文圆环、AI 运行用时、积分、错误数
3. `恢复默认`

**对话里**：让 AI 调 `status_bar_config` MCP 工具，如“关闭缓存命中率这一段”“切回旧版 Token 状态栏”“把底栏关了”。参数：`mode`（`rich|simple|off`）、`segments`（`{键: 布尔}`）、`reset`。

**配置文件**：设置保存在 `~/.qoder-cn/rich-status-bar.json`（可用环境变量 `QODER_RICH_STATUS_CONFIG` 覆盖路径），叠加条每 5 秒随数据拉取，另存后立即生效。

## 信息段与数据口径

| 段 | 键 | 含义 | 来源与口径 |
| --- | --- | --- | --- |
| 会话状态 | `status` | 运行中 / 空闲 | `chat_session_active_turns` 有本会话记录即运行中 |
| 当前模型 | `model` | 模型显示名 + 思考强度 | BYOK 模型档案 / 内置文案 + 模型偏好或运行时配置 |
| 会话标题 | `title` | 会话标题 | `chat_sessions.title` |
| 工作区 | `workspace` | 工作目录名 | `chat_sessions.cwd` 目录名 |
| 轮次与步数 | `turns` | 用户提问次数 / 模型请求次数 | 会话转录 |
| 模型与工具耗时 | `time` | 模型响应耗时 / 工具调用耗时 | 模型：各步响应耗时之和（本地估算）；工具：`tool_use`→`tool_result` 时间戳差之和 |
| 输出速度 | `speed` | tok/s | 输出 token 本地估算 ÷ 各步响应耗时之和 |
| 输入/输出 | `io` | 累计输入 / 输出 token | 已完成轮次按 `turn_total_tokens` 真实值折算，进行中为本地估算 |
| 缓存命中率 | `cache` | 缓存命中率 | 本地估算；带真实 usage 时用 `cache_read_input_tokens` |
| 上下文圆环 | `context` | 上下文占用（悬停看 tokens 与压缩次数） | 应用数据库实时快照 `percentage` 优先 |
| AI 运行用时 | `ai` | 各轮墙钟用时之和 | 用户提问到最后一次回复；进行中计到当前 |
| 积分 | `credits` | 各步 credits 之和 | 转录中真实 `usage.credits` |
| 错误数 | `errors` | 工具错误次数（>0 标红） | `tool_result.is_error` |

## 入口

- **主界面底部中间（Windows）**：MCP 服务器启动时在 `127.0.0.1:47831` 提供本地端点：`GET /stats`（数据+当前配置）、`GET/POST /config`（读写设置）。并拉起 WPF 叠加条停靠在 Qoder 主窗口底部居中，每 5 秒刷新；仅在显示具体会话时出现；不修改 Qoder 安装文件。
- 侧栏 **更多** → **多段状态栏** / 会话右侧应用菜单 → **会话多段状态** / 命令 `/rich-status`：沿用原插件的页面与内联卡片。

## 环境要求

- Qoder CN Desktop（Windows 10/11；在 0.6.11 上验证）。
- 叠加条用 Windows PowerShell 5.1 或 PowerShell 7 运行；`overlay/overlay.ps1` 必须保存为 **UTF-8 带 BOM**，否则 PowerShell 5.1 会按 ANSI 解析导致语法错误。
- Node ≥ 22（MCP 服务器使用内置 `node:sqlite`，运行在 Qoder 自带 Node 运行时上）。

## 已知限制

- 不提供首 token 耗时（TTFT）与流式实时 TPS：Qoder 转录只在每步完成时落盘，没有流式分块时间戳。
- 费用没有人民币/美元价格表；用 Qoder 自己的 credits 代替。
- 模型耗时、工具耗时为按时间戳的本地估算；工具并行时工具耗时为各调用耗时之和，可能大于墙钟时间。
- 底栏可点击（右键/齿轮/悬停）后不再鼠标穿透，会挡住它所占区域下方 Qoder UI 的点击；`mode=off` 或隐藏后恢复。
- 若同时启用「Token 状态栏」(qoder-token-status) 插件，两条底部叠加条会重叠，建议只保留本插件（用它的 `simple` 模式即可得到旧版样式）。

## 隐私与卸载

全程只读本机 `~/.qoder-cn` 会话转录与 Qoder 应用数据库（`main.sqlite`），不联网、不上传；唯一写入是本机设置文件 `~/.qoder-cn/rich-status-bar.json` 与临时目录的叠加条调试日志 `qoder-rich-status-overlay.log`。唯一通信是 `127.0.0.1` 回环（叠加窗 ↔ 本地服务）。卸载 = 移除本插件。

## 版本

- 0.2.1：旧版 Token 状态栏单行模式也显示 ⚙ 设置齿轮（修复切到旧版后无按钮切回）。
- 0.2.0：两行展示；底栏右键/⚙ 设置菜单（三模式切换 + 13 段开关 + 恢复默认）；新增 会话状态/模型/标题/工作区 独立段；`status_bar_config` 工具；`/config` 本地端点；配置文件持久化。
- 0.1.0：单行 10 段底栏初版。

## 许可

MIT。基于 https://github.com/Roiyaru/qoder-token-status 的 v0.5.6 改写。
