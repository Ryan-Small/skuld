# Project Template — Spec-Driven Development with audit discipline

A GitHub project template embodying a methodology for stakeholder-readable Spec-Driven Development with audit-friendly documentation discipline, a refined issue lifecycle, and first-person-attestation PR reviews.

## What's in this template

- `.github/` — issue templates, PR templates (issue + release), discussion template, CODEOWNERS, Dependabot config, and the release/deploy workflows (`cut-release`, `deploy-prod`, `deploy-beta`, `deploy-alpha`, `release`)
- `docs/README.md` — methodology framing (specs, features, plans, rationale conventions)
- `docs/process/issue-lifecycle.md` — full workflow definition (states, branching, approval mechanism, audit trail, skill responsibilities, Project field semantics)
- `docs/process/environments.md` — branch-to-environment mapping (prod, beta, alpha)
- `docs/process/release.md` — release ceremony (versioning, cutting, promoting, publishing, closing)
- `scripts/setup.sh` — bootstrap script (run once after cloning; see below). Template-only — excluded from spawned repos.
- `scripts/close-release.sh` — run at each release close to sweep the milestone's issues to Project `Status: Released` (see `docs/process/release.md`). Ships with spawned repos.
- `scripts/release-notes.sh` — builds categorized release notes from labels (invoked by `cut-release`, `deploy-beta`, and `release` workflows; see `docs/process/release.md` § Release notes). Ships with spawned repos.
- `scripts/rehearse.sh` — end-to-end rehearsal that spins up a throwaway repo and exercises the full release pipeline; the template's own regression test. Template-only — excluded from spawned repos.

## Using this template

This repo is a [GitHub Template Repository](https://docs.github.com/en/repositories/creating-and-managing-repositories/creating-a-repository-from-a-template). Use the green **"Use this template"** button on the GitHub UI, or run:

```bash
gh repo create my-new-project --template Ryan-Small/skuld --private --clone
cd my-new-project
```

Visibility (`--private` or `--public`) is chosen at this step — GitHub creates the repo with the template's files as a single "Initial commit from template."

1. Run the configuration script:

   ```bash
   ./scripts/setup.sh
   ```

   With a confirmation before each step, the script will:
   1. Customize template placeholders (substitute the `CODEOWNERS` @-handle, rewrite `README.md` to a project skeleton).
   2. Remove the template-only scripts (`scripts/setup.sh` and `scripts/rehearse.sh`). `scripts/close-release.sh` stays — it's used at every release close.
   3. Commit steps 1+2 and **direct-push** `chore: configure from template` to `main`. This happens *before* branch protection, so the bootstrap commit lands without needing a PR + self-approval (which a single-CODEOWNER spawning can't merge).
   4. Reset labels to the curated content-classification set (`bug`, `feature`, `chore`, `dependencies` — drives release-notes categorization). Workflow-state metadata still lives on Project fields; labels are reserved for content classification only.
   5. Configure branch protection on `main` (require CODEOWNERS review, linear history, no force-push, signed commits). From this point on, all changes go through PR + CODEOWNER review.
   6. Create a GitHub Project with four single-select fields — `Status`, `Block reason`, `Priority`, `Complexity` — linked to the new repo. See [`docs/process/issue-lifecycle.md`](docs/process/issue-lifecycle.md#project-fields) for what each field means.
   7. Create `prod` and `beta` GitHub Environments with branch-deploy policies (`main` → `prod`, `beta/*` → `beta`). See [`docs/process/environments.md`](docs/process/environments.md#github-environment-objects-vs-deployed-instances) for the policy-holder model.
   8. Enable Discussions on the repo (activates the shipped Ideas template at `.github/DISCUSSION_TEMPLATE/ideas.yml`).

2. After the script finishes, enable three Project workflows in the UI (Project → **Workflows** tab — not yet API-configurable):
   - **Auto-add to project** — adds new issues to the board. The filter has two knobs:
     - **Repo chip** (small button at the left of the filter row): set to this repo by name. It defaults to a different repo you own, *not* the just-created one.
     - **Keyword query**: **replace** with `is:issue is:open` (drop the shipped `,pr` and any `label:bug`). PRs are not Project items in this methodology; the issue's `Status` field tracks the work.
   - **Item added to project** — sets the new item's Status to `Backlog`. **Configure the action: Set Status → Backlog.** Auto-add itself does not set field values; this companion workflow is what realizes the state machine's `Backlog` entry state.
   - **Auto-archive items** — archives closed items unchanged for ≥2 weeks (GitHub's default filter `is:issue is:closed updated:<@today-2w`; enable as-is). In this methodology, closure happens at release, so closed items are the released ones.

   `Pull request merged` is intentionally **not** enabled: GitHub's workflow targets the PR card rather than the linked issue, and we want Status transitions on the issue. `In Progress → Merged` is a manual one-click step at PR merge (see [`docs/process/issue-lifecycle.md`](docs/process/issue-lifecycle.md#project-workflows)).

   See [`docs/process/issue-lifecycle.md`](docs/process/issue-lifecycle.md#project-workflows) for why these three, and not the others, plus configuration notes (filter, action setup, why PRs aren't Project items).

   Then edit `README.md` to add a project description (the title is already templated by Step 1). If your project uses a package manager (npm, pip, cargo, gomod, etc.), uncomment the matching ecosystem block in [`.github/dependabot.yml`](.github/dependabot.yml) so Dependabot opens labeled PRs that surface under 📦 Dependencies in release notes.

## Requirements

- [GitHub CLI](https://cli.github.com) (`gh`), authenticated via `gh auth login`.
- Git.
- Bash (works on macOS's default 3.2 and on Linux 4+).
- A commit-signing key (GPG or SSH) configured for `git`. The script enables `required_signatures` on the `main` branch protection rule, so post-setup commits must be signed. See [GitHub's signed-commit verification guide](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification). If you don't want signed commits, disable `required_signatures` in the branch-protection settings after setup.

For the **Project** step, `gh` needs the `project` and `read:project` scopes. If they aren't present, the script skips Project setup with a hint:

```bash
gh auth refresh -s project,read:project --hostname github.com
```

For the **Environments** step, branch-deploy policies require **GitHub Pro** on private repos. Without it, the script still creates the `prod` and `beta` environment objects but skips the branch-policy rules.

## The methodology in brief

See `docs/README.md` for the full conventions. Core ideas:

- **Specs** capture design intent and rationale per capability; they're permanent and evolve under change control with status fields and changelogs.
- **Gherkin feature files** are executable acceptance criteria, referenced from specs (specs don't duplicate scenarios as prose).
- **Plans** are version-named delivery commitments that freeze as historical record at release.
- **Issue lifecycle** routes every issue through Refining → Queued → In Progress → Merged → Released with discrete `/approve` audit events. See [`docs/process/issue-lifecycle.md`](docs/process/issue-lifecycle.md).
- **PR review** uses first-person attestations rather than checkbox theater. The default template is the issue-PR ([`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md)); the release-PR template is at [`.github/PULL_REQUEST_TEMPLATE/release-pr.md`](.github/PULL_REQUEST_TEMPLATE/release-pr.md) and is picked via `?template=release-pr.md` on the PR-create URL.
- **Workflow metadata** (Status, Block reason, Priority, Complexity) lives on GitHub Project fields, not labels or issue body. Pull-based developer pickup via self-assignment from a saved queue view.
