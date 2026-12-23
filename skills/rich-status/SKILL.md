---
name: rich-status
description: 显示和设置当前 Qoder 会话的多段状态栏：两行显示运行状态、模型、标题、工作区、轮数/步数、模型与工具耗时、输出速度 tok/s、输入/输出 token、缓存命中率、上下文圆环、AI 用时、积分（credits）与错误数；支持旧版 Token 状态栏单行模式、关闭底栏，以及每段单独开关。当用户提到状态栏、当前会话状态、跑了多久、token 用量、上下文占用、积分消耗、错误数，或要求开关某一段、切换底栏样式时使用。数据来自本机只读统计，不联网。 / Show and configure the current Qoder session's multi-segment status bar (two rows: running state, model, title, workspace, turns/steps, model & tool time, tok/s, input/output tokens, cache hit rate, context ring, AI run time, credits, errors). Supports a classic single-row Token bar mode, hiding the bar, and per-segment toggles. Local read-only stats, no network.
---

# 多段状态栏

在 Qoder CN 客户端里实时查看并配置当前会话状态。Windows 底部叠加条默认两行：

`● 运行中  DeepSeek-Flash · max  ≡ 会话标题  📁 工作区  ⟂ 6 轮 86 步  ⚙`
`🕒 模型 7m53s · 工具 8m43s  ⚡ 209 tok/s  🗄 入 14.9M · 出 178K  缓存命中 98%  ◔ 22%  ⏳ AI 用时 15m08s  🏷 积分 48.11  ⚠ 错误 1`

## 首选路径：对话内卡片 / 文本状态

若当前会话可用 MCP 工具 `open_token_status`（服务器 `rich-status-bar`），直接调用它。
Qoder 会在对话中渲染状态栏卡片并每分钟自动刷新；用户说“刷新状态栏”时再次调用即可。

用户只想看数字时，读取工具返回的 `structuredContent` 并简要汇报：
`running`、`turns`、`steps`、`modelDisplay`、`reasoningEffort`、`title`、`project`、`genMs`、`toolMs`、`tokPerSec`、`inputTokens`、`outputTokens`、`cacheHit`、`contextPercent`、`aiRunMs`、`credits`、`errorCount`、`config`。

## 修改底栏设置（模式与各段开关）

用户说“切回旧版状态栏 / 用旧版 Token 状态栏”“关闭底栏 / 用原生底栏”“关掉缓存段 / 只留轮次和耗时”等时，调用 MCP 工具 `status_bar_config`：

- `mode`: `rich`（多段两行，默认）· `simple`（旧版 Token 状态栏单行）· `off`（隐藏底栏，用 Qoder 原生页脚）
- `segments`: `status` `model` `title` `workspace` `turns` `time` `speed` `io` `cache` `context` `ai` `credits` `errors` 的布尔开关（只作用于 rich 模式）
- `reset: true`: 恢复默认（rich，全部开启）

不传修改参数只调用一次可读取当前设置。设置保存在 `~/.qoder-cn/rich-status-bar.json`，叠加条每 5 秒随数据一起拉取，立即生效。
界面上也可以直接在底栏上**右键**或点第 1 行末尾的 **⚙ 齿轮**弹出菜单切换：顶部是模式（多段 / 旧版 Token 状态栏 / 关闭底栏），中间是 13 个带勾的信息段开关，底部是“恢复默认”。

## 数据口径（汇报时须遵守）

- **会话状态**：Qoder 应用数据库 `chat_session_active_turns` 中存在本会话记录即为运行中。
- **当前模型 / 思考强度**：模型显示名来自 Qoder 的 BYOK 模型档案与内置模型文案；思考强度来自模型偏好或运行时配置。
- **会话标题 / 工作区**：应用数据库 `chat_sessions.title` / `cwd` 目录名。
- **轮**：会话中真实用户提问次数（不含工具结果与系统注入消息）。
- **步**：模型请求次数（按响应链统计）。
- **模型耗时**：各步响应耗时之和（本地估算）。
- **工具耗时**：每次工具调用 `tool_use` 到对应 `tool_result` 时间戳之差的总和。
- **tok/s**：输出 token 本地估算 ÷ 各步响应耗时之和。
- **输入 / 输出 token**：累计值按应用数据库的 `turn_total_tokens`（真实值）折算；进行中轮次为本地估算。
- **缓存命中率**：本地估算（上一轮上下文作为可命中缓存 ÷ 累计输入）；转录带真实 usage 时用 `cache_read_input_tokens`。
- **上下文占用 %**：优先取应用数据库的实时快照 `percentage`，缺失时用本地上下文估算 ÷ 上下文窗口；压缩次数来自 `is_compaction_boundary`。
- **AI 用时**：各轮从用户提问到最后一次回复的墙钟时间之和；进行中轮次计到当前时刻。
- **积分（credits）**：转录中各步真实 `usage.credits` 之和。
- **错误数**：工具结果中 `is_error` 为真的次数。

汇报估算类数据时带一句“本地估算”。

## 入口

- **主界面底部中间（Windows）**：插件 MCP 服务器启动时在本机 `127.0.0.1:47831` 提供只读 `/stats` 与可写的 `/config` 端点，并拉起透明 WPF 叠加条停靠在 Qoder 主窗口底部居中，每 5 秒刷新；仅在显示具体会话时出现；窗口变窄时自动等比缩小字号（低至 0.6 倍）；不修改 Qoder 安装文件。
- 侧栏 **更多** → **多段状态栏**：独立视图列出本地已打开项目的会话数据
- 会话右侧应用菜单 → **会话多段状态**：在对话旁打开状态栏
- 命令 `/rich-status`：在对话中显示内联卡片

## 隐私与卸载

全程只读本机 `~/.qoder-cn` 会话转录与 Qoder 应用数据库，不联网、不上传；唯一写入是本机配置文件 `~/.qoder-cn/rich-status-bar.json`（界面设置）与系统临时目录的叠加条调试日志 `qoder-rich-status-overlay.log`。唯一通信是 `127.0.0.1` 回环（叠加窗 ↔ 本地服务）。
卸载 = 移除本插件，无残留（配置文件可自行删除）。
