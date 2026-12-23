// Page side of the Token status bar. Speaks the MCP Apps JSON-RPC bridge with
// the Qoder host. Inline mode shows the current session's compact status bar;
// fullscreen mode lists local project sessions and refreshes once a minute.
const REFRESH_MS = 60000;
const RING_RADIUS = 6.5;
const RING_CIRCUMFERENCE = 2 * Math.PI * RING_RADIUS;

const ICON_GAUGE =
  '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m12 14 4-4"/><path d="M3.34 19a10 10 0 1 1 17.32 0"/></svg>';
const ICON_DB =
  '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><ellipse cx="12" cy="5" rx="9" ry="3"/><path d="M3 5v14a9 3 0 0 0 18 0V5"/><path d="M3 12a9 3 0 0 0 18 0"/></svg>';
const ICON_FOLDER =
  '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>';
const ICON_CHEVRON =
  '<svg class="chevron" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg>';

const root = document.querySelector("#root");
const els = {
  turns: document.querySelector("#turns"),
  steps: document.querySelector("#steps"),
  speed: document.querySelector("#speed"),
  total: document.querySelector("#total"),
  cache: document.querySelector("#cache"),
  ctx: document.querySelector("#ctx"),
  ring: document.querySelector("#ring-fill"),
  speedSeg: document.querySelector("#speed-seg"),
  totalSeg: document.querySelector("#total-seg"),
  ctxSeg: document.querySelector("#ctx-seg"),
  meta: document.querySelector("#meta"),
  bar: document.querySelector("#bar"),
  panel: document.querySelector("#panel"),
  panelTitle: document.querySelector("#panel-title"),
  panelSub: document.querySelector("#panel-sub"),
  panelDisclaimer: document.querySelector("#panel-disclaimer"),
  panelLoading: document.querySelector("#panel-loading"),
  panelUpdated: document.querySelector("#panel-updated"),
  sessions: document.querySelector("#sessions"),
  panelEmpty: document.querySelector("#panel-empty"),
  lblTurns: document.querySelector("#lbl-turns"),
  lblSteps: document.querySelector("#lbl-steps"),
  lblCache: document.querySelector("#lbl-cache"),
  error: document.querySelector("#error"),
};

let sequence = 0;
const pending = new Map();
let ready = false;
let closed = false;
let context = {};
let lang = "zh";
let sessionId = null;
let pollTimer = null;
let pollBusy = false;
let lastHeight = 0;
let lastListPayload = null;
let lastSingleStats = null;
const openProjects = new Set();
const openSessions = new Set();
const projectDetails = new Map();
const projectLoading = new Set();

const send = (message) => window.parent.postMessage({ jsonrpc: "2.0", ...message }, "*");
const T = (zh, en) => (lang === "zh" ? zh : en);

function clamp01(value) {
  return Math.min(1, Math.max(0, value));
}

function escapeHtml(value) {
  return String(value == null ? "" : value).replace(/[&<>"']/g, (ch) => {
    if (ch === "&") return "&amp;";
    if (ch === "<") return "&lt;";
    if (ch === ">") return "&gt;";
    if (ch === '"') return "&quot;";
    return "&#39;";
  });
}

function fmtTokens(n) {
  n = Math.max(0, Number(n) || 0);
  if (n >= 1e9) return `${(n / 1e9).toFixed(1)}B`;
  if (n >= 1e6) return `${(n / 1e6).toFixed(1)}M`;
  if (n >= 1e5) return `${Math.round(n / 1e3)}K`;
  if (n >= 1e3) return `${(n / 1e3).toFixed(1)}K`;
  return String(Math.round(n));
}

function pad2(value) {
  return String(value).padStart(2, "0");
}

// 使用系统本地时区输出“年-月-日 时:分:秒”。
function formatDateTime(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "";
  return (
    `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ` +
    `${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`
  );
}

function sessionTimeText(session) {
  const text = formatDateTime(session?.updatedAt);
  return text ? `${T("最近活跃", "Last active")} ${text}` : "";
}

function updateStaticTexts() {
  document.documentElement.lang = lang === "zh" ? "zh-CN" : "en";
  document.title = T("Token 状态栏", "Token Status Bar");
  els.panelTitle.textContent = T("Token 状态栏", "Token Status Bar");
  els.panelSub.textContent = T(
    "本地项目会话 · 每分钟自动刷新 · 静止会话复用上次活跃数据",
    "Local project sessions · Refreshes every minute · Idle sessions reuse last active data",
  );
  els.panelDisclaimer.textContent = T(
    "所有数据来源本地简易统计，仅供参考，如有错误，具体调用数据以服务提供方后台数据为准。",
    "All data comes from simple local estimation and is for reference only. If there are discrepancies, refer to the service provider's backend data.",
  );
  els.panelLoading.textContent = T("正在读取本地项目会话…", "Loading local project sessions…");
  els.panelEmpty.textContent = T("暂无本地项目会话数据", "No local project session data");
  els.lblTurns.textContent = T("轮", "turns");
  els.lblSteps.textContent = T("步", "steps");
  els.lblCache.textContent = T("缓存命中", "cache hit");
  els.speedSeg.title = T("轮数与步数 · 输出速度", "Turns & steps · output speed");
  els.totalSeg.title = T("累计 token 与缓存命中率", "Total tokens & cache hit rate");
  els.ctxSeg.title = T("上下文占用", "Context usage");
  els.bar.setAttribute?.("aria-label", T("当前会话 Token 状态", "Current session token status"));
  els.panel.setAttribute?.("aria-label", T("本地项目会话 Token 状态", "Local project session token status"));
}

function normalizeStats(stats) {
  const turns = Math.max(0, Math.round(Number(stats?.turns) || 0));
  const steps = Math.max(0, Math.round(Number(stats?.steps) || 0));
  const totalTokens = Math.max(0, Number(stats?.totalTokens) || 0);
  const speedTxt = Number(stats?.tokPerSec) > 0 ? String(Math.round(Number(stats.tokPerSec))) : "—";
  const cacheTxt = steps > 0 ? `${Math.round(clamp01(Number(stats?.cacheHit) || 0) * 100)}%` : "—";
  const rawCtx = stats?.contextPercent;
  const ctxPct = typeof rawCtx === "number" && Number.isFinite(rawCtx) ? clamp01(rawCtx) : null;
  const ctxTxt = ctxPct === null ? "—" : `${Math.round(ctxPct * 100)}%`;
  return { turns, steps, totalTokens, speedTxt, cacheTxt, ctxPct, ctxTxt };
}

function ringSvg(ctxPct) {
  const pct = ctxPct === null ? 0 : ctxPct;
  const level = ctxPct === null ? "ok" : pct >= 0.95 ? "danger" : pct >= 0.8 ? "warn" : "ok";
  const offset = RING_CIRCUMFERENCE * (1 - pct);
  return {
    level,
    html:
      `<svg class="ring" width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">` +
      `<circle class="track" cx="8" cy="8" r="${RING_RADIUS}"/>` +
      `<circle class="fill" cx="8" cy="8" r="${RING_RADIUS}" style="stroke-dasharray:${RING_CIRCUMFERENCE};stroke-dashoffset:${offset}"/>` +
      `</svg>`,
  };
}

function effortLabel(key) {
  if (!key) return "";
  const maps = {
    zh: { high: "高", max: "最大", xhigh: "超高", medium: "中", low: "低", minimal: "最小", none: "无", off: "关闭", on: "开启" },
    en: { high: "High", max: "Max", xhigh: "Extra High", medium: "Medium", low: "Low", minimal: "Minimal", none: "None", off: "Off", on: "On" },
  };
  const active = maps[lang] || maps.zh;
  const raw = String(key).trim();
  return active[raw.toLowerCase()] || raw;
}

function modelSegmentHTML(stats) {
  const name = typeof stats?.modelDisplay === "string" ? stats.modelDisplay.trim() : "";
  if (!name) return "";
  const effort = effortLabel(stats.reasoningEffort);
  const switched = Boolean(stats.modelSwitched);
  const switchedText = T("任务过程中曾切换过模型", "Model switched during this task");
  const title = T(
    `当前模型：${name}${effort ? ` · 思考强度：${effort}` : ""}${switched ? `（${switchedText}）` : ""}`,
    `Current model: ${name}${effort ? ` · Thinking effort: ${effort}` : ""}${switched ? ` (${switchedText})` : ""}`,
  );
  return (
    `<span class="seg model-seg" title="${escapeHtml(title)}">` +
    `<span class="model-name">${escapeHtml(name)}</span>` +
    (effort ? `<span class="model-effort">${escapeHtml(effort)}</span>` : "") +
    (switched ? `<span class="model-switched">${escapeHtml(switchedText)}</span>` : "") +
    `</span>`
  );
}

function barHTML(stats) {
  const n = normalizeStats(stats);
  const ring = ringSvg(n.ctxPct);
  const first = T(
    `${n.turns} 轮 ${n.steps} 步 · ${n.speedTxt} tok/s`,
    `${n.turns} turns ${n.steps} steps · ${n.speedTxt} tok/s`,
  );
  const second = T(
    `${fmtTokens(n.totalTokens)} tok · 缓存命中 ${n.cacheTxt}`,
    `${fmtTokens(n.totalTokens)} tok · cache hit ${n.cacheTxt}`,
  );
  return (
    `<div class="bar" role="group" aria-label="${escapeHtml(T("Token 状态", "Token status"))}">` +
    `<span class="seg" data-level="ok">${ICON_GAUGE}<span>${escapeHtml(first)}</span></span>` +
    `<span class="seg">${ICON_DB}<span>${escapeHtml(second)}</span></span>` +
    `<span class="seg" data-level="${ring.level}">${ring.html}<span>${n.ctxTxt}</span></span>` +
    modelSegmentHTML(stats) +
    `</div>`
  );
}

function firstText(result) {
  return typeof result?.content?.[0]?.text === "string" ? result.content[0].text : "";
}

function request(method, params) {
  if (closed || pending.size >= 8) return Promise.reject(new Error(T("页面不可用，请重新打开插件。", "Page unavailable. Please reopen the plugin.")));
  const id = `token-status-${++sequence}`;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(T("宿主未响应，稍后自动重试。", "Host is not responding; retrying automatically.")));
    }, 15000);
    pending.set(id, { resolve, reject, timer });
    try {
      send({ id, method, params });
    } catch {
      clearTimeout(timer);
      pending.delete(id);
      reject(new Error(T("无法连接宿主，请重新打开插件。", "Cannot reach the host. Please reopen the plugin.")));
    }
  });
}

function size() {
  if (closed || context.displayMode !== "inline") return;
  const height = Math.ceil(root.getBoundingClientRect().height);
  if (height > 0 && height !== lastHeight) {
    lastHeight = height;
    send({ method: "ui/notifications/size-changed", params: { height } });
  }
}

function showError(text) {
  els.error.textContent = text;
  els.error.hidden = false;
  size();
}

function clearError() {
  els.error.hidden = true;
  els.error.textContent = "";
}

function renderSingle(stats) {
  if (typeof stats.sessionId === "string" && stats.sessionId) sessionId = stats.sessionId;
  lastSingleStats = stats;
  const n = normalizeStats(stats);

  els.turns.textContent = String(n.turns);
  els.steps.textContent = String(n.steps);
  els.speed.textContent = n.speedTxt;
  els.total.textContent = fmtTokens(n.totalTokens);
  els.cache.textContent = n.cacheTxt;
  els.ctx.textContent = n.ctxTxt;

  const pct = n.ctxPct === null ? 0 : n.ctxPct;
  els.ring.style.strokeDasharray = String(RING_CIRCUMFERENCE);
  els.ring.style.strokeDashoffset = String(RING_CIRCUMFERENCE * (1 - pct));
  els.ctxSeg.dataset.level = pct >= 0.95 ? "danger" : pct >= 0.8 ? "warn" : "ok";

  els.speedSeg.title = T(
    `本会话 ${n.turns} 轮 · ${n.steps} 步；输出速度约 ${n.speedTxt} tok/s（本地估算）`,
    `This session: ${n.turns} turns · ${n.steps} steps; output speed ≈ ${n.speedTxt} tok/s (local estimate)`,
  );
  els.totalSeg.title = T(
    `累计 ${fmtTokens(n.totalTokens)} tokens${stats.totalTokensEstimated ? "（进行中轮次为本地估算）" : ""}；缓存命中率 ${n.cacheTxt}`,
    `Total ${fmtTokens(n.totalTokens)} tokens${stats.totalTokensEstimated ? " (current turn estimated locally)" : ""}; cache hit rate ${n.cacheTxt}`,
  );
  const ctxDetail = stats.contextWindow
    ? T(
        `（约 ${fmtTokens(stats.contextTokens || 0)} / ${fmtTokens(stats.contextWindow)}）`,
        ` (approx. ${fmtTokens(stats.contextTokens || 0)} / ${fmtTokens(stats.contextWindow)})`,
      )
    : "";
  els.ctxSeg.title = T(`上下文占用 ${n.ctxTxt}${ctxDetail}`, `Context usage ${n.ctxTxt}${ctxDetail}`);

  const label =
    stats.title ||
    (sessionId
      ? T(`会话 ${String(sessionId).slice(0, 8)}`, `Session ${String(sessionId).slice(0, 8)}`)
      : T("当前会话", "Current session"));
  const clock = formatDateTime(stats.updatedAt);
  els.meta.textContent = clock ? `${label} · ${T("更新于", "Updated")} ${clock}` : label;
  size();
}

function projectKeyOf(item) {
  return item.projectKey || item.projectPath || item.project || T("本地项目", "Local project");
}

function statCardsHTML(detail) {
  const rate = Math.round(clamp01(Number(detail.cacheHit) || 0) * 100);
  const cachedTxt = fmtTokens(detail.cachedTokens);
  const speedTxt = (value) => (Number(value) > 0 ? String(Math.round(Number(value))) : "—");
  const card = (kind, label, value, unit, sub) =>
    `<div class="stat-card k-${kind}"><div class="stat-label">${escapeHtml(label)}</div>` +
    `<div class="stat-value">${escapeHtml(value)}${unit ? `<span class="unit">${escapeHtml(unit)}</span>` : ""}</div>` +
    `<div class="stat-sub">${escapeHtml(sub)}</div></div>`;
  const turns = String(Math.max(0, Math.round(Number(detail.turns) || 0)));
  const steps = String(Math.max(0, Math.round(Number(detail.steps) || 0)));
  const compactions = String(Math.max(0, Math.round(Number(detail.compactionCount) || 0)));
  const cards = [
    card(
      "total",
      T("Token 合计 · 全部", "Total Tokens · All"),
      fmtTokens(detail.totalTokens),
      "",
      T(`总缓存 ${cachedTxt} · 命中 ${rate}%`, `Total cache ${cachedTxt} · Hit ${rate}%`),
    ),
    card(
      "output",
      T("输出 Token", "Output Tokens"),
      fmtTokens(detail.outputTokens),
      "",
      T("模型生成的输出 token", "Tokens generated by the model"),
    ),
    card(
      "input",
      T("输入 Token", "Input Tokens"),
      fmtTokens(detail.inputTokens),
      "",
      T(`输入缓存 ${cachedTxt} · 命中 ${rate}%`, `Input cache ${cachedTxt} · Hit ${rate}%`),
    ),
    card("requests", T("请求总次数", "Total Prompts"), turns, T("次", ""), T("用户提问轮次", "User prompt turns")),
    card("requests", T("请求总步数", "Total Steps"), steps, T("步", ""), T("模型调用步数", "Model call steps")),
    card(
      "compact",
      T("上下文压缩次数", "Context Compactions"),
      compactions,
      T("次", ""),
      T("会话上下文被压缩/摘要的次数", "Times session context was compacted"),
    ),
    card(
      "speed",
      T("平均 tok/s", "Avg tok/s"),
      speedTxt(detail.tokPerSecAvg),
      "tok/s",
      T("输出 token ÷ 生成耗时", "Output tokens ÷ generation time"),
    ),
    card(
      "speed",
      T("最大 tok/s", "Max tok/s"),
      speedTxt(detail.tokPerSecMax),
      "tok/s",
      T("单步最高速度", "Highest per-step speed"),
    ),
    card(
      "speed",
      T("最小 tok/s", "Min tok/s"),
      speedTxt(detail.tokPerSecMin),
      "tok/s",
      T("单步最低速度（>0）", "Lowest per-step speed (>0)"),
    ),
  ];
  return `<div class="detail-grid">${cards.join("")}</div>`;
}

function projectDetailHTML(projectKey) {
  const detail = projectDetails.get(projectKey);
  if (!detail) {
    return `<div class="detail-note">${escapeHtml(
      projectLoading.has(projectKey) ? T("正在汇总项目数据…", "Summarizing project data…") : T("点击项目查看汇总", "Click the project to view its summary"),
    )}</div>`;
  }
  if (!detail.sessionCount) {
    return `<div class="detail-note">${escapeHtml(T("该项目暂无可汇总的本地会话数据。", "No local sessions to summarize for this project."))}</div>`;
  }
  const clock = formatDateTime(detail.generatedAt);
  const count = Math.max(0, Math.round(Number(detail.sessionCount) || 0));
  const foot = T(
    `本项目共 ${count} 个本地会话`,
    `This project: ${count} local ${count === 1 ? "session" : "sessions"}`,
  );
  return (
    statCardsHTML(detail) +
    `<div class="detail-foot">${escapeHtml(foot)}${clock ? ` · ${escapeHtml(T("汇总于", "Summarized at"))} ${escapeHtml(clock)}` : ""}</div>`
  );
}

function sessionDetailHTML(item) {
  const detail = {
    totalTokens: item.totalTokens,
    outputTokens: item.outputTokens,
    inputTokens: item.inputTokens,
    cachedTokens: item.cachedTokens,
    cacheHit: item.cacheHit,
    turns: item.turns,
    steps: item.steps,
    compactionCount: item.compactionCount,
    tokPerSecAvg: item.tokPerSec,
    tokPerSecMax: item.stepSpeedMax,
    tokPerSecMin: item.stepSpeedMin,
  };
  const time = sessionTimeText(item);
  return (
    statCardsHTML(detail) +
    `<div class="detail-foot">${escapeHtml(T("本次会话汇总", "This session summary"))}${time ? ` · ${escapeHtml(time)}` : ""}</div>`
  );
}

function renderList() {
  const payload = lastListPayload;
  if (!payload) return;
  const sessions = payload.sessions;

  if (!sessions.length) {
    els.sessions.innerHTML = "";
    els.panelEmpty.hidden = false;
    return;
  }
  els.panelEmpty.hidden = true;

  const groups = new Map();
  for (const item of sessions) {
    const key = projectKeyOf(item);
    if (!groups.has(key)) {
      groups.set(key, {
        key,
        name: item.project || T("本地项目", "Local project"),
        path: item.projectPath || "",
        items: [],
      });
    }
    groups.get(key).items.push(item);
  }

  let html = "";
  for (const group of groups.values()) {
    const isOpen = openProjects.has(group.key);
    html += `<section class="group${isOpen ? " open" : ""}">`;
    html +=
      `<div class="group-head" role="button" tabindex="0" data-project-key="${escapeHtml(group.key)}" ` +
      `aria-expanded="${isOpen ? "true" : "false"}" title="${escapeHtml(T("点击展开/收起项目汇总", "Click to expand/collapse project summary"))}">` +
      `${ICON_CHEVRON}${ICON_FOLDER}<span class="group-name">${escapeHtml(group.name)}</span>`;
    if (group.path) html += `<span class="group-path">${escapeHtml(group.path)}</span>`;
    const countLabel = T(`${group.items.length} 个会话`, `${group.items.length} ${group.items.length === 1 ? "session" : "sessions"}`);
    html += `<span class="group-count">${escapeHtml(countLabel)}</span></div>`;
    if (isOpen) html += `<div class="project-detail">${projectDetailHTML(group.key)}</div>`;
    for (const item of group.items) {
      const title = item.title || T(`会话 ${String(item.sessionId || "").slice(0, 8)}`, `Session ${String(item.sessionId || "").slice(0, 8)}`);
      const badge = item.current
        ? `<span class="badge current">${escapeHtml(T("当前", "Current"))}</span>`
        : item.active
          ? `<span class="badge active">${escapeHtml(T("活跃中", "Active"))}</span>`
          : `<span class="badge idle">${escapeHtml(T("未活跃", "Idle"))}</span>`;
      const time = sessionTimeText(item);
      const sessionKey = String(item.sessionId || "");
      const sessionOpen = sessionKey && openSessions.has(sessionKey);
      html +=
        `<article class="session${item.current ? " current" : ""}${sessionOpen ? " open" : ""}" ` +
        `role="button" tabindex="0" data-session-key="${escapeHtml(sessionKey)}" ` +
        `aria-expanded="${sessionOpen ? "true" : "false"}" title="${escapeHtml(T("点击查看该会话汇总", "Click to view this session summary"))}">`;
      html += `<div class="session-top"><span class="session-title">${escapeHtml(title)}</span>${badge}`;
      if (time) html += `<span class="session-time">${escapeHtml(time)}</span>`;
      html += `</div>${barHTML(item)}</article>`;
      if (sessionOpen) html += `<div class="project-detail session-detail">${sessionDetailHTML(item)}</div>`;
    }
    html += `</section>`;
  }
  els.sessions.innerHTML = html;
  size();
}

function renderSessions(payload) {
  if (typeof payload.currentSessionId === "string" && payload.currentSessionId) sessionId = payload.currentSessionId;
  const sessions = (Array.isArray(payload.sessions) ? payload.sessions : []).filter((item) => item && typeof item === "object");
  const generated = formatDateTime(payload.generatedAt);
  els.panelUpdated.textContent = generated ? `${T("更新于", "Updated")} ${generated}` : "";
  lastListPayload = {
    sessions,
    currentSessionId: typeof payload.currentSessionId === "string" ? payload.currentSessionId : null,
  };
  renderList();
  for (const key of openProjects) void loadProjectDetail(key, true);
}

async function loadProjectDetail(projectKey, silent) {
  if (closed || !projectKey || projectLoading.has(projectKey)) return;
  projectLoading.add(projectKey);
  if (!silent || !projectDetails.has(projectKey)) renderList();
  try {
    const result = await request("tools/call", { name: "token_status_project", arguments: { projectKey } });
    if (closed) return;
    if (result?.isError) throw new Error(firstText(result) || T("项目汇总读取失败。", "Failed to load project summary."));
    const data = result?.structuredContent;
    if (!data || typeof data !== "object") throw new Error(T("项目汇总数据无效。", "Invalid project summary data."));
    projectDetails.set(projectKey, data);
    clearError();
  } catch (error) {
    if (!closed && !silent) showError(`${T("项目汇总读取失败：", "Failed to load project summary: ")}${error?.message || error}`);
  } finally {
    projectLoading.delete(projectKey);
    if (!closed) renderList();
  }
}

function toggleProject(projectKey) {
  if (!projectKey) return;
  if (openProjects.has(projectKey)) {
    openProjects.delete(projectKey);
    renderList();
    return;
  }
  openProjects.add(projectKey);
  if (projectDetails.has(projectKey)) {
    renderList();
    void loadProjectDetail(projectKey, true);
  } else {
    void loadProjectDetail(projectKey, false);
  }
}

function toggleSession(sessionKey) {
  if (!sessionKey) return;
  if (openSessions.has(sessionKey)) openSessions.delete(sessionKey);
  else openSessions.add(sessionKey);
  renderList();
}

function nearestAttr(target, attr, datasetKey) {
  try {
    const trigger = target && typeof target.closest === "function" ? target.closest(`[${attr}]`) : null;
    return trigger && trigger.dataset ? trigger.dataset[datasetKey] || null : null;
  } catch {
    return null;
  }
}
function nearestProjectKey(target) {
  return nearestAttr(target, "data-project-key", "projectKey");
}
function nearestSessionKey(target) {
  return nearestAttr(target, "data-session-key", "sessionKey");
}

function render(result) {
  if (result?.isError) throw new Error(firstText(result) || T("服务器返回错误。", "Server returned an error."));
  const data = result?.structuredContent;
  if (!data || typeof data !== "object") throw new Error(T("状态数据无效。", "Invalid status data."));
  if (Array.isArray(data.sessions)) renderSessions(data);
  else renderSingle(data);
}

function applyHostContext(value) {
  context = { ...context, ...(value || {}) };
  let langChanged = false;
  if (typeof context.locale === "string" && context.locale.trim()) {
    const nextLang = /^zh/i.test(context.locale) ? "zh" : "en";
    langChanged = nextLang !== lang;
    lang = nextLang;
  }
  updateStaticTexts();
  if (langChanged) {
    if (lastListPayload) renderList();
    if (lastSingleStats) renderSingle(lastSingleStats);
  }
  if (["light", "dark"].includes(context.theme)) document.documentElement.dataset.theme = context.theme;
  root.dataset.mode = context.displayMode === "fullscreen" ? "fullscreen" : "inline";
  lastHeight = 0;
  size();
}

function receive(event) {
  if (event.source !== window.parent || closed) return;
  const message = event.data;
  if (!message || message.jsonrpc !== "2.0" || typeof message !== "object") return;
  if (!message.method && pending.has(message.id)) {
    const task = pending.get(message.id);
    if (!("error" in message) && !("result" in message)) return;
    pending.delete(message.id);
    clearTimeout(task.timer);
    if (message.error) task.reject(new Error(T("宿主未完成请求，稍后自动重试。", "The host did not complete the request; retrying automatically.")));
    else task.resolve(message.result);
    return;
  }
  if (message.method === "ui/notifications/tool-result") {
    try {
      render(message.params);
      clearError();
    } catch (error) {
      showError(`${T("状态读取失败：", "Failed to read status: ")}${error?.message || error}`);
    }
  } else if (message.method === "ui/notifications/host-context-changed") {
    applyHostContext(message.params ?? {});
  } else if (message.method === "ui/notifications/tool-cancelled") {
    showError(T("读取已取消，稍后自动重试。", "Request cancelled; retrying automatically."));
  } else if (message.id !== undefined) {
    if (message.method === "ping") send({ id: message.id, result: {} });
    else if (message.method === "ui/resource-teardown") {
      send({ id: message.id, result: {} });
      dispose();
    } else send({ id: message.id, error: { code: -32601, message: "Method not supported" } });
  }
}

function pageHidden() {
  return typeof document.visibilityState === "string" && document.visibilityState !== "visible";
}

async function poll() {
  if (!ready || closed || pollBusy || pageHidden()) return;
  pollBusy = true;
  try {
    const toolName = context.displayMode === "fullscreen" ? "token_status_sessions" : "token_status_snapshot";
    const result = await request("tools/call", { name: toolName, arguments: sessionId ? { sessionId } : {} });
    if (closed) return;
    render(result);
    clearError();
  } catch (error) {
    if (!closed) showError(`${T("读取失败，稍后自动重试：", "Load failed; retrying automatically: ")}${error?.message || error}`);
  } finally {
    pollBusy = false;
  }
}

function dispose() {
  if (closed) return;
  closed = true;
  if (pollTimer !== null) {
    clearInterval(pollTimer);
    pollTimer = null;
  }
  for (const task of pending.values()) {
    clearTimeout(task.timer);
    task.reject(new Error(T("页面已关闭。", "Page closed.")));
  }
  pending.clear();
  window.removeEventListener("message", receive);
  window.removeEventListener("pagehide", dispose);
}

window.addEventListener("message", receive);
window.addEventListener("pagehide", dispose);
els.sessions.addEventListener("click", (event) => {
  const projectKey = nearestProjectKey(event?.target);
  if (projectKey) {
    toggleProject(projectKey);
    return;
  }
  const sessionKey = nearestSessionKey(event?.target);
  if (sessionKey) toggleSession(sessionKey);
});
els.sessions.addEventListener("keydown", (event) => {
  if (event?.key !== "Enter" && event?.key !== " ") return;
  const projectKey = nearestProjectKey(event?.target);
  if (projectKey) {
    event.preventDefault?.();
    toggleProject(projectKey);
    return;
  }
  const sessionKey = nearestSessionKey(event?.target);
  if (sessionKey) {
    event.preventDefault?.();
    toggleSession(sessionKey);
  }
});
if (typeof document.addEventListener === "function") {
  document.addEventListener("visibilitychange", () => {
    if (!pageHidden()) void poll();
  });
}

if (window.parent === window) {
  showError(T("请在 Qoder 中打开此插件；直接打开 HTML 无法连接宿主。", "Open this plugin inside Qoder; the page cannot connect to the host when opened directly."));
} else {
  request("ui/initialize", {
    protocolVersion: "2026-01-26",
    appInfo: { name: "qoder-token-status", version: "0.5.6" },
    appCapabilities: { availableDisplayModes: ["inline", "fullscreen"] },
  })
    .then((result) => {
      if (closed) return;
      if (result?.protocolVersion !== "2026-01-26") {
        throw new Error(T("宿主协议版本不匹配，请更新客户端。", "Host protocol version mismatch; please update the client."));
      }
      ready = Boolean(result.hostCapabilities?.serverTools);
      applyHostContext(result.hostContext ?? {});
      send({ method: "ui/notifications/initialized", params: {} });
      if (!ready) {
        showError(T("当前宿主不支持页面工具调用，无法自动刷新。", "This host does not support page tool calls; auto-refresh is unavailable."));
        return;
      }
      void poll();
      pollTimer = setInterval(() => {
        void poll();
      }, REFRESH_MS);
    })
    .catch((error) => {
      if (!closed) showError(`${T("连接失败：", "Connection failed: ")}${error?.message || error}`);
    });
}
