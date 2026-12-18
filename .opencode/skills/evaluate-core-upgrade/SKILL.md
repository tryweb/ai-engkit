---
name: evaluate-core-upgrade
description: Evaluate important AI-ENGKIT dependency upgrades, plan isolated dev validation, and assess required integration changes before an approved upgrade.
---

# Evaluate Core Dependency Upgrades

Use for impact assessments of important AI-ENGKIT dependencies such as OpenCode,
OpenChamber, lean-ctx, and their integrations. This skill separates research,
dev validation, and implementation; it does not itself authorize an upgrade.
Scale the work to the actual change and affected deployment paths.

## Scope and authorization

- Identify the requested packages, target versions, branch, and whether the user
  requested analysis only, dev testing, or implementation. An explicit request
  for implementation includes the testing needed for that implementation.
- Analysis alone does not authorize changing pins, building or starting
  containers, modifying a shared dev environment, committing, or releasing.
  Ask before moving to dev validation or implementation if not already authorized.
- Before a state-changing test, identify the environment, image tag, project
  name, ports, mounts, persistent volumes, and cleanup plan. Use an isolated
  environment and test data; do not overwrite a running service, shared image,
  user configuration, or persistent data. Docker socket access controls the
  host daemon. If isolation cannot be established, stop and report the blocker.
- Never infer authorization to commit, publish, deploy, or remove existing
  resources. Follow repository and user instructions for those operations.

## 1. Establish the baseline and research upstream

1. Record the branch, working-tree state, current pins, actual installed versions
   when relevant, proposed versions, and any discrepancy between them. Identify
   dependent or derived pins; don't assume similarly named pins are interchangeable.
2. Check official release notes for the entire range from the current version to
   the target, relevant migration notes, compatibility requirements, and security
   advisories. Cite links and retrieval date; distinguish upstream claims from
   measured results and identify missing or unavailable information.
3. Inspect repository guidance, version-management scripts, integration code,
   existing tests, and relevant `docs/knowledge/` entries. For unfamiliar issues,
   recall prior knowledge before debugging. Use the project's source and effective
   configuration, not release notes alone, to establish what is actually used.

## 2. Assess AI-ENGKIT impact

For each relevant upstream change, record the impacted path or component,
why it matters, risk, evidence, and a targeted validation. Separate direct
effects from possible interactions or speculative benefits. Include, as relevant:

- Image build, version pins, distribution, platform, and dependency pairing.
- OpenCode server, CLI, API and plugin compatibility; events, session lifecycle,
  agent delegation, model routing, compaction, and permission inheritance.
- OpenChamber integration versus upstream OpenCode Desktop/Web: do not treat
  changes to one interface as changes to the other.
- MCP tools and skills, trust boundaries, configuration and persisted data.
- lean-ctx routing policy, path jail, shell security, memory, and output
  correctness; preserve the repository's fail-closed routing decision.
- Startup, authentication, networking, runtime resources, rollback, and
  existing integration tests when affected.

Choose tests based on the changes and deployed paths, not a fixed blanket suite.
Distinguish mandatory upgrade gates from optional feature exploration.

## 3. Plan and perform dev validation

Before tests, provide the target versions, isolation approach, exact test
scenarios and expected results, prerequisite access, rollback/cleanup, and
possible shared-resource impact. If the user has not authorized dev testing,
stop here and request approval.

For a core dependency, **an upgrade-ready verdict requires successful relevant
dev validation**, not just static analysis. If validation cannot run or a
required gate is unverified, report `Pending validation` or `Blocked`, with
the reason; never call the upgrade compatible.

Use an isolated image and environment with explicit candidate versions; leave
repository pins and the current dev stack untouched during evaluation. Record
commands, actual versions, test environment, exit codes, observed behavior,
and test artifacts or links. Test the affected integration end to end and the
repository's applicable build and regression gates. For Docker Compose services,
verify the mapped port and connectivity before testing; a sibling container
may require the Docker bridge gateway rather than localhost.

Investigate failures against existing project knowledge first. Distinguish an
upstream regression, AI-ENGKIT integration defect, environment problem, and
unknown cause; do not assert a cause without evidence. Clean up only resources
created for the evaluation and only when authorized.

## 4. Decision and development assessment

Give one verdict with supporting evidence:

- **Ready to upgrade**: all applicable required gates passed; no required
  integration changes identified.
- **Changes required**: describe each defect, affected files or components,
  proposed fix, acceptance tests, dependencies, and residual risk.
- **Defer/blocked**: identify the blocker and concrete unblock condition.
- **Pending validation**: identify each unrun or inconclusive required gate.

Keep optional improvements separate from changes required for compatibility.
State rollback steps and risks, and make clear whether the recommendation
applies only to the tested environment.

## 5. Implement only when authorized

Present the proposed scope and obtain approval unless the original request
already authorized the upgrade and necessary integration fixes. After approval,
apply only the agreed changes, preserving unrelated work. Follow `check-updates`
for applicable pin, build, test, and release-line procedures, but retain this
skill's isolation and authorization gates; never let the handoff expand the
approved package or deployment scope.

Run the applicable build and targeted plus regression tests against the final
candidate, not just the earlier evaluation image. Reconcile documentation or
project knowledge when warranted. Report changed files, tested versions,
results and remaining limitations. Do not commit or release without the
authorization required by repository guidance and the user's request.

## Report template

- **Baseline and target:** package, current pin / observed version, candidate,
  branch, date, source links, and relevant dependent pins.
- **Impact:** upstream change → AI-ENGKIT integration → risk → evidence.
- **Validation:** environment and isolation, scenario, expected versus observed
  result, pass/fail/not run, command or artifact, and limitations.
- **Verdict:** one of the four states above; rationale and remaining risks.
- **Development:** required changes and acceptance criteria; optional follow-ups
  separately; rollback and next decision needed.
