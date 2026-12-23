// Protocol and page-script checks for qoder-token-status.
// Uses a temporary fixture (transcript only, no app database) so results do
// not depend on real local sessions; this is not visual acceptance testing.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, utimes, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createInterface } from "node:readline";
import vm from "node:vm";

const serverPath = fileURLToPath(new URL("../server/index.mjs", import.meta.url));
const overlayPath = fileURLToPath(new URL("../overlay/overlay.ps1", import.meta.url));
const fixtureRoot = await mkdtemp(join(tmpdir(), "token-status-"));
const homeDir = join(fixtureRoot, "home");
const appDataDir = join(fixtureRoot, "appdata");
const sessionId = "sess-smoke-1";

if (process.platform === "win32") {
  const parseScript = `$errors = $null; [void][System.Management.Automation.Language.Parser]::ParseFile('${overlayPath}', [ref]$null, [ref]$errors); if ($errors.Count -gt 0) { $errors | ForEach-Object { $_.Message }; exit 1 }`;
  const shells = ["powershell.exe"];
  try {
    execFileSync("pwsh", ["-NoProfile", "-Command", "$PSVersionTable.PSVersion.Major"], { encoding: "utf8", timeout: 10000 });
    shells.push("pwsh");
  } catch {
    // PowerShell 7 is optional; the overlay falls back to Windows PowerShell 5.1
  }
  for (const shell of shells) {
    const output = execFileSync(shell, ["-NoProfile", "-Command", parseScript], { encoding: "utf8", timeout: 15000 });
    assert.equal(output.trim(), "", `overlay.ps1 should parse without PowerShell syntax errors under ${shell}`);
  }
}

const httpPort = await new Promise((resolve, reject) => {
  const probe = createServer();
  probe.once("error", reject);
  probe.listen(0, "127.0.0.1", () => {
    const { port } = probe.address();
    probe.close(() => resolve(port));
  });
});

// 网络边界：运行时代码不允许引用任何非回环地址，插件不依赖云端/外网。
const runtimeFiles = ["server/index.mjs", "server/stats.mjs", "app/status.html", "app/status.js", "overlay/overlay.ps1"];
for (const rel of runtimeFiles) {
  const text = await readFile(new URL(`../${rel}`, import.meta.url), "utf8");
  const urls = text.match(/\bhttps?:\/\/[^\s"'`)\]]+/gi) ?? [];
  const external = urls.filter((u) => !/^https?:\/\/(127\.0\.0\.1|localhost)(:|\/|$)/i.test(u));
  assert.deepEqual(external, [], `${rel} must only use loopback addresses, found: ${external.join(", ")}`);
}

function transcriptLines() {
  const t = (ms) => new Date(Date.UTC(2026, 0, 1, 0, 0, 0, ms)).toISOString();
  const assistant = (uuid, parentUuid, content, stopReason, ms) =>
    JSON.stringify({
      type: "assistant",
      uuid,
      parentUuid,
      timestamp: t(ms),
      message: { role: "assistant", content, stop_reason: stopReason },
    });
  return [
    JSON.stringify({ type: "runtime-config", contextWindow: 100000, model: "demo-model", timestamp: t(0) }),
    JSON.stringify({
      type: "user",
      uuid: "u1",
      timestamp: t(1000),
      origin: { kind: "human" },
      humanInput: { text: "你好" },
      requestSetId: "turn-1",
      message: { role: "user", content: [{ type: "text", text: "请帮我看看这个项目的结构，然后总结一下。" }] },
    }),
    assistant("a1", "u1", [{ type: "thinking", thinking: "Let me inspect the project files first." }], null, 2500),
    assistant("a2", "a1", [{ type: "tool_use", id: "call_1", name: "Bash", input: { command: "ls -la" } }], "tool_use", 2500),
    JSON.stringify({
      type: "user",
      uuid: "u2",
      timestamp: t(3000),
      parentUuid: "a2",
      message: { role: "user", content: [{ type: "tool_result", tool_use_id: "call_1", content: "README.md\nsrc\npackage.json" }] },
    }),
    assistant("a3", "u2", [{ type: "text", text: "项目包含 README、src 目录与 package.json，结构很清晰。" }], "end_turn", 5200),
    JSON.stringify({
      type: "user",
      uuid: "u3",
      timestamp: t(6000),
      origin: { kind: "human" },
      humanInput: { text: "继续" },
      requestSetId: "turn-2",
      message: { role: "user", content: [{ type: "text", text: "继续深入看一下 src 目录。" }] },
    }),
    assistant("a4", "u3", [{ type: "text", text: "src 目录里是插件的服务端与页面代码。" }], "end_turn", 8000),
  ].join("\n") + "\n";
}

await mkdir(join(homeDir, "projects", "Demo-Project"), { recursive: true });
await mkdir(join(homeDir, "projects", "Other-Project"), { recursive: true });
await mkdir(appDataDir, { recursive: true });
const transcriptFile = join(homeDir, "projects", "Demo-Project", `${sessionId}.jsonl`);
await writeFile(transcriptFile, transcriptLines());
const oldSessionId = "sess-smoke-old";
const oldTranscriptFile = join(homeDir, "projects", "Other-Project", `${oldSessionId}.jsonl`);
await writeFile(oldTranscriptFile, transcriptLines());
const oldTime = new Date(Date.UTC(2025, 11, 31, 22, 0, 0));
await utimes(oldTranscriptFile, oldTime, oldTime);

function pageScript(html) {
  const match = /<script>([\s\S]*?)<\/script>/i.exec(html);
  assert.ok(match, "The UI resource should contain an executable page script");
  return match[1];
}

const child = spawn(process.execPath, [serverPath], {
  stdio: ["pipe", "pipe", "inherit"],
  env: {
    ...process.env,
    QODER_TOKEN_STATUS_HOME: homeDir,
    QODER_TOKEN_STATUS_APPDATA: appDataDir,
    QODER_TOKEN_STATUS_PORT: String(httpPort),
  },
});
const lines = createInterface({ input: child.stdout });
const pending = new Map();
let id = 0;
lines.on("line", (line) => {
  const response = JSON.parse(line);
  const item = pending.get(response.id);
  if (item) {
    pending.delete(response.id);
    clearTimeout(item.timer);
    item.resolve(response);
  }
});
const call = (method, params = {}) =>
  new Promise((resolve, reject) => {
    const requestId = ++id;
    const timer = setTimeout(() => {
      pending.delete(requestId);
      reject(new Error(`Timeout: ${method}`));
    }, 5000);
    pending.set(requestId, { resolve, reject, timer });
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: requestId, method, params })}\n`);
  });

try {
  // --- MCP server, non-App host ---
  const init = await call("initialize", { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "smoke", version: "1" } });
  assert.equal(init.result.protocolVersion, "2025-11-25");
  child.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');

  const rawTools = (await call("tools/list")).result.tools;
  assert.ok(rawTools.every((tool) => !tool._meta["qoder/ui"]?.entrypoints), "entry tools are hidden from non-App hosts");
  assert.ok(rawTools.some((tool) => tool.name === "open_token_status"));
  assert.deepEqual(rawTools.find((tool) => tool.name === "token_status_snapshot")._meta.ui.visibility, ["app"]);
  assert.deepEqual(rawTools.find((tool) => tool.name === "token_status_sessions")._meta.ui.visibility, ["app"]);
  assert.deepEqual(rawTools.find((tool) => tool.name === "token_status_project")._meta.ui.visibility, ["app"]);

  const openTool = rawTools.find((tool) => tool.name === "open_token_status");
  const inline = (await call("resources/read", { uri: openTool._meta.ui.resourceUri })).result.contents[0];
  assert.equal(inline.mimeType, "text/html;profile=mcp-app");
  assert.deepEqual(inline._meta["qoder/ui"], { availableDisplayModes: ["inline", "fullscreen"], preferredDisplayMode: "inline" });
  assert.match(inline.text, /id="turns"/);
  assert.match(inline.text, /所有数据来源本地简易统计，仅供参考，如有错误，具体调用数据以服务提供方后台数据为准。/);

  const open = await call("tools/call", {
    name: "open_token_status",
    arguments: {},
    _meta: { "com.qoder/turnContext": { sessionId } },
  });
  const stats = open.result.structuredContent;
  assert.equal(stats.sessionId, sessionId);
  assert.equal(stats.cached, false, "first snapshot computes fresh metrics");
  assert.equal(stats.compactionCount, 0, "compaction count falls back to 0 without app database");
  assert.equal(stats.turns, 2, "two human prompts");
  assert.equal(stats.steps, 3, "three model responses");
  assert.ok(stats.tokPerSec > 0, "generation speed estimated from timestamps");
  assert.ok(stats.totalTokens > 0, "estimated total tokens");
  assert.equal(stats.totalTokensEstimated, true);
  assert.ok(stats.cacheHit > 0 && stats.cacheHit < 1, "cache hit estimated in (0, 1)");
  assert.equal(stats.contextWindow, 100000);
  assert.ok(stats.contextPercent > 0 && stats.contextPercent < 1, "context percent falls back to transcript estimate");
  assert.match(open.result.content[0].text, /2 轮 3 步/);

  const snap = await call("tools/call", { name: "token_status_snapshot", arguments: {} });
  assert.equal(snap.result.structuredContent.sessionId, sessionId, "snapshot reuses the last opened session");
  assert.equal(snap.result.structuredContent.cached, true, "unchanged snapshot reuses cached stats");

  const explicit = await call("tools/call", { name: "token_status_snapshot", arguments: { sessionId } });
  assert.equal(explicit.result.structuredContent.turns, 2);
  assert.equal(explicit.result.structuredContent.cached, true);

  // Local HTTP endpoint used by the main-window overlay
  const httpStats = await fetch(`http://127.0.0.1:${httpPort}/stats`);
  assert.equal(httpStats.status, 200);
  assert.equal(httpStats.headers.get("access-control-allow-origin"), null, "no CORS header on local stats endpoint");
  const httpBody = await httpStats.json();
  assert.equal(httpBody.sessionId, sessionId);
  assert.equal(httpBody.turns, 2);
  assert.equal(httpBody.steps, 3);
  assert.equal(httpBody.appearance, "dark", "appearance falls back to dark without app database");
  assert.equal((await fetch(`http://127.0.0.1:${httpPort}/missing`)).status, 404);
  assert.equal((await fetch(`http://127.0.0.1:${httpPort}/stats`, { method: "POST" })).status, 405);
  const byTitle = await fetch(`http://127.0.0.1:${httpPort}/stats?title=${encodeURIComponent("演示会话")}`);
  assert.equal(byTitle.status, 200);
  assert.equal((await byTitle.json()).sessionId, sessionId, "title lookup falls back to the latest active session without an app database");

  assert.equal((await call("tools/call", { name: "open_token_status", arguments: { unexpected: true } })).result.isError, true);
  assert.equal((await call("tools/call", { name: "token_status_snapshot", arguments: { sessionId: "../evil" } })).result.isError, true);
  assert.equal((await call("tools/call", { name: "unknown_tool", arguments: {} })).result.isError, true);
  assert.equal((await call("resources/read", { uri: "ui://unknown/main.html" })).error.code, -32602);
  assert.equal((await call("unknown/method")).error.code, -32601);

  // --- MCP App host: entrypoints appear, fullscreen resource matches ---
  await call("initialize", {
    protocolVersion: "2025-11-25",
    capabilities: { extensions: { "io.modelcontextprotocol/ui": { mimeTypes: ["text/html;profile=mcp-app"] } } },
    clientInfo: { name: "app-host", version: "1" },
  });
  const appTools = (await call("tools/list")).result.tools;
  assert.equal(appTools.find((tool) => tool.name === "open_token_status")._meta["qoder/ui"], undefined);
  for (const [name, type] of [["open_token_status_global", "global"], ["open_token_status_thread", "thread"]]) {
    const tool = appTools.find((item) => item.name === name);
    assert.deepEqual(tool._meta["qoder/ui"].entrypoints, [{ type }]);
    assert.deepEqual(tool._meta.ui.visibility, ["app"]);
    assert.ok(Array.isArray(tool.icons) && tool.icons.length >= 1, "entrypoint tool declares an icon");
    assert.ok(tool.icons[0].src.startsWith("data:image/png;base64,"), "icon is an embedded PNG data URL");
    assert.ok(tool.icons[0].src.length <= 65536, "icon data URL stays within the host limit");
    const result = await call("tools/call", { name, arguments: {} });
    assert.equal(result.result.structuredContent.sessionId, sessionId);
    assert.equal((await call("tools/call", { name, arguments: { extra: 1 } })).result.isError, true);
    const page = (await call("resources/read", { uri: tool._meta.ui.resourceUri })).result.contents[0];
    assert.equal(page.uri, tool._meta.ui.resourceUri);
    assert.equal(page.text, inline.text);
    assert.deepEqual(page._meta["qoder/ui"], { availableDisplayModes: ["inline", "fullscreen"], preferredDisplayMode: "fullscreen" });
  }

  // --- Local project session list (minute-level page data + idle snapshot cache) ---
  for (const bad of [{ limit: 0 }, { limit: 51 }, { limit: 1.5 }, { sessionId: "../evil" }, { extra: 1 }]) {
    const badList = await call("tools/call", { name: "token_status_sessions", arguments: bad });
    assert.equal(badList.result.isError, true, `invalid session list arguments rejected: ${JSON.stringify(bad)}`);
  }
  const list1 = await call("tools/call", { name: "token_status_sessions", arguments: { sessionId } });
  const data1 = list1.result.structuredContent;
  assert.equal(data1.sessions.length, 2, "lists local project sessions");
  assert.equal(data1.currentSessionId, sessionId);
  assert.match(list1.result.content[0].text, /2 个/);
  const first1 = data1.sessions[0];
  assert.equal(first1.sessionId, sessionId);
  assert.equal(first1.current, true);
  assert.equal(first1.active, true);
  assert.equal(first1.cached, false, "first read computes fresh metrics");
  assert.equal(first1.modelDisplay, "Demo-Model");
  assert.equal(first1.modelSwitched, false);
  assert.equal(first1.reasoningEffort, null);
  assert.equal(first1.project, "Demo-Project");
  assert.equal(first1.turns, 2);
  assert.equal(first1.steps, 3);
  assert.ok(first1.tokPerSec > 0);
  assert.ok(first1.totalTokens > 0);
  assert.match(first1.title, /^会话 sess-smo/);
  const old1 = data1.sessions[1];
  assert.equal(old1.sessionId, oldSessionId);
  assert.equal(old1.active, false, "old session is marked inactive");
  assert.equal(old1.cached, false);
  assert.equal(old1.project, "Other-Project");

  const limited = await call("tools/call", { name: "token_status_sessions", arguments: { limit: 1, sessionId } });
  assert.equal(limited.result.structuredContent.sessions.length, 1, "limit caps the session list");
  assert.equal(limited.result.structuredContent.sessions[0].cached, true, "unchanged session reuses cached snapshot");

  const list2 = await call("tools/call", { name: "token_status_sessions", arguments: { sessionId } });
  const data2 = list2.result.structuredContent;
  assert.equal(data2.sessions[0].cached, true, "unchanged active session reuses cached snapshot");
  assert.equal(data2.sessions[0].turns, 2);
  assert.equal(data2.sessions[1].cached, true, "inactive session reuses last active snapshot");
  assert.equal(data2.sessions[1].active, false);

  const t = (ms) => new Date(Date.UTC(2026, 0, 1, 0, 0, 0, ms)).toISOString();
  const extraLines = [
    JSON.stringify({ type: "runtime-config", contextWindow: 100000, model: "demo-model-v2", reasoningEffort: "high", timestamp: t(8500) }),
    JSON.stringify({
      type: "user",
      uuid: "u4",
      timestamp: t(9000),
      origin: { kind: "human" },
      requestSetId: "turn-3",
      message: { role: "user", content: [{ type: "text", text: "再看一下测试脚本。" }] },
    }),
    JSON.stringify({
      type: "assistant",
      uuid: "a5",
      parentUuid: "u4",
      timestamp: t(11000),
      message: { role: "assistant", content: [{ type: "text", text: "测试脚本已覆盖。" }], stop_reason: "end_turn" },
    }),
  ].join("\n");
  await writeFile(transcriptFile, transcriptLines() + extraLines + "\n");
  const list3 = await call("tools/call", { name: "token_status_sessions", arguments: { sessionId } });
  const data3 = list3.result.structuredContent;
  assert.equal(data3.sessions[0].cached, false, "changed active session is recomputed");
  assert.equal(data3.sessions[0].turns, 3);
  assert.equal(data3.sessions[0].active, true);
  assert.equal(data3.sessions[0].modelDisplay, "Demo-Model-V2");
  assert.equal(data3.sessions[0].reasoningEffort, "high");
  assert.equal(data3.sessions[0].modelSwitched, true, "model switch during task is detected");
  assert.equal(data3.sessions[1].modelSwitched, false);
  assert.equal(data3.sessions[1].cached, true, "idle session is not refreshed when another session changes");
  assert.equal(data3.sessions[1].active, false);

  const snapAfter = await call("tools/call", { name: "token_status_snapshot", arguments: { sessionId } });
  const snapAfterData = snapAfter.result.structuredContent;
  assert.equal(snapAfterData.cached, false, "changed session snapshot is recomputed");
  assert.equal(snapAfterData.turns, 3);
  const snapAgain = await call("tools/call", { name: "token_status_snapshot", arguments: { sessionId } });
  assert.equal(snapAgain.result.structuredContent.cached, true, "idle session snapshot reuses last active data");
  assert.equal(snapAgain.result.structuredContent.updatedAt, snapAfterData.updatedAt);
  assert.equal(snapAgain.result.structuredContent.turns, 3);

  // --- Project detail aggregate (click project on the page) ---
  for (const bad of [{}, { projectKey: "" }, { projectKey: 1 }, { projectKey: "x", extra: 1 }]) {
    const badProject = await call("tools/call", { name: "token_status_project", arguments: bad });
    assert.equal(badProject.result.isError, true, `invalid project arguments rejected: ${JSON.stringify(bad)}`);
  }
  const projectResult = await call("tools/call", { name: "token_status_project", arguments: { projectKey: "Demo-Project" } });
  const projectData = projectResult.result.structuredContent;
  assert.equal(projectData.projectKey, "Demo-Project");
  assert.equal(projectData.sessionCount, 1);
  assert.equal(projectData.turns, 3, "project turns aggregate");
  assert.equal(projectData.steps, 4, "project steps aggregate");
  assert.equal(projectData.totalTokens, data3.sessions[0].totalTokens);
  assert.equal(projectData.inputTokens + projectData.outputTokens, projectData.totalTokens, "input + output = total tokens");
  assert.ok(projectData.cachedTokens >= 0 && projectData.cachedTokens <= projectData.inputTokens);
  assert.ok(projectData.cacheHit >= 0 && projectData.cacheHit <= 1);
  assert.equal(projectData.compactionCount, 0, "project compactions aggregate");
  assert.ok(projectData.tokPerSecAvg > 0);
  assert.ok(projectData.tokPerSecMax >= projectData.tokPerSecMin && projectData.tokPerSecMin > 0);
  assert.match(projectResult.result.content[0].text, /Demo-Project/);
  const emptyProject = await call("tools/call", { name: "token_status_project", arguments: { projectKey: "No-Such-Project" } });
  assert.equal(emptyProject.result.structuredContent.sessionCount, 0);
  const otherProject = await call("tools/call", { name: "token_status_project", arguments: { projectKey: "Other-Project" } });
  const otherData = otherProject.result.structuredContent;
  assert.equal(otherData.sessionCount, 1, "project summary only includes that project's sessions");
  assert.equal(otherData.turns, 2);
  assert.notEqual(otherData.totalTokens, projectData.totalTokens, "different projects have independent totals");

  // --- Page script against a simulated host ---
  const nodes = new Map();
  const events = new Map();
  const timers = new Map();
  const intervals = new Map();
  const sent = [];
  let timerId = 0;
  const makeNode = (selector) => {
    const node = {
      textContent: "",
      dataset: {},
      style: {},
      title: "",
      hidden: selector === "#error",
      handlers: new Map(),
      addEventListener(name, fn) {
        this.handlers.set(name, fn);
      },
      removeEventListener(name) {
        this.handlers.delete(name);
      },
      getBoundingClientRect() {
        return { height: 36 };
      },
      innerHTML: "",
    };
    return node;
  };
  const node = (selector) => {
    if (!nodes.has(selector)) nodes.set(selector, makeNode(selector));
    return nodes.get(selector);
  };
  const parent = { postMessage: (message) => sent.push(message) };
  const window = {
    parent,
    addEventListener(name, fn) {
      events.set(name, fn);
    },
    removeEventListener(name) {
      events.delete(name);
    },
  };
  const document = {
    querySelector: node,
    documentElement: { dataset: {} },
    visibilityState: "visible",
    addEventListener() {},
  };
  const env = {
    window,
    document,
    setTimeout(fn) {
      const key = ++timerId;
      timers.set(key, fn);
      return key;
    },
    clearTimeout(key) {
      timers.delete(key);
    },
    setInterval(fn, ms) {
      const key = ++timerId;
      intervals.set(key, { fn, ms });
      return key;
    },
    clearInterval(key) {
      intervals.delete(key);
    },
  };
  vm.runInNewContext(pageScript(inline.text), env);
  const deliver = (data) => events.get("message")({ source: parent, data: { jsonrpc: "2.0", ...data } });
  const flush = () => new Promise((resolve) => setImmediate(resolve));
  const ringCircumference = 2 * Math.PI * 6.5;
  const sample = (overrides = {}) => ({
    content: [{ type: "text", text: "ok" }],
    structuredContent: {
      sessionId,
      title: "演示会话",
      turns: 2,
      steps: 265,
      tokPerSec: 56.4,
      totalTokens: 46300000,
      totalTokensEstimated: false,
      cacheHit: 0.99,
      contextPercent: 0.25,
      contextTokens: 250000,
      contextWindow: 1000000,
      updatedAt: "2026-01-01T00:00:00.000Z",
      ...overrides,
    },
  });

  const handshake = sent.find((message) => message.method === "ui/initialize");
  assert.ok(handshake, "page sends ui/initialize");
  assert.equal(handshake.params.protocolVersion, "2026-01-26");
  deliver({
    id: handshake.id,
    result: { protocolVersion: "2026-01-26", hostCapabilities: { serverTools: {} }, hostContext: { theme: "light", displayMode: "inline" } },
  });
  await flush();
  assert.ok(sent.some((message) => message.method === "ui/notifications/initialized"));

  const firstPoll = sent.filter((message) => message.method === "tools/call").at(-1);
  assert.ok(firstPoll, "page polls immediately after initialization");
  assert.equal(firstPoll.params.name, "token_status_snapshot");
  assert.equal(JSON.stringify(firstPoll.params.arguments), "{}");
  deliver({ id: firstPoll.id, result: sample() });
  await flush();

  assert.equal(node("#turns").textContent, "2");
  assert.equal(node("#steps").textContent, "265");
  assert.equal(node("#speed").textContent, "56");
  assert.equal(node("#total").textContent, "46.3M");
  assert.equal(node("#cache").textContent, "99%");
  assert.equal(node("#ctx").textContent, "25%");
  assert.equal(node("#ctx-seg").dataset.level, "ok");
  assert.equal(Number(node("#ring-fill").style.strokeDasharray), ringCircumference);
  assert.ok(Math.abs(Number(node("#ring-fill").style.strokeDashoffset) - ringCircumference * 0.75) < 1e-6);
  assert.equal(node("#error").hidden, true);
  assert.match(node("#meta").textContent, /演示会话/);
  assert.ok(sent.some((message) => message.method === "ui/notifications/size-changed" && message.params.height === 36));
  assert.equal(intervals.size, 1, "polling interval registered");

  const intervalEntry = [...intervals.values()][0];
  assert.equal(intervalEntry.ms, 60000, "page polls once per minute");
  intervalEntry.fn();
  const secondPoll = sent.filter((message) => message.method === "tools/call").at(-1);
  assert.notEqual(secondPoll.id, firstPoll.id);
  assert.equal(JSON.stringify(secondPoll.params.arguments), JSON.stringify({ sessionId }));
  deliver({ id: secondPoll.id, result: sample({ contextPercent: 0.96, contextTokens: 960000, contextWindow: 1000000 }) });
  await flush();
  assert.equal(node("#ctx").textContent, "96%");
  assert.equal(node("#ctx-seg").dataset.level, "danger");
  assert.ok(Math.abs(Number(node("#ring-fill").style.strokeDashoffset) - ringCircumference * 0.04) < 1e-6);

  deliver({ method: "ui/notifications/tool-result", params: { isError: true, content: [{ type: "text", text: "读取失败" }] } });
  await flush();
  assert.equal(node("#error").hidden, false);
  assert.match(node("#error").textContent, /读取失败/);

  deliver({ method: "ui/notifications/host-context-changed", params: { theme: "dark", displayMode: "fullscreen" } });
  assert.equal(document.documentElement.dataset.theme, "dark");
  assert.equal(node("#root").dataset.mode, "fullscreen");
  deliver({ method: "ui/notifications/host-context-changed", params: { theme: "light", displayMode: "inline" } });
  assert.equal(node("#root").dataset.mode, "inline");
  assert.equal(node("#turns").textContent, "2", "state survives context changes");

  // Fullscreen view: local project session list, cached idle sessions, HTML escaping.
  deliver({ method: "ui/notifications/host-context-changed", params: { theme: "dark", displayMode: "fullscreen" } });
  assert.equal(node("#root").dataset.mode, "fullscreen");
  document.visibilityState = "hidden";
  const callsWhileHidden = sent.filter((message) => message.method === "tools/call").length;
  intervalEntry.fn();
  await flush();
  assert.equal(sent.filter((message) => message.method === "tools/call").length, callsWhileHidden, "hidden page skips polling");
  document.visibilityState = "visible";
  intervalEntry.fn();
  await flush();
  const listPoll = sent.filter((message) => message.method === "tools/call").at(-1);
  assert.notEqual(listPoll.id, secondPoll.id);
  assert.equal(listPoll.params.name, "token_status_sessions");
  assert.equal(JSON.stringify(listPoll.params.arguments), JSON.stringify({ sessionId }));
  const listSample = {
    appearance: "dark",
    currentSessionId: sessionId,
    generatedAt: "2026-01-01T00:05:00.000Z",
    activeWindowMinutes: 10,
    sessions: [
      {
        sessionId,
        title: "演示会话",
        project: "Demo-Project",
        projectPath: "D:\\Demo\\Project",
        updatedAt: "2026-01-01T00:00:00.000Z",
        turns: 2,
        steps: 265,
        tokPerSec: 56.4,
        totalTokens: 46300000,
        inputTokens: 46000000,
        outputTokens: 300000,
        cachedTokens: 45540000,
        stepSpeedMin: 12.5,
        stepSpeedMax: 88.2,
        compactionCount: 0,
        totalTokensEstimated: false,
        cacheHit: 0.99,
        contextPercent: 0.25,
        contextTokens: 250000,
        contextWindow: 1000000,
        modelDisplay: "DeepSeek-V4.1-Flash-1214",
        reasoningEffort: "high",
        modelSwitched: true,
        current: true,
        active: true,
        cached: true,
      },
      {
        sessionId: "sess-old",
        title: "旧会话 <b>",
        project: "Other-Project",
        projectPath: "D:\\Demo\\Other",
        updatedAt: "2025-12-31T22:00:00.000Z",
        turns: 1,
        steps: 2,
        tokPerSec: 20,
        totalTokens: 1200,
        inputTokens: 1000,
        outputTokens: 200,
        cachedTokens: 500,
        stepSpeedMin: 10,
        stepSpeedMax: 30,
        compactionCount: 1,
        totalTokensEstimated: true,
        cacheHit: 0.5,
        contextPercent: 0.82,
        contextTokens: 82000,
        contextWindow: 100000,
        modelDisplay: "DeepSeek-Flash",
        reasoningEffort: "low",
        modelSwitched: false,
        current: false,
        active: false,
        cached: true,
      },
    ],
  };
  deliver({ id: listPoll.id, result: { content: [{ type: "text", text: "ok" }], structuredContent: listSample } });
  await flush();
  assert.equal(node("#error").hidden, true);
  assert.match(node("#panel-updated").textContent, /更新于 \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/);
  const listHtml = node("#sessions").innerHTML;
  assert.ok(!listHtml.includes("current-card"), "top current-session card is removed");
  assert.match(listHtml, /Demo-Project/);
  assert.match(listHtml, /Other-Project/);
  assert.match(listHtml, /1 个会话/);
  assert.match(listHtml, /当前/);
  assert.match(listHtml, /未活跃/);
  assert.match(listHtml, /最近活跃 \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/, "activity times use unified wording with date and local time");
  assert.match(listHtml, /model-seg[\s\S]*DeepSeek-V4\.1-Flash-1214[\s\S]*高/);
  assert.match(listHtml, /任务过程中曾切换过模型/);
  assert.ok(!listHtml.includes("⚡"), "no lightning icon in model label");
  assert.ok(!listHtml.includes("上次活跃") && !listHtml.includes("最近活动"), "activity wording is unified");
  assert.match(listHtml, /旧会话 &lt;b&gt;/);
  assert.ok(!listHtml.includes("<b>"), "session titles are escaped");
  assert.equal(node("#panel-empty").hidden, true);

  // Clicking a project header expands its detailed aggregate cards.
  const clickHandler = node("#sessions").handlers.get("click");
  assert.ok(clickHandler, "session list handles project clicks");
  clickHandler({ target: { closest: () => ({ dataset: { projectKey: "D:\\Demo\\Project" } }) } });
  await flush();
  const projectPoll = sent.filter((message) => message.method === "tools/call").at(-1);
  assert.notEqual(projectPoll.id, listPoll.id);
  assert.equal(projectPoll.params.name, "token_status_project");
  assert.equal(JSON.stringify(projectPoll.params.arguments), JSON.stringify({ projectKey: "D:\\Demo\\Project" }));
  const projectSample = {
    projectKey: "D:\\Demo\\Project",
    project: "Demo-Project",
    projectPath: "D:\\Demo\\Project",
    generatedAt: "2026-01-01T00:05:30.000Z",
    sessionCount: 2,
    turns: 3,
    steps: 267,
    totalTokens: 46301200,
    inputTokens: 46000000,
    outputTokens: 301200,
    cachedTokens: 45540000,
    cacheHit: 0.99,
    compactionCount: 2,
    tokPerSecAvg: 56.4,
    tokPerSecMax: 88.2,
    tokPerSecMin: 12.5,
    totalTokensEstimated: false,
  };
  deliver({ id: projectPoll.id, result: { content: [{ type: "text", text: "ok" }], structuredContent: projectSample } });
  await flush();
  const detailHtml = node("#sessions").innerHTML;
  assert.match(detailHtml, /project-detail/);
  assert.match(detailHtml, /Token 合计 · 全部/);
  assert.match(detailHtml, /总缓存 45\.5M/);
  assert.match(detailHtml, /输出 Token/);
  assert.match(detailHtml, /模型生成的输出 token/);
  assert.ok(!detailHtml.includes("输出缓存"), "output cache text removed");
  assert.match(detailHtml, /输入 Token/);
  assert.match(detailHtml, /输入缓存 45\.5M/);
  assert.match(detailHtml, /请求总次数/);
  assert.match(detailHtml, /请求总步数/);
  assert.match(detailHtml, /上下文压缩次数/);
  assert.match(detailHtml, /会话上下文被压缩\/摘要的次数/);
  assert.match(detailHtml, /k-compact[\s\S]*2/);
  assert.match(detailHtml, /267/);
  assert.match(detailHtml, /平均 tok\/s/);
  assert.match(detailHtml, /最大 tok\/s/);
  assert.match(detailHtml, /最小 tok\/s/);
  assert.match(detailHtml, /本项目共 2 个本地会话/);

  // Clicking a session card expands that session's own detailed totals inline.
  clickHandler({
    target: {
      closest: (selector) => (selector === "[data-session-key]" ? { dataset: { sessionKey: "sess-old" } } : null),
    },
  });
  await flush();
  const sessionDetailHtml = node("#sessions").innerHTML;
  assert.match(sessionDetailHtml, /session-detail/);
  assert.match(sessionDetailHtml, /本次会话汇总/);
  assert.match(sessionDetailHtml, /session-detail[\s\S]*1\.2K/, "session detail shows that session's own total tokens");
  assert.match(sessionDetailHtml, /session-detail[\s\S]*模型生成的输出 token/);
  assert.ok(!sessionDetailHtml.includes("输出缓存"), "session detail omits output cache text");
  assert.match(sessionDetailHtml, /session-detail[\s\S]*最小 tok\/s/);

  // English UI follows host locale and re-renders the list and open details.
  deliver({ method: "ui/notifications/host-context-changed", params: { theme: "light", displayMode: "fullscreen", locale: "en-US" } });
  assert.equal(document.documentElement.lang, "en");
  assert.equal(document.title, "Token Status Bar");
  assert.equal(node("#panel-title").textContent, "Token Status Bar");
  assert.match(node("#panel-disclaimer").textContent, /All data comes from simple local estimation/);
  const enHtml = node("#sessions").innerHTML;
  assert.match(enHtml, /Total Tokens · All/);
  assert.match(enHtml, /Context Compactions/);
  assert.match(enHtml, /Last active \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/);
  assert.match(enHtml, /Current/);
  assert.match(enHtml, /Idle/);
  assert.match(enHtml, /This session summary/);
  assert.match(enHtml, /This project: 2 local sessions/);
  assert.match(enHtml, /DeepSeek-V4\.1-Flash-1214[\s\S]*High/);
  assert.match(enHtml, /Model switched during this task/);
  assert.ok(!enHtml.includes("上下文压缩次数") && !enHtml.includes("请求总次数") && !enHtml.includes("最近活跃"), "English labels replace Chinese UI text");
  deliver({ method: "ui/notifications/host-context-changed", params: { theme: "light", displayMode: "inline", locale: "zh-CN" } });
  assert.equal(node("#root").dataset.mode, "inline");
  assert.equal(node("#panel-title").textContent, "Token 状态栏");

  deliver({ id: "close", method: "ui/resource-teardown" });
  await flush();
  assert.equal(intervals.size, 0, "polling stopped on teardown");
  assert.equal(timers.size, 0, "pending timers cleared on teardown");
  assert.equal(events.size, 0, "window listeners removed on teardown");

  console.log(
    "Passed: MCP tools/resources, argument validation, transcript metrics fixture, local project session list and idle snapshot cache, project detail aggregate, entrypoints, page handshake, initial render, minute-level polling refresh, fullscreen session list and project detail expansion, error state, theme/fullscreen handling, and teardown cleanup.",
  );
} finally {
  for (const item of pending.values()) clearTimeout(item.timer);
  lines.close();
  child.stdin.end();
  child.kill();
  await rm(fixtureRoot, { recursive: true, force: true });
}
