---
description: 显示/刷新当前会话的多段状态栏 · Show/refresh the rich status bar
---

调用 rich-status-bar MCP 服务器的 `open_token_status` 工具，在对话中渲染当前会话的多段状态栏（运行状态、模型、轮/步、模型与工具耗时、tok/s、输入/输出 token、缓存命中率、上下文占用、AI 用时、积分、错误数），卡片会每分钟自动刷新。Windows 下插件服务还会在 Qoder 主界面底部中间显示同款状态条（透明叠加，不修改客户端文件）。若该 MCP 服务器不可用，直接说明服务器未连接。
Call the `open_token_status` tool of the rich-status-bar MCP server to render the current session's multi-segment status bar in the conversation. The card refreshes once per minute. On Windows, the plugin service also shows the same status bar at the bottom center of the Qoder main window. If the MCP server is unavailable, say the server is not connected.
