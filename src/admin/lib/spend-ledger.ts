// Spend/failover ledger: append-only JSONL shared with the Admin container via
// ~/.config/opencode (the same shared path as routing.json). No model IDs are
// hardcoded here; every line records what the live session actually used.
export type LedgerEvent =
  | "fallback"
  | "caller-fallback"
  | "fallback-skip"
  | "chain-exhausted";

export type LedgerLine = {
  t: string;
  agent: string;
  event: LedgerEvent;
  model?: string;
  reason?: string;
  inputTokens?: number;
  outputTokens?: number;
};

const LEDGER_PATH = "$HOME/.config/opencode/agent-spend-ledger.jsonl";

function resolveLedgerPath(): string {
  const override = process.env.SPEND_LEDGER_PATH;
  if (override && override.length > 0) return override;
  return LEDGER_PATH.replace("$HOME", process.env.HOME ?? "/home/devuser");
}
const PRUNE_AFTER_DAYS = 30;
let appendCount = 0;

function fs(): typeof import("node:fs") {
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  return require("node:fs") as typeof import("node:fs");
}

export function ledgerPath(): string {
  return resolveLedgerPath();
}

export function appendLedger(line: Omit<LedgerLine, "t">): void {
  try {
    const full: LedgerLine = { t: new Date().toISOString(), ...line };
    fs().appendFileSync(resolveLedgerPath(), JSON.stringify(full) + "\n");
    appendCount += 1;
    if (appendCount % 100 === 0) pruneLedger();
  } catch {}
}

export function pruneLedger(nowMs: number = Date.now()): void {
  try {
    const path = resolveLedgerPath();
    const f = fs();
    if (!f.existsSync(path)) return;
    const cutoff = nowMs - PRUNE_AFTER_DAYS * 24 * 60 * 60 * 1000;
    const kept = f.readFileSync(path, "utf-8").split("\n").filter((raw) => {
      if (!raw.trim()) return false;
      try {
        const parsed = JSON.parse(raw) as { t?: string };
        if (typeof parsed.t !== "string") return true;
        return Date.parse(parsed.t) >= cutoff;
      } catch {
        return true;
      }
    });
    f.writeFileSync(path, kept.length ? kept.join("\n") + "\n" : "");
  } catch {}
}

export type AgentLedgerSummary = {
  readonly agent: string;
  readonly events: number;
  readonly fallbacks: number;
  readonly callerFallbacks: number;
  readonly skips: number;
  readonly models: readonly string[];
};

/**
 * Cross-isolate action claim. The host may run several setup() loops (or
 * workers) in this container; in-memory guards cannot coordinate those, so
 * the fallback action itself is claimed with an atomic mkdir under /tmp
 * (container-local, shared by every loop in this container). First claim
 * wins; losers skip with a duplicate-action skip line.
 */
export function claimFallbackAction(sessionID: string, key: string): boolean {
  const safe = `${sessionID}-${key}`.replace(/[^A-Za-z0-9_-]/g, "_");
  try {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    (require("node:fs") as typeof import("node:fs")).mkdirSync(`/tmp/b1-claim-${safe}`);
    return true;
  } catch {
    return false;
  }
}

export function releaseFallbackClaims(sessionID: string): void {
  try {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    const fs = require("node:fs") as typeof import("node:fs");
    const prefix = `b1-claim-${sessionID}-`;
    for (const f of fs.readdirSync("/tmp")) {
      if (typeof f === "string" && f.startsWith(prefix)) {
        fs.rmSync(`/tmp/${f}`, { recursive: true, force: true });
      }
    }
    // Opportunistic prune of stale claims (older than 1h) from dead sessions.
    const now = Date.now();
    for (const f of fs.readdirSync("/tmp")) {
      if (typeof f !== "string" || !f.startsWith("b1-claim-")) continue;
      try {
        if (now - fs.statSync(`/tmp/${f}`).mtimeMs > 3_600_000) fs.rmSync(`/tmp/${f}`, { recursive: true, force: true });
      } catch {}
    }
  } catch {}
}

export function summarizeLedger(raw: string): AgentLedgerSummary[] {
  const byAgent = new Map<string, { events: number; fallbacks: number; callerFallbacks: number; skips: number; models: Set<string> }>();
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    let parsed: LedgerLine;
    try {
      parsed = JSON.parse(line) as LedgerLine;
    } catch {
      continue;
    }
    if (!parsed.agent) continue;
    let acc = byAgent.get(parsed.agent);
    if (!acc) {
      acc = { events: 0, fallbacks: 0, callerFallbacks: 0, skips: 0, models: new Set() };
      byAgent.set(parsed.agent, acc);
    }
    acc.events += 1;
    if (parsed.event === "fallback") acc.fallbacks += 1;
    if (parsed.event === "caller-fallback") acc.callerFallbacks += 1;
    if (parsed.event === "fallback-skip") acc.skips += 1;
    if (parsed.model) acc.models.add(parsed.model);
  }
  return [...byAgent.entries()].map(([agent, acc]) => ({
    agent,
    events: acc.events,
    fallbacks: acc.fallbacks,
    callerFallbacks: acc.callerFallbacks,
    skips: acc.skips,
    models: [...acc.models].sort(),
  }));
}
