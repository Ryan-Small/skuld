# Process: Release

## Purpose

Defines the release ceremony — how a `beta/vX.Y.Z` branch is cut, worked through, promoted to `main`, and published as a tagged GitHub Release. Complements [Issue Lifecycle](./issue-lifecycle.md) and [Environments](./environments.md): the issue lifecycle defines how individual issues flow through the beta branch; environments define how branches map to deployment targets; this document defines the release ceremony itself.

## Versioning

Releases follow **Semantic Versioning** (`X.Y.Z`):

| Bump | Trigger |
|---|---|
| **Major** (`X`) | Breaking change to a consumer contract — removed/renamed public API, incompatible schema change, removed configuration key |
| **Minor** (`Y`) | Additive change — new feature, new optional configuration, new behavior that does not break existing consumers |
| **Patch** (`Z`) | Bug fix only — no behavior change beyond the fix; no new functionality |

The tech lead picks the bump based on the assembled release's content. If a release combines multiple change categories, the highest applicable bump wins (one breaking change in a release of new features = major).

**Naming convention.** All Git artifacts for a release carry the `v` prefix on the version number, for cross-artifact consistency: the branch is `beta/vX.Y.Z`, the milestone is `vX.Y.Z`, and the tag is `vX.Y.Z`. The `v` after `beta/` is intentionally redundant — one mental model maps unambiguously across all three artifacts, and workflows that bridge them (e.g., `release.yml`) don't need prefix munging.

**Build identifier.** The deployed artifact's version string is `vX.Y.Z+<short-sha>` — the release version plus SemVer build metadata identifying the exact commit running. This is the form exposed by `--version`, `/health`, `/version`, log headers, metric labels, and Docker image tags (alongside `:vX.Y.Z` and `:latest`).

- The `+` is SemVer's canonical build-metadata separator; build metadata does not affect version precedence (`v1.2.3+abc` and `v1.2.3+def` compare equal as releases).
- `<short-sha>` is the 7-character abbreviated commit SHA (`git rev-parse --short HEAD`). Projects with collision concerns at scale can use longer SHAs; the format remains `vX.Y.Z+<sha>` regardless of length.
- Stamping happens at build time in the CI pipeline; the implementation lives in the project's IaC, not in this document.

Rationale: tags point to a SHA, but that mapping lives only in Git. When you're looking at a running container, a log line, or a metric, the deployed-artifact version is the only thing in front of you. Embedding the SHA suffix removes the need to trust an external lookup to answer "what's running?" The Git artifacts (branch, milestone, tag) stay clean — they identify scope, not builds.

## Cutting a release

The tech lead decides when to cut a release — on-demand, not on a fixed cadence. Triggers include accumulated `Queued` work reaching a coherent scope, an urgent fix needing to ship (hotfix), or stakeholder readiness for a new feature set.

**Determine the version** first — per [Versioning](#versioning), pick the smallest bump that accommodates the highest change category in scope.

Then run the **`Cut Release`** workflow (`cut-release.yml`): Actions tab → Cut Release → Run workflow → enter the version (`vX.Y.Z`). It performs the mechanical steps:

1. Creates the `beta/vX.Y.Z` branch from `main`. Pushing it creates the version-stamped beta environment (see [Environments § Beta](./environments.md#beta)).
2. Creates the GitHub Milestone `vX.Y.Z` — matches the tag exactly, so cross-artifact lookup (e.g., `release.yml` matching the milestone to the release tag) is a direct string match.
3. Creates a **draft GitHub Release** `vX.Y.Z`. Its notes start sparse and are refreshed by `deploy-beta.yml` as issue PRs merge into the beta branch — the draft is a live "what's in `vX.Y.Z` so far" view throughout the cycle, editable at any time before it publishes.

All three creation steps are idempotent — each notices a pre-existing artifact and continues rather than failing. A partially-completed cut (e.g., branch created but draft-release creation hit a transient API error) can be retried by re-running the workflow with the same version.

One step stays manual: **tag candidate issues with the `vX.Y.Z` milestone.** That is a scope decision, not a mechanical one. Issues without an explicit target may be added later as scope settles.

**Milestone tagging is intentionally manual and load-bearing.** It is the tech lead's scope declaration — *which* issues are in this release. The downstream consequences split along that line: release **notes** track what *merged* into the beta branch regardless of milestone (factual record of merged PRs), while release **issue closing** acts only on the *milestone* (your declared scope). A PR that merges into the beta branch without its issue being scoped into the milestone shows in notes but does not auto-close its issue at release; manual milestone tagging overrides any `Closes #N` claim a PR might make. The milestone is the source of truth for what auto-closes.

The beta branch exists from this point until promoted to `main`. Issue branches merging into it pick up the version stamp automatically via the milestone.

## Working through the release

Issue branches merge into `beta/vX.Y.Z` as their PRs are reviewed and approved (per [Issue Lifecycle § Stage 3](./issue-lifecycle.md#stage-3--implementation)). Each merge updates the beta environment and refreshes the draft Release's notes.

Stakeholders perform UAT against the beta environment as the release approaches readiness. Findings during UAT are pre-release defects (see [Issue Lifecycle § Defect handling](./issue-lifecycle.md#defect-handling-pre-release-vs-post-release)) — they return the originating issue to active work rather than spawning new bug tickets. The issue is still open (it does not close until release), so its Project `Status` simply moves back.

The release is ready to promote when:

- All milestone issues are `Merged`.
- UAT outcomes are recorded against the beta environment.
- Smoke checks (if configured per [Environments § Beta](./environments.md#beta)) pass on the latest beta deploy.

## Promoting to main

The tech lead opens a PR titled `Release vX.Y.Z` from `beta/vX.Y.Z` to `main`, filled out with the release PR template ([`PULL_REQUEST_TEMPLATE/release-pr.md`](../../.github/PULL_REQUEST_TEMPLATE/release-pr.md)). The release PR is the deploy-approval artifact — it captures release scope, UAT outcome, aggregated breaking changes, risk assessment, and smoke-check status; see the template for the field structure.

A CODEOWNER reviews and approves the PR. Per [Environments § Prod](./environments.md#prod), this review event *is* the production deploy approval; there is no separate post-merge gate.

The PR merges via squash to `main` (linear history is enforced by branch protection). Production deploy follows automatically.

## Publication

Publication is a two-workflow chain that fires after the `beta/v* → main` merge:

1. **`deploy-prod.yml`** runs on push to `main`. It deploys to production via the consumer-supplied IaC (the template ships a placeholder step; replace with your invocation — terraform, kubectl, aws-cli, serverless, etc.).
2. **`release.yml`** runs on `Prod Deploy` workflow success. It looks up the PR for the merged commit; when the source branch was `beta/v*`, it:
   - **Publishes the draft GitHub Release** for `vX.Y.Z` — the draft created at cut and kept current through the cycle, flipped from draft to published with its tag pointed at the merge commit. Its notes are preserved as-is, not regenerated. If no draft exists (release cut without `cut-release.yml`), it creates the Release fresh with auto-generated notes.
   - **Closes the matching milestone** (`vX.Y.Z`).
   - **Closes the milestone's issues** (see [Closing the release](#closing-the-release)). The release tag, the milestone closure, and each issue's link to the milestone together carry the traceability — no extra "Released in vX.Y.Z" comment is added.

   For non-release commits (direct main push, hotfix from another branch type), `release.yml` no-ops with a notice.

This chain enforces the methodology's definition of `Released` — *merged to `main` AND deployed to production* (see [Issue Lifecycle § State machine](./issue-lifecycle.md#state-machine)). A failed deploy leaves the milestone open and the Release unpublished; retry the deploy via `workflow_dispatch` on `deploy-prod.yml`, and on success the chain resumes. `release.yml` is idempotent — if a *published* Release for the tag already exists, it skips with a notice rather than failing.

Release notes can be curated **before** publication — the draft Release is editable throughout the beta cycle, so polishing happens continuously with no rushed pre-publish window. Post-publish edits remain possible too; GitHub preserves the edit history on the Release for audit.

The published release is the design output of record for `vX.Y.Z`. The tag and Release together form the durable, externally-citable artifact; the release PR itself becomes part of the audit trail.

## Release notes

Notes are built by `scripts/release-notes.sh`, invoked from three workflows (`cut-release.yml` for the initial draft, `deploy-beta.yml` on every beta push, `release.yml`'s fallback when no draft exists). The script discovers PRs via GitHub's `POST /releases/generate-notes` API, resolves each PR's linked issue from a `Closes #N` keyword in the PR body, and categorizes by the issue's labels (PR labels are used only when a PR has no linked issue — the Dependabot exception).

**Structure:**

```
**Build:** `vX.Y.Z+<short-sha>`
**Milestone:** [vX.Y.Z](.../milestone/N)

## ✨ Features
* <issue-title> ([#N](...), [PR #M](...))
...

## 🐛 Fixes
* ...

## 🔧 Internal
* ...

## 📦 Dependencies
* ...

**Full Changelog:** vX.Y.(Z-1)...vX.Y.Z
```

Sections with no entries are omitted entirely.

**Categorization** is driven by the curated label set on the issue (see [Issue Lifecycle § Labels](./issue-lifecycle.md#labels)). Precedence is first-match-wins:

| Label | Section |
|---|---|
| `bug` | 🐛 Fixes |
| `dependencies` | 📦 Dependencies |
| `chore` | 🔧 Internal |
| `feature` *or* no label | ✨ Features |

Each entry uses the linked **issue's** title (the durable, refinement-curated name) rather than the PR title. The PR # is included as the implementation traceability link. PRs without a linked issue (Dependabot is the documented methodology exception) fall back to the PR's own title and labels.

**Curating before publishing.** The draft is editable at any point in the cycle. If a release note needs a stakeholder-facing rewording, edit the draft directly — `deploy-beta.yml`'s refresh will overwrite the body on the next beta push, so do final polishing after the last merge to beta.

## Closing the release

`release.yml` runs automatically when the production deploy succeeds (see [Publication](#publication)). It publishes the GitHub Release, closes the milestone, and **closes every open issue in the milestone** — all repository-owned actions the workflow's built-in token can perform. No per-issue comment is posted; the tag, milestone, and each issue's own milestone link are the traceability path.

Two steps remain, run locally by the tech lead:

1. **Sweep Project `Status` → `Released`.** Run `./scripts/close-release.sh vX.Y.Z` from a clone of the repo. It sets the `Status` field of the milestone's issues to `Released`. This is local rather than part of `release.yml` because GitHub Projects v2 are account-owned — a workflow's built-in `GITHUB_TOKEN` cannot write them, whereas your authenticated `gh` session can. Requires `gh` with the `project` scope: `gh auth refresh -s project,read:project --hostname github.com`.
2. **Delete the beta branch** (`beta/vX.Y.Z`). Its beta environment is torn down per [Environments § Beta](./environments.md#beta).

If the workflow logs a warning that no open milestone matched the tag, close the milestone manually in the GitHub UI — usually a sign the milestone was misnamed or already closed.

**Why issues close at release, not at beta merge.** An issue's PR merges into a `beta/v*` branch, not the default branch — so GitHub's `Closes #N` auto-close (which only fires on default-branch merges) does not apply. That is deliberate: an issue whose code is in beta but not yet shipped is not done — it stays open through UAT and closes only when the release reaches production. `release.yml` performs that close.

## Hotfixes

Hotfixes follow the same convention — a `beta/vX.Y.Z` branch with a patch-bump version (e.g., `beta/v1.2.4` when `v1.2.3` is the current production version). The runbook above applies in full; the differences are operational, not structural:

- **Scope is typically one or two issues** — a single critical fix, possibly with a tightly-scoped accompanying change.
- **UAT may be abbreviated** — smoke-check pass on beta plus targeted stakeholder verification of the specific fix, rather than full regression UAT.
- **Cadence is faster** — the hotfix may go from cut to published in hours rather than the usual release cycle; the ceremony (PR, review, tag, GitHub Release) is unchanged.

Hotfixes are always cut from `main`, never from another open beta branch.

## Parallel releases

Multiple `beta/vX.Y.Z` branches may be open at once (see [Environments § Beta](./environments.md#beta)). Coordination notes:

- **Promote in version order.** The older release merges to `main` first. If `beta/v1.2.0` and `beta/v1.3.0` are both open, `v1.2.0` merges first; `v1.3.0` then rebases on the updated `main` before its own promotion.
- **Each issue belongs to exactly one milestone.** If a fix is needed in both releases, cherry-pick rather than dual-milestoning.
- **Hotfixes interrupt feature releases.** A hotfix cut from `main` while a feature `beta/*` is open promotes immediately; the feature branch rebases on the updated `main` afterward.

## Audit trail

| Audit concern | Evidence |
|---|---|
| Review evidence | Release PR review on `beta/* → main` (deploy approval); UAT outcomes recorded against the beta environment |
| Design outputs | Published GitHub Release at `vX.Y.Z` with curated notes; merged release PR as source-of-truth artifact |
| Control of nonconforming outputs | Post-release defects filed as bug tickets only after publication; pre-release defects return original issues to active work |
| Control of documented information | Milestone closure marks the release scope as complete; the tag and GitHub Release are immutable artifacts; the deployed-artifact version stamp (`vX.Y.Z+<sha>`) provides forensic traceability from runtime back to source commit |

## Open questions / future work

- **Rollback procedure.** Out of scope for the initial runbook; warrants its own document once the production deploy pipeline matures.
