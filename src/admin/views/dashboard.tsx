import type { FC } from "hono/jsx";
import { html } from "hono/html";
import { Layout } from "./layout";
import type { GainStats, LeanCtxSiteStats, SignedLedgerEvidenceStats, SavingsReportStats, ValueReportStats } from "../lib/project-tool-status";
import type { DashboardCenterSummary, DashboardRuntimeProfile, ProviderSummary, SubagentSummary, LspSummary } from "../lib/dashboard-aggregates";
import { deriveSecurity, formatArchive, formatCompression, formatPermissionInheritance, formatTools, formatApplyState, formatBytesEnUs, formatIntEnUs, deriveDbHealthFreeSpaceTone } from "../lib/dashboard-aggregates";
import type { DbHealthSummary } from "../lib/dashboard-aggregates";

interface UpdateCheckResult {
  current: string;
  latest: string;
  update_available: boolean;
  status: "checking" | "up-to-date" | "update-available" | "check-failed" | "pinned";
  configured: string | null;
  message: string;
}

interface UpgradeEvent {
  id: number;
  step: string;
  status: string;
  message: string;
  timestamp: string;
}

interface DashboardData {
  container_status: string;
  uptime_seconds: number | null;
  versions: Record<string, string>;
  gh_auth: string;
  glab_auth: string;
  git_user: string;
  project_count: number;
  ssh_key_count: number;
  center?: DashboardCenterSummary;
  runtimeProfile?: DashboardRuntimeProfile;
  providerSummary?: ProviderSummary;
  subagentSummary?: SubagentSummary;
  lspSummary?: LspSummary | null;
  leanctx: LeanCtxSiteStats | null;
  gain: GainStats | null;
  valueReport: ValueReportStats | null;
  proveReport: SignedLedgerEvidenceStats | null;
  savingsReport: SavingsReportStats | null;
  update_check: UpdateCheckResult;
  upgrade_state: string;
  upgrade_events: UpgradeEvent[];
  upgrade_current_step: string;
  upgrade_progress_pct: number;
  admin_version: string;
  admin_version_mismatch: boolean;
  dbHealth?: DbHealthSummary | null;
}

const UpdateBadge: FC<{ check: UpdateCheckResult; adminVersion: string }> = ({ check, adminVersion }) => {
  if (check.status === "pinned") {
    return <span class="badge" style="background:rgba(99,102,241,0.15);color:var(--accent);font-size:0.65rem;">● Target pin {check.configured || check.current}</span>;
  }
  if (check.status === "update-available") {
    return <button type="button" class="badge badge-warning" style="cursor:pointer;font-family:inherit;" onclick="startUpgrade()">▲ Upgrade</button>;
  }
  if (check.status === "check-failed") {
    return <span class="badge" style="background:rgba(139,143,163,0.15);color:var(--text-muted);font-size:0.65rem;">? unavailable</span>;
  }
  if (adminVersion === "dev" || adminVersion === "v2dev") {
    return null;
  }
  return <span class="badge badge-success" style="font-size:0.65rem;">✓ Latest</span>;
};

type PillTone = "success" | "danger" | "warning" | "neutral";

function savingsPeriodLabel(period: string | undefined): string {
  switch (period) {
    case "day": return "last 24 hours";
    case "week": return "last 7 days";
    case "month": return "last 30 days";
    case "all": return "all time";
    default: return period || "period unavailable";
  }
}

/** Reusable status pill — tone maps to .status-pill--{tone}; ariaLabel for glyph-only labels. */
const StatusPill: FC<{ tone: PillTone; label: string; ariaLabel?: string }> = ({ tone, label, ariaLabel }) =>
  ariaLabel ? (
    <span class={`status-pill status-pill--${tone}`} role="img" aria-label={ariaLabel}>{label}</span>
  ) : (
    <span class={`status-pill status-pill--${tone}`}>{label}</span>
  );

/** Reusable overview metric card — dl/dt/dd semantics; optional accent tone for the headline metric. */
const MetricCard: FC<{
  title: string;
  value: string;
  sub?: string;
  foot?: string;
  tone?: "default" | "accent";
  id?: string;
}> = ({ title, value, sub, foot, tone = "default", id }) => (
  <dl id={id} class={`metric-card${tone === "accent" ? " metric-card--accent" : ""}`}>
    <dt class="metric-card__title">{title}</dt>
    <dd class="metric-card__value">{value}</dd>
    {sub && <dd class="metric-card__sub">{sub}</dd>}
    {foot && <dd class="metric-card__foot">{foot}</dd>}
  </dl>
);

const DashboardContent: FC<{ data: DashboardData }> = ({ data }) => {
  const isRunning = data.container_status === "running";
  const isUpgrading = data.upgrade_state === "running";
  const { gain, leanctx, valueReport, proveReport, savingsReport } = data;
  const dbEstimateRequired = data.dbHealth?.estimatedRequiredBytes ?? null;
  const dbEstimateFree = data.dbHealth?.freeSpaceBytes ?? null;
  const dbEstimateStatus = dbEstimateRequired === null || dbEstimateFree === null
    ? "unknown"
    : dbEstimateFree >= dbEstimateRequired ? "estimate met" : "below estimate";
  const dbEstimateTone = dbEstimateStatus === "estimate met" ? "success" : dbEstimateStatus === "below estimate" ? "warning" : "neutral";
  const uptime = data.uptime_seconds != null ? `${Math.floor(data.uptime_seconds / 60)}m` : null;
  const center = data.center ?? { state: "unavailable" as const, label: "Unavailable", tone: "danger" as const, href: "/agent" as const, ariaLabel: "Center Unavailable" };
  const runtimeProfile = data.runtimeProfile ?? { applyState: "runtime-unavailable" as const, source: "unavailable" as const, compressionLevel: null, toolProfile: null, permissionInheritance: null, crossProjectSearch: null, secretDetectionEnabled: null, secretRedactionEnabled: null, allowIdeConfigDirs: null, archiveEnabled: null, archiveMaxAgeHours: null, archiveMaxDiskMb: null };
  const providerSummary = data.providerSummary ?? { state: "unavailable" as const, totalCount: 0, issueCount: 0, label: "Status unavailable", tone: "neutral" as const, href: "/providers" as const };
  const subagentSummary = data.subagentSummary ?? { state: "unavailable" as const, configuredCount: 0, worstCount: 0, label: "Status unavailable", tone: "neutral" as const, href: "/agent-models" as const };
  const lspSummary = data.lspSummary ?? { state: "unavailable" as const, totalCount: 0, enabledCount: 0, driftCount: 0, label: "Status unavailable", tone: "neutral" as const, href: "/lsp" as const };
  return (
    <div class="dashboard">
      <h2 class="dashboard__heading">Dashboard</h2>

      <section class="site-summary" aria-label="Site summary">
        <span class="site-summary__item">
          <StatusPill tone={isRunning ? "success" : "danger"} label={data.container_status} />
          <span id="ai-dev-uptime-summary" class="site-summary__value">{uptime ? `${uptime} uptime` : "unknown"}</span>
        </span>
        <a href="/projects" class="site-summary__item site-summary__item--link" aria-label={`Projects ${data.project_count} workspace projects`}>
          <span class="site-summary__label">Projects</span>
          <strong class="site-summary__value">{data.project_count}</strong>
        </a>
        <a href="/auth/git-hosting" class="site-summary__item site-summary__item--link" aria-label={`GitHub ${data.gh_auth}`}>
          <span class="site-summary__label">GitHub</span>
          <StatusPill tone={data.gh_auth === "authenticated" ? "success" : "warning"} label={data.gh_auth === "authenticated" ? "✓" : "✗"} />
        </a>
        <a href="/auth/git-hosting" class="site-summary__item site-summary__item--link" aria-label={`GitLab ${data.glab_auth}`}>
          <span class="site-summary__label">GitLab</span>
          <StatusPill tone={data.glab_auth === "authenticated" ? "success" : "warning"} label={data.glab_auth === "authenticated" ? "✓" : "✗"} />
        </a>
        <a href="/auth/git-hosting" class="site-summary__item site-summary__item--link" aria-label={data.git_user ? `Git ${data.git_user}` : "Git not configured"}>
          <span class="site-summary__label">Git</span>
          <span class={`site-summary__value${data.git_user ? "" : " text-muted"}`}>{data.git_user || "not configured"}</span>
        </a>
        <a href="/ssh-keys" class="site-summary__item site-summary__item--link" aria-label={`SSH keys ${data.ssh_key_count}`}>
          <span class="site-summary__label">SSH Keys</span>
          <StatusPill tone={data.ssh_key_count > 0 ? "success" : "warning"} label={String(data.ssh_key_count)} />
        </a>
        <a href={center.href} class="site-summary__item site-summary__item--link" aria-label={center.ariaLabel}>
          <span class="site-summary__label">Center</span>
          <StatusPill tone={center.tone} label={center.label} />
        </a>
        <a href={lspSummary.href} class="site-summary__item site-summary__item--link" aria-label={`LSP ${lspSummary.label}`}>
          <span class="site-summary__label">LSP</span>
          <StatusPill tone={lspSummary.tone} label={lspSummary.label} />
        </a>
        {data.admin_version_mismatch && (
          <span class="site-summary__item">
            <StatusPill tone="warning" label={`⚠ ${data.admin_version}`} ariaLabel={`Admin container version mismatch: ${data.admin_version}`} />
          </span>
        )}
        <span class="site-summary__item">
          <UpdateBadge check={data.update_check} adminVersion={data.admin_version} />
        </span>
      </section>

      {!isRunning && (
        <div class="card" style="border-color:var(--danger);">
          <strong class="text-danger">⚠ ai-dev container is not running</strong>
          <p class="text-sm text-muted mt-4">Some features (auth, SSH, git, projects, upgrade) are unavailable while ai-dev is down.</p>
        </div>
      )}

      <section class="metric-row" aria-label="Overview metrics">
        <MetricCard
          id="metric-savings"
          title="Token Savings"
          tone="accent"
          value={gain ? new Intl.NumberFormat("en-US").format(gain.netTokensSaved) : "—"}
          sub={gain ? `$${gain.netUsdSaved.toFixed(2)} net saved` : "unavailable"}
          foot={gain ? `${gain.compressionPct.toFixed(1)}% compression` : undefined}
        />
        <MetricCard
          id="metric-memory"
          title="leanCTX Memory"
          value={leanctx ? new Intl.NumberFormat("en-US").format(leanctx.totalMemoryFacts) : "—"}
          sub={leanctx ? `${new Intl.NumberFormat("en-US").format(leanctx.projectsWithFacts)} projects with facts` : "unavailable"}
          foot={leanctx ? `${new Intl.NumberFormat("en-US").format(leanctx.healthCoverage)} projects with health score` : undefined}
        />
        <MetricCard
          id="metric-activity"
          title="leanCTX Activity"
          value={leanctx ? new Intl.NumberFormat("en-US").format(leanctx.activeProjects24h) : "—"}
          sub={leanctx ? "active in last 24h" : "unavailable"}
          foot={gain ? (gain.ledgerVerified ? `✓ ledger intact · ${new Intl.NumberFormat("en-US").format(gain.ledgerEvents)} events` : "⚠ ledger unverified") : undefined}
        />
      </section>
      {(() => {
        const apply = formatApplyState(runtimeProfile.applyState);
        const comp = formatCompression(runtimeProfile.compressionLevel);
        const tools = formatTools(runtimeProfile.toolProfile);
        const arch = formatArchive(runtimeProfile.archiveEnabled, runtimeProfile.archiveMaxAgeHours);
        const sec = deriveSecurity({ secretDetectionEnabled: runtimeProfile.secretDetectionEnabled, secretRedactionEnabled: runtimeProfile.secretRedactionEnabled, crossProjectSearch: runtimeProfile.crossProjectSearch, allowIdeConfigDirs: runtimeProfile.allowIdeConfigDirs ?? null });
        const perm = formatPermissionInheritance(runtimeProfile.permissionInheritance);
        const isUnavailable = runtimeProfile.applyState === "runtime-unavailable";
        return (
          <section class="runtime-profile card" aria-label="LeanCTX Runtime Profile">
            <div class="runtime-profile__header">
              <h3>LeanCTX Runtime</h3>
              <a href="/leanctx" class="btn btn-outline runtime-profile__action">Open configuration</a>
            </div>
            {isUnavailable ? (
              <div class="runtime-profile__fields runtime-profile__fields--unavailable">
                <span class={`status-pill status-pill--${apply.tone}`} role="img" aria-label={apply.ariaLabel}>{apply.value}</span>
              </div>
            ) : (
              <dl class="runtime-profile__fields">
                <div class="runtime-profile__field">
                  <dt class="runtime-profile__label">{apply.label}</dt>
                  <dd class={`runtime-profile__value status-pill status-pill--${apply.tone}`}>{apply.value}</dd>
                </div>
                <div class="runtime-profile__field">
                  <dt class="runtime-profile__label">{comp.label}</dt>
                  <dd class={`runtime-profile__value status-pill status-pill--${comp.tone}`}>{comp.value}</dd>
                </div>
                <div class="runtime-profile__field">
                  <dt class="runtime-profile__label">{tools.label}</dt>
                  <dd class={`runtime-profile__value status-pill status-pill--${tools.tone}`}>{tools.value}</dd>
                </div>
                <div class="runtime-profile__field runtime-profile__field--security">
                  <dt class="runtime-profile__label">{sec.label}</dt>
                  <dd class={`runtime-profile__value status-pill status-pill--${sec.tone}`}>
                    <button type="button" class="runtime-profile__value-trigger" aria-describedby="runtime-profile-security-detail">{sec.value}</button>
                  </dd>
                  <div id="runtime-profile-security-detail" class="runtime-profile__security-detail" role="tooltip">
                    {sec.detail.map((d) => <span key={d.label}>{d.label}: {d.value}</span>)}<span>Permission inheritance: {perm}</span>
                  </div>
                </div>
                <div class="runtime-profile__field">
                  <dt class="runtime-profile__label">{arch.label}</dt>
                  <dd class={`runtime-profile__value status-pill status-pill--${arch.tone}`}>{arch.value}</dd>
                </div>
              </dl>
            )}
          </section>
        );
      })()}

      <div class="dashboard__ops-row">
        <div class="card">
          <h3>Container Status</h3>
          <div class="flex items-center gap-2">
            <span class={`badge ${isRunning ? "badge-success" : "badge-danger"}`}>{data.container_status}</span>
            <span id="ai-dev-uptime-container" class="text-sm text-muted">Uptime: {data.uptime_seconds != null ? `${Math.floor(data.uptime_seconds / 60)}m` : "unknown"}</span>
            <span id="ai-dev-health" class="status-pill status-pill--neutral">health unknown</span>
          </div>
          {isRunning && (
            <div style="margin-top:12px;padding-top:12px;border-top:1px solid var(--border);">
              <div class="flex items-center gap-2">
                <span id="dash-restart-status" class="text-sm text-muted"></span>
                <button type="button" id="btn-dash-restart" onclick="dashRestartAiDev()" class="btn-outline" style="color:var(--danger);border-color:var(--danger);">↻ Restart ai-dev</button>
              </div>
            </div>
          )}
          {data.admin_version_mismatch && (
            <div style="margin-top:8px;padding-top:8px;border-top:1px solid var(--border);">
              <div class="flex items-center gap-2">
                <span class="text-sm">ai-admin</span>
                <span class="badge badge-warning" style="font-size:0.65rem;">⚠ {data.admin_version}</span>
              <button type="button" onclick="restartAdmin(event)" class="btn-outline" style="padding:2px 8px;font-size:0.7rem;color:var(--danger);border-color:var(--danger);">↻ Restart</button>
              </div>
              <p class="text-sm text-muted" style="margin-top:4px;">ai-admin is running a different image from ai-dev. Restart recreates ai-admin to apply the configured image.</p>
            </div>
          )}
        </div>
        <a href="/projects" class="card card--link" aria-label={`Projects ${data.project_count} workspace projects`}>
          <h3>Projects</h3>
          <p class="stat-number">{data.project_count}</p>
          <p class="text-sm text-muted">workspace projects</p>
          <span class="ai-runtime__rows">
            <span class="ai-runtime__row">
              <span class="ai-runtime__label">CodeGraph</span>
              <span id="project-codegraph-value" class="ai-runtime__value status-pill status-pill--neutral">…</span>
            </span>
          </span>
        </a>
      <section class="ai-runtime card" aria-label="AI Runtime">
        <div class="ai-runtime__header">
          <h3>AI Runtime</h3>
        </div>
        <div class="ai-runtime__rows">
          <a href={providerSummary.href} class="ai-runtime__row" aria-label={`Providers ${providerSummary.label}`}>
            <span class="ai-runtime__label">Providers</span>
            <span class={`ai-runtime__value status-pill status-pill--${providerSummary.tone}`}>{providerSummary.label}</span>
          </a>
          <a href={subagentSummary.href} class="ai-runtime__row" aria-label={`Subagents ${subagentSummary.label}`}>
            <span class="ai-runtime__label">Subagents</span>
            <span class={`ai-runtime__value status-pill status-pill--${subagentSummary.tone}`}>{subagentSummary.label}</span>
          </a>
        </div>
      </section>
      </div>
      <section class="db-health card" aria-label="Database Health">
        <div class="db-health__header">
          <h3>Database Health</h3>
          <div class="db-health__header-actions">
            {data.dbHealth ? (
              <StatusPill tone={deriveDbHealthFreeSpaceTone(data.dbHealth.freeSpaceBytes)} label={data.dbHealth.freeSpaceBytes !== null ? formatBytesEnUs(data.dbHealth.freeSpaceBytes) + " free" : "free space unknown"} ariaLabel={data.dbHealth.freeSpaceBytes !== null ? `Free space ${formatBytesEnUs(data.dbHealth.freeSpaceBytes)}` : "Free space unknown"} />
            ) : (
              <StatusPill tone="neutral" label="unavailable" ariaLabel="Database health unavailable" />
            )}
            <a href="/retention-policy" class="db-health__link">Configure retention →</a>
          </div>
        </div>
        {data.dbHealth ? (
          <div class="db-health__metrics">
            <MetricCard id="metric-db-size" title="DB File Size" value={formatBytesEnUs(data.dbHealth.fileSizeBytes)} />
            <MetricCard id="metric-db-sessions" title="Sessions" value={formatIntEnUs(data.dbHealth.rowCounts.session)} />
            <MetricCard id="metric-db-events" title="Events" value={formatIntEnUs(data.dbHealth.rowCounts.event)} />
            <MetricCard id="metric-db-messages" title="Messages" value={formatIntEnUs(data.dbHealth.rowCounts.message)} />
            <MetricCard id="metric-db-parts" title="Parts" value={formatIntEnUs(data.dbHealth.rowCounts.part)} />
          </div>
        ) : (
          <p class="text-sm text-muted">Health data unavailable — probe failed or timed out.</p>
        )}
        <div class="db-health__estimate" style="display:flex;align-items:flex-start;gap:12px;flex-wrap:wrap;margin-top:12px;padding:12px;border:1px solid var(--border);border-radius:var(--radius);">
          <span id="db-space-estimate-status" class={`status-pill status-pill--${dbEstimateTone}`}>{dbEstimateStatus}</span>
          <span id="db-space-estimate-detail" class="text-sm text-muted" style="flex:1;min-width:220px;white-space:normal;overflow-wrap:anywhere;">
            Estimated required: {dbEstimateRequired === null ? "unknown" : formatBytesEnUs(dbEstimateRequired)} · Available: {dbEstimateFree === null ? "unknown" : formatBytesEnUs(dbEstimateFree)}. DB-only estimate (DB file size + 20% margin); sidecars and disk usage changes are not included. The actual prod gate is authoritative.
          </span>
        </div>
      </section>
      <section class="db-health card" aria-label="Host Storage">
        <div class="db-health__header">
          <h3>Host Storage</h3>
          <div class="db-health__header-actions">
            <span id="host-storage-pill" class="status-pill status-pill--neutral">loading</span>
            <a href="/host-maintenance" class="db-health__link">Manage cleanup →</a>
          </div>
        </div>
        <div id="host-storage-detail" class="text-sm text-muted">Loading host storage…</div>
      </section>
      <section class="insights card" aria-label="LeanCTX Insights">
        <h3>LeanCTX Insights</h3>
        <div class="insights__grid">
        <div class="insights__subsection insights__subsection--wide">
          <h4 class="insights__title">Savings Economics</h4>
          {data.gain ? (
            <div>
              <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;">
                <span class="text-sm text-muted">gross saved</span>
                <span class="text-sm">{`$${data.gain.grossUsdSaved.toFixed(2)}`} ({new Intl.NumberFormat("en-US").format(data.gain.tokensSaved)} tokens)</span>
              </div>
              <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;">
                <span class="text-sm text-muted">stream overhead</span>
                <span class="text-sm">{`$${data.gain.overheadUsd.toFixed(2)}`} ({new Intl.NumberFormat("en-US").format(data.gain.bounceTokens)} bounce tokens)</span>
              </div>
              <div style="display:flex;align-items:center;justify-content:space-between;padding-top:8px;border-top:1px solid var(--border);">
                <span class="text-sm text-muted">savings ledger</span>
                {data.gain.ledgerVerified ? (
                  <span class="badge badge-success" style="font-size:0.8rem;">✓ SHA-256 chain intact · {new Intl.NumberFormat("en-US").format(data.gain.ledgerEvents)} events</span>
                ) : (
                  <span class="badge badge-warning" style="font-size:0.8rem;">⚠ chain unverified</span>
                )}
              </div>
            </div>
          ) : (
            <p class="text-sm text-muted">Data unavailable</p>
          )}
        </div>
        <div class="insights__subsection">
          <h4 class="insights__title">Decision Quality</h4>
          {data.valueReport ? (
            data.valueReport.totalTasks > 0 ? (
              <div class="flex items-center gap-2" style="flex-wrap:wrap;">
                <span class="badge" style="font-size:0.8rem;">{new Intl.NumberFormat("en-US").format(data.valueReport.totalTasks)} tasks assessed</span>
                <span class="badge" style="font-size:0.8rem;">{`${(data.valueReport.acceptedRate <= 1 ? data.valueReport.acceptedRate * 100 : data.valueReport.acceptedRate).toFixed(1)}%`} acceptance</span>
                <span class="badge" style="font-size:0.8rem;">CPAO ${(data.valueReport.cpaoMicros / 1_000_000).toFixed(4)}</span>
                <span class="badge" style="font-size:0.8rem;">ETPAO {new Intl.NumberFormat("en-US").format(data.valueReport.etpaoTokens)} tokens</span>
              </div>
            ) : (
              <p class="text-sm text-muted">No assessments recorded yet</p>
            )
          ) : (
            <p class="text-sm text-muted">Data unavailable</p>
          )}
        </div>
        <div class="insights__subsection">
          <h4 class="insights__title">Evidence</h4>
          {data.proveReport ? (
            <div class="flex items-center gap-2" style="flex-wrap:wrap;">
                <span class={`badge ${data.proveReport.chainValid ? "badge-success" : "badge-warning"}`} style="font-size:0.8rem;">
                  {data.proveReport.chainValid ? "SHA-256 chain valid" : "Chain invalid"}
                </span>
                <span class={`badge ${data.proveReport.signed ? "badge-success" : "badge-warning"}`} style="font-size:0.8rem;">
                  {data.proveReport.signed ? "Signed" : "Unsigned"}
                </span>
                <span class="badge" style="font-size:0.8rem;">{new Intl.NumberFormat("en-US").format(data.proveReport.totalEvents)} ledger events</span>
                <span class="badge" style="font-size:0.8rem;">{new Intl.NumberFormat("en-US").format(data.proveReport.netSavedTokens)} net tokens saved</span>
              </div>
          ) : (
            <p class="text-sm text-muted">Signed ledger evidence unavailable</p>
          )}
        </div>
        <div class="insights__subsection insights__subsection--wide">
          <h4 class="insights__title">{`Top Saving Tools (${savingsPeriodLabel(savingsReport?.period)})`}</h4>
          {data.savingsReport ? (
            data.savingsReport.topSources.length > 0 ? (
              <table>
                <thead><tr><th>Tool</th><th>Tokens saved</th><th>Share</th></tr></thead>
                <tbody>
                {(() => {
                  const top5 = [...data.savingsReport!.topSources].sort((a, b) => b[1] - a[1]).slice(0, 5);
                  const total = data.savingsReport!.tokensSaved;
                  return top5.map(([name, tokens]) => (
                    <tr key={name}>
                      <td>{name}</td>
                      <td>{new Intl.NumberFormat("en-US").format(tokens)}</td>
                      <td>
                        <div class="share-bar"><div class="share-bar__fill" style={`width:${total > 0 ? ((tokens / total) * 100).toFixed(1) : 0}%`}></div></div>
                        {total > 0 ? `${((tokens / total) * 100).toFixed(1)}%` : "—"}
                      </td>
                    </tr>
                  ));
                })()}
                </tbody>
              </table>
            ) : (
              <p class="text-sm text-muted">No savings data</p>
            )
          ) : (
            <p class="text-sm text-muted">Data unavailable</p>
          )}
        </div>
        </div>
      </section>
      <div class="card" id="versions-card">
        <h3>Component Versions</h3>
        <table>
          <tr><th>Component</th><th>Version</th></tr>
          {Object.entries(data.versions).map(([name, version]) => (
            <tr key={name}>
              <td>{name === "AI-EngKit" ? "AI-EngKit (ai-dev)" : name}</td>
              <td>
                {name === "AI-EngKit" ? (
                  <a href="/upgrade" aria-label={`AI-EngKit (ai-dev) version ${version || "unknown"}`}><code>{version || "unknown"}</code></a>
                ) : (
                  <code>{version}</code>
                )}
                {name === "AI-EngKit" && !isUpgrading && <span style="margin-left:8px;"><UpdateBadge check={data.update_check} adminVersion={data.admin_version} /></span>}
                {name === "AI-EngKit" && isUpgrading && <span class="badge" style="background:rgba(99,102,241,0.15);color:var(--accent);margin-left:8px;">running</span>}
              </td>
            </tr>
          ))}
          <tr>
            <td>AI-EngKit Admin (ai-admin)</td>
            <td><code>{data.admin_version || "unknown"}</code></td>
          </tr>
        </table>
        <p class="text-sm text-muted" style="margin-top:12px;">
          <a href="/env">Advanced: raw .env editor</a> for variables without a dedicated settings page.
        </p>
        {isUpgrading && (
          <div id="upgrade-inline-progress" style="margin-top:12px;">
            <div class="progress-bar mb-4"><div class="fill" id="inline-progress-fill" style={`width:${data.upgrade_progress_pct}%;`} /></div>
            <div id="inline-log-viewer" class="log-viewer" style="max-height:200px;">
              {data.upgrade_events.map(e => (
                <div class="log-entry" key={e.id}>
                  <span class="step">{e.step}</span>
                  <span class={`status ${e.status === 'success' ? 'text-success' : e.status === 'failure' ? 'text-danger' : ''}`}>{e.status}</span>
                  <span class="msg">{e.message}</span>
                </div>
              ))}
            </div>
          </div>
        )}
      </div>
      {/* allow: SIZE_OK — file dominated by the pre-existing inline upgrade/restart JS; splitting into app.js is out of scope */}
      <script>{html`
        let inlineEventSource = null;
        let lastEventId = 0;
        async function startUpgrade() {
          if (!confirm("ai-dev will restart during this upgrade (2-3s downtime). Proceed?")) return;
          let versions;
          try {
            const versionsRes = await fetch("/api/upgrade/versions");
            versions = await versionsRes.json();
            if (!versionsRes.ok || !versions.official_version) {
              alert(versions.error || versions.warning || "No official release is available");
              return;
            }
          } catch (e) {
            alert("Failed to load the official release: " + (e instanceof Error ? e.message : String(e)));
            return;
          }
          const res = await fetch("/api/upgrade", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ version: versions.official_version }),
          });
          if (res.status === 409) {
            const data = await res.json();
            if (data.status && data.status.state === "running") {
              connectUpgradeSSE();
              return;
            }
            alert("Upgrade already in progress");
            return;
          }
          if (!res.ok) { alert("Failed to start upgrade"); return; }
          connectUpgradeSSE();
        }
        async function restartAdmin(event) {
          if (!confirm("Restart admin container? Dashboard will reload after restart completes.")) return;
          const btn = event.target;
          btn.disabled = true;
          btn.textContent = "Restarting...";
          let baselineUptime = null;
          let baselineDigest = null;
          try {
            const baseRes = await fetch("/api/admin/status");
            if (baseRes.ok) {
              const baseData = await baseRes.json();
              if (typeof baseData.uptime_seconds === "number") baselineUptime = baseData.uptime_seconds;
              if (typeof baseData.image_digest === "string" && baseData.image_digest) baselineDigest = baseData.image_digest;
            }
          } catch (_baselineError) {
            baselineUptime = null;
            baselineDigest = null;
          }
          try {
            const res = await fetch("/api/admin/restart", { method: "POST" });
            if (!res.ok) {
              let message = "Failed to restart admin";
              try {
                const data = await res.json();
                if (data && typeof data.error === "string" && data.error) message = data.error;
                else if (data && typeof data.message === "string" && data.message) message = data.message;
              } catch (_parseError) {
                message = "Failed to restart admin";
              }
              alert(message);
              btn.disabled = false;
              btn.textContent = "↻ Restart";
              return;
            }
            const deadline = Date.now() + 120000;
            let observedUnavailability = false;
            const poll = async () => {
              if (Date.now() > deadline) {
                alert("Admin restart timed out — please check container status and logs");
                btn.disabled = false;
                btn.textContent = "↻ Restart";
                return;
              }
              try {
                const statusRes = await fetch("/api/admin/status");
                if (!statusRes.ok) {
                  observedUnavailability = true;
                  setTimeout(poll, 1000);
                  return;
                }
                const statusData = await statusRes.json();
                const newDigest = typeof statusData.image_digest === "string" ? statusData.image_digest : null;
                const newUptime = typeof statusData.uptime_seconds === "number" ? statusData.uptime_seconds : null;
                if (baselineDigest !== null && newDigest !== null && newDigest !== baselineDigest) {
                  location.reload();
                  return;
                }
                if (typeof baselineUptime === "number" && typeof newUptime === "number" && newUptime < baselineUptime) {
                  location.reload();
                  return;
                }
                if (observedUnavailability) {
                  location.reload();
                  return;
                }
              } catch (_pollError) {
                observedUnavailability = true;
              }
              setTimeout(poll, 1000);
            };
            setTimeout(poll, 1000);
          } catch (e) {
            alert("Error: " + (e instanceof Error ? e.message : String(e)));
            btn.disabled = false;
            btn.textContent = "↻ Restart";
          }
        }
        async function dashRestartAiDev() {
          if (!confirm("Restart ai-dev container? This will briefly interrupt OpenCode and OpenChamber.")) return;
          var btn = document.getElementById("btn-dash-restart");
          var status = document.getElementById("dash-restart-status");
          if (!btn || !status) return;
          btn.disabled = true;
          status.textContent = "Restarting...";
          try {
            var res = await fetch("/api/env/restart", { method: "POST" });
            if (res.ok) {
              await refreshAiDevUptime();
              status.textContent = "Restarted ✔";
              setTimeout(function () { status.textContent = ""; btn.disabled = false; }, 3000);
            } else {
              var d = await res.json();
              status.textContent = "Error: " + (d.error || "unknown");
              btn.disabled = false;
            }
          } catch (e) {
            status.textContent = "Error: " + e.message;
            btn.disabled = false;
          }
        }
        async function refreshAiDevUptime() {
          var summary = document.getElementById("ai-dev-uptime-summary");
          var container = document.getElementById("ai-dev-uptime-container");
          try {
            var res = await fetch("/api/admin/ai-dev-uptime");
            var body = res.ok ? await res.json() : {};
            var seconds = body && typeof body.uptime_seconds === "number" && isFinite(body.uptime_seconds) ? body.uptime_seconds : null;
            var value = seconds === null ? "unknown" : Math.floor(seconds / 60) + "m";
            if (summary) summary.textContent = seconds === null ? "unknown" : value + " uptime";
            if (container) container.textContent = "Uptime: " + value;
          } catch (_) {
            if (summary) summary.textContent = "unknown";
            if (container) container.textContent = "Uptime: unknown";
          }
        }
        setInterval(refreshAiDevUptime, 60000);
        document.addEventListener("visibilitychange", function () {
          if (document.visibilityState === "visible") refreshAiDevUptime();
        });
        function ensureProgressElements() {
          var card = document.getElementById("versions-card");
          if (!card) return null;
          var existing = document.getElementById("upgrade-inline-progress");
          if (existing) return existing;
          var container = document.createElement("div");
          container.id = "upgrade-inline-progress";
          container.style.marginTop = "12px";
          container.innerHTML = '<div class="progress-bar mb-4"><div class="fill" id="inline-progress-fill" style="width:0%;"></div></div><div id="inline-log-viewer" class="log-viewer" style="max-height:200px;"></div>';
          card.appendChild(container);
          return container;
        }
        function connectUpgradeSSE() {
          if (inlineEventSource) inlineEventSource.close();
          ensureProgressElements();
          inlineEventSource = new EventSource("/api/upgrade/log");
          inlineEventSource.onmessage = function(e) {
            try {
              const ev = JSON.parse(e.data);
              if (ev.id && ev.id <= lastEventId) return;
              lastEventId = ev.id;
              var logViewer = document.getElementById("inline-log-viewer");
              var fill = document.getElementById("inline-progress-fill");
              var progressCard = document.getElementById("upgrade-inline-progress");
              if (progressCard) progressCard.style.display = "block";
              if (logViewer) {
                var entry = document.createElement("div");
                entry.className = "log-entry";
                entry.textContent = "";
                var tSpan = document.createElement("span");
                tSpan.className = "step";
                tSpan.textContent = ev.step;
                var sSpan = document.createElement("span");
                sSpan.className = "status " + (ev.status === 'success' ? 'text-success' : ev.status === 'failure' ? 'text-danger' : '');
                sSpan.textContent = ev.status;
                var mSpan = document.createElement("span");
                mSpan.className = "msg";
                mSpan.textContent = ev.message || '';
                entry.appendChild(tSpan);
                entry.appendChild(sSpan);
                entry.appendChild(mSpan);
                logViewer.appendChild(entry);
                logViewer.scrollTop = logViewer.scrollHeight;
              }
              var steps = ["digest_compare","backup","merge_env","recreate","poll_health","cleanup"];
              var idx = steps.indexOf(ev.step);
              if (idx >= 0 && (ev.status === 'success' || ev.status === 'failure')) {
                var pct = Math.round(((idx + 1) / steps.length) * 100);
                if (fill) fill.style.width = pct + "%";
              }
              if (ev.step === "cleanup" && ev.status === "success") {
                setTimeout(function() { location.reload(); }, 2000);
              }
              if (ev.step === "cleanup" && ev.status === "failure") {
                if (inlineEventSource) inlineEventSource.close();
              }
            } catch(_) {}
          };
          inlineEventSource.onerror = function() {
            /* reconnect automatically */
          };
        }
        function fmtInt(n) { try { return new Intl.NumberFormat("en-US").format(n); } catch (_) { return String(n); } }
        function fmtBytes(n) {
          try {
            var v = Number(n);
            if (!isFinite(v) || v < 0) return "—";
            if (v < 1024) return fmtInt(v) + " B";
            if (v < 1024 * 1024) return (v / 1024).toFixed(1) + " KB";
            if (v < 1024 * 1024 * 1024) return (v / (1024 * 1024)).toFixed(1) + " MB";
            return (v / (1024 * 1024 * 1024)).toFixed(2) + " GB";
          } catch (_) { return "—"; }
        }
        function setCard(id, value, sub, foot) {
          var card = document.getElementById(id);
          if (!card) return;
          var v = card.querySelector(".metric-card__value");
          var s = card.querySelector(".metric-card__sub");
          var f = card.querySelector(".metric-card__foot");
          if (v && typeof value === "string" && value) v.textContent = value;
          if (s && typeof sub === "string" && sub) s.textContent = sub;
          if (f && typeof foot === "string" && foot) f.textContent = foot;
        }
        async function hydrateDeferred() {
          try {
            var res = await fetch("/api/status");
            if (res.ok) {
              var s = await res.json();
              if (s.gain) {
                setCard("metric-savings", fmtInt(s.gain.netTokensSaved), "$" + Number(s.gain.netUsdSaved).toFixed(2) + " net saved", Number(s.gain.compressionPct).toFixed(1) + "% compression");
              }
              var health = s.ai_dev_health || {};
              var healthPill = document.getElementById("ai-dev-health");
              if (healthPill) {
                var healthTone = health.status === "healthy" ? "success" : health.status === "unhealthy" ? "danger" : "neutral";
                healthPill.className = "status-pill status-pill--" + healthTone;
                healthPill.textContent = health.status === "unknown" ? "health unknown" : "health " + health.status + (typeof health.http_code === "number" ? " · HTTP " + health.http_code : "") + (typeof health.latency_ms === "number" ? " · " + health.latency_ms + "ms" : "");
              }
              if (s.leanctx) {
                setCard("metric-memory", fmtInt(s.leanctx.totalMemoryFacts), fmtInt(s.leanctx.projectsWithFacts) + " projects with facts", fmtInt(s.leanctx.healthCoverage) + " projects with health score");
                setCard("metric-activity", fmtInt(s.leanctx.activeProjects24h), "active in last 24h", s.gain ? (s.gain.ledgerVerified ? "✓ ledger intact · " + fmtInt(s.gain.ledgerEvents) + " events" : "⚠ ledger unverified") : undefined);
              }
            }
          } catch (_) {}
          try {
            var hres = await fetch("/api/db-health");
            if (hres.ok) {
              var h = await hres.json();
              if (h && h.rowCounts) {
                setCard("metric-db-size", fmtBytes(h.fileSizeBytes), undefined, undefined);
                setCard("metric-db-sessions", fmtInt(h.rowCounts.session), undefined, undefined);
                setCard("metric-db-events", fmtInt(h.rowCounts.event), undefined, undefined);
                setCard("metric-db-messages", fmtInt(h.rowCounts.message), undefined, undefined);
                setCard("metric-db-parts", fmtInt(h.rowCounts.part), undefined, undefined);
                var estimateStatus = document.getElementById("db-space-estimate-status");
                var estimateDetail = document.getElementById("db-space-estimate-detail");
                var required = typeof h.estimatedRequiredBytes === "number" && isFinite(h.estimatedRequiredBytes) ? h.estimatedRequiredBytes : null;
                var available = typeof h.freeSpaceBytes === "number" && isFinite(h.freeSpaceBytes) ? h.freeSpaceBytes : null;
                var state = required === null || available === null ? "unknown" : available >= required ? "estimate met" : "below estimate";
                if (estimateStatus) {
                  estimateStatus.textContent = state;
                  estimateStatus.className = "status-pill status-pill--" + (state === "estimate met" ? "success" : state === "below estimate" ? "warning" : "neutral");
                }
                if (estimateDetail) {
                  estimateDetail.textContent = "Estimated required: " + (required === null ? "unknown" : fmtBytes(required)) + " · Available: " + (available === null ? "unknown" : fmtBytes(available)) + ". DB-only estimate (DB file size + 20% margin); sidecars and disk usage changes are not included. The actual prod gate is authoritative.";
                }
              }
            }
          } catch (_) {}
          try {
            var sres = await fetch("/api/admin/host-maintenance/status");
            if (sres.ok) {
              var sdata = await sres.json();
              var pill = document.getElementById("host-storage-pill");
              var detail = document.getElementById("host-storage-detail");
              var wm = (sdata && sdata.watermark) || "unknown";
              var tone = wm === "ok" ? "success" : wm === "warn" ? "warning" : wm === "crit" ? "danger" : "neutral";
              var rootAvail = sdata && sdata.storage && sdata.storage.root ? sdata.storage.root.availBytes : null;
              if (pill) {
                pill.className = "status-pill status-pill--" + tone;
                pill.textContent = typeof rootAvail === "number" ? fmtBytes(rootAvail) + " free" : wm;
              }
              if (detail) {
                var dockerInfo = sdata && sdata.storage && sdata.storage.docker;
                var text = typeof rootAvail === "number" ? fmtBytes(rootAvail) + " free on /" : "free space unknown";
                if (dockerInfo && dockerInfo.images && typeof dockerInfo.images.reclaimableBytesApprox === "number") {
                  text += " · ~" + fmtBytes(dockerInfo.images.reclaimableBytesApprox) + " reclaimable images";
                }
                if (dockerInfo && dockerInfo.buildCache && typeof dockerInfo.buildCache.reclaimableBytesApprox === "number" && dockerInfo.buildCache.reclaimableBytesApprox > 0) {
                  text += " · ~" + fmtBytes(dockerInfo.buildCache.reclaimableBytesApprox) + " build cache";
                }
                if (wm === "warn" || wm === "crit") {
                  text += wm === "crit" ? " — cleanup recommended before next upgrade" : " — consider running cleanup";
                }
                detail.textContent = text;
              }
            }
          } catch (_) {}
        }
        setTimeout(hydrateDeferred, 0);
        async function hydrateProjects() {
          try {
            var res = await fetch("/api/projects/overview");
            if (!res.ok) return;
            var data = await res.json();
            var total = 0, indexed = 0, stale = 0;
            for (var k in data) {
              if (!Object.prototype.hasOwnProperty.call(data, k)) continue;
              var p = data[k] || {};
              if (p.disabled) continue;
              total++;
              var cg = p.codegraph;
              if (cg && cg.initialized) {
                indexed++;
                if (cg.index && cg.index.reindexRecommended) stale++;
              }
            }
            var missing = total - indexed;
            var label = "…", tone = "neutral";
            if (total === 0) { label = "No projects"; }
            else if (stale > 0) { label = indexed + " indexed · " + stale + " need reindex"; tone = "warning"; }
            else if (missing > 0) { label = indexed + " indexed · " + missing + " not indexed"; tone = "warning"; }
            else { label = indexed + " indexed"; tone = "success"; }
            var el = document.getElementById("project-codegraph-value");
            if (el) { el.textContent = label; el.className = "ai-runtime__value status-pill status-pill--" + tone; }
          } catch (_) {}
        }
        setTimeout(hydrateProjects, 0);
        var us = document.getElementById("upgrade-inline-progress");
        if (us && us.style.display !== "none") {
          connectUpgradeSSE();
        }
      `}</script>
    </div>
  );
};

export function DashboardPage(data: DashboardData) {
  return (
    <Layout title="Dashboard" currentPath="/">
      <DashboardContent data={data} />
    </Layout>
  );
}
