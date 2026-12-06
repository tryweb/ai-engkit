import type { ExecResult } from "./docker";

export interface FallbackModelEntry {
  readonly model: string;
  readonly variant?: string;
}

export interface AgentModelChange {
  readonly agent: string;
  readonly entries: readonly FallbackModelEntry[];
}

export interface ResolvedModel {
  readonly modelID: string;
  readonly providerID: string;
}

export interface AgentModelEntry {
  readonly name: string;
  readonly configured: readonly FallbackModelEntry[];
  /** Agent-level model reported by OpenCode's /api/agent endpoint, before per-request V2 routing. */
  readonly resolved: ResolvedModel | null;
  /** Model metadata reported by the most recent successful request for this agent. */
  readonly requestVerified: ResolvedModel | null;
  readonly lastSuccessfulRequestAt: number | null;
  readonly providerConnected: boolean;
  readonly source: "configured" | "inherited" | "plugin";
  readonly pinned: boolean;
  readonly invalid: boolean;
  readonly effectiveness: "effective" | "runtime_mismatch" | "awaiting_request" | "invalid" | "plugin" | "unverified";
}

export interface AgentModelConfig {
  readonly model?: string;
  readonly variant?: string;
  readonly models?: readonly FallbackModelEntry[];
  readonly invalid: boolean;
}

export type ApplyResult =
  | {
      readonly ok: true;
      readonly status: "configured" | "verified" | "cleared";
      readonly resolved: ResolvedModel | null;
      readonly requestVerified: ResolvedModel | null;
    }
  | {
      readonly ok: true;
      readonly status: "applied_with_quota_warning";
      readonly resolved: ResolvedModel | null;
      readonly requestVerified: ResolvedModel | null;
      readonly warning: string;
    }
  | {
      readonly ok: false;
      readonly status: "runtime_mismatch";
      readonly configured: string;
      readonly resolved: ResolvedModel | null;
      readonly requestVerified: ResolvedModel | null;
      readonly error: string;
    }
  | { readonly ok: false; readonly status: "write_failed"; readonly error: string }
  | { readonly ok: false; readonly status: "restart_failed"; readonly error: string }
  | { readonly ok: false; readonly status: "rollback_failed"; readonly error: string }
  | { readonly ok: false; readonly status: "probe_failed"; readonly error: string }
  | { readonly ok: false; readonly status: "unverified"; readonly error: string };

export interface AgentModelsDeps {
  readonly exec: (command: string, timeoutMs?: number) => Promise<ExecResult>;
  readonly restart: () => Promise<{ readonly ok: true } | { readonly ok: false; readonly error: string }>;
  readonly readEnv: () => Record<string, string>;
  /** Local lock directory; defaults to the current user's reconciliation lock. */
  readonly reconcileLockPath?: string;
}

export const MANAGED_OPENCODE_DIR = "$HOME/.config/openchamber/managed-opencode";

/**
 * Shell fragment enumerating managed-OpenCode registry entries (pid files)
 * newest-first. OpenChamber >= 2.8.2 scopes the registry per runtime
 * ($MANAGED_DIR/web/<pid>.json); a flat *.json glob only sees stale
 * pre-2.8.2 entries, so every consumer must use this recursive form.
 */
export function managedRegistryFindShell(dir = "$HOME/.config/openchamber/managed-opencode"): string {
  return `find ${dir} -maxdepth 2 -type f -name '*.json' -printf '%T@ %p\\n' 2>/dev/null | sort -rn | cut -d' ' -f2-`;
}

/** TS-template-literal spelling: $(find ...) with interpolation intact.
 * NOTE: inside a TS template literal, `\\$` emits a literal backslash + `$`
 * (i.e. `\$(`), which under `sh -c` is an *escaped* substitution — dash
 * prints it literally and the loop iterates over the find output text.
 * The correct emission is `\$(` with a SINGLE backslash (shell-escaped `$`),
 * so this function is written with `\$` (not `\\$`). Do not "fix" it. */
export function managedRegistryFindTS(dir: string = MANAGED_OPENCODE_DIR): string {
  return `\$(find ${dir} -maxdepth 2 -type f -name '*.json' -printf '%T@ %p\\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)`;
}

/** Newest-first registry entry, for `latest="$(... | head -n1)"` use. */
export function managedRegistryLatestTS(dirExpr: string): string {
  return `$(find "${dirExpr}" -maxdepth 2 -type f -name '*.json' -printf '%T@ %p\\n' 2>/dev/null | sort -rn | cut -d' ' -f2- | head -n1)`;
}
export const VARIANTS = ["low", "medium", "high", "xhigh", "max"] as const;

// V2 native routing configuration.
export const ROUTING_CONFIG = "~/.config/opencode/routing.json";
export const OPENCODE_JSON = "~/.config/opencode/opencode.json";

export const NATIVE12_AGENTS = [
  "plan",
  "prometheus",
  "explore",
  "oracle",
  "librarian",
  "multimodal-looker",
  "metis",
  "momus",
  "sisyphus",
  "hephaestus",
  "atlas",
  "sisyphus-junior",
] as const;

export const V2_SUBAGENT_AGENTS = [
  "general", "explore", "librarian", "metis", "momus",
  "multimodal-looker", "oracle", "prometheus",
] as const;
export const V2_HIDDEN_MECHANISM_AGENTS = ["build", "compaction", "title", "summary"] as const;

// V2 built-ins that share the same chain namespace (B1 §4.3) — kept separate
// from NATIVE12 for UI filtering but valid as routing keys.
export const V2_BUILTIN_AGENTS = ["build", "general", "scout", "compaction", "title", "summary"] as const;

// ── Chain types per trial/B1-ROUTING-SPEC.md:§4.4 ──
export interface ChainEntry {
  readonly model: string;
  readonly variant?: string;
  readonly reasoningEffort?: string;
  readonly textVerbosity?: string;
  readonly reasoningSummary?: string;
  readonly temperature?: number;
  readonly top_p?: number;
  readonly maxTokens?: number;
  readonly thinking?: { readonly type: "enabled" | "disabled"; readonly budgetTokens?: number };
}

export interface AgentChain {
  readonly chain: readonly ChainEntry[];
  readonly cooldownSeconds?: number;
  readonly maxFallbackAttempts?: number;
  readonly notifyOnFallback?: boolean;
}

export interface RoutingDefaults {
  readonly cooldownSeconds?: number;
  readonly maxFallbackAttempts?: number;
  readonly notifyOnFallback?: boolean;
}

export interface RoutingConfig {
  readonly version: number;
  readonly defaults?: RoutingDefaults;
  readonly chains: Record<string, AgentChain>;
  readonly $schema?: string;
}

export interface PerAgentError {
  readonly agent: string;
  readonly errors: readonly string[];
}

export type VerificationMode = "readiness" | "inference";
export const VERIFICATION_MODES = ["readiness", "inference"] as const;

export function parseVerificationMode(value: unknown): VerificationMode | null {
  if (value === undefined) return "readiness";
  if (typeof value === "string" && (value === "readiness" || value === "inference")) return value;
  return null;
}
