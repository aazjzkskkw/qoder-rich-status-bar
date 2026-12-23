---
name: rich-status
description: 显示当前 Qoder 会话的多段状态栏：运行状态、模型与思考强度、轮数/步数、模型与工具耗时、输出速度 tok/s、输入/输出 token、缓存命中率、上下文占用与压缩次数、AI 用时、积分（credits）与错误数。当用户提到状态栏、当前会话状态、跑了多久、token 用量、上下文占用、积分消耗、错误数等需求时使用。数据来自本机只读统计，不联网。 / Show the current Qoder session's multi-segment status bar: running state, model, turns/steps, model & tool time, tok/s, input/output tokens, cache hit rate, context usage, AI run time, credits and errors. Local read-only stats, no network.
---

# 多段状态栏

在 Qoder CN 客户端里实时查看当前会话状态，底部叠加条样式：
`● 运行中 · DeepSeek-Flash · max   6 轮 47 步   模型 3m40s · 工具 7m24s   204 tok/s   入 4.0M · 出 80K   缓存命中 92%   ◔ 17%   AI 用时 11m11s   积分 30.92   错误 1`

## 首选路径：客户端内状态栏（应用型插件）

若当前会话可用 MCP 工具 `open_token_status`（服务器 `rich-status-bar`），直接调用它。
Qoder 会在对话中渲染状态栏卡片，并每分钟自动读取当前会话的最新数据。
用户说“刷新状态栏”时再次调用 `open_token_status` 即可。

用户只想看数字时，读取工具返回的 `structuredContent` 并简要汇报：
`running`、`turns`、`steps`、`modelDisplay`、`reasoningEffort`、`genMs`、`toolMs`、`tokPerSec`、`inputTokens`、`outputTokens`、`cacheHit`、`contextPercent`、`aiRunMs`、`credits`、`errorCount`。

## 数据口径（汇报时须遵守）

- **运行状态**：Qoder 应用数据库 `chat_session_active_turns` 中存在本会话记录即为运行中。
- **模型 / 思考强度**：模型显示名来自 Qoder 的 BYOK 模型档案与内置模型文案；思考强度来自模型偏好或运行时配置。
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

- **主界面底部中间（Windows）**：插件 MCP 服务器启动时会在本机 `127.0.0.1:47831` 提供只读 `/stats` 端点，并拉起一个透明、鼠标穿透的 WPF 叠加条，停靠在 Qoder 主窗口底部居中，每 5 秒自动刷新；仅在显示具体会话时出现；窗口变窄时自动等比缩小字号；不修改 Qoder 安装文件。
- 侧栏 **更多** → **多段状态栏**：独立视图列出本地已打开项目的会话数据
- 会话右侧应用菜单 → **会话多段状态**：在对话旁打开状态栏
- 命令 `/rich-status`：在对话中显示内联卡片

## 隐私与卸载

全程只读本机 `~/.qoder-cn` 会话转录与 Qoder 应用数据库，不联网、不上传、不写任何文件；无云端依赖，唯一通信是 `127.0.0.1` 回环（叠加窗 ↔ 本地服务）。叠加条日志写到系统临时目录 `qoder-rich-status-overlay.log`。
卸载 = 移除本插件，无残留。
