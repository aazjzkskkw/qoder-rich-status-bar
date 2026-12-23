// Local, read-only token metrics for a Qoder CN session.
//
// Sources (never written to):
//   ~/.qoder-cn/projects/<slug>/<sessionId>.jsonl  turns, steps, timing, local token estimates
//   %APPDATA%/com.qodercn.app.stable/main.sqlite    real per-turn token totals, context usage, titles
//
// Completed turns prefer the app database's real turn_total_tokens. The turn
// in progress is estimated from the transcript and scaled toward the real
// context size reported by the app, because the transcript excludes system
// prompt and tool definitions.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";

const APP_ID = "com.qodercn.app.stable";
const CJK = /[\u3400-\u4dbf\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af\uff00-\uffef]/g;

export function qoderHome() {
  return process.env.QODER_TOKEN_STATUS_HOME || path.join(os.homedir(), ".qoder-cn");
}

function appDataDir() {
  if (process.env.QODER_TOKEN_STATUS_APPDATA) return process.env.QODER_TOKEN_STATUS_APPDATA;
  if (process.platform === "win32") {
    return path.join(process.env.APPDATA || path.join(os.homedir(), "AppData", "Roaming"), APP_ID);
  }
  if (process.platform === "darwin") {
    return path.join(os.homedir(), "Library", "Application Support", APP_ID);
  }
  return path.join(os.homedir(), ".config", APP_ID);
}

export function estimateTokens(text) {
  if (!text) return 0;
  const str = String(text);
  const cjk = (str.match(CJK) || []).length;
  const rest = str.length - cjk;
  return Math.round(cjk * 1.6 + rest / 4) || (str.length ? 1 : 0);
}

function contentToText(content, includeToolResult) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts = [];
  for (const block of content) {
    if (!block || typeof block !== "object") continue;
    if (block.type === "text" && block.text) parts.push(block.text);
    else if (block.type === "thinking" && block.thinking) parts.push(block.thinking);
    else if (block.type === "tool_use") {
      parts.push(block.name || "");
      try {
        parts.push(JSON.stringify(block.input ?? ""));
      } catch {
        // ignore unserializable tool input
      }
    } else if (includeToolResult && block.type === "tool_result") {
      if (typeof block.content === "string") parts.push(block.content);
      else if (Array.isArray(block.content)) {
        for (const item of block.content) {
          if (item && item.type === "text" && item.text) parts.push(item.text);
        }
      }
    }
  }
  return parts.join(" ");
}

function isToolResultEntry(entry) {
  const content = entry?.message?.content;
  return Array.isArray(content) && content.some((block) => block && block.type === "tool_result");
}

function isHumanPrompt(entry) {
  if (isToolResultEntry(entry) || entry.isMeta) return false;
  const origin = entry.origin;
  if (origin && typeof origin === "object" && origin.kind && origin.kind !== "human") return false;
  return true;
}

function emptyParse() {
  return {
    turns: 0,
    steps: 0,
    outTokens: 0,
    inputTokens: 0,
    cachedTokens: 0,
    genMs: 0,
    minStepSpeed: null,
    maxStepSpeed: null,
    ctxTokens: 0,
    contextWindow: 0,
    model: null,
    modelHistory: [],
    reasoningEffort: null,
    realCacheRead: 0,
    realInputTotal: 0,
    toolMs: 0,
    toolCalls: 0,
    errorCount: 0,
    credits: 0,
    aiRunMs: 0,
    openTurnStartMs: 0,
    openTurnEndMs: 0,
    turnsList: [],
  };
}

export function parseTranscriptText(text) {
  const s = emptyParse();
  let lastTs = 0;
  let lastAssistantUuid = null;
  let chain = null;
  let prevInput = 0;
  let curTurn = null;
  const toolUseAt = new Map();
  let lastCreditsTs = null;
  let openTurnStart = 0;
  let openTurnEnd = 0;

  const flush = () => {
    const c = chain;
    chain = null;
    if (!c || (c.outEst <= 0 && !c.real)) return;
    s.steps += 1;
    const out = c.real ? c.realOut : c.outEst;
    const inp = c.real ? c.realIn : c.inputEst;
    s.outTokens += out;
    s.inputTokens += inp;
    s.cachedTokens += Math.max(0, c.inputEst - c.newEst);
    if (c.real && c.realCacheRead > 0) {
      s.realCacheRead += c.realCacheRead;
      s.realInputTotal += c.realIn;
    }
    if (c.durationMs > 0) {
      s.genMs += c.durationMs;
      if (out > 0) {
        const speed = out / (c.durationMs / 1000);
        if (Number.isFinite(speed) && speed > 0) {
          if (s.minStepSpeed === null || speed < s.minStepSpeed) s.minStepSpeed = speed;
          if (s.maxStepSpeed === null || speed > s.maxStepSpeed) s.maxStepSpeed = speed;
        }
      }
    }
    if (curTurn) {
      curTurn.estTotal += inp + out;
      curTurn.steps += 1;
    }
  };

  for (const raw of text.split("\n")) {
    if (!raw.trim()) continue;
    let entry;
    try {
      entry = JSON.parse(raw);
    } catch {
      continue;
    }
    if (entry.type === "runtime-config") {
      if (Number.isFinite(entry.contextWindow) && entry.contextWindow > 0) s.contextWindow = entry.contextWindow;
      if (typeof entry.model === "string" && entry.model && entry.model !== "auto") {
        s.model = entry.model;
        if (!s.modelHistory.includes(entry.model)) s.modelHistory.push(entry.model);
      }
      if (typeof entry.reasoningEffort === "string" && entry.reasoningEffort) s.reasoningEffort = entry.reasoningEffort;
      continue;
    }
    if (entry.type !== "user" && entry.type !== "assistant") continue;
    const message = entry.message;
    if (!message || typeof message !== "object") continue;
    const ts = Date.parse(entry.timestamp);

    if (entry.type === "user") {
      if (isHumanPrompt(entry)) {
        flush();
        if (openTurnStart > 0 && openTurnEnd > openTurnStart) s.aiRunMs += openTurnEnd - openTurnStart;
        if (Number.isFinite(ts)) {
          openTurnStart = ts;
          openTurnEnd = ts;
        }
        s.turns += 1;
        curTurn = {
          turnId: typeof entry.requestSetId === "string" && entry.requestSetId ? entry.requestSetId : entry.uuid || null,
          estTotal: 0,
          steps: 0,
        };
        s.turnsList.push(curTurn);
      } else if (Array.isArray(message.content) && Number.isFinite(ts)) {
        for (const block of message.content) {
          if (!block || block.type !== "tool_result") continue;
          if (block.is_error === true) s.errorCount += 1;
          const useTs = toolUseAt.get(block.tool_use_id);
          if (Number.isFinite(useTs)) {
            const dur = ts - useTs;
            if (dur > 0 && dur < 6 * 3600 * 1000) s.toolMs += dur;
          }
        }
      }
      s.ctxTokens += estimateTokens(contentToText(message.content, true));
      if (Number.isFinite(ts)) lastTs = ts;
      lastAssistantUuid = entry.uuid ?? null;
      continue;
    }

    if (Number.isFinite(ts)) openTurnEnd = ts;
    if (Array.isArray(message.content)) {
      for (const block of message.content) {
        if (block && block.type === "tool_use" && typeof block.id === "string") {
          s.toolCalls += 1;
          if (Number.isFinite(ts)) toolUseAt.set(block.id, ts);
        }
      }
    }
    const stepUsage = message.usage;
    if (stepUsage && typeof stepUsage === "object" && ts !== lastCreditsTs) {
      const stepCredits = Number(stepUsage.credits);
      if (Number.isFinite(stepCredits) && stepCredits > 0) {
        s.credits += stepCredits;
        lastCreditsTs = ts;
      }
    }
    const continues = chain && entry.parentUuid && entry.parentUuid === lastAssistantUuid;
    if (!continues) {
      flush();
      const inputEst = s.ctxTokens;
      chain = {
        inputEst,
        newEst: Math.max(0, inputEst - prevInput),
        outEst: 0,
        durationMs: Number.isFinite(ts) && lastTs ? Math.max(0, ts - lastTs) : 0,
        real: false,
        realIn: 0,
        realOut: 0,
        realCacheRead: 0,
      };
      prevInput = inputEst;
      const usage = message.usage;
      if (usage && typeof usage === "object") {
        const cacheRead = Number(usage.cache_read_input_tokens) || 0;
        const cacheCreate = Number(usage.cache_creation_input_tokens) || 0;
        const inputTokens = Number(usage.input_tokens) || 0;
        const outputTokens = Number(usage.output_tokens) || 0;
        if (cacheRead + cacheCreate + inputTokens + outputTokens > 0) {
          chain.real = true;
          chain.realIn = inputTokens + cacheRead + cacheCreate;
          chain.realOut = outputTokens;
          chain.realCacheRead = cacheRead;
        }
      }
    }
    const tokens = estimateTokens(contentToText(message.content, false));
    chain.outEst += tokens;
    s.ctxTokens += tokens;
    if (Number.isFinite(ts)) lastTs = ts;
    lastAssistantUuid = entry.uuid ?? null;
    if (message.stop_reason) flush();
  }
  flush();
  s.credits = Math.round(s.credits * 100) / 100;
  s.openTurnStartMs = openTurnStart;
  s.openTurnEndMs = openTurnEnd;
  return s;
}

const transcriptCache = new Map();

function parseTranscriptFile(file) {
  let stat;
  try {
    stat = fs.statSync(file);
  } catch {
    return null;
  }
  const key = `${stat.size}:${stat.mtimeMs}`;
  const cached = transcriptCache.get(file);
  if (cached && cached.key === key) return cached.parsed;
  let parsed;
  try {
    parsed = parseTranscriptText(fs.readFileSync(file, "utf8"));
  } catch {
    return null;
  }
  transcriptCache.set(file, { key, parsed });
  if (transcriptCache.size > 24) transcriptCache.delete(transcriptCache.keys().next().value);
  return parsed;
}

const sessionFileIndex = new Map();

function listSessionFiles() {
  const root = path.join(qoderHome(), "projects");
  const out = [];
  sessionFileIndex.clear();
  let projects;
  try {
    projects = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return out;
  }
  for (const project of projects) {
    if (!project.isDirectory()) continue;
    const dir = path.join(root, project.name);
    let files;
    try {
      files = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const file of files) {
      if (!file.isFile() || !file.name.endsWith(".jsonl")) continue;
      const sessionId = file.name.slice(0, -".jsonl".length);
      const fullPath = path.join(dir, file.name);
      out.push({ sessionId, file: fullPath });
      sessionFileIndex.set(sessionId, fullPath);
    }
  }
  return out;
}

export function findSessionFile(sessionId) {
  if (sessionId) {
    // 高频轮询（叠加条/内联卡片）先查索引，避免每次都遍历项目目录。
    const known = sessionFileIndex.get(sessionId);
    if (known && fs.existsSync(known)) return { sessionId, file: known };
    const hit = listSessionFiles().find((item) => item.sessionId === sessionId);
    return hit ? { sessionId: hit.sessionId, file: hit.file } : null;
  }
  const files = listSessionFiles();
  let best = null;
  for (const item of files) {
    try {
      const mtimeMs = fs.statSync(item.file).mtimeMs;
      if (!best || mtimeMs > best.mtimeMs) best = { ...item, mtimeMs };
    } catch {
      // file vanished between readdir and stat
    }
  }
  return best ? { sessionId: best.sessionId, file: best.file } : null;
}

// WSL 会话的转录写在 Linux 发行版自己的 ~/.qoder-cn/projects 下，Windows 主目录里没有，
// 需要经 \\wsl.localhost\<发行版>\... 访问；会话的 execution_target_json 记录了发行版名。
const WSL_DISTRO_RE = /^[A-Za-z0-9][A-Za-z0-9._ -]{0,63}$/;
const WSL_SESSION_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const wslHomeCache = new Map();
const wslProjectsCache = new Map();

function wslDistroOf(executionTargetJson) {
  if (typeof executionTargetJson !== "string" || !executionTargetJson) return null;
  try {
    const target = JSON.parse(executionTargetJson);
    const host = target && target.host;
    if (!host || host.kind !== "wsl") return null;
    const raw = typeof host.wslDistribution === "string" && host.wslDistribution.trim() ? host.wslDistribution : host.label;
    const distro = typeof raw === "string" ? raw.trim() : "";
    return WSL_DISTRO_RE.test(distro) ? distro : null;
  } catch {
    return null;
  }
}

function wslHome(distro) {
  if (process.platform !== "win32") return null;
  const now = Date.now();
  const cached = wslHomeCache.get(distro);
  if (cached && (cached.home || now - cached.at < 60000)) return cached.home;
  let home = null;
  const candidates = ["wsl.exe", path.join(process.env.SystemRoot || "C:\\Windows", "System32", "wsl.exe")];
  for (const exe of candidates) {
    try {
      const out = execFileSync(exe, ["-d", distro, "--", "sh", "-c", 'printf "%s" "$HOME"'], {
        encoding: "utf8",
        timeout: 4000,
        windowsHide: true,
        stdio: ["ignore", "pipe", "ignore"],
      });
      const clean = String(out || "").trim();
      if (clean.startsWith("/")) {
        home = clean;
        break;
      }
    } catch {
      // try next wsl.exe candidate
    }
  }
  wslHomeCache.set(distro, { home, at: now });
  return home;
}

function wslProjectsRoot(distro) {
  const now = Date.now();
  const cached = wslProjectsCache.get(distro);
  if (cached && (cached.root || now - cached.at < 60000)) return cached.root;
  let root = null;
  const home = wslHome(distro);
  if (home) {
    const parts = home.split("/").filter(Boolean);
    for (const host of ["//wsl.localhost", "//wsl$"]) {
      const candidate = [host, distro, ...parts, ".qoder-cn", "projects"].join("/");
      try {
        if (fs.statSync(candidate).isDirectory()) {
          root = candidate;
          break;
        }
      } catch {
        // host or distro not reachable
      }
    }
  }
  wslProjectsCache.set(distro, { root, at: now });
  return root;
}

function findWslTranscriptFile(sessionId, distro, cwd) {
  if (!sessionId || !WSL_SESSION_ID_RE.test(sessionId) || !distro) return null;
  const root = wslProjectsRoot(distro);
  if (!root) return null;
  const fileName = `${sessionId}.jsonl`;
  if (typeof cwd === "string" && cwd) {
    // 项目目录名与 Qoder 一致：把所有非字母数字字符替换为 "-"
    const guessed = path.join(root, cwd.replace(/[^A-Za-z0-9]/g, "-"), fileName);
    try {
      if (fs.statSync(guessed).isFile()) return guessed;
    } catch {
      // fall through to scan
    }
  }
  let projects;
  try {
    projects = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return null;
  }
  for (const project of projects) {
    if (!project.isDirectory()) continue;
    const candidate = path.join(root, project.name, fileName);
    try {
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // not in this project
    }
  }
  return null;
}

function wslFileItem(sessionId, executionTargetJson, cwd) {
  const distro = wslDistroOf(executionTargetJson);
  if (!distro) return null;
  const file = findWslTranscriptFile(sessionId, distro, cwd);
  if (!file) return null;
  const cleanCwd = typeof cwd === "string" ? cwd.trim().replace(/[\\/]+$/, "") : "";
  const projectDir = cleanCwd ? cleanCwd.split(/[\\/]/).pop() : path.basename(path.dirname(file));
  return { sessionId, file, projectDir };
}

let sqlitePromise = null;
function loadSqlite() {
  if (!sqlitePromise) {
    sqlitePromise = import("node:sqlite")
      .then((mod) => mod.DatabaseSync)
      .catch(() => null);
  }
  return sqlitePromise;
}

// 按会话标题反查当前显示的会话（标题重复时取最近更新的一个）。
export async function findSessionIdByTitle(title) {
  if (typeof title !== "string") return null;
  const clean = title.trim();
  if (!clean || clean.length > 512) return null;
  const DatabaseSync = await loadSqlite();
  if (!DatabaseSync) return null;
  const dbPath = path.join(appDataDir(), "main.sqlite");
  if (!fs.existsSync(dbPath)) return null;
  let db;
  try {
    db = new DatabaseSync(dbPath, { readOnly: true });
  } catch {
    return null;
  }
  try {
    const row = db
      .prepare("select session_id from chat_sessions where title = ? and deleted_at is null order by updated_at desc limit 1")
      .get(clean);
    return row && typeof row.session_id === "string" ? row.session_id : null;
  } catch {
    return null;
  } finally {
    try {
      db.close();
    } catch {
      // ignore
    }
  }
}

function emptyAppDb() {
  return {
    available: false,
    title: null,
    modelKey: null,
    reasoningEffort: null,
    contextPct: null,
    contextWindow: 0,
    completedTurns: [],
    compactionCount: 0,
    appearance: null,
    cwd: null,
    gitBranch: null,
    running: false,
  };
}

async function openAppDb() {
  const DatabaseSync = await loadSqlite();
  if (!DatabaseSync) return null;
  const dbPath = path.join(appDataDir(), "main.sqlite");
  if (!fs.existsSync(dbPath)) return null;
  try {
    return new DatabaseSync(dbPath, { readOnly: true });
  } catch {
    return null;
  }
}

function readAppearance(db) {
  if (!db) return null;
  try {
    const row = db
      .prepare("select value_json from app_settings where setting_key = 'applicationIcon.resolvedAppearance'")
      .get();
    if (row && typeof row.value_json === "string") {
      const value = JSON.parse(row.value_json);
      if (value === "light" || value === "dark") return value;
    }
  } catch {
    // ignore missing table or malformed value
  }
  return null;
}

function readAppDbFrom(db, sessionId) {
  const out = emptyAppDb();
  if (!db) return out;
  try {
    const session = db.prepare("select title, model, cwd, git_branch from chat_sessions where session_id = ?").get(sessionId);
    if (session) {
      out.available = true;
      out.title = typeof session.title === "string" && session.title.trim() ? session.title.trim() : null;
      out.modelKey = typeof session.model === "string" ? session.model : null;
      out.cwd = typeof session.cwd === "string" && session.cwd.trim() ? session.cwd.trim() : null;
      out.gitBranch = typeof session.git_branch === "string" && session.git_branch.trim() ? session.git_branch.trim() : null;
    }
    try {
      const active = db.prepare("select turn_id from chat_session_active_turns where session_id = ?").get(sessionId);
      out.running = !!active;
    } catch {
      out.running = false;
    }
    const usage = db.prepare("select snapshot_json from chat_session_context_usage where session_id = ?").get(sessionId);
    if (usage && typeof usage.snapshot_json === "string") {
      try {
        const snapshot = JSON.parse(usage.snapshot_json);
        if (Number.isFinite(snapshot.percentage) && snapshot.percentage >= 0) out.contextPct = snapshot.percentage;
      } catch {
        // malformed snapshot: fall back to transcript estimate
      }
    }
    const rows = db
      .prepare(
        "select turn_id, turn_total_tokens from chat_session_messages " +
          "where session_id = ? and role = 'assistant' and turn_total_tokens is not null order by sequence asc",
      )
      .all(sessionId);
    for (const row of rows) {
      const tokens = Number(row.turn_total_tokens);
      if (Number.isFinite(tokens) && tokens > 0) {
        out.completedTurns.push({ turnId: String(row.turn_id || ""), tokens });
      }
    }
    try {
      const compaction = db
        .prepare("select count(*) as n from chat_session_messages where session_id = ? and is_compaction_boundary = 1")
        .get(sessionId);
      out.compactionCount = Number(compaction?.n) || 0;
    } catch {
      out.compactionCount = 0;
    }
    if (out.modelKey) {
      const pref = db
        .prepare("select context_window, reasoning_effort from chat_model_preferences where model_key = ?")
        .get(out.modelKey);
      if (pref && Number.isFinite(pref.context_window) && pref.context_window > 0) out.contextWindow = pref.context_window;
      if (pref && typeof pref.reasoning_effort === "string" && pref.reasoning_effort) out.reasoningEffort = pref.reasoning_effort;
    }
  } catch {
    // tables missing on older builds: transcript estimates still work
  }
  return out;
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value));
}

function round(value, digits) {
  const f = 10 ** digits;
  return Math.round(value * f) / f;
}

function buildSessionStats(sessionId, transcript, db) {
  const turns = transcript.turnsList.length;
  const steps = transcript.steps;
  const tokPerSec = transcript.genMs > 0 && transcript.outTokens > 0 ? transcript.outTokens / (transcript.genMs / 1000) : 0;
  const openStart = Number(transcript.openTurnStartMs) || 0;
  const openEnd = db.running ? Date.now() : Number(transcript.openTurnEndMs) || 0;
  const aiRunMs = Math.max(0, Math.round((Number(transcript.aiRunMs) || 0) + (openStart > 0 && openEnd > openStart ? openEnd - openStart : 0)));

  // Match each human turn to a completed real total: by turn id first, then by
  // ordinal position (task-notification rows can carry a different turn id).
  const completed = db.completedTurns;
  const usedRows = new Set();
  const matched = new Array(transcript.turnsList.length).fill(null);
  transcript.turnsList.forEach((turn, i) => {
    const id = String(turn.turnId || "");
    if (!id) return;
    const idx = completed.findIndex((row, j) => {
      if (usedRows.has(j) || !row.turnId) return false;
      return row.turnId === id || row.turnId.startsWith(id.slice(0, 8)) || id.startsWith(row.turnId.slice(0, 8));
    });
    if (idx !== -1) {
      usedRows.add(idx);
      matched[i] = completed[idx].tokens;
    }
  });
  transcript.turnsList.forEach((_, i) => {
    if (matched[i] !== null) return;
    if (i < completed.length && !usedRows.has(i)) {
      usedRows.add(i);
      matched[i] = completed[i].tokens;
    }
  });

  let realSum = 0;
  let realEstSum = 0;
  let liveEst = 0;
  transcript.turnsList.forEach((turn, i) => {
    if (matched[i] !== null) {
      realSum += matched[i];
      realEstSum += turn.estTotal;
    } else {
      liveEst += turn.estTotal;
    }
  });

  const contextWindow =
    (db.contextWindow > 0 ? db.contextWindow : 0) || (transcript.contextWindow > 0 ? transcript.contextWindow : 0) || 0;

  let scale = 1;
  if (realEstSum > 0 && realSum > 0) scale = clamp(realSum / realEstSum, 1, 3);
  else if (db.contextPct != null && contextWindow > 0 && transcript.ctxTokens > 0) {
    scale = clamp((db.contextPct * contextWindow) / transcript.ctxTokens, 1, 3);
  }

  let totalTokens = Math.round(realSum + liveEst * scale);
  if (!transcript.turnsList.length && completed.length) {
    totalTokens = Math.round(completed.reduce((sum, row) => sum + row.tokens, 0));
  }

  let cacheHit = 0;
  if (transcript.realCacheRead > 0 && transcript.realInputTotal > 0) {
    cacheHit = clamp(transcript.realCacheRead / transcript.realInputTotal, 0, 0.999);
  } else if (transcript.inputTokens > 0) {
    cacheHit = clamp(transcript.cachedTokens / transcript.inputTokens, 0, 0.99);
  }

  let contextPercent = null;
  if (db.contextPct != null) contextPercent = clamp(db.contextPct, 0, 1);
  else if (contextWindow > 0) contextPercent = clamp(transcript.ctxTokens / contextWindow, 0, 1);

  // 将转录估算的输入/输出按累计 token 折算，保证展示的输入 + 输出 = 总 token。
  const estBase = transcript.inputTokens + transcript.outTokens;
  const breakdownScale = estBase > 0 && totalTokens > 0 ? totalTokens / estBase : 1;
  const inputTokens = Math.max(0, Math.round(transcript.inputTokens * breakdownScale));
  const outputTokens = Math.max(0, Math.round(totalTokens) - inputTokens);
  const cachedTokens = Math.max(0, Math.min(inputTokens, Math.round(inputTokens * cacheHit)));

  return {
    sessionId,
    title: db.title || null,
    turns,
    steps,
    tokPerSec: round(tokPerSec, 1),
    totalTokens,
    inputTokens,
    outputTokens,
    cachedTokens,
    rawOutputTokens: transcript.outTokens,
    genMs: transcript.genMs,
    stepSpeedMin: transcript.minStepSpeed == null ? null : round(transcript.minStepSpeed, 1),
    stepSpeedMax: transcript.maxStepSpeed == null ? null : round(transcript.maxStepSpeed, 1),
    totalTokensEstimated: liveEst > 0,
    cacheHit: round(cacheHit, 4),
    compactionCount: Number(db.compactionCount) || 0,
    contextPercent: contextPercent == null ? null : round(contextPercent, 4),
    contextTokens: contextPercent == null || !contextWindow ? null : Math.round(contextPercent * contextWindow),
    contextWindow: contextWindow || null,
    model: transcript.model || db.modelKey || null,
    modelHistory: transcript.modelHistory.slice(),
    reasoningEffort: transcript.reasoningEffort || db.reasoningEffort || null,
    running: !!db.running,
    project: db.cwd ? projectNameFrom(db.cwd, null) : null,
    projectPath: db.cwd || null,
    gitBranch: db.gitBranch || null,
    aiRunMs,
    toolMs: Math.max(0, Math.round(Number(transcript.toolMs) || 0)),
    toolCalls: Number(transcript.toolCalls) || 0,
    errorCount: Number(transcript.errorCount) || 0,
    credits: round(Number(transcript.credits) || 0, 2),
    appearance: db.appearance || "dark",
    updatedAt: new Date().toISOString(),
  };
}

// 单个会话快照缓存：转录、数据库元信息与外观都未变化时直接复用上次计算，
// 使叠加条与内联卡片对静止会话的轮询不重复解析转录或查询数据库。
const sessionStatsCache = new Map();
const SESSION_STATS_CACHE_MAX = 200;

let langCache = { value: "", at: 0 };
// 读取 Qoder 界面语言（Local Storage 中的 loop.language），用于 MCP 文本/叠加条与页面保持一致；
// 读取失败时默认中文，并可通过 QODER_TOKEN_STATUS_LANG=en|zh 显式覆盖。
export function detectInterfaceLanguage() {
  const forced = (process.env.QODER_TOKEN_STATUS_LANG || "").toLowerCase();
  if (forced === "en" || forced === "zh") return forced;
  const now = Date.now();
  if (langCache.value && now - langCache.at < 10000) return langCache.value;
  let lang = "zh";
  try {
    const dir = path.join(appDataDir(), "Local Storage", "leveldb");
    const files = fs
      .readdirSync(dir)
      .filter((name) => name.endsWith(".ldb") || name.endsWith(".log"))
      .map((name) => {
        const full = path.join(dir, name);
        let mtime = 0;
        try {
          mtime = fs.statSync(full).mtimeMs;
        } catch {
          // ignore vanished file
        }
        return { full, mtime };
      })
      .sort((a, b) => b.mtime - a.mtime);
    const marker = Buffer.from("loop.language", "ascii");
    const zhBytes = Buffer.from("zh", "ascii");
    const enBytes = Buffer.from("en", "ascii");
    for (const file of files) {
      let buf;
      try {
        buf = fs.readFileSync(file.full);
      } catch {
        continue;
      }
      const idx = buf.lastIndexOf(marker);
      if (idx === -1) continue;
      const after = buf.subarray(idx + marker.length, idx + marker.length + 10);
      if (after.includes(zhBytes)) {
        lang = "zh";
        break;
      }
      if (after.includes(enBytes)) {
        lang = "en";
        break;
      }
    }
  } catch {
    // keep default
  }
  langCache = { value: lang, at: now };
  return lang;
}

export async function getSessionStats(requestedSessionId) {
  const language = detectInterfaceLanguage();
  const found = findSessionFile(requestedSessionId || null);
  const sessionId = found?.sessionId || requestedSessionId || null;
  if (!sessionId) {
    return { ...buildSessionStats(null, emptyParse(), emptyAppDb()), cached: false, language };
  }
  const db = await openAppDb();
  try {
    let appearance = "dark";
    let metaKey = "nodb";
    let session = null;
    if (db) {
      appearance = readAppearance(db) || "dark";
      try {
        session = db
          .prepare("select title, model, updated_at, cwd, execution_target_json from chat_sessions where session_id = ?")
          .get(sessionId);
        const usage = db.prepare("select snapshot_json from chat_session_context_usage where session_id = ?").get(sessionId);
        const snapshotJson = usage && typeof usage.snapshot_json === "string" ? usage.snapshot_json : "";
        let compactionKey = "0";
        try {
          const compaction = db
            .prepare("select count(*) as n from chat_session_messages where session_id = ? and is_compaction_boundary = 1")
            .get(sessionId);
          compactionKey = String(Number(compaction?.n) || 0);
        } catch {
          compactionKey = "0";
        }
        // While a turn is running, aiRunMs grows with wall time, so the stats
        // must be recomputed on each poll instead of reused from cache.
        let runningKey = "0";
        try {
          const active = db.prepare("select turn_id from chat_session_active_turns where session_id = ?").get(sessionId);
          if (active) runningKey = `run${Math.floor(Date.now() / 1000)}`;
        } catch {
          runningKey = "0";
        }
        metaKey = session
          ? `${session.title || ""}|${session.model || ""}|${session.updated_at || ""}|${snapshotJson}|${compactionKey}|${runningKey}`
          : `nosession|${snapshotJson}|${compactionKey}|${runningKey}`;
      } catch {
        metaKey = "dberr";
      }
    }
    let transcriptFile = found?.file || null;
    if (!transcriptFile && session) {
      const wslItem = wslFileItem(sessionId, session.execution_target_json, session.cwd);
      if (wslItem) transcriptFile = wslItem.file;
    }
    let fileStat = null;
    if (transcriptFile) {
      try {
        fileStat = fs.statSync(transcriptFile);
      } catch {
        fileStat = null;
        transcriptFile = null;
      }
    }
    const fileKey = fileStat ? `${fileStat.size}|${fileStat.mtimeMs}` : "nofile";
    const fingerprint = `${fileKey}|${appearance}|${metaKey}`;
    const cachedEntry = sessionStatsCache.get(sessionId);
    if (cachedEntry && cachedEntry.fingerprint === fingerprint) {
      return { ...cachedEntry.stats, cached: true, language };
    }
    const parsed = transcriptFile ? parseTranscriptFile(transcriptFile) : null;
    const transcript = parsed || emptyParse();
    const dbData = db ? readAppDbFrom(db, sessionId) : emptyAppDb();
    dbData.appearance = appearance;
    const modelInfo = resolveModelInfo({
      dbModel: dbData.modelKey,
      transcriptModel: transcript.model,
      history: transcript.modelHistory,
      transcriptEffort: transcript.reasoningEffort,
      prefEffort: dbData.reasoningEffort,
      catalog: db ? getModelCatalog(db) : new Map(),
      builtinNames: getQoderModelTexts().names,
    });
    const stats = {
      ...buildSessionStats(sessionId, transcript, dbData),
      modelDisplay: modelInfo.modelDisplay,
      reasoningEffort: modelInfo.reasoningEffort || transcript.reasoningEffort || dbData.reasoningEffort || null,
      modelSwitched: modelInfo.modelSwitched,
      cached: false,
    };
    sessionStatsCache.set(sessionId, { fingerprint, stats });
    if (sessionStatsCache.size > SESSION_STATS_CACHE_MAX) {
      const oldest = sessionStatsCache.keys().next().value;
      if (oldest !== undefined) sessionStatsCache.delete(oldest);
    }
    return { ...stats, language };
  } finally {
    if (db) {
      try {
        db.close();
      } catch {
        // ignore
      }
    }
  }
}

// 已静止的会话不重复解析转录/查询数据库：按会话记录 fingerprint 复用上次结果。
export const SESSION_ACTIVE_WINDOW_MS = 10 * 60 * 1000;
const snapshotCache = new Map();
const SNAPSHOT_CACHE_MAX = 200;

function projectNameFrom(cwd, dirName) {
  if (typeof cwd === "string" && cwd.trim()) {
    const clean = cwd.trim().replace(/[\\/]+$/, "");
    const parts = clean.split(/[\\/]/);
    const base = parts[parts.length - 1];
    if (base) return base;
  }
  return dirName || "本地项目";
}

function sessionTitleOf(title, sessionId) {
  const clean = typeof title === "string" ? title.trim() : "";
  return clean || `会话 ${String(sessionId || "").slice(0, 8)}`;
}

function sessionProjectKey(cwd, dirName) {
  return typeof cwd === "string" && cwd.trim() ? cwd.trim() : dirName || "本地项目";
}

let modelTextsCache = { stamp: "", names: new Map(), effortLabels: { en: {}, zh: {} } };
// 读取 Qoder 自身缓存的模型显示名与思考强度文案（dynamic-texts.json），保证显示与客户端一致。
function getQoderModelTexts() {
  let stamp = "";
  let file = "";
  try {
    file = path.join(qoderHome(), ".auth", "dynamic-texts.json");
    stamp = `${file}|${fs.statSync(file).mtimeMs}|${fs.statSync(file).size}`;
  } catch {
    return modelTextsCache;
  }
  if (modelTextsCache.stamp === stamp) return modelTextsCache;
  const names = new Map();
  const effortLabels = { en: {}, zh: {} };
  try {
    const data = JSON.parse(fs.readFileSync(file, "utf8"));
    const locales = data && typeof data.locales === "object" ? data.locales : {};
    for (const localeKey of ["en", "zh-CN", "zh"]) {
      const locale = locales[localeKey];
      if (!locale || typeof locale !== "object") continue;
      for (const [key, value] of Object.entries(locale)) {
        if (typeof value !== "string") continue;
        const item = /^modelSelector\.item\.([^.]+)$/.exec(key);
        if (item && !names.has(item[1])) names.set(item[1], value);
        const label = /^modelSelector\.runtimeLabel\.([^.]+)$/.exec(key);
        if (label) {
          const target = localeKey === "en" ? effortLabels.en : effortLabels.zh;
          if (!target[label[1]]) target[label[1]] = value;
        }
      }
    }
  } catch {
    // fall back to heuristic names
  }
  modelTextsCache = { stamp, names, effortLabels };
  return modelTextsCache;
}

const MODEL_BRANDS = { deepseek: "DeepSeek", qwen: "Qwen", glm: "GLM", kimi: "Kimi", mimo: "MiMo", claude: "Claude", gemini: "Gemini", gpt: "GPT", gpt5: "GPT-5" };
function humanizeModelSlug(slug) {
  let text = String(slug || "").trim();
  text = text.replace(/[-_](?:tp|pg|intl|global)$/i, "");
  const parts = text.split(/[-_]+/).filter(Boolean);
  const formatted = parts.map((part) => {
    const lower = part.toLowerCase();
    for (const brand of Object.keys(MODEL_BRANDS)) {
      if (lower === brand) return MODEL_BRANDS[brand];
      if (lower.startsWith(brand) && /^[0-9.]/.test(lower.slice(brand.length))) {
        return MODEL_BRANDS[brand] + lower.slice(brand.length);
      }
    }
    if (/^v[0-9.]/.test(lower)) return "V" + part.slice(1);
    return part.charAt(0).toUpperCase() + part.slice(1);
  });
  return formatted.join("-");
}

function parseEffortsJson(raw) {
  if (typeof raw !== "string" || !raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((item) => typeof item === "string" && item) : [];
  } catch {
    return [];
  }
}

function getModelCatalog(db) {
  const catalog = new Map();
  if (!db) return catalog;
  try {
    for (const row of db
      .prepare("select profile_id, model_key, model_display_name, efforts_json from byok_model_profiles")
      .all()) {
      if (!row || typeof row.profile_id !== "string") continue;
      catalog.set(row.profile_id, {
        slug: typeof row.model_key === "string" ? row.model_key : null,
        displayName: typeof row.model_display_name === "string" && row.model_display_name.trim() ? row.model_display_name.trim() : null,
        efforts: parseEffortsJson(row.efforts_json),
      });
    }
  } catch {
    // optional table
  }
  try {
    for (const row of db
      .prepare("select config_id, model_key, efforts_json from byok_model_capability_metadata")
      .all()) {
      if (!row || typeof row.config_id !== "string") continue;
      const existing = catalog.get(row.config_id) || {};
      const efforts = existing.efforts && existing.efforts.length ? existing.efforts : parseEffortsJson(row.efforts_json);
      catalog.set(row.config_id, {
        ...existing,
        slug: existing.slug || (typeof row.model_key === "string" ? row.model_key : null),
        efforts,
      });
    }
  } catch {
    // optional table
  }
  return catalog;
}

function resolveModelInfo({ dbModel, transcriptModel, history, transcriptEffort, prefEffort, catalog, builtinNames }) {
  const norm = (value) => (typeof value === "string" ? value.trim().replace(/^byok:/i, "") : "");
  const models = [];
  for (const raw of [...(Array.isArray(history) ? history : []), transcriptModel, dbModel]) {
    const item = norm(raw);
    if (item && item !== "auto" && !models.includes(item)) models.push(item);
  }
  const dbNorm = norm(dbModel);
  const latest = dbNorm && dbNorm !== "auto" ? dbNorm : models.length ? models[models.length - 1] : null;
  const switched = models.length > 1;
  if (!latest) {
    return { modelDisplay: null, reasoningEffort: transcriptEffort || prefEffort || null, modelSwitched: false };
  }
  const entry = catalog.get(latest) || catalog.get(norm(dbModel)) || null;
  let display = entry && entry.displayName ? entry.displayName : null;
  const efforts = entry && Array.isArray(entry.efforts) ? entry.efforts : [];
  if (!display && entry && entry.slug) {
    display = builtinNames.get(entry.slug) || builtinNames.get(entry.slug.toLowerCase()) || humanizeModelSlug(entry.slug);
  }
  if (!display) {
    display = builtinNames.get(latest) || builtinNames.get(latest.toLowerCase()) || humanizeModelSlug(latest);
  }
  let effort = transcriptEffort || prefEffort || null;
  if (!effort && efforts.length) effort = efforts[0];
  return { modelDisplay: display || null, reasoningEffort: effort || null, modelSwitched: switched };
}

export async function listProjectSessions(options = {}) {
  const rawLimit = Number(options.limit);
  const limit = Number.isFinite(rawLimit) ? Math.min(200, Math.max(1, Math.round(rawLimit))) : 20;
  const currentSessionId =
    typeof options.currentSessionId === "string" && options.currentSessionId ? options.currentSessionId : null;
  const targetProjectKey =
    typeof options.projectKey === "string" && options.projectKey.trim() ? options.projectKey.trim() : null;
  const now = Number.isFinite(options.now) ? options.now : Date.now();

  const fileById = new Map();
  for (const item of listSessionFiles()) {
    fileById.set(item.sessionId, { ...item, projectDir: path.basename(path.dirname(item.file)) });
  }

  const db = await openAppDb();
  try {
    const modelCatalog = db ? getModelCatalog(db) : new Map();
    const modelTexts = getQoderModelTexts();
    let appearance = "dark";
    const rows = [];
    const seen = new Set();
    if (db) {
      try {
        appearance = readAppearance(db) || "dark";
        const dbRows = db
          .prepare(
            "select session_id, title, cwd, updated_at, model, execution_target_json from chat_sessions where deleted_at is null order by updated_at desc limit 500",
          )
          .all();
        for (const row of dbRows) {
          if (!row || typeof row.session_id !== "string" || seen.has(row.session_id)) continue;
          let fileItem = fileById.get(row.session_id);
          if (!fileItem) {
            fileItem = wslFileItem(row.session_id, row.execution_target_json, row.cwd);
            if (fileItem) fileById.set(row.session_id, fileItem);
          }
          if (!fileItem) continue;
          const cwd = typeof row.cwd === "string" ? row.cwd : null;
          const projectKey = sessionProjectKey(cwd, fileItem.projectDir);
          if (targetProjectKey && projectKey !== targetProjectKey) continue;
          seen.add(row.session_id);
          rows.push({
            session_id: row.session_id,
            title: typeof row.title === "string" ? row.title : null,
            cwd,
            model: typeof row.model === "string" ? row.model : null,
            updatedAtMs: Number(row.updated_at) || 0,
            projectKey,
          });
          if (rows.length >= limit) break;
        }
        if (!targetProjectKey && currentSessionId && !seen.has(currentSessionId)) {
          const cur = db
            .prepare(
              "select session_id, title, cwd, updated_at, model, execution_target_json from chat_sessions where session_id = ? and deleted_at is null",
            )
            .get(currentSessionId);
          let curFile = cur && typeof cur.session_id === "string" ? fileById.get(cur.session_id) : null;
          if (!curFile && cur && typeof cur.session_id === "string") {
            curFile = wslFileItem(cur.session_id, cur.execution_target_json, cur.cwd);
            if (curFile) fileById.set(cur.session_id, curFile);
          }
          if (cur && typeof cur.session_id === "string" && curFile) {
            const cwd = typeof cur.cwd === "string" ? cur.cwd : null;
            rows.unshift({
              session_id: cur.session_id,
              title: typeof cur.title === "string" ? cur.title : null,
              cwd,
              model: typeof cur.model === "string" ? cur.model : null,
              updatedAtMs: Number(cur.updated_at) || 0,
              projectKey: sessionProjectKey(cwd, curFile.projectDir),
            });
            seen.add(cur.session_id);
          }
        }
      } catch {
        rows.length = 0;
      }
    }
    if (!rows.length) {
      // 应用数据库不可用或没有匹配记录时，按本地转录文件修改时间列出项目会话。
      const fallback = [];
      for (const item of fileById.values()) {
        const projectKey = sessionProjectKey(null, item.projectDir);
        if (targetProjectKey && projectKey !== targetProjectKey) continue;
        try {
          const st = fs.statSync(item.file);
          fallback.push({ session_id: item.sessionId, title: null, cwd: null, model: null, updatedAtMs: st.mtimeMs, projectKey });
        } catch {
          // file vanished
        }
      }
      fallback.sort((a, b) => b.updatedAtMs - a.updatedAtMs);
      for (const row of fallback.slice(0, limit)) rows.push(row);
    }

    const sessions = [];
    for (const row of rows) {
      const fileItem = fileById.get(row.session_id);
      if (!fileItem) continue;
      let fileStat;
      try {
        fileStat = fs.statSync(fileItem.file);
      } catch {
        continue;
      }
      const updatedMs = row.updatedAtMs > 0 ? row.updatedAtMs : fileStat.mtimeMs;
      const projectKey = row.projectKey || sessionProjectKey(row.cwd, fileItem.projectDir);
      const fingerprint = `${updatedMs}|${row.title || ""}|${row.cwd || ""}|${row.model || ""}|${fileStat.size}|${fileStat.mtimeMs}`;
      const cachedEntry = snapshotCache.get(row.session_id);
      let summary;
      let cached = false;
      if (cachedEntry && cachedEntry.fingerprint === fingerprint) {
        summary = { ...cachedEntry.summary };
        cached = true;
      } else {
        const parsed = parseTranscriptFile(fileItem.file) || emptyParse();
        const dbData = db ? readAppDbFrom(db, row.session_id) : emptyAppDb();
        const stats = buildSessionStats(row.session_id, parsed, { ...dbData, appearance });
        const modelInfo = resolveModelInfo({
          dbModel: row.model || dbData.modelKey,
          transcriptModel: parsed.model,
          history: parsed.modelHistory,
          transcriptEffort: parsed.reasoningEffort,
          prefEffort: dbData.reasoningEffort,
          catalog: modelCatalog,
          builtinNames: modelTexts.names,
        });
        summary = {
          sessionId: row.session_id,
          title: sessionTitleOf(stats.title || row.title, row.session_id),
          project: projectNameFrom(row.cwd, fileItem.projectDir),
          projectPath: row.cwd || null,
          projectKey,
          updatedAt: new Date(updatedMs).toISOString(),
          turns: stats.turns,
          steps: stats.steps,
          tokPerSec: stats.tokPerSec,
          totalTokens: stats.totalTokens,
          inputTokens: stats.inputTokens,
          outputTokens: stats.outputTokens,
          cachedTokens: stats.cachedTokens,
          rawOutputTokens: stats.rawOutputTokens,
          genMs: stats.genMs,
          stepSpeedMin: stats.stepSpeedMin,
          stepSpeedMax: stats.stepSpeedMax,
          compactionCount: stats.compactionCount,
          totalTokensEstimated: stats.totalTokensEstimated,
          cacheHit: stats.cacheHit,
          contextPercent: stats.contextPercent,
          contextTokens: stats.contextTokens,
          contextWindow: stats.contextWindow,
          model: stats.model,
          modelDisplay: modelInfo.modelDisplay,
          reasoningEffort: modelInfo.reasoningEffort,
          modelSwitched: modelInfo.modelSwitched,
        };
        snapshotCache.set(row.session_id, { fingerprint, summary });
        if (snapshotCache.size > SNAPSHOT_CACHE_MAX) {
          const oldest = snapshotCache.keys().next().value;
          if (oldest !== undefined) snapshotCache.delete(oldest);
        }
      }
      const isCurrent = row.session_id === currentSessionId;
      const active = isCurrent || now - updatedMs <= SESSION_ACTIVE_WINDOW_MS;
      sessions.push({ ...summary, current: isCurrent, active, cached });
    }

    return {
      appearance,
      currentSessionId: sessions.some((session) => session.current) ? currentSessionId : null,
      generatedAt: new Date(now).toISOString(),
      activeWindowMinutes: SESSION_ACTIVE_WINDOW_MS / 60000,
      sessions,
    };
  } finally {
    if (db) {
      try {
        db.close();
      } catch {
        // ignore
      }
    }
  }
}

export async function getProjectStats(projectKey) {
  const key = typeof projectKey === "string" ? projectKey.trim() : "";
  if (!key) return null;
  const data = await listProjectSessions({ limit: 200, projectKey: key });
  const sessions = data.sessions;
  let turns = 0;
  let steps = 0;
  let totalTokens = 0;
  let inputTokens = 0;
  let outputTokens = 0;
  let cachedTokens = 0;
  let rawOutputTokens = 0;
  let genMs = 0;
  let compactionCount = 0;
  let maxSpeed = null;
  let minSpeed = null;
  for (const session of sessions) {
    turns += Number(session.turns) || 0;
    steps += Number(session.steps) || 0;
    totalTokens += Number(session.totalTokens) || 0;
    inputTokens += Number(session.inputTokens) || 0;
    outputTokens += Number(session.outputTokens) || 0;
    cachedTokens += Number(session.cachedTokens) || 0;
    rawOutputTokens += Number(session.rawOutputTokens) || 0;
    genMs += Number(session.genMs) || 0;
    compactionCount += Number(session.compactionCount) || 0;
    if (typeof session.stepSpeedMax === "number" && Number.isFinite(session.stepSpeedMax)) {
      if (maxSpeed === null || session.stepSpeedMax > maxSpeed) maxSpeed = session.stepSpeedMax;
    }
    if (typeof session.stepSpeedMin === "number" && Number.isFinite(session.stepSpeedMin) && session.stepSpeedMin > 0) {
      if (minSpeed === null || session.stepSpeedMin < minSpeed) minSpeed = session.stepSpeedMin;
    }
  }
  const cacheHit = inputTokens > 0 ? round(clamp(cachedTokens / inputTokens, 0, 1), 4) : 0;
  const tokPerSecAvg = genMs > 0 && rawOutputTokens > 0 ? round(rawOutputTokens / (genMs / 1000), 1) : 0;
  return {
    projectKey: key,
    project: sessions[0]?.project || null,
    projectPath: sessions[0]?.projectPath || null,
    generatedAt: new Date().toISOString(),
    sessionCount: sessions.length,
    turns,
    steps,
    totalTokens,
    inputTokens,
    outputTokens,
    cachedTokens,
    cacheHit,
    compactionCount,
    tokPerSecAvg,
    tokPerSecMax: maxSpeed === null ? null : round(maxSpeed, 1),
    tokPerSecMin: minSpeed === null ? null : round(minSpeed, 1),
    totalTokensEstimated: sessions.some((session) => session.totalTokensEstimated),
  };
}
