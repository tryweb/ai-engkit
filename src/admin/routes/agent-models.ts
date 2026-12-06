import { Hono } from "hono";
import {
  collectAgentModelState,
  createAgentModelsLib,
  validateFallbackModels,
  REAL_DEPS,
  type AgentModelsDeps,
  type ApplyResult,
  type ApplyJob,
} from "../lib/agent-models";
import { parseVerificationMode, type VerificationMode } from "../lib/agent-model-types";
import { createAgentModelReconciler } from "../lib/agent-model-reconciler";
import { listUnhealthyModels, parseModelReference, probeModel } from "../lib/model-probe";
import { AgentModelsPage } from "../views/agent-models";
import { validateAgentChain } from "../lib/agent-model-config";
import { readAgentModelPolicy, writeAgentModelPolicy } from "../lib/agent-model-policy";
import { setPinnedAgent } from "../lib/agent-model-pinned";

function normalizeChainEntries(raw: Record<string, unknown>): Array<{ model: string; variant?: string }> | null {
  const chain = (raw.chain ?? raw.entries) as unknown;
  if (!Array.isArray(chain)) return null;
  return chain as Array<{ model: string; variant?: string }>;
}

const AGENT_KEY_PATTERN = /^[a-z0-9][a-z0-9-]*$/;
const ALLOWED_MODES = new Set(["free", "economy", "performance"] as const);
type SuggestionMode = "free" | "economy" | "performance";

function validateSuggestionBody(
  body: unknown,
): { readonly providers: readonly string[] | null; readonly mode?: SuggestionMode } | string {
  if (body === undefined || body === null) return { providers: null };
  if (typeof body !== "object" || Array.isArray(body)) return "Request body must be a JSON object";
  const record = body as Record<string, unknown>;
  const providersRaw = record.providers;
  let providers: readonly string[] | null = null;
  if (providersRaw !== undefined) {
    if (!Array.isArray(providersRaw) || providersRaw.some((provider) => typeof provider !== "string" || provider.trim().length === 0)) {
      return "providers must be an array of non-empty strings";
    }
    providers = [...new Set(providersRaw.map((provider) => provider.trim()))];
  }
  const modeRaw = record.mode;
  if (modeRaw !== undefined) {
    if (typeof modeRaw !== "string" || !ALLOWED_MODES.has(modeRaw as SuggestionMode)) {
      return "mode must be one of free, economy, performance";
    }
    return { providers, mode: modeRaw as SuggestionMode };
  }
  return { providers };
}

function validateBatchBody(body: unknown): { changes: Array<{ agent: string; entries: Array<{ model: string; variant?: string }> }>; verification: VerificationMode } | string {
  if (typeof body !== "object" || body === null || Array.isArray(body)) return "Request body must be a JSON object with changes array";
  const record = body as Record<string, unknown>;
  if (!Array.isArray(record.changes)) return "changes must be an array";
  const changes = record.changes as unknown[];
  for (const item of changes) {
    if (typeof item !== "object" || item === null || Array.isArray(item)) return "each change must be an object with agent and entries";
    const change = item as Record<string, unknown>;
    const agent = change.agent;
    if (typeof agent !== "string" || !AGENT_KEY_PATTERN.test(agent.trim())) return "each change requires a valid agent name";
    const entries = normalizeChainEntries(change);
    if (entries === null) return `agent ${agent}: entries must be an array of { model, variant? }`;
    if (entries.length !== 0) {
      const err = validateAgentChain(entries);
      if (err !== null) return `agent ${agent}: ${err}`;
    }
  }
  if (record.verification !== undefined) {
    const verification = parseVerificationMode(record.verification);
    if (verification === null) return "verification must be \"readiness\" or \"inference\"";
    return { changes: (changes as Array<Record<string, unknown>>).map((c) => ({ agent: (c.agent as string).trim(), entries: normalizeChainEntries(c as Record<string, unknown>)! })), verification };
  }
  return { changes: (changes as Array<Record<string, unknown>>).map((c) => ({ agent: (c.agent as string).trim(), entries: normalizeChainEntries(c as Record<string, unknown>)! })), verification: "readiness" };
}

function parseSingleVerification(body: unknown): VerificationMode | string {
  if (typeof body !== "object" || body === null || Array.isArray(body)) return "readiness";
  const record = body as Record<string, unknown>;
  if (record.verification === undefined) return "readiness";
  const verification = parseVerificationMode(record.verification);
  if (verification === null) return "verification must be \"readiness\" or \"inference\"";
  return verification;
}

const MAX_VERIFY_TARGETS = 12;
const VERIFY_TOTAL_DEADLINE_MS = 300_000;

function parseVerifyBody(body: unknown): { readonly agents: readonly string[] | null; readonly verification: VerificationMode } | string {
  if (body === null || body === undefined) return { agents: null, verification: "inference" };
  if (typeof body !== "object" || Array.isArray(body)) return "Request body must be a JSON object";
  const record = body as Record<string, unknown>;
  let agents: readonly string[] | null = null;
  if (record.agents !== undefined) {
    if (!Array.isArray(record.agents)) return "agents must be an array of valid agent names";
    const raw = record.agents as unknown[];
    if (raw.length === 0) {
      agents = null;
    } else {
      const cleaned: string[] = [];
      for (const entry of raw) {
        if (typeof entry !== "string" || entry.trim().length === 0 || !AGENT_KEY_PATTERN.test(entry.trim())) {
          return "agents must be an array of valid agent names";
        }
        cleaned.push(entry.trim());
      }
      agents = [...new Set(cleaned)];
    }
  }
  let verification: VerificationMode = "inference";
  if (record.verification !== undefined) {
    const parsed = parseVerificationMode(record.verification);
    if (parsed === null) return "verification must be \"readiness\" or \"inference\"";
    verification = parsed;
  }
  return { agents, verification };
}

export function createAgentModelsRoutes(deps: AgentModelsDeps): Hono {
  const lib = createAgentModelsLib(deps);
  const reconciler = createAgentModelReconciler(deps);
  const agentModels = new Hono();

  agentModels.get("/api/agent-models", async (c) => {
    const password = lib.getServerPassword();
    const state = await collectAgentModelState(lib, password);
    return c.json(state);
  });

  agentModels.post("/api/agent-models/suggestions", async (c) => {
    const body: unknown = await c.req.json().catch(() => null);
    const parsed = validateSuggestionBody(body);
    if (typeof parsed === "string") return c.json({ error: parsed }, 400);

    const password = lib.getServerPassword();
    if (password === null) return c.json({ error: "OPENCODE_SERVER_PASSWORD is not set in .env" }, 409);
    const state = await collectAgentModelState(lib, password);
    if (!state.catalogAvailable) return c.json({ error: "model catalog unavailable" }, 409);

    const connected = new Set(state.providers);
    const unknown = parsed.providers?.find((provider) => !connected.has(provider));
    if (unknown !== undefined) return c.json({ error: `provider ${unknown} is not connected` }, 400);
    const selected = parsed.providers === null || parsed.providers.length === 0
      || parsed.providers.length === state.providers.length
      ? null
      : parsed.providers;
    if (parsed.mode !== undefined) {
      const out = await reconciler.suggestExplicit(parsed.mode, selected);
      const suggestions: Record<string, { readonly model: string; readonly metadata: { readonly inputPrice: number | null; readonly outputPrice: number | null; readonly contextLimit: number | null; readonly outputLimit: number | null; readonly reasoning: boolean | null; readonly toolCall: boolean | null; readonly structuredOutput: boolean | null; readonly deprecated: boolean }; readonly reason: string; readonly heuristic: boolean }> = {};
      for (const [agent, entry] of out.suggestions) {
        suggestions[agent] = {
          model: entry.model,
          metadata: { ...entry.metadata },
          reason: entry.reason,
          heuristic: entry.heuristic,
        };
      }
      return c.json({
        mode: out.mode,
        providers: [...out.providers],
        sourceStatus: out.sourceStatus,
        sourceAgeMs: out.sourceAgeMs,
        warnings: [...out.warnings],
        suggestions,
      });
    }
    const suggestions = await reconciler.suggest(selected);
    const result: Record<string, readonly { readonly model: string; readonly variant?: string }[]> = {};
    for (const [agent, entries] of suggestions) result[agent] = entries;
    return c.json({ suggestions: result, providers: state.providers });
  });

  agentModels.get("/api/agent-models/policy", async (c) => {
    const mode = await readAgentModelPolicy(deps);
    return c.json({ mode });
  });

  agentModels.put("/api/agent-models/policy", async (c) => {
    const body: unknown = await c.req.json().catch(() => null);
    if (typeof body !== "object" || body === null || Array.isArray(body)) {
      return c.json({ error: "Request body must be a JSON object" }, 400);
    }
    const mode = (body as Record<string, unknown>).mode;
    if (typeof mode !== "string" || !ALLOWED_MODES.has(mode as SuggestionMode)) {
      return c.json({ error: "mode must be one of free, economy, performance" }, 400);
    }
    const result = await writeAgentModelPolicy(deps, mode as SuggestionMode);
    if (!result.ok) return c.json({ error: result.error ?? "policy write failed" }, 500);
    return c.json({ mode });
  });

  // Batch endpoint: single restart for N changes
  agentModels.put("/api/agent-models", async (c) => {
    const body: unknown = await c.req.json().catch(() => null);
    const parsed = validateBatchBody(body);
    if (typeof parsed === "string") {
      return c.json({ error: parsed }, 400);
    }
    if (parsed.changes.length === 0) return c.json({ results: {} });

    const password = lib.getServerPassword();
    if (password === null) {
      return c.json(
        {
          error:
            "OPENCODE_SERVER_PASSWORD is not set in .env — live verification and restart-on-save are unavailable. Set it via the Environment page to enable applying agent models.",
        },
        409,
      );
    }

    const state = await collectAgentModelState(lib, password);
    const knownAgents = new Set(state.agents.map((entry) => entry.name));
    for (const change of parsed.changes) {
      const agent = change.agent.trim();
      if (!knownAgents.has(agent)) {
        return c.json({ error: `agent ${agent} is not a configurable live subagent` }, 403);
      }
    }
    if (!state.catalogAvailable && parsed.changes.some((change) => change.entries.length > 0)) {
      return c.json({ error: "model catalog unavailable" }, 409);
    }
    const catalog = new Set(state.catalog);
    for (const change of parsed.changes) {
      if (change.entries.some((entry) => !catalog.has(entry.model))) {
        return c.json({ error: `model ${change.entries.find((e) => !catalog.has(e.model))?.model} is not available in the current environment catalog` }, 400);
      }
    }

    // Async apply: write chains sync (fast, <30s), restart+verify in the
    // background. The old single-PUT shape held the connection 150s+, past
    // every reverse-proxy default timeout (Nginx 60s) — the browser got an
    // HTML timeout page instead of JSON. Now PUT returns 202 immediately
    // and the UI polls GET /api/agent-models/apply/:jobId.
    const batchChanges = parsed.changes.map((change) => ({ agent: change.agent.trim(), entries: change.entries }));
    const started = await lib.applyBatchStart(
      batchChanges,
      parsed.verification,
      // writePhase: snapshot + write all chains (no restart yet)
      async (cs) => {
        const written: string[] = [];
        const failed: Record<string, string> = {};
        const snap = await lib.snapshotRoutingConfig();
        if (snap === null) {
          for (const ch of cs) failed[ch.agent] = "could not snapshot routing config before applying";
          return { ok: false, written, failed, snapshot: null, changes: cs };
        }
        for (const ch of cs) {
          const chain = ch.entries;
          if (chain.length > 0) {
            const chainErr = validateAgentChain(chain as never);
            if (chainErr !== null) { failed[ch.agent] = chainErr; continue; }
          }
          const w = await lib.writeAgentChain(ch.agent, chain as never);
          if (!w.ok) { failed[ch.agent] = w.error ?? "routing write failed"; continue; }
          written.push(ch.agent);
        }
        if (written.length === 0) return { ok: false, written, failed, snapshot: null, changes: cs };
        return { ok: true, written, failed, snapshot: snap, changes: cs };
      },
      // finishPhase: restart + verify each written agent, then pin
      async (job, snapshot, frozenChanges) => {
        const snap = snapshot;
        const t0 = Date.now();
        const step = (m: string) => console.error(`[apply-job ${job.id}] ${(Date.now() - t0) / 1000}s ${m}`);
        const effectiveChanges = frozenChanges;
        const results: Record<string, ApplyResult> = {};
        if (snap === null) {
          for (const a of job.agents) results[a] = { ok: false, status: "write_failed", error: "missing routing snapshot" };
          job.status = "failed";
          job.done = { results, finishedAt: Date.now() };
          return;
        }
        step("restart begin");
        const restart = await deps.restart();
        step(`restart done ok=${!("error" in restart)}`);
        if ("error" in restart) {
          const rb = await lib.restoreRoutingConfig(snap);
          for (const a of job.agents) {
            results[a] = rb.ok
              ? { ok: false, status: "restart_failed", error: restart.error }
              : { ok: false, status: "rollback_failed", error: `${restart.error}; ${rb.error ?? "rollback failed"}` };
          }
          job.status = "failed";
          job.done = { results, finishedAt: Date.now() };
          return;
        }
        let allOk = true;
        for (const a of job.agents) {
          const entries = effectiveChanges.find((ch) => ch.agent === a)?.entries ?? [];
          step(`verify begin ${a}`);
          const r = await lib.verifyAgent(a, entries, job.verification);
          step(`verify done ${a} ok=${r.ok} status=${r.status}`);
          results[a] = r;
          if (!r.ok) allOk = false;
          else {
            const change = effectiveChanges.find((ch) => ch.agent === a);
            await setPinnedAgent(deps, a, (change?.entries.length ?? 0) > 0);
          }
        }
        job.status = allOk ? "done" : "failed";
        job.done = { results, finishedAt: Date.now() };
        step(`job ${job.status}`);
      },
    );
    return c.json({ jobId: started.jobId, written: started.written, failed: started.failed }, 202);
  });

  // Poll endpoint for an async apply job. 404 unknown id (e.g. admin
  // restarted mid-job) — the UI reports it explicitly instead of hanging.
  agentModels.get("/api/agent-models/apply/:jobId", async (c) => {
    const job: ApplyJob | null = lib.getApplyJob(c.req.param("jobId"));
    if (job === null) return c.json({ error: "unknown apply job (admin may have restarted)" }, 404);
    if (job.done === null) {
      return c.json({ jobId: job.id, status: job.status, agents: job.agents, startedAt: job.startedAt });
    }
    return c.json({ jobId: job.id, status: job.status, agents: job.agents, startedAt: job.startedAt, done: { results: job.done.results, finishedAt: job.done.finishedAt }, results: job.done.results, finishedAt: job.done.finishedAt, error: job.error });
  });

  agentModels.put("/api/agent-models/:agent", async (c) => {
    const agent = c.req.param("agent").trim();
    if (!AGENT_KEY_PATTERN.test(agent)) {
      return c.json({ error: "invalid agent name" }, 400);
    }

    const body: unknown = await c.req.json().catch(() => null);
    const verificationRaw = parseSingleVerification(body);
    if (typeof verificationRaw === "string" && verificationRaw.startsWith("verification")) {
      return c.json({ error: verificationRaw }, 400);
    }
    const verification: VerificationMode = verificationRaw === "inference" ? "inference" : "readiness";
    if (body !== null && typeof body === "object" && !Array.isArray(body)) {
      const br = body as Record<string, unknown>;
      const ent = normalizeChainEntries(br);
      if (ent === null && br.entries !== undefined && br.chain !== undefined) {
        return c.json({ error: "entries must be an array of { model, variant? }" }, 400);
      }
      if (ent !== null) {
        if (ent.length !== 0) {
          const e = validateAgentChain(ent);
          if (e !== null) return c.json({ error: e }, 400);
        }
      } else {
        const error = validateFallbackModels(body);
        if (error !== null) return c.json({ error }, 400);
      }
    } else {
      const error = validateFallbackModels(body);
      if (error !== null) return c.json({ error }, 400);
    }

    const password = lib.getServerPassword();
    if (password === null) {
      return c.json(
        {
          error:
            "OPENCODE_SERVER_PASSWORD is not set in .env — live verification and restart-on-save are unavailable. Set it via the Environment page to enable applying agent models.",
        },
        409,
      );
    }

    const rawBody = body as Record<string, unknown>;
    const entries = (normalizeChainEntries(rawBody) ?? (rawBody.entries as Array<{ model: string; variant?: string }>) ?? []) as Array<{ model: string; variant?: string }>;
    const state = await collectAgentModelState(lib, password);
    if (!state.agents.some((entry) => entry.name === agent)) {
      return c.json({ error: "agent is not a configurable live subagent" }, 403);
    }
    if (!state.catalogAvailable && entries.length > 0) {
      return c.json({ error: "model catalog unavailable" }, 409);
    }
    const catalog = new Set(state.catalog);
    if (entries.some((entry) => !catalog.has(entry.model))) {
      return c.json({ error: "model is not available in the current environment catalog" }, 400);
    }

    const result = await reconciler.applyAgent(agent, entries, verification);
    if (result.ok) {
      await setPinnedAgent(deps, agent, entries.length > 0);
    }
    return c.json(result);
  });

  agentModels.post("/api/agent-models/verify", async (c) => {
    const body: unknown = await c.req.json().catch(() => null);
    const parsed = parseVerifyBody(body);
    if (typeof parsed === "string") {
      return c.json({ error: parsed }, 400);
    }
    const { agents: requestedAgents, verification } = parsed;
    const password = lib.getServerPassword();
    if (password === null) return c.json({ error: "OPENCODE_SERVER_PASSWORD is not set in .env" }, 409);
    const state = await collectAgentModelState(lib, password);

    const configurableNames = new Set(state.agents.map((entry) => entry.name));
    const configuredByAgent = new Map(state.agents.map((entry) => [entry.name, entry.configured] as const));

    let targetAgents: readonly string[];
    if (requestedAgents === null || requestedAgents.length === 0) {
      targetAgents = state.agents.filter((entry) => (configuredByAgent.get(entry.name)?.length ?? 0) > 0).map((entry) => entry.name);
    } else {
      const unknown = requestedAgents.find((agent) => !configurableNames.has(agent));
      if (unknown !== undefined) {
        return c.json({ error: `agent ${unknown} is not a configurable live subagent` }, 400);
      }
      targetAgents = requestedAgents;
    }

    if (targetAgents.length === 0) {
      return c.json({ verification, results: {}, summary: { total: 0, healthy: 0, configured: 0, unconfigured: 0, failed: 0, verification } });
    }

    if (targetAgents.length > MAX_VERIFY_TARGETS) {
      return c.json({ error: `too many agents to verify: ${targetAgents.length} exceeds limit ${MAX_VERIFY_TARGETS}` }, 400);
    }

    const deadlineAt = Date.now() + VERIFY_TOTAL_DEADLINE_MS;

    const results: Record<string, { readonly model: string | null; readonly requestModel?: string; readonly status: string; readonly reason?: string; readonly verification: VerificationMode }> = {};
    for (const agent of targetAgents) {
      const entries = configuredByAgent.get(agent) ?? [];
      const model = entries[0]?.model ?? null;
      if (model === null) {
        results[agent] = { model: null, status: "unconfigured", reason: "agent has no configured primary model", verification };
        continue;
      }
      let check: ApplyResult;
      if (verification === "inference") {
        const remainingMs = deadlineAt - Date.now();
        if (remainingMs <= 0) {
          results[agent] = { model, status: "unverified", reason: "verification deadline exceeded", verification };
          continue;
        }
        let timer: ReturnType<typeof setTimeout> | undefined;
        try {
          check = await Promise.race([
            lib.verifyAgent(agent, entries, verification),
            new Promise<ApplyResult>((resolve) => {
              timer = setTimeout(() => resolve({ ok: false, status: "unverified", error: "verification deadline exceeded" }), remainingMs);
            }),
          ]);
        } finally {
          if (timer !== undefined) clearTimeout(timer);
        }
      } else {
        check = await lib.verifyAgent(agent, entries, verification);
      }
      const requestVerified = "requestVerified" in check ? check.requestVerified : null;
      const requestModel = requestVerified === null
        ? undefined
        : `${requestVerified.providerID}/${requestVerified.modelID}`;
      const status = check.ok
        ? verification === "readiness" || check.status === "configured" ? "configured" : "healthy"
        : check.status;
      const reason = "error" in check
        ? check.error
        : verification === "readiness" || check.status === "configured"
          ? "provider connected; no SubAgent request was sent"
          : undefined;
      results[agent] = { model, ...(requestModel !== undefined ? { requestModel } : {}), status, ...(reason !== undefined ? { reason } : {}), verification };
    }

    const summary = {
      total: targetAgents.length,
      healthy: Object.values(results).filter((entry) => entry.status === "healthy").length,
      configured: Object.values(results).filter((entry) => entry.status === "configured").length,
      unconfigured: Object.values(results).filter((entry) => entry.status === "unconfigured").length,
      failed: Object.values(results).filter((entry) => !["healthy", "configured", "unconfigured"].includes(entry.status)).length,
      verification,
    };

    return c.json({ verification, results, summary });
  });

  agentModels.get("/api/agent-models/unhealthy", async (c) => {
    const unhealthy = await listUnhealthyModels(deps);
    return c.json({ unhealthy: [...unhealthy] });
  });

  agentModels.get("/api/agent-models/verify-model", async (c) => {
    const modelRef = c.req.query("model");
    if (!modelRef) return c.json({ error: "model parameter required" }, 400);

    const ref = parseModelReference(modelRef);
    if (ref === null) return c.json({ error: "invalid model format — expected provider/model" }, 400);

    const probe = await probeModel(deps, ref.providerID, ref.modelID);
    return c.json({ model: modelRef, ...probe });
  });

  agentModels.get("/agent-models", async (c) => {
    const password = lib.getServerPassword();
    const state = await collectAgentModelState(lib, password);
    const unhealthy = await listUnhealthyModels(deps);
    const unhealthyReasons: Record<string, string> = {};
    for (const u of unhealthy) {
      if (u.reason) unhealthyReasons[u.model] = u.reason;
    }
    return c.html(AgentModelsPage({ ...state, unhealthyModels: unhealthy.map((u) => u.model), unhealthyReasons }));
  });

  return agentModels;
}

export const agentModelsRoutes = createAgentModelsRoutes(REAL_DEPS);

export default agentModelsRoutes;
