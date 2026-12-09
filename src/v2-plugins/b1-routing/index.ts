// @ts-ignore - resolved via .opencode/plugins/node_modules symlink in-container and bundled external
import { Plugin } from "@opencode/plugin";
import { existsSync, watchFile, unwatchFile } from "node:fs";
import { join } from "node:path";
import { loadRoutingConfigFromPaths, parseModelString, getMaxFallbackAttempts } from "./routing-config";
import type { RoutingConfig, ChainEntry } from "./routing-config";
import { createRoutingStateStore } from "./routing-state";
import { extractSessionModel, isHeadModel, resolveHeadEnforcement } from "./head-enforcement";
import { isTokenLimitError, isUnrecoverableRequestError, isRetryableModelError, isQuotaStopError, toErrorInfo, getStatusCode } from "./error-classifier";
import { appendLedger, claimFallbackAction, releaseFallbackClaims } from "../../admin/lib/spend-ledger";

const PLUGIN_ID = "b1-routing";
const HOLD_MS = 5000;

function log(...args: unknown[]): void {
  const line = `[${PLUGIN_ID}] ${new Date().toISOString()} ${args.map((a) => typeof a === "string" ? a : JSON.stringify(a)).join(" ")}`;
  try {
    // eslint-disable-next-line no-console
    console.log(line);
  } catch {}
  try {
    const { appendFileSync } = require("node:fs");
    appendFileSync("/tmp/b1-routing.log", line + "\n");
  } catch {}
  try {
    const { appendFileSync: af2 } = require("node:fs");
    af2("/home/devuser/.local/share/opencode/log/b1-routing.log", line + "\n");
  } catch {}
}

function extractSessionID(data: Record<string, unknown>): string | undefined {
  for (const k of ["sessionID", "id", "sessionId"]) {
    const v = data[k];
    if (typeof v === "string" && v.length > 0) return v;
  }
  const info = data["info"] as Record<string, unknown> | undefined;
  if (info && typeof info["id"] === "string") return info["id"] as string;
  return undefined;
}

function extractError(data: Record<string, unknown>): unknown {
  if (data["error"] !== undefined) return data["error"];
  if (data["data"] !== undefined) {
    const d = data["data"] as Record<string, unknown>;
    if (d && d["error"] !== undefined) return d["error"];
  }
  return data;
}

function normalizeAgentKey(a: string): string { return a.toLowerCase().trim(); }

// Shared across setup() invocations within one process. The host may call
// setup again on config reload without disposing the previous loop, so
// per-setup stores would blind each loop's hold guard to the others'
// in-flight fallbacks (duplicate switchModel + ledger lines for one failure).
// Module state is per-process: all loops in this bundle instance coordinate.
const sharedStore = createRoutingStateStore();
sharedStore.startPrune();
const sharedLastPrompt = {} as Record<string, string>;
const sharedLastPromptAgent = {} as Record<string, string>;
const sharedPrevPromptAgent = {} as Record<string, string>;
let sharedCachedDefaultAgent: string | null = null;

// @ts-ignore - Plugin.define resolved via external @opencode/plugin bundle
export const plugin = Plugin.define({
  id: PLUGIN_ID,
  setup: async (ctx: Plugin.Context) => {
    log("setup start");

    // --- config loading (no sibling asset reads at import time; all inside setup) ---
    const globalPath = "/home/devuser/.config/opencode/routing.json";
    const projectPath = join((ctx as unknown as { directory?: string }).directory ?? "/home/devuser/workspace", ".opencode", "routing.json");
    const altProjectPath = "/home/devuser/workspace/.opencode/routing.json";
    const configPaths = [globalPath, projectPath, altProjectPath];

    let routingConfig: RoutingConfig | undefined;
    let configErrors: string[] = [];

    function reload(): void {
      const res = loadRoutingConfigFromPaths(configPaths);
      routingConfig = res.config;
      configErrors = res.errors;
      if (routingConfig) {
        log(`config loaded from ${res.path ?? "merged"} chains=${Object.keys(routingConfig.chains).join(",")} errors=${configErrors.length}`);
        for (const e of configErrors) log(`config warn: ${e}`);
      } else {
        log(`config absent or invalid: ${configErrors.join("; ")}`);
      }
    }

    reload();

    // watch files via watchFile polling (simple, no native watcher dependency)
    for (const p of configPaths) {
      try {
        if (existsSync(p)) {
          watchFile(p, { interval: 2000 }, () => { log(`config file changed ${p}, reloading`); reload(); });
        }
      } catch {}
    }
    // also poll for new file creation (global may be created later)
    const pollNew = setInterval(() => {
      for (const p of configPaths) {
        if (existsSync(p)) {
          // if not yet watched, watch it
          try { watchFile(p, { interval: 2000 }, () => { log(`config file changed ${p}, reloading`); reload(); }); } catch {}
        }
      }
      // try reload if we have no config but file appeared
      if (!routingConfig) {
        const hasAny = configPaths.some((p) => existsSync(p));
        if (hasAny) reload();
      }
    }, 3000);
    // @ts-ignore
    if (typeof (pollNew as unknown as { unref?: () => void }).unref === "function") (pollNew as unknown as { unref: () => void }).unref();

    const store = sharedStore;

    const lastPrompt = sharedLastPrompt;
    const lastPromptAgent = sharedLastPromptAgent;
    const prevPromptAgent = sharedPrevPromptAgent;

    function readDefaultAgent(): string {
      if (sharedCachedDefaultAgent) return sharedCachedDefaultAgent;
      try {
        // eslint-disable-next-line @typescript-eslint/no-require-imports
        const fs = require("node:fs") as typeof import("node:fs");
        const raw = fs.readFileSync("/home/devuser/.config/opencode/opencode.json", "utf-8");
        const parsed = JSON.parse(raw) as { default_agent?: unknown };
        if (typeof parsed.default_agent === "string" && parsed.default_agent.length > 0) {
          sharedCachedDefaultAgent = parsed.default_agent;
          return sharedCachedDefaultAgent;
        }
      } catch {}
      sharedCachedDefaultAgent = "sisyphus";
      return sharedCachedDefaultAgent;
    }

    // capture prompt text for replay
    try {
      await ctx.session.hook("prompt", async (input: unknown) => {
        const rec = input as Record<string, unknown>;
        const sid = typeof rec["sessionID"] === "string" ? (rec["sessionID"] as string) : undefined;
        if (!sid) return;
        // prompt shape: {sessionID, messageID, prompt: PromptInput, delivery}
        const promptObj = rec["prompt"] as Record<string, unknown> | string | undefined;
        let text = "";
        if (typeof promptObj === "string") text = promptObj;
        else if (promptObj && typeof promptObj === "object") {
          // PromptInput may have text field or content
          const t = (promptObj as Record<string, unknown>)["text"];
          if (typeof t === "string") text = t;
          else {
            // try parts array
            const parts = (promptObj as Record<string, unknown>)["parts"];
            if (Array.isArray(parts)) {
              for (const part of parts as Record<string, unknown>[]) {
                if (part && part["type"] === "text" && typeof part["text"] === "string") text += part["text"] as string + "\n";
              }
            }
          }
        } else if (typeof rec["text"] === "string") text = rec["text"] as string;
        if (text) {
          lastPrompt[sid] = text;
          // also try to capture agent if present in promptObj or rec
          const ag = (promptObj as Record<string, unknown> | undefined)?.["agent"] ?? rec["agent"];
          if (typeof ag === "string" && ag.length > 0) {
            const prev = lastPromptAgent[sid];
            if (prev && prev !== ag) prevPromptAgent[sid] = prev;
            lastPromptAgent[sid] = ag;
          }
          log(`captured prompt for ${sid.slice(0,8)} len=${text.length} agent=${String(ag ?? "-")}`);
        }

        try {
          let agentForHead = lastPromptAgent[sid] || "";
          if (!agentForHead) {
            const maybeAg = (promptObj as Record<string, unknown> | undefined)?.["agent"] ?? rec["agent"];
            if (typeof maybeAg === "string" && maybeAg.length > 0) agentForHead = maybeAg;
          }
          let sessionInfo: unknown;
          async function getSessionInfo(): Promise<unknown> {
            if (sessionInfo === undefined) {
              try {
                sessionInfo = await ctx.session.get({ sessionID: sid });
              } catch (error) {
                sessionInfo = null;
                log(`head session lookup failed sid=${sid.slice(0,8)} err=${String(error)}`);
              }
            }
            return sessionInfo;
          }
          if (!agentForHead) {
            const info = await getSessionInfo();
            const unwrapped = (info as Record<string, unknown> | null)?.["data"] as Record<string, unknown> | undefined;
            const src = unwrapped ?? (info as Record<string, unknown>);
            if (src && typeof src["agent"] === "string") agentForHead = src["agent"] as string;
          }
          if (!agentForHead) agentForHead = "build";
          const headState = store.get(sid);
          const decision = resolveHeadEnforcement(routingConfig, agentForHead, headState);
          if (decision) {
            const current = extractSessionModel(await getSessionInfo());
            if (current && !isHeadModel(current, decision)) {
              log(`head skip user override sid=${sid.slice(0,8)} agent=${agentForHead} current=${current.providerID}/${current.id} head=${decision.parsed.providerID}/${decision.parsed.modelID}`);
            } else if (current) {
              log(`head already sid=${sid.slice(0,8)} agent=${agentForHead} model=${current.providerID}/${current.id}`);
            } else {
              try {
                await ctx.session.switchModel({ sessionID: sid, model: decision.payload });
                log(`head enforce sid=${sid.slice(0,8)} agent=${agentForHead} -> ${decision.parsed.providerID}/${decision.parsed.modelID} variant=${decision.entry.variant ?? "-"}`);
              } catch (e) {
                log(`head switchModel failed sid=${sid.slice(0,8)} err=${String(e)}`);
              }
            }
          } else {
            if (headState && (headState.cursor > 0 || headState.attemptCount > 0)) {
              log(`head skip in-flight fallback sid=${sid.slice(0,8)} cursor=${headState.cursor} attempt=${headState.attemptCount}`);
            }
          }
        } catch (e) {
          log(`head enforcement error sid=${sid.slice(0,8)} err=${String(e)}`);
        }
      });
      log("prompt hook registered");
    } catch (e) {
      log(`prompt hook failed: ${String(e)}`);
    }

    // also hook retry to observe fallback attempts if available (V2 SessionRetry)
    try {
      // @ts-ignore - retry hook may not exist on some versions
      await ctx.session.hook("retry" as unknown as string, async (input: unknown) => {
        const rec = input as Record<string, unknown>;
        log(`retry hook fired sid=${String(rec["sessionID"] ?? "").slice(0,8)} agent=${String(rec["agent"] ?? "-")} attempt=${String(rec["attempt"] ?? "-")}`);
        // don't interfere, just observe
      });
      log("retry hook registered");
    } catch {
      log("retry hook not available");
    }

    const ac = new AbortController();

    async function switchAndReplay(
      sessionID: string,
      providerID: string,
      modelID: string,
      variant: string | undefined,
      tag: string,
    ): Promise<boolean> {
      try {
        const modelPayload: Record<string, string> = { id: modelID, providerID };
        if (variant) modelPayload["variant"] = variant;
        await (ctx.session as unknown as { switchModel: (arg: unknown) => Promise<void> }).switchModel({ sessionID, model: modelPayload });
        log(`switchModel ok sid=${sessionID.slice(0,8)} -> ${providerID}/${modelID} (${tag})`);
      } catch (e) {
        log(`${tag} switchModel failed sid=${sessionID.slice(0,8)} err=${String(e)}`);
        return false;
      }
      const replayText = lastPrompt[sessionID] || "Reply with exactly this word: ok";
      try {
        const promptApi = ctx.session as unknown as { prompt: (arg: unknown) => Promise<void> };
        try {
          await promptApi.prompt({ sessionID, text: replayText, delivery: "queue" });
        } catch (firstErr) {
          log(`prompt shape1 failed, trying shape2: ${String(firstErr)}`);
          await promptApi.prompt({ sessionID, prompt: { text: replayText }, delivery: "queue" } as unknown as Record<string, unknown>);
        }
        log(`re-dispatched prompt sid=${sessionID.slice(0,8)} len=${replayText.length} (${tag})`);
      } catch (e) {
        log(`prompt replay failed sid=${sessionID.slice(0,8)} err=${String(e)}`);
      }
      return true;
    }

    async function handleCallerFallback(sessionID: string, agent: string, normAgent: string): Promise<void> {
      const st = store.get(sessionID);
      if (st?.callerTried) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=caller-already-tried`);
        appendLedger({ agent: normAgent, event: "chain-exhausted", reason: "caller-already-tried" });
        return;
      }
      const caller = prevPromptAgent[sessionID] || readDefaultAgent();
      const callerChain = routingConfig?.chains[normalizeAgentKey(caller)]?.chain
        ?? routingConfig?.chains[readDefaultAgent()]?.chain;
      const head = callerChain?.[0];
      const parsed = head ? parseModelString(head.model) : undefined;
      if (!parsed) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=no-caller-model caller=${caller}`);
        appendLedger({ agent: normAgent, event: "chain-exhausted", reason: "no-caller-model" });
        return;
      }
      const ref = `${parsed.providerID}/${parsed.modelID}`;
      if (!claimFallbackAction(sessionID, `caller-${ref}`)) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=duplicate-action model=${ref}`);
        appendLedger({ agent: normAgent, event: "fallback-skip", model: ref, reason: "duplicate-action" });
        return;
      }
      log(`caller-fallback sid=${sessionID.slice(0,8)} agent=${normAgent} caller=${caller} model=${ref} variant=${head?.variant ?? "-"}`);
      const cur = store.get(sessionID);
      store.set(sessionID, {
        chain: cur?.chain ?? st?.chain ?? [],
        cursor: cur?.cursor ?? st?.cursor ?? 0,
        attemptCount: (cur?.attemptCount ?? st?.attemptCount ?? 0) + 1,
        holdUntil: Date.now() + HOLD_MS,
        lastError: cur?.lastError ?? st?.lastError,
        stopModels: cur?.stopModels ?? st?.stopModels,
        callerTried: true,
      });
      const switched = await switchAndReplay(sessionID, parsed.providerID, parsed.modelID, head?.variant, "caller-fallback");
      if (switched) {
        appendLedger({ agent: normAgent, event: "caller-fallback", model: ref, reason: `caller=${caller}` });
      } else {
        appendLedger({ agent: normAgent, event: "chain-exhausted", model: ref, reason: "caller-switch-failed" });
      }
    }

    async function handleFailure(rawData: Record<string, unknown>): Promise<void> {
      const sessionID = extractSessionID(rawData);
      if (!sessionID) {
        log(`failure event without sessionID: ${JSON.stringify(rawData).slice(0,200)}`);
        return;
      }
      const errorRaw = extractError(rawData);
      const errInfo = toErrorInfo(errorRaw);
      const statusCode = getStatusCode(errorRaw);

      log(`failure sid=${sessionID.slice(0,8)} name=${String(errInfo.name ?? "-")} status=${String(statusCode ?? "-")} msg=${(errInfo.message ?? "").slice(0,180)}`);

      // classifications
      const modelOf = (info: unknown): string | undefined => {
        try {
          const rec = info as Record<string, unknown>;
          const m = (rec?.["model"] ?? (rec?.["data"] as Record<string, unknown> | undefined)?.["model"]) as Record<string, unknown> | undefined;
          if (m && typeof m["providerID"] === "string" && typeof m["id"] === "string") return `${m["providerID"]}/${m["id"]}`;
        } catch {}
        return undefined;
      };
      if (isQuotaStopError(errInfo)) {
        const st0 = store.get(sessionID) ?? { chain: [], cursor: 0, attemptCount: 0, holdUntil: 0 };
        const failedModel = modelOf(rawData);
        if (failedModel && !(st0.stopModels ?? []).includes(failedModel)) {
          store.set(sessionID, { ...st0, stopModels: [...(st0.stopModels ?? []), failedModel] });
        }
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=quota-stop model=${failedModel ?? "-"}`);
        appendLedger({ agent: lastPromptAgent[sessionID] ?? "unknown", event: "fallback-skip", model: failedModel, reason: "quota-stop" });
        return;
      }
      if (isTokenLimitError(errInfo)) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=token-limit`);
        appendLedger({ agent: lastPromptAgent[sessionID] ?? "unknown", event: "fallback-skip", reason: "token-limit" });
        return;
      }
      if (isUnrecoverableRequestError(errorRaw)) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=unrecoverable-request`);
        appendLedger({ agent: lastPromptAgent[sessionID] ?? "unknown", event: "fallback-skip", reason: "unrecoverable-request" });
        return;
      }
      if (!isRetryableModelError({ ...errInfo, statusCode })) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=non-retryable`);
        appendLedger({ agent: lastPromptAgent[sessionID] ?? "unknown", event: "fallback-skip", reason: "non-retryable" });
        return;
      }

      // hold guard 5s, claimed synchronously: the agent-resolution await
      // below would otherwise let duplicate deliveries of the same failure
      // all pass the check before any of them records state.
      const st = store.get(sessionID);
      const now = Date.now();
      if (st && now < st.holdUntil) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=hold-guard until=${st.holdUntil - now}ms left`);
        appendLedger({ agent: lastPromptAgent[sessionID] ?? "unknown", event: "fallback-skip", reason: "hold-guard" });
        return;
      }
      store.set(sessionID, {
        chain: st?.chain ?? [],
        cursor: st?.cursor ?? 0,
        attemptCount: st?.attemptCount ?? 0,
        holdUntil: now + HOLD_MS,
        lastError: st?.lastError,
        stopModels: st?.stopModels,
        callerTried: st?.callerTried,
      });

      // resolve agent
      let agent = lastPromptAgent[sessionID] || "";
      if (!agent) {
        try {
          const info = await (ctx.session as unknown as { get: (arg: unknown) => Promise<unknown> }).get({ sessionID } as unknown as Record<string, unknown>) as Record<string, unknown>;
          // unwrap data field if needed
          const unwrapped = (info as Record<string, unknown>)["data"] as Record<string, unknown> | undefined;
          const src = unwrapped ?? info;
          if (src && typeof src["agent"] === "string") agent = src["agent"] as string;
          else if (src && typeof (src as Record<string, unknown>)["id"] === "string") {
            // fallback: try context to infer agent
          }
        } catch {}
      }
      if (!agent) agent = "build";
      const normAgent = normalizeAgentKey(agent);

      // lookup chain
      let chain: ChainEntry[] | undefined;
      let chainKey = normAgent;
      if (routingConfig) {
        chain = routingConfig.chains[normAgent]?.chain;
        if (!chain) {
          // try verbatim hyphenated? already normalized handles hyphen
          // fallback to build if not found
          if (normAgent !== "build") {
            chain = routingConfig.chains["build"]?.chain;
            if (chain) chainKey = "build";
          }
        }
      }
      if (!chain || chain.length === 0) {
        log(`no chain for agent=${agent} norm=${normAgent} sid=${sessionID.slice(0,8)}`);
        return;
      }

      const attemptCount = st?.attemptCount ?? 0;
      const maxAttempts = routingConfig ? getMaxFallbackAttempts(routingConfig, chainKey) : 3;
      if (attemptCount >= maxAttempts) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=max-attempts attempt=${attemptCount} max=${maxAttempts}`);
        appendLedger({ agent: chainKey, event: "fallback-skip", reason: "max-attempts" });
        return;
      }
      // Walk the configured chain in order, skipping STOP-marked models.
      let nextIdx = attemptCount + 1;
      let next = chain[nextIdx];
      while (next) {
        const parsedProbe = parseModelString(next.model);
        const ref = parsedProbe ? `${parsedProbe.providerID}/${parsedProbe.modelID}` : next.model;
        if (!(st?.stopModels ?? []).includes(ref)) break;
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=stop-marked model=${ref}`);
        nextIdx += 1;
        next = chain[nextIdx];
      }
      if (nextIdx >= chain.length || !next) {
        await handleCallerFallback(sessionID, agent, normAgent);
        return;
      }
      const parsed = parseModelString(next.model);
      if (!parsed) {
        log(`invalid model string ${next.model}`);
        return;
      }
      const nextRef = `${parsed.providerID}/${parsed.modelID}`;
      if (!claimFallbackAction(sessionID, `fb-${nextIdx}-${nextRef}`)) {
        log(`fallback-skip sid=${sessionID.slice(0,8)} reason=duplicate-action model=${nextRef}`);
        appendLedger({ agent: chainKey, event: "fallback-skip", model: nextRef, reason: "duplicate-action" });
        return;
      }



      const fresh = store.get(sessionID);
      store.set(sessionID, { chain, cursor: nextIdx, attemptCount: nextIdx, holdUntil: Date.now() + HOLD_MS, lastError: errorRaw, stopModels: fresh?.stopModels ?? st?.stopModels, callerTried: fresh?.callerTried ?? st?.callerTried });
      log(`fallback sid=${sessionID.slice(0,8)} agent=${chainKey} ${attemptCount}->${nextIdx} model=${parsed.providerID}/${parsed.modelID} variant=${next.variant ?? "-"}`);

      // switchModel: verify signature {sessionID, model:{id,providerID,variant?}}
      if (await switchAndReplay(sessionID, parsed.providerID, parsed.modelID, next.variant, "fallback")) {
        appendLedger({ agent: chainKey, event: "fallback", model: `${parsed.providerID}/${parsed.modelID}` });
      }
    }

    // event subscription loop (defensive both types)
    (async () => {
      try {
        const stream = (ctx.event as unknown as { subscribe: (opts: { signal: AbortSignal }) => AsyncIterable<{ type: string; data: Record<string, unknown>; id?: string }> }).subscribe({ signal: ac.signal });
        log("event loop started, subscribing to session.error + session.execution.failed + session.created");
        for await (const ev of stream) {
          const t = ev.type as string;
          log(`event received type=${t} data=${JSON.stringify((ev as unknown as { data: unknown }).data).slice(0,500)}`);
          if (t === "session.error" || t === "session.execution.failed" || t === "session.status") {
            if (t === "session.status") {
              const d = (ev as unknown as { data: Record<string, unknown> }).data as Record<string, unknown> | undefined;
              if (d && (d["status"] as Record<string, unknown>)?.["type"] === "retry") {
                log(`session.status retry sid=${String(d["sessionID"] ?? "").slice(0,8)}`);
              }
              continue;
            }
            const data = (ev as unknown as { data: Record<string, unknown> }).data ?? (ev as unknown as { properties: Record<string, unknown> }).properties ?? {};
            await handleFailure(data as Record<string, unknown>);
          } else if (t === "session.created") {
            const d = (ev as unknown as { data: Record<string, unknown> }).data ?? {};
            const sid = extractSessionID(d);
            if (sid) log(`session.created sid=${sid.slice(0,8)}`);
          } else if (t === "session.idle") {
            const sid = extractSessionID(ev.data);
            if (sid) {
              store.delete(sid);
              delete lastPrompt[sid];
              delete lastPromptAgent[sid];
              delete prevPromptAgent[sid];
              releaseFallbackClaims(sid);
              log(`fallback state cleared sid=${sid.slice(0,8)}`);
            }
          }
        }
      } catch (e) {
        if ((e as Error).name !== "AbortError") log(`event loop error: ${String(e)} ${(e as Error).stack ?? ""}`);
      }
    })();

    log("setup complete, no tools registered (hooks+events only)");

    return async () => {
      log("dispose start");
      ac.abort();
      for (const p of [globalPath, projectPath, altProjectPath]) {
        try { unwatchFile(p); } catch {}
      }
      clearInterval(pollNew);
      // Shared store intentionally survives dispose: other setup() loops in
      // this process still coordinate through it. Prune timer is unref'd.
      log("dispose done");
    };
  },
});

export default plugin;
