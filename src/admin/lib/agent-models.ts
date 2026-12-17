import {
  buildRoutingWriteCommand,
  displayNameToKey,
  parseRoutingConfig,
  validateAgentChain,
  validateFallbackModels,
} from "./agent-model-config";
import { createAgentModelLiveClient } from "./agent-model-live";
import {
  V2_SUBAGENT_AGENTS,
  V2_HIDDEN_MECHANISM_AGENTS,
  OPENCODE_JSON,
  ROUTING_CONFIG,
  VARIANTS,
  type AgentModelConfig,
  type AgentModelChange,
  type AgentModelEntry,
  type AgentModelsDeps,
  type ApplyResult,
  type ChainEntry,
  type FallbackModelEntry,
  type ResolvedModel,
  type RoutingConfig,
  type VerificationMode,
} from "./agent-model-types";
import { execInAiDev } from "./docker";
import { readEnvFile } from "./env";
import { restartManagedOpenCode } from "./restart-ai-dev";
import { parseModelReference } from "./model-probe";
import { summarizeLedger, ledgerPath } from "./spend-ledger";

export {
  buildRoutingWriteCommand,
  V2_SUBAGENT_AGENTS,
  displayNameToKey,
  OPENCODE_JSON,
  ROUTING_CONFIG,
  parseRoutingConfig,
  validateAgentChain,
  validateFallbackModels,
  VARIANTS,
};
export type {
  AgentModelConfig,
  AgentModelChange,
  AgentModelEntry,
  AgentModelsDeps,
  ApplyResult,
  FallbackModelEntry,
  ResolvedModel,
} from "./agent-model-types";

export const REAL_DEPS: AgentModelsDeps = {
  exec: execInAiDev,
  restart: restartManagedOpenCode,
  readEnv: readEnvFile,
};

export interface ApplyJobDone {
  readonly results: Record<string, ApplyResult>;
  readonly finishedAt: number;
}
export interface ApplyJob {
  readonly id: string;
  status: "running" | "done" | "failed";
  readonly agents: readonly string[];
  readonly verification: VerificationMode;
  readonly startedAt: number;
  done: ApplyJobDone | null;
  error: string | null;
}

export type AgentModelChangeSource = "admin-apply" | "suggestion-apply" | "reconciler-fill" | "clear" | "rollback";

/** Stable greppable audit line for every persisted chain change. */
export function chainChangeLine(agent: string, oldChain: readonly string[], newChain: readonly string[], source: AgentModelChangeSource, effect: string): string {
  return `[agent-models] chain-change agent=${agent} old=[${oldChain.join(",")}] new=[${newChain.join(",")}] source=${source} effect=${effect}`;
}

export function createAgentModelsLib(deps: AgentModelsDeps = REAL_DEPS) {
  const live = createAgentModelLiveClient(deps);

  // Readiness can run right after a managed restart before the server has
  // finished loading providers; retry briefly instead of a false "not connected".
  const VERIFY_PROVIDER_ATTEMPTS = 4;
  const VERIFY_PROVIDER_RETRY_DELAY_MS = 500;

  async function fetchConnectedProvidersWithRetry(
    password: string,
    isConnected: (connected: readonly string[]) => boolean,
    isAborted: () => boolean,
  ): Promise<readonly string[]> {
    let connected = (await live.fetchProviderSnapshot(password)).connectedProviders;
    for (let attempt = 1; attempt < VERIFY_PROVIDER_ATTEMPTS; attempt++) {
      if (isConnected(connected) || isAborted()) return connected;
      await new Promise((resolve) => setTimeout(resolve, VERIFY_PROVIDER_RETRY_DELAY_MS));
      if (isAborted()) return connected;
      connected = (await live.fetchProviderSnapshot(password)).connectedProviders;
    }
    return connected;
  }

  function chainHasConnectedProvider(entries: readonly FallbackModelEntry[], connected: readonly string[]): boolean {
    return entries.some((entry) => {
      const parsed = parseModelReference(entry.model);
      return parsed !== null && connected.includes(parsed.providerID);
    });
  }

  /** Old chains from a `snapshotRoutingConfig` file pair (snapR:snapO). */
  async function snapshotOldChains(snapshotFile: string | null): Promise<ReadonlyMap<string, readonly string[]>> {
    const out = new Map<string, readonly string[]>();
    if (snapshotFile === null) return out;
    const [snapR] = snapshotFile.split(":");
    if (!snapR) return out;
    const result = await deps.exec(`cat '${snapR}' 2>/dev/null || echo '{}'`, 10_000);
    if (result.exitCode !== 0) return out;
    const routing = parseRoutingConfig(result.stdout);
    for (const [agent, chainVal] of Object.entries(routing.chains)) {
      out.set(agent, chainVal.chain.map((e) => e.model));
    }
    return out;
  }

  /** Emit one chain-change audit line per change. */
  async function logBatchEffect(snapshotFile: string | null, changes: readonly AgentModelChange[], source: AgentModelChangeSource, effect: string): Promise<void> {
    const old = await snapshotOldChains(snapshotFile);
    for (const change of changes) {
      const newChain = change.entries.map((e) => e.model);
      const effectiveSource = newChain.length === 0 ? "clear" : source;
      // eslint-disable-next-line no-console
      console.error(chainChangeLine(change.agent, old.get(change.agent) ?? [], newChain, effectiveSource, effect));
    }
  }

  async function readRoutingConfig(): Promise<RoutingConfig> {
    const result = await deps.exec(`jq -c '.' ${ROUTING_CONFIG} 2>/dev/null || echo '{"version":1,"chains":{}}'`, 10_000);
    return result.exitCode === 0 ? parseRoutingConfig(result.stdout) : { version: 1, chains: {} };
  }

  async function writeAgentFallbackModels(
    agent: string,
    entries: readonly FallbackModelEntry[],
  ): Promise<{ readonly ok: boolean; readonly error?: string }> {
    const chain: readonly ChainEntry[] = entries as readonly ChainEntry[];
    const perAgentErr = validateAgentChain(chain as unknown);
    if (chain.length > 0 && perAgentErr !== null) return { ok: false, error: perAgentErr };
    const result = await deps.exec(buildRoutingWriteCommand(agent, chain), 30_000);
    if (result.exitCode !== 0) return { ok: false, error: result.stderr || result.stdout || "jq routing write failed" };
    return { ok: true };
  }

  async function writeAgentChain(agent: string, chain: readonly ChainEntry[]): Promise<{ readonly ok: boolean; readonly error?: string }> {
    return writeAgentFallbackModels(agent, chain as unknown as readonly FallbackModelEntry[]);
  }

  async function snapshotRoutingConfig(): Promise<string | null> {
    const result = await deps.exec(
      `snap_r=$(mktemp /tmp/routing.json.snapshot.XXXXXX) && snap_o=$(mktemp /tmp/opencode.json.snapshot.XXXXXX) && cat ${ROUTING_CONFIG} > "$snap_r" 2>/dev/null; cat ${OPENCODE_JSON} > "$snap_o" 2>/dev/null; printf '%s:%s' "$snap_r" "$snap_o"`,
      10_000,
    );
    if (result.exitCode !== 0 || !result.stdout.trim()) return null;
    return result.stdout.trim();
  }

  async function restoreRoutingConfig(snapshotFile: string): Promise<{ readonly ok: boolean; readonly error?: string }> {
    const [snapR, snapO] = snapshotFile.split(":");
    const result = await deps.exec(
      `cat '${snapR ?? ""}' > ${ROUTING_CONFIG}.tmp && mv ${ROUTING_CONFIG}.tmp ${ROUTING_CONFIG} 2>/dev/null; cat '${snapO ?? ""}' > ${OPENCODE_JSON}.tmp && mv ${OPENCODE_JSON}.tmp ${OPENCODE_JSON} 2>/dev/null; rm -f '${snapR ?? ""}' '${snapO ?? ""}'`,
      15_000,
    );
    if (result.exitCode !== 0) return { ok: false, error: result.stderr || result.stdout || "routing restore failed" };
    return { ok: true };
  }

  function getServerPassword(): string | null {
    const trimmed = deps.readEnv()["OPENCODE_SERVER_PASSWORD"]?.trim();
    return trimmed ? trimmed : null;
  }

  async function verifyAppliedAgent(agent: string, entries: readonly FallbackModelEntry[], verification: VerificationMode = "readiness", isAborted: () => boolean = () => false): Promise<ApplyResult> {
    if (isAborted()) {
      return { ok: false, status: "unverified", error: verification === "inference" ? "Apply timed out after 300 seconds; the configuration was written but verification did not complete. Check provider quota and try again." : "Apply timed out after 180 seconds; the configuration was written but readiness verification did not complete. Try again or check managed OpenCode health." };
    }
    const password = getServerPassword();
    if (password === null) {
      return { ok: false, status: "unverified", error: "OPENCODE_SERVER_PASSWORD missing after restart" };
    }
    if (verification === "readiness") {
      const configuredV2 = entries[0]?.model;
      if (configuredV2 === undefined) {
        const resolvedMapV2 = await live.fetchResolvedAgentModels(password);
        const resolvedV2 = resolvedMapV2?.get(agent)
          ?? [...(resolvedMapV2?.entries() ?? [])].find(([name]) => displayNameToKey(name, new Set([agent])) === agent)?.[1]
          ?? null;
        return { ok: true, status: "cleared", resolved: resolvedV2, requestVerified: null };
      }
      const parsedV2 = parseModelReference(configuredV2);
      if (parsedV2 === null) {
        return { ok: false, status: "runtime_mismatch", configured: configuredV2, resolved: null, requestVerified: null, error: `Configured model ${configuredV2} is not a valid provider/model reference` };
      }
      if (isAborted()) {
        return { ok: false, status: "unverified", error: "Apply timed out after 180 seconds; the configuration was written but readiness verification did not complete. Try again or check managed OpenCode health." };
      }
      const connectedProvidersV2 = await fetchConnectedProvidersWithRetry(password, (connected) => connected.includes(parsedV2.providerID), isAborted);
      if (isAborted()) {
        return { ok: false, status: "unverified", error: "Apply timed out after 180 seconds; the configuration was written but readiness verification did not complete. Try again or check managed OpenCode health." };
      }
      if (!connectedProvidersV2.includes(parsedV2.providerID)) {
        return { ok: false, status: "unverified", error: `provider ${parsedV2.providerID} is not connected` };
      }
      const resolvedMapV2 = await live.fetchResolvedAgentModels(password);
      const resolvedV2 = resolvedMapV2?.get(agent)
        ?? [...(resolvedMapV2?.entries() ?? [])].find(([name]) => displayNameToKey(name, new Set([agent])) === agent)?.[1]
        ?? null;
      return { ok: true, status: "configured", resolved: resolvedV2, requestVerified: null };
    }
    if (verification === "inference") {
      const configuredV2 = entries[0]?.model;
      if (configuredV2 === undefined) {
        const resolvedMapV2 = await live.fetchResolvedAgentModels(password);
        const resolvedV2 = resolvedMapV2?.get(agent)
          ?? [...(resolvedMapV2?.entries() ?? [])].find(([name]) => displayNameToKey(name, new Set([agent])) === agent)?.[1]
          ?? null;
        return { ok: true, status: "cleared", resolved: resolvedV2, requestVerified: null };
      }
      const parsedV2 = parseModelReference(configuredV2);
      if (parsedV2 === null) {
        return { ok: false, status: "runtime_mismatch", configured: configuredV2, resolved: null, requestVerified: null, error: `Configured model ${configuredV2} is not a valid provider/model reference` };
      }
      if (isAborted()) {
        return { ok: false, status: "unverified", error: "Apply timed out after 300 seconds; the configuration was written but verification did not complete. Check provider quota and try again." };
      }
      const connectedProvidersV2 = await fetchConnectedProvidersWithRetry(password, (connected) => chainHasConnectedProvider(entries, connected), isAborted);
      if (isAborted()) {
        return { ok: false, status: "unverified", error: "Apply timed out after 300 seconds; the configuration was written but verification did not complete. Check provider quota and try again." };
      }
      if (!chainHasConnectedProvider(entries, connectedProvidersV2)) {
        return { ok: false, status: "unverified", error: "no configured chain provider is connected" };
      }
      const resolvedMapV2 = await live.fetchResolvedAgentModels(password);
      const resolvedV2 = resolvedMapV2?.get(agent)
        ?? [...(resolvedMapV2?.entries() ?? [])].find(([name]) => displayNameToKey(name, new Set([agent])) === agent)?.[1]
        ?? null;
      if (isAborted()) {
        return { ok: false, status: "unverified", error: "Apply timed out after 300 seconds; the configuration was written but verification did not complete. Check provider quota and try again." };
      }
      const requestVerified = await live.fetchSuccessfulRequestModel(password, agent);
      if (requestVerified === null) {
        return { ok: false, status: "unverified", error: `no successful ${agent} request returned assistant model metadata; the request may have timed out or failed` };
      }
      const requestActual = `${requestVerified.providerID}/${requestVerified.modelID}`;
      if (!entries.some((entry) => entry.model === requestActual)) {
        return {
          ok: false,
          status: "runtime_mismatch",
          configured: configuredV2,
          resolved: resolvedV2,
          requestVerified,
          error: `Configured chain for ${agent} did not include request-verified ${requestActual}`,
        };
      }
      return { ok: true, status: "verified", resolved: resolvedV2, requestVerified };
    }
  }

  // In-memory apply jobs for the async PUT → poll API. Single-admin-container
  // scope is sufficient: the UI polls the same container it PUT to. A container
  // restart drops jobs; the UI reports unknown ids explicitly instead of
  // hanging.
  const applyJobs = new Map<string, ApplyJob>();

  /** Start a background apply job: writes run sync (fast), restart+verify in background. */
  async function applyBatchStart(
    changes: readonly AgentModelChange[],
    verification: VerificationMode,
    writePhase: (c: readonly AgentModelChange[]) => Promise<{ readonly ok: boolean; readonly written: readonly string[]; readonly failed: Record<string, string>; readonly snapshot: string | null; readonly changes: readonly AgentModelChange[] }>,
    finishPhase: (job: ApplyJob, snapshot: string | null, changes: readonly AgentModelChange[]) => Promise<void>,
  ): Promise<{ readonly jobId: string; readonly written: readonly string[]; readonly failed: Record<string, string> }> {
    const jobId = crypto.randomUUID();
    const job: ApplyJob = {
      id: jobId,
      status: "running",
      agents: changes.map((c) => c.agent),
      verification,
      startedAt: Date.now(),
      done: null,
      error: null,
    };
    applyJobs.set(jobId, job);
    if (applyJobs.size > 20) {
      const oldest = [...applyJobs.keys()][0];
      if (oldest !== undefined && oldest !== jobId) applyJobs.delete(oldest);
    }
    const started = await writePhase(changes);
    const snapshot = started.snapshot;
    const frozenChanges = started.changes;
    if (!started.ok) {
      job.status = "failed";
      job.error = "write phase failed before restart";
      job.done = { results: {}, finishedAt: Date.now() };
      return { jobId, written: [], failed: started.failed };
    }
    void (async () => {
      try {
        await finishPhase(job, snapshot, frozenChanges);
        if (job.status === "running") job.status = "done";
      } catch (err: unknown) {
        // eslint-disable-next-line no-console
        console.error(`[apply-job ${jobId}] finishPhase threw:`, err instanceof Error ? err.stack ?? err.message : String(err));
        job.status = "failed";
        job.error = err instanceof Error ? err.message : String(err);
        job.done = { results: {}, finishedAt: Date.now() };
      }
    })();
    return { jobId, written: [...started.written], failed: started.failed };
  }
  function getApplyJob(jobId: string): ApplyJob | null {
    return applyJobs.get(jobId) ?? null;
  }

  async function applyAndVerifyBatch(changes: readonly AgentModelChange[], verification: VerificationMode = "readiness", source: AgentModelChangeSource = "admin-apply"): Promise<ReadonlyMap<string, ApplyResult>> {
    const backendTimeoutMs = verification === "inference" ? 300_000 : 180_000;
    const timeoutError: ApplyResult = { ok: false, status: "unverified", error: verification === "inference" ? "Apply timed out after 300 seconds; the configuration was written but verification did not complete. Check provider quota and try again." : "Apply timed out after 180 seconds; the configuration was written but readiness verification did not complete. Try again or check managed OpenCode health." };
    let timeoutId: ReturnType<typeof setTimeout> | undefined;
    let timedOut = false;
    const timeoutPromise = new Promise<never>((_, reject) => {
      timeoutId = setTimeout(() => {
        timedOut = true;
        reject(new Error("timeout"));
      }, backendTimeoutMs);
    });

    const work = async (): Promise<ReadonlyMap<string, ApplyResult>> => {
      const results = new Map<string, ApplyResult>();
      if (changes.length === 0) return results;

        const before = await readRoutingConfig();
        const oldChains = new Map<string, readonly string[]>();
        for (const change of changes) {
          oldChains.set(change.agent, ((before.chains[change.agent]?.chain ?? []) as readonly ChainEntry[]).map((e) => e.model));
        }
        const snapshot = await snapshotRoutingConfig();
        if (timedOut) {
          for (const change of changes) if (!results.has(change.agent)) results.set(change.agent, timeoutError);
          return results;
        }
        if (snapshot === null) {
          for (const change of changes) {
            results.set(change.agent, { ok: false, status: "write_failed", error: "could not snapshot routing config before applying" });
          }
          return results;
        }
        const succeeded: AgentModelChange[] = [];
        for (const change of changes) {
          if (timedOut) { if (!results.has(change.agent)) results.set(change.agent, timeoutError); continue; }
          const chain = change.entries as unknown as readonly ChainEntry[];
          if (chain.length > 0) {
            const chainErr = validateAgentChain(chain as unknown);
            if (chainErr !== null) { results.set(change.agent, { ok: false, status: "write_failed", error: chainErr }); continue; }
          }
          const write = await deps.exec(buildRoutingWriteCommand(change.agent, chain), 30_000);
          if (timedOut) { if (!results.has(change.agent)) results.set(change.agent, timeoutError); continue; }
          if (write.exitCode !== 0) {
            results.set(change.agent, { ok: false, status: "write_failed", error: write.stderr || write.stdout || "jq routing write failed" });
            continue;
          }
          succeeded.push(change);
        }
        if (succeeded.length === 0) {
          return results;
        }
        const restart = await deps.restart();
        if (timedOut) {
          for (const change of succeeded) if (!results.has(change.agent)) results.set(change.agent, timeoutError);
          return results;
        }
        if ("error" in restart) {
          const rollback = await restoreRoutingConfig(snapshot);
          for (const change of succeeded) {
            const newChain = (change.entries as unknown as readonly ChainEntry[]).map((e) => e.model);
            const effectiveSource = newChain.length === 0 ? "clear" : source;
            // eslint-disable-next-line no-console
            console.error(chainChangeLine(change.agent, oldChains.get(change.agent) ?? [], newChain, effectiveSource, "restart_failed"));
            if (rollback.ok) {
              // eslint-disable-next-line no-console
              console.error(chainChangeLine(change.agent, newChain, oldChains.get(change.agent) ?? [], "rollback", "restart-ok"));
            }
            results.set(change.agent, rollback.ok
              ? { ok: false, status: "restart_failed", error: restart.error }
              : { ok: false, status: "rollback_failed", error: `${restart.error}; ${rollback.error ?? "rollback failed"}` });
          }
          return results;
        }
        const quotaModels = new Set<string>();
        const quotaWarningByModel = new Map<string, ApplyResult>();
        for (const change of succeeded) {
          if (timedOut) { if (!results.has(change.agent)) results.set(change.agent, timeoutError); continue; }
          const configured = (change.entries as unknown as readonly ChainEntry[])[0]?.model;
          if (verification === "inference" && configured !== undefined && quotaModels.has(configured)) {
            const cached = quotaWarningByModel.get(configured);
            if (cached !== undefined) { results.set(change.agent, cached); continue; }
          }
          const result = await verifyAppliedAgent(change.agent, change.entries, verification, () => timedOut);
          if (timedOut && !results.has(change.agent)) { results.set(change.agent, timeoutError); continue; }
          results.set(change.agent, result);
          if (result.ok && result.status === "applied_with_quota_warning" && configured !== undefined) {
            quotaModels.add(configured);
            quotaWarningByModel.set(configured, result);
          }
        }
        if (timedOut) {
          for (const change of succeeded) if (!results.has(change.agent)) results.set(change.agent, timeoutError);
          return results;
        }
        for (const change of succeeded) {
          const result = results.get(change.agent);
          const newChain = (change.entries as unknown as readonly ChainEntry[]).map((e) => e.model);
          const effectiveSource = newChain.length === 0 ? "clear" : source;
          // eslint-disable-next-line no-console
          console.error(chainChangeLine(change.agent, oldChains.get(change.agent) ?? [], newChain, effectiveSource, result?.ok === true ? "restart-ok" : `verify-${result?.ok === false ? result.status : "timeout"}`));
        }
        const probeFailure = [...results.entries()].find(([, result]) => !result.ok && result.status === "probe_failed");
        if (probeFailure !== undefined) {
          const probeFailureError = "error" in probeFailure[1] ? probeFailure[1].error : "model probe failed";
          const rollback = await restoreRoutingConfig(snapshot);
          for (const change of succeeded) {
            const rolledBack = (change.entries as unknown as readonly ChainEntry[]).map((e) => e.model);
            // eslint-disable-next-line no-console
            console.error(chainChangeLine(change.agent, rolledBack, oldChains.get(change.agent) ?? [], "rollback", rollback.ok ? "restart-ok" : "restart_failed"));
          }
          const recovery = rollback.ok ? await deps.restart() : { ok: false, error: "recovery restart skipped" };
          if (!rollback.ok || "error" in recovery) {
            for (const change of succeeded) {
              results.set(change.agent, { ok: false, status: "rollback_failed", error: `${probeFailureError}; ${rollback.error ?? ("error" in recovery ? recovery.error : "rollback failed")}` });
            }
          } else {
            for (const [agent] of results) {
              if (agent !== probeFailure[0]) results.set(agent, { ok: false, status: "rollback_failed", error: `batch rolled back after ${probeFailure[0]} probe failure` });
            }
          }
        }
        return results;
    };

    try {
      const result = await Promise.race([work(), timeoutPromise]);
      if (timeoutId) clearTimeout(timeoutId);
      return result;
    } catch (error: unknown) {
      if (timeoutId) clearTimeout(timeoutId);
      if (timedOut) {
        const results = new Map<string, ApplyResult>();
        for (const change of changes) results.set(change.agent, timeoutError);
        return results;
      }
      throw error;
    }
  }

  async function applyAndVerify(agent: string, entries: readonly FallbackModelEntry[], verification: VerificationMode = "readiness", source: AgentModelChangeSource = "admin-apply"): Promise<ApplyResult> {
    return (await applyAndVerifyBatch([{ agent, entries }], verification, source)).get(agent)
      ?? { ok: false, status: "write_failed", error: "agent model apply returned no result" };
  }

  async function verifyAgent(agent: string, entries: readonly FallbackModelEntry[], verification: VerificationMode): Promise<ApplyResult> {
    return verifyAppliedAgent(agent, entries, verification);
  }

  /** Per-agent failover activity from the shared spend ledger. */
  async function fetchLedgerSummary(): Promise<ReadonlyMap<string, { readonly events: number; readonly fallbacks: number; readonly callerFallbacks: number; readonly skips: number; readonly models: readonly string[] }>> {
    const out = new Map<string, { readonly events: number; readonly fallbacks: number; readonly callerFallbacks: number; readonly skips: number; readonly models: readonly string[] }>();
    const result = await deps.exec(`cat "${ledgerPath()}" 2>/dev/null || true`, 10_000);
    if (result.exitCode !== 0 || !result.stdout.trim()) return out;
    for (const s of summarizeLedger(result.stdout)) {
      out.set(s.agent, { events: s.events, fallbacks: s.fallbacks, callerFallbacks: s.callerFallbacks, skips: s.skips, models: s.models });
    }
    return out;
  }

  return {
    readRoutingConfig,
    writeAgentFallbackModels,
    writeAgentChain,
    snapshotRoutingConfig,
    restoreRoutingConfig,
    applyAndVerifyBatch,
    applyBatchStart,
    getApplyJob,
    getServerPassword,
    fetchConnectedCatalog: live.fetchConnectedCatalog,
    fetchProviderSnapshot: live.fetchProviderSnapshot,
    fetchRecentRequestModels: live.fetchRecentRequestModels,
    fetchRecentSuccessfulRequestModel: live.fetchRecentSuccessfulRequestModel,
    fetchSuccessfulRequestModel: live.fetchSuccessfulRequestModel,
    fetchResolvedAgentModels: live.fetchResolvedAgentModels,
    fetchSubagentNames: live.fetchSubagentNames,
    applyAndVerify,
    verifyAgent,
    logBatchEffect,
    fetchLedgerSummary,
  };
}

export type AgentModelsLib = ReturnType<typeof createAgentModelsLib>;

export type AgentModelStateSource = {
  readonly readRoutingConfig: () => Promise<RoutingConfig>;
  readonly fetchResolvedAgentModels: (password: string) => Promise<ReadonlyMap<string, ResolvedModel> | null>;
  readonly fetchProviderSnapshot: (password: string | null) => Promise<{ readonly connectedProviders: readonly string[]; readonly catalog: readonly string[] }>;
  readonly fetchSubagentNames: (password: string) => Promise<readonly string[]>;
  readonly fetchRecentRequestModels: (password: string) => Promise<{ readonly models: readonly { readonly agent: string; readonly modelID: string; readonly providerID: string; readonly completedAt: number }[]; readonly truncated: boolean; readonly warning?: string }>;
  readonly fetchLedgerSummary?: () => Promise<ReadonlyMap<string, AgentLedgerActivity>>;
};

/** Per-agent view state shared by the admin UI and the center agent protocol. */
export type AgentLedgerActivity = {
  readonly events: number;
  readonly fallbacks: number;
  readonly callerFallbacks: number;
  readonly skips: number;
  readonly models: readonly string[];
};

export type AgentModelsViewState = {
  agents: AgentModelEntry[];
  catalog: string[];
  providers: string[];
  hasPassword: boolean;
  catalogAvailable: boolean;
  historyTruncated?: boolean;
  historyWarning?: string;
  ledgerByAgent?: Record<string, AgentLedgerActivity>;
};

/** Merge configured agents with live /agent names into per-agent view entries. */
export async function collectAgentModelState(
  lib: AgentModelStateSource,
  password: string | null,
): Promise<AgentModelsViewState> {
  const [routing, resolvedMap, providerSnapshot, subagentNames] = await Promise.all([
    lib.readRoutingConfig(),
    password !== null ? lib.fetchResolvedAgentModels(password) : Promise.resolve(null),
    lib.fetchProviderSnapshot(password),
    password !== null ? lib.fetchSubagentNames(password) : Promise.resolve([]),
  ]);
  const ledgerByAgent = typeof lib.fetchLedgerSummary === "function" ? await lib.fetchLedgerSummary().catch(() => new Map()) : new Map();
  const config: Record<string, AgentModelConfig> = {};
  for (const [agent, chainVal] of Object.entries(routing.chains)) {
    const chain = chainVal.chain;
    const primary = chain[0];
    config[agent] = {
      model: primary?.model,
      variant: primary?.variant,
      models: chain,
      invalid: validateAgentChain(chain) !== null,
    };
  }

  const knownKeys = new Set(Object.keys(config));
  // /agent returns display names ("Sisyphus - ultraworker"); map them back to
  // config keys so configured rows and resolved models line up.
  const resolvedByKey = new Map<string, ResolvedModel>();
  for (const [displayName, resolved] of resolvedMap ?? []) {
    const key = displayNameToKey(displayName, knownKeys) ?? displayName;
    if (!resolvedByKey.has(key)) resolvedByKey.set(key, resolved);
  }

  // Include the opencode-native subagents that are safe to configure (e.g.
  // general); internal mechanism agents (compaction, summary, title, build)
  // stay out because changing their model can break opencode internals.
  const configurableKeys = new Set<string>();
  const gatingAgents: readonly string[] = V2_SUBAGENT_AGENTS;
  for (const displayName of subagentNames) {
    const key = displayNameToKey(displayName, knownKeys) ?? displayName.toLowerCase();
    if (gatingAgents.includes(key)) {
      configurableKeys.add(key);
    }
  }
  for (const agent of V2_SUBAGENT_AGENTS) configurableKeys.add(agent);
  for (const key of V2_HIDDEN_MECHANISM_AGENTS) configurableKeys.delete(key);

  const names = [...configurableKeys].sort();

  const recentRequestResult = password === null
    ? { models: [], truncated: false }
    : await lib.fetchRecentRequestModels(password);
  const recentRequestModels = recentRequestResult.models;
  const resolvedDisplayNames = new Set(resolvedMap ? resolvedMap.keys() : []);
  const recentRequestByKey = new Map<string, (typeof recentRequestModels)[number]>();
  for (const request of recentRequestModels) {
    const directKey = request.agent.toLowerCase().trim();
    const mappedKey = displayNameToKey(request.agent, knownKeys);
    const key = knownKeys.has(directKey)
      ? directKey
      : mappedKey !== null && resolvedDisplayNames.has(request.agent)
        ? mappedKey
        : request.agent;
    const previous = recentRequestByKey.get(key);
    if (previous === undefined || request.completedAt >= previous.completedAt) recentRequestByKey.set(key, request);
  }
  const requestVerifiedByKey = new Map<string, (typeof recentRequestModels)[number] | null>();
  for (const name of names) {
    const entry = config[name];
    if (entry?.invalid === true) {
      requestVerifiedByKey.set(name, null);
      continue;
    }
    const match = recentRequestByKey.get(name);
    requestVerifiedByKey.set(name, match ?? null);
  }

  const agents: AgentModelEntry[] = names.map((name) => {
    const entry = config[name];
    const configured: readonly FallbackModelEntry[] = entry?.models && entry.models.length > 0
      ? entry.models as readonly FallbackModelEntry[]
      : entry?.model ? [{ model: entry.model, ...(entry.variant ? { variant: entry.variant } : {}) }] : [];
    const resolved = resolvedByKey.get(name) ?? null;
    const request = requestVerifiedByKey.get(name) ?? null;
    const requestVerified = request === null ? null : { modelID: request.modelID, providerID: request.providerID };
    const providerConnected = configured.length > 0
      ? (() => {
          const cm = configured[0]?.model;
          const parsed = cm ? parseModelReference(cm) : null;
          return parsed !== null && providerSnapshot.connectedProviders.includes(parsed.providerID);
        })()
      : resolved !== null && providerSnapshot.connectedProviders.includes(resolved.providerID);
    let source: AgentModelEntry["source"] = "plugin";
    if (configured.length > 0) {
      source = "configured";
    }
    let effectiveness: AgentModelEntry["effectiveness"] = "plugin";
    if (entry?.invalid === true) {
      effectiveness = "invalid";
    } else if (configured.length > 0) {
      if (!providerConnected) {
        effectiveness = "unverified";
      } else if (requestVerified === null) {
        effectiveness = "awaiting_request";
      } else {
        const requestedModel = `${requestVerified.providerID}/${requestVerified.modelID}`;
        effectiveness = configured.some((entry) => entry.model === requestedModel) ? "effective" : "runtime_mismatch";
      }
    }
    return {
      name,
      configured,
      resolved,
      requestVerified,
      lastSuccessfulRequestAt: request?.completedAt ?? null,
      providerConnected,
      source,
      pinned: false,
      invalid: entry?.invalid ?? false,
      effectiveness,
    };
  });

  return {
    agents,
    catalog: [...providerSnapshot.catalog],
    providers: [...providerSnapshot.connectedProviders].sort(),
    hasPassword: password !== null,
    catalogAvailable: providerSnapshot.catalog.length > 0,
    ledgerByAgent: Object.fromEntries(ledgerByAgent.entries()),
    ...(recentRequestResult.truncated ? { historyTruncated: true, historyWarning: recentRequestResult.warning } : {}),
  };
}
