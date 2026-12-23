// Qoder Token 状态栏 — MCP App server (stdio, line-delimited JSON-RPC).
// Exposes the status bar page as an mcp-app resource and serves live session
// metrics from local, read-only sources (see stats.mjs).

import { readFile } from "node:fs/promises";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import http from "node:http";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { getSessionStats, findSessionIdByTitle, listProjectSessions, getProjectStats, detectInterfaceLanguage } from "./stats.mjs";
import { loadConfig, saveConfig, applyPatch, defaultConfig, SEGMENT_KEYS, MODES } from "./config.mjs";

const RESOURCE_INLINE = "ui://qoder-token-status/status.html";
const RESOURCE_VIEW = "ui://qoder-token-status/panel.html";
const SERVER_INFO = { name: "qoder-rich-status-bar", version: "0.2.0" };

const SESSION_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const LOCAL_HTTP_PORT = Number(process.env.QODER_TOKEN_STATUS_PORT) || 47831;
const OVERLAY_ENABLED =
  process.platform === "win32" && !process.env.QODER_TOKEN_STATUS_HOME && !process.env.QODER_TOKEN_STATUS_NO_OVERLAY;

const pageScript = (await readFile(new URL("../app/status.js", import.meta.url), "utf8")).replaceAll("</script", "<\\/script");
const pageHtml = (await readFile(new URL("../app/status.html", import.meta.url), "utf8")).replace("/* APP_SCRIPT */", () => pageScript);
const iconPng = await readFile(new URL("../assets/icon-256.png", import.meta.url));
const TOOL_ICONS = [{ src: `data:image/png;base64,${iconPng.toString("base64")}`, mimeType: "image/png", sizes: ["256x256"] }];
const tr = (zh, en) => (detectInterfaceLanguage() === "en" ? en : zh);

const emptySchema = { type: "object", properties: {}, additionalProperties: false };
const snapshotSchema = {
  type: "object",
  properties: { sessionId: { type: "string", pattern: "^[A-Za-z0-9_-]{1,128}$" } },
  additionalProperties: false,
};
const sessionsSchema = {
  type: "object",
  properties: {
    sessionId: { type: "string", pattern: "^[A-Za-z0-9_-]{1,128}$" },
    limit: { type: "integer", minimum: 1, maximum: 50 },
  },
  additionalProperties: false,
};
const projectSchema = {
  type: "object",
  properties: { projectKey: { type: "string", minLength: 1, maxLength: 512 } },
  required: ["projectKey"],
  additionalProperties: false,
};

const tools = [
  {
    name: "open_token_status",
    title: tr("多段状态栏", "Rich Status Bar"),
    description: tr(
      "在当前对话中显示本会话的多段状态栏：运行状态、模型、轮/步、模型与工具耗时、tok/s、输入/输出 token、缓存命中率、上下文占用、AI 用时、积分与错误数。本地只读统计，不联网。",
      "Show this session's multi-segment status bar in the current conversation: running state, model, turns/steps, model & tool time, tok/s, input/output tokens, cache hit rate, context usage, AI run time, credits and errors. Local read-only stats, no network.",
    ),
    inputSchema: emptySchema,
    annotations: { readOnlyHint: true },
    icons: TOOL_ICONS,
    _meta: { ui: { resourceUri: RESOURCE_INLINE } },
  },
  {
    name: "open_token_status_global",
    title: tr("多段状态栏", "Rich Status Bar"),
    description: tr(
      "在独立视图打开当前（最近活跃）会话的多段状态栏。",
      "Open the multi-segment status page in an independent view with local project sessions and the current session highlighted.",
    ),
    inputSchema: emptySchema,
    annotations: { readOnlyHint: true },
    icons: TOOL_ICONS,
    _meta: { ui: { resourceUri: RESOURCE_VIEW, visibility: ["app"] }, "qoder/ui": { entrypoints: [{ type: "global" }] } },
  },
  {
    name: "open_token_status_thread",
    title: tr("会话多段状态", "Session Status"),
    description: tr(
      "在对话右侧打开当前（最近活跃）会话的多段状态栏。",
      "Open the multi-segment status page beside the conversation for the current session.",
    ),
    inputSchema: emptySchema,
    annotations: { readOnlyHint: true },
    icons: TOOL_ICONS,
    _meta: { ui: { resourceUri: RESOURCE_VIEW, visibility: ["app"] }, "qoder/ui": { entrypoints: [{ type: "thread" }] } },
  },
  {
    name: "token_status_snapshot",
    title: tr("读取 Token 状态", "Read Token Status"),
    description: tr(
      "读取当前或指定会话的最新 token 统计（仅供状态栏页面自动刷新）。",
      "Read the latest token stats for the current or specified session (used by the status page auto-refresh).",
    ),
    inputSchema: snapshotSchema,
    annotations: { readOnlyHint: true },
    _meta: { ui: { visibility: ["app"] } },
  },
  {
    name: "token_status_sessions",
    title: tr("读取项目会话 Token 列表", "Read Project Session Tokens"),
    description: tr(
      "读取本机已打开项目会话的 token 状态列表（供插件页面按分钟刷新；已静止的会话直接返回上次活动数据）。",
      "Read the token status list of local opened project sessions (refreshed once per minute; idle sessions reuse their last active snapshot).",
    ),
    inputSchema: sessionsSchema,
    annotations: { readOnlyHint: true },
    _meta: { ui: { visibility: ["app"] } },
  },
  {
    name: "token_status_project",
    title: tr("读取项目 Token 汇总", "Read Project Token Summary"),
    description: tr(
      "汇总单个本地项目的 Token 输入/输出/缓存、请求轮/步数与 tok/s 统计（供插件页面点击项目时展示详情）。",
      "Summarize input/output/cached tokens, request turns/steps and tok/s for one local project (shown when clicking a project on the plugin page).",
    ),
    inputSchema: projectSchema,
    annotations: { readOnlyHint: true },
    _meta: { ui: { visibility: ["app"] } },
  },
  {
    name: "status_bar_config",
    title: tr("状态栏设置", "Status Bar Settings"),
    description: tr(
      "读取或修改多段状态栏的设置：mode 为 rich（多段两行）/ simple（旧版 Token 状态栏单行）/ off（关闭底栏用原生），segments 为各信息段开关：" +
        SEGMENT_KEYS.join(", ") +
        "；传 reset=true 恢复默认。不传任何参数则只读取当前设置。",
      "Read or update the status bar settings: mode is rich (multi-segment, two rows) / simple (classic single-row token bar) / off (hide bar, native footer); segments toggles: " +
        SEGMENT_KEYS.join(", ") +
        "; pass reset=true to restore defaults. Call with no arguments to read the current settings.",
    ),
    inputSchema: {
      type: "object",
      properties: {
        mode: { type: "string", enum: MODES },
        segments: { type: "object", additionalProperties: { type: "boolean" } },
        reset: { type: "boolean" },
      },
      additionalProperties: false,
    },
    annotations: { readOnlyHint: false },
    _meta: {},
  },
];

let offersApps = false;
let lastSessionId = null;

function fmtTokens(n) {
  n = Math.max(0, Number(n) || 0);
  if (n >= 1e9) return `${(n / 1e9).toFixed(1)}B`;
  if (n >= 1e6) return `${(n / 1e6).toFixed(1)}M`;
  if (n >= 1e5) return `${Math.round(n / 1e3)}K`;
  if (n >= 1e3) return `${(n / 1e3).toFixed(1)}K`;
  return String(Math.round(n));
}

function fmtDuration(ms) {
  let s = Math.max(0, Math.round((Number(ms) || 0) / 1000));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  s %= 60;
  if (m < 60) return `${m}m${String(s).padStart(2, "0")}s`;
  const h = Math.floor(m / 60);
  const rm = m % 60;
  return `${h}h${String(rm).padStart(2, "0")}m`;
}

function describe(stats) {
  if (!stats.sessionId) return tr("未找到可统计的会话数据。", "No session data available to summarize.");
  const en = detectInterfaceLanguage() === "en";
  const speed = stats.tokPerSec > 0 ? `${Math.round(stats.tokPerSec)} tok/s` : "— tok/s";
  const cache = stats.steps > 0 ? `${Math.round(stats.cacheHit * 100)}%` : "—";
  const ctx = stats.contextPercent == null ? "—" : `${Math.round(stats.contextPercent * 100)}%`;
  const model = [stats.modelDisplay || stats.model, stats.reasoningEffort].filter(Boolean).join(" · ") || "—";
  const status = stats.running ? (en ? "running" : "运行中") : (en ? "idle" : "空闲");
  const credits = stats.credits > 0 ? Number(stats.credits).toFixed(2) : "—";
  if (en) {
    const est = stats.totalTokensEstimated ? " (current turn estimated)" : "";
    return (
      `Current session status (local stats): ${status} · ${model} · ${stats.turns} turns ${stats.steps} steps · ` +
      `LLM ${fmtDuration(stats.genMs)} · tools ${fmtDuration(stats.toolMs)} · ${speed} · ` +
      `in ${fmtTokens(stats.inputTokens)} / out ${fmtTokens(stats.outputTokens)} tok${est} · ` +
      `cache hit ${cache} · context ${ctx} · AI run ${fmtDuration(stats.aiRunMs)} · credits ${credits} · errors ${stats.errorCount}`
    );
  }
  const est = stats.totalTokensEstimated ? "（进行中轮次为估算）" : "";
  return (
    `当前会话状态（本地统计）：${status} · ${model} · ${stats.turns} 轮 ${stats.steps} 步 · ` +
    `模型 ${fmtDuration(stats.genMs)} · 工具 ${fmtDuration(stats.toolMs)} · ${speed} · ` +
    `入 ${fmtTokens(stats.inputTokens)} 出 ${fmtTokens(stats.outputTokens)} tok${est} · ` +
    `缓存命中 ${cache} · 上下文 ${ctx} · AI 用时 ${fmtDuration(stats.aiRunMs)} · 积分 ${credits} · 错误 ${stats.errorCount}`
  );
}

async function toolResult(sessionId) {
  const stats = await getSessionStats(sessionId);
  if (stats.sessionId && SESSION_ID_RE.test(stats.sessionId)) lastSessionId = stats.sessionId;
  return {
    content: [{ type: "text", text: describe(stats) }],
    structuredContent: { ...stats, config: loadConfig() },
  };
}

function metaSessionId(params) {
  const meta = params && typeof params._meta === "object" && params._meta !== null ? params._meta : {};
  const turnContext = meta["com.qoder/turnContext"];
  const id = turnContext && typeof turnContext === "object" ? turnContext.sessionId : null;
  return typeof id === "string" && SESSION_ID_RE.test(id) ? id : null;
}

const reply = (message) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);

async function handle(request) {
  if (!request || request.jsonrpc !== "2.0" || typeof request.method !== "string") {
    return reply({ id: null, error: { code: -32600, message: "Invalid request" } });
  }
  if (request.id === undefined) return;
  const { id, method, params = {} } = request;
  const fail = (code, message) => reply({ id, error: { code, message } });
  if (!params || typeof params !== "object" || Array.isArray(params)) return fail(-32602, "Parameters must be an object");
  switch (method) {
    case "initialize": {
      const mimeTypes = params.capabilities?.extensions?.["io.modelcontextprotocol/ui"]?.mimeTypes;
      offersApps = Array.isArray(mimeTypes) && mimeTypes.includes("text/html;profile=mcp-app");
      return reply({
        id,
        result: {
          protocolVersion: ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"].includes(params.protocolVersion)
            ? params.protocolVersion
            : "2025-11-25",
          capabilities: { tools: {}, resources: {} },
          serverInfo: SERVER_INFO,
        },
      });
    }
    case "ping":
      return reply({ id, result: {} });
    case "tools/list":
      return reply({ id, result: { tools: offersApps ? tools : tools.filter((tool) => !tool._meta["qoder/ui"]?.entrypoints) } });
    case "resources/list":
      return reply({
        id,
        result: {
          resources: [
            { uri: RESOURCE_INLINE, name: tr("Token 状态栏", "Token Status Bar"), mimeType: "text/html;profile=mcp-app" },
            { uri: RESOURCE_VIEW, name: tr("会话 Token 状态栏", "Session Token Status"), mimeType: "text/html;profile=mcp-app" },
          ],
        },
      });
    case "resources/read": {
      if (params.uri !== RESOURCE_INLINE && params.uri !== RESOURCE_VIEW) return fail(-32602, "Resource not found");
      const preferredDisplayMode = params.uri === RESOURCE_INLINE ? "inline" : "fullscreen";
      return reply({
        id,
        result: {
          contents: [
            {
              uri: params.uri,
              mimeType: "text/html;profile=mcp-app",
              text: pageHtml,
              _meta: { "qoder/ui": { availableDisplayModes: ["inline", "fullscreen"], preferredDisplayMode } },
            },
          ],
        },
      });
    }
    case "tools/call": {
      const args = params.arguments ?? {};
      if (!args || typeof args !== "object" || Array.isArray(args)) return fail(-32602, "Tool arguments must be an object");
      const { name } = params;
      try {
        if (name === "open_token_status") {
          if (Object.keys(args).length > 0) return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("本工具不需要参数。", "This tool takes no arguments.") }] } });
          const sessionId = metaSessionId(params) || lastSessionId;
          return reply({ id, result: await toolResult(sessionId) });
        }
        if (name === "open_token_status_global" || name === "open_token_status_thread") {
          if (!offersApps || Object.keys(args).length > 0) {
            return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("当前宿主不支持该入口或参数无效。", "This host does not support this entrypoint or the arguments are invalid.") }] } });
          }
          const sessionId = metaSessionId(params) || lastSessionId;
          return reply({ id, result: await toolResult(sessionId) });
        }
        if (name === "token_status_snapshot") {
          const keys = Object.keys(args);
          const validId = typeof args.sessionId === "string" && SESSION_ID_RE.test(args.sessionId);
          if (keys.some((key) => key !== "sessionId") || (keys.length > 0 && !validId)) {
            return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("参数无效：sessionId 格式不正确。", "Invalid arguments: sessionId format is invalid.") }] } });
          }
          return reply({ id, result: await toolResult(validId ? args.sessionId : lastSessionId || null) });
        }
        if (name === "token_status_sessions") {
          const keys = Object.keys(args);
          const validId = typeof args.sessionId === "string" && SESSION_ID_RE.test(args.sessionId);
          const validLimit = args.limit === undefined || (Number.isInteger(args.limit) && args.limit >= 1 && args.limit <= 50);
          if (
            keys.some((key) => key !== "sessionId" && key !== "limit") ||
            (args.sessionId !== undefined && !validId) ||
            !validLimit
          ) {
            return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("参数无效：sessionId 或 limit 格式不正确。", "Invalid arguments: sessionId or limit is invalid.") }] } });
          }
          const data = await listProjectSessions({
            limit: args.limit ?? 20,
            currentSessionId: validId ? args.sessionId : lastSessionId,
          });
          if (data.currentSessionId) lastSessionId = data.currentSessionId;
          const activeCount = data.sessions.filter((session) => session.active).length;
          return reply({
            id,
            result: {
              content: [{ type: "text", text: tr(`本地项目会话 ${data.sessions.length} 个（活跃 ${activeCount} 个）。`, `Local project sessions: ${data.sessions.length} (${activeCount} active).`) }],
              structuredContent: data,
            },
          });
        }
        if (name === "token_status_project") {
          const keys = Object.keys(args);
          const validKey = typeof args.projectKey === "string" && args.projectKey.trim().length > 0 && args.projectKey.length <= 512;
          if (keys.some((key) => key !== "projectKey") || !validKey) {
            return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("参数无效：projectKey 格式不正确。", "Invalid arguments: projectKey format is invalid.") }] } });
          }
          const data = await getProjectStats(args.projectKey);
          if (!data) {
            return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("项目汇总数据无效。", "Invalid project summary data.") }] } });
          }
          return reply({
            id,
            result: {
              content: [
                {
                  type: "text",
                  text: tr(`项目 ${data.project || data.projectKey} 汇总：${data.sessionCount} 个会话，${data.turns} 轮 ${data.steps} 步，${fmtTokens(data.totalTokens)} tokens。`, `Project ${data.project || data.projectKey} summary: ${data.sessionCount} sessions, ${data.turns} turns ${data.steps} steps, ${fmtTokens(data.totalTokens)} tokens.`),
                },
              ],
              structuredContent: data,
            },
          });
        }
        if (name === "status_bar_config") {
          const keys = Object.keys(args);
          const invalid = (msgZh, msgEn) => reply({ id, result: { isError: true, content: [{ type: "text", text: tr(msgZh, msgEn) }] } });
          if (keys.some((key) => !["mode", "segments", "reset"].includes(key))) return invalid("参数无效：只支持 mode、segments、reset。", "Invalid arguments: only mode, segments and reset are supported.");
          if (args.mode !== undefined && (typeof args.mode !== "string" || !MODES.includes(args.mode))) return invalid(`参数无效：mode 只能是 ${MODES.join(" / ")}。`, `Invalid arguments: mode must be one of ${MODES.join(" / ")}.`);
          if (args.reset !== undefined && typeof args.reset !== "boolean") return invalid("参数无效：reset 必须是布尔值。", "Invalid arguments: reset must be a boolean.");
          if (args.segments !== undefined) {
            if (!args.segments || typeof args.segments !== "object" || Array.isArray(args.segments)) return invalid("参数无效：segments 必须是对象。", "Invalid arguments: segments must be an object.");
            for (const [key, value] of Object.entries(args.segments)) {
              if (!SEGMENT_KEYS.includes(key)) return invalid(`参数无效：未知信息段 ${key}。`, `Invalid arguments: unknown segment ${key}.`);
              if (typeof value !== "boolean") return invalid(`参数无效：${key} 必须是布尔值。`, `Invalid arguments: ${key} must be a boolean.`);
            }
          }
          let cfg;
          if (args.reset === true) cfg = saveConfig(defaultConfig());
          else if (args.mode === undefined && args.segments === undefined) cfg = loadConfig();
          else cfg = applyPatch({ mode: args.mode, segments: args.segments });
          const on = SEGMENT_KEYS.filter((key) => cfg.segments[key]).length;
          const off = SEGMENT_KEYS.filter((key) => !cfg.segments[key]);
          const text = tr(
            `状态栏设置：模式 ${cfg.mode}；开启 ${on}/${SEGMENT_KEYS.length} 段${off.length ? `，已关闭：${off.join(", ")}` : ""}。`,
            `Status bar settings: mode ${cfg.mode}; ${on}/${SEGMENT_KEYS.length} segments on${off.length ? `; off: ${off.join(", ")}` : ""}.`,
          );
          return reply({ id, result: { content: [{ type: "text", text }], structuredContent: cfg } });
        }
        return reply({ id, result: { isError: true, content: [{ type: "text", text: tr("未知工具。", "Unknown tool.") }] } });
      } catch (error) {
        return reply({ id, result: { isError: true, content: [{ type: "text", text: tr(`读取失败：${String(error?.message ?? error)}`, `Read failed: ${String(error?.message ?? error)}`) }] } });
      }
    }
    default:
      return fail(-32601, "Method not supported");
  }
}

const maxLineBytes = 256 * 1024;
let buffer = Buffer.alloc(0);
process.stdin.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  let end;
  while ((end = buffer.indexOf(10)) !== -1) {
    const line = buffer.subarray(0, end);
    buffer = buffer.subarray(end + 1);
    if (line.length > maxLineBytes) {
      process.stderr.write("Request exceeds budget\n");
      process.exit(1);
    }
    if (!line.toString("utf8").trim()) continue;
    try {
      handle(JSON.parse(line.toString("utf8"))).catch((error) => process.stderr.write(`${String(error?.message ?? error)}\n`));
    } catch {
      reply({ id: null, error: { code: -32700, message: "Invalid JSON" } });
    }
  }
  if (buffer.length > maxLineBytes) {
    process.stderr.write("Request exceeds budget\n");
    process.exit(1);
  }
});

// Localhost-only endpoint for the main-window overlay (no CORS headers, so web
// pages in the renderer cannot read responses). Serves the most recently active
// session when no sessionId is given. Falls back to the next few ports when an
// older plugin server instance still holds the default one.
function startLocalServer() {
  return new Promise((resolve) => {
    const server = http.createServer(async (req, res) => {
      try {
        const url = new URL(req.url, "http://127.0.0.1");
        if (url.pathname === "/config") {
          if (req.method === "GET") {
            res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
            res.end(JSON.stringify(loadConfig()));
            return;
          }
          if (req.method === "POST") {
            let body = "";
            req.on("data", (chunk) => {
              body += chunk;
              if (body.length > 16384) req.destroy();
            });
            await new Promise((resolve) => req.on("end", resolve));
            let patch = null;
            try {
              patch = JSON.parse(body);
            } catch {
              patch = null;
            }
            const cfg = patch && typeof patch === "object" && !Array.isArray(patch) ? applyPatch(patch) : loadConfig();
            res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
            res.end(JSON.stringify(cfg));
            return;
          }
          res.writeHead(405);
          res.end();
          return;
        }
        if (req.method !== "GET") {
          res.writeHead(405);
          res.end();
          return;
        }
        if (url.pathname === "/stats") {
          const sid = url.searchParams.get("sessionId");
          let sessionId = null;
          if (sid && SESSION_ID_RE.test(sid)) {
            sessionId = sid;
          } else {
            const title = url.searchParams.get("title");
            if (title) sessionId = await findSessionIdByTitle(title);
          }
          const stats = await getSessionStats(sessionId);
          res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
          res.end(JSON.stringify({ ...stats, config: loadConfig() }));
          return;
        }
        res.writeHead(404);
        res.end();
      } catch (error) {
        res.writeHead(500, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ error: String(error?.message ?? error) }));
      }
    });
    let port = LOCAL_HTTP_PORT;
    const lastPort = LOCAL_HTTP_PORT + 9;
    const tryListen = () => {
      server.once("error", () => {
        port += 1;
        if (port > lastPort) {
          resolve(null);
          return;
        }
        tryListen();
      });
      server.listen(port, "127.0.0.1", () => {
        server.unref();
        resolve({ port });
      });
    };
    tryListen();
  });
}

function overlayLogPath() {
  return path.join(os.tmpdir(), "qoder-rich-status-overlay.log");
}

function appendOverlayLog(line) {
  try {
    const file = overlayLogPath();
    if (fs.existsSync(file) && fs.statSync(file).size > 256 * 1024) fs.truncateSync(file, 0);
    fs.appendFileSync(file, `[${new Date().toISOString()}] ${line}\n`);
  } catch {
    // logging must never break the server
  }
}

// Prefer PowerShell 7 (pwsh) when available, fall back to Windows PowerShell 5.1.
// lstat is used instead of existsSync/stat because Store-installed pwsh is an
// app execution alias (reparse point) that stat() rejects with EACCES.
function pathExists(target) {
  try {
    fs.lstatSync(target);
    return true;
  } catch {
    return false;
  }
}

function findPwsh() {
  if (process.env.QODER_TOKEN_STATUS_NO_PWSH) return null;
  const candidates = [];
  if (process.env.QODER_TOKEN_STATUS_PWSH) candidates.push(process.env.QODER_TOKEN_STATUS_PWSH);
  const programFiles = process.env.ProgramFiles || "C:\\Program Files";
  const localAppData = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
  candidates.push(path.join(programFiles, "PowerShell", "7", "pwsh.exe"));
  candidates.push(path.join(localAppData, "Microsoft", "WindowsApps", "pwsh.exe"));
  candidates.push(path.join(programFiles, "PowerShell", "7-preview", "pwsh.exe"));
  for (const dir of (process.env.PATH || "").split(path.delimiter)) {
    const clean = dir.trim().replace(/^"|"$/g, "");
    if (clean) candidates.push(path.join(clean, "pwsh.exe"));
  }
  for (const candidate of candidates) {
    if (pathExists(candidate)) return candidate;
  }
  return null;
}

function startOverlay(port) {
  const script = fileURLToPath(new URL("../overlay/overlay.ps1", import.meta.url));
  const systemRoot = process.env.SystemRoot || process.env.windir || "C:\\Windows";
  const psExe = findPwsh() || `${systemRoot}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe`;
  try {
    const fd = fs.openSync(overlayLogPath(), "a");
    let child;
    try {
      // Not detached: detached PowerShell processes exit immediately on Windows.
      // The overlay exits on its own once the stats endpoint or Qoder disappears.
      child = spawn(
        psExe,
        [
          "-NoProfile",
          "-ExecutionPolicy",
          "Bypass",
          "-STA",
          "-WindowStyle",
          "Hidden",
          "-File",
          script,
          "-Port",
          String(port),
          "-LogPath",
          overlayLogPath(),
        ],
        { stdio: ["ignore", "ignore", fd], windowsHide: true },
      );
    } finally {
      fs.closeSync(fd);
    }
    appendOverlayLog(`spawned overlay pid=${child.pid} port=${port} shell=${psExe}`);
    child.on("error", (error) => appendOverlayLog(`spawn error: ${error?.message ?? error}`));
    child.on("exit", (code, signal) => appendOverlayLog(`overlay exited code=${code} signal=${signal}`));
    child.unref();
  } catch (error) {
    appendOverlayLog(`spawn failed: ${error?.message ?? error}`);
  }
}

const localServer = await startLocalServer();
if (localServer && OVERLAY_ENABLED) startOverlay(localServer.port);

