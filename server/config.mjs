// User settings for the rich status bar (mode + per-segment toggles).
// Stored as JSON under the Qoder home directory; override with
// QODER_RICH_STATUS_CONFIG for tests.

import fs from "node:fs";
import path from "node:path";
import { qoderHome } from "./stats.mjs";

export const MODES = ["rich", "simple", "off"];
export const SEGMENT_KEYS = [
  "status",
  "model",
  "title",
  "workspace",
  "turns",
  "time",
  "speed",
  "io",
  "cache",
  "context",
  "ai",
  "credits",
  "errors",
];

export function defaultConfig() {
  const segments = {};
  for (const key of SEGMENT_KEYS) segments[key] = true;
  return { mode: "rich", segments };
}

function configPath() {
  return process.env.QODER_RICH_STATUS_CONFIG || path.join(qoderHome(), "rich-status-bar.json");
}

function normalize(raw) {
  const out = defaultConfig();
  if (raw && typeof raw === "object") {
    if (typeof raw.mode === "string" && MODES.includes(raw.mode)) out.mode = raw.mode;
    if (raw.segments && typeof raw.segments === "object") {
      for (const key of SEGMENT_KEYS) {
        if (typeof raw.segments[key] === "boolean") out.segments[key] = raw.segments[key];
      }
    }
  }
  return out;
}

export function loadConfig() {
  try {
    return normalize(JSON.parse(fs.readFileSync(configPath(), "utf8")));
  } catch {
    return defaultConfig();
  }
}

export function saveConfig(next) {
  const cfg = normalize(next);
  const file = configPath();
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify(cfg, null, 2));
  } catch {
    // read-only or locked config: keep serving defaults
  }
  return cfg;
}

export function applyPatch(patch) {
  const cur = loadConfig();
  if (patch && typeof patch === "object") {
    if (typeof patch.mode === "string" && MODES.includes(patch.mode)) cur.mode = patch.mode;
    if (patch.segments && typeof patch.segments === "object") {
      for (const key of SEGMENT_KEYS) {
        if (typeof patch.segments[key] === "boolean") cur.segments[key] = patch.segments[key];
      }
    }
  }
  return saveConfig(cur);
}
