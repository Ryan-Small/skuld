#!/usr/bin/env bash
# scripts/rehearse.sh — End-to-end rehearsal of the release pipeline.
#
# Spins up a fresh repo from this template's local state, drives a complete
# release cycle with placeholder deploys, verifies the pipeline at every
# checkpoint, and cleans up. Designed as a regression test for the template
# itself: run it before/after non-trivial changes and confirm green.
#
# Usage:
#   ./scripts/rehearse.sh --name <test-repo-name> [--version vX.Y.Z]
#                         [--keep] [--keep-on-failure]
#
# Defaults:
#   --version  v0.1.0
#
# What it tests:
#   Phase 1     setup.sh end-to-end (repo, labels, branch protection, Project,
#               environments, Discussions)
#   Phase 2     cut-release.yml (branch + milestone + draft Release)
#   Phase 3     issue PR → deploy-alpha → manual sidebar link → merge →
#               deploy-beta → draft notes refresh → Status: Merged
#   Free play   operator-driven experimentation — more issues, PRs, note edits
#               (skipped under --no-pause)
#   Phase 4     release PR → deploy-prod → release.yml (publish + close milestone
#               + close milestone issues)
#   Phase 5     close-release.sh (Project Status sweep to Released)
#
# What it can't test (no API surface): the three Project workflows
# (auto-add, item-added-to-project, auto-archive). The script verifies
# their *outcomes* and warns when they didn't fire; enabling them is
# a manual UI step.
#
# Requires `gh`, authenticated, with `repo`, `delete_repo`, `project`,
# `read:project`, and `workflow` scopes (the same surface setup.sh needs,
# plus delete_repo for cleanup).

set -euo pipefail

# ----- Configuration -----
NAME=""
VERSION="v0.1.0"
KEEP=false
KEEP_ON_FAILURE=false
NO_PAUSE=false
STATUS="fail"          # flipped to "pass" at the end of a successful run
TEST_DIR=""
PROJECT_NUM=""
REPO_CREATED=false
WARN_COUNT=0           # incremented by warn(); shown in the final summary

# ----- Helpers -----
red()     { printf "\033[31m%s\033[0m\n" "$*"; }
green()   { printf "\033[32m%s\033[0m\n" "$*"; }
yellow()  { printf "\033[33m%s\033[0m\n" "$*"; }
cyan()    { printf "\033[36m%s\033[0m\n" "$*"; }
phase()   { echo ""; green "═══ $* ═══"; }
ok()      { green "  ✓ $*"; }
warn()    { yellow "  ⚠ $*"; WARN_COUNT=$((WARN_COUNT + 1)); }
narrate() { cyan "  ┃ $*"; }   # explanatory; visually distinct from ok/warn/error
die()     { red "ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
scripts/rehearse.sh — End-to-end rehearsal of the release pipeline.

Usage:
  ./scripts/rehearse.sh --name <test-repo-name> [--version vX.Y.Z]
                        [--keep] [--keep-on-failure]

  --name              required; name of the throwaway test repo
  --version           release version to cut (default: v0.1.0)
  --keep              skip cleanup on success (inspect the test repo afterward)
  --keep-on-failure   skip cleanup on failure (inspect what broke)
  --no-pause, -n      skip all manual-action pauses (workflow-enable, milestone-tag,
                      sidebar-link, free play); useful for scripted regression runs
EOF
  exit 0
}

cleanup() {
  local exit_code=$?
  if [[ "$KEEP" == "true" && "$STATUS" == "pass" ]] \
     || [[ "$KEEP_ON_FAILURE" == "true" && "$STATUS" == "fail" ]]; then
    echo ""
    yellow "Skipping cleanup (--keep/--keep-on-failure)."
    [[ -n "$TEST_DIR" ]] && yellow "  Test dir: $TEST_DIR"
    [[ "$REPO_CREATED" == "true" ]] && yellow "  Repo:     $OWNER/$NAME"
    [[ -n "$PROJECT_NUM" ]] && yellow "  Project:  #$PROJECT_NUM"
    exit "$exit_code"
  fi
  echo ""
  yellow "Cleanup…"
  if [[ -n "$PROJECT_NUM" ]]; then
    gh project delete "$PROJECT_NUM" --owner "$OWNER" >/dev/null 2>&1 \
      && ok "Project #$PROJECT_NUM deleted" \
      || warn "Project delete failed (manual: gh project delete $PROJECT_NUM --owner $OWNER)"
  fi
  if [[ "$REPO_CREATED" == "true" ]]; then
    gh repo delete "$OWNER/$NAME" --yes >/dev/null 2>&1 \
      && ok "Repo $OWNER/$NAME deleted" \
      || warn "Repo delete failed (manual: gh repo delete $OWNER/$NAME --yes)"
  fi
  if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
    cd "$HOME" 2>/dev/null || cd /
    rm -rf "$TEST_DIR" && ok "Test dir removed"
  fi
  exit "$exit_code"
}
trap cleanup EXIT

# wait_for_workflow <workflow-name> [initial-delay-sec] [expected-sha]
#
# Polls until a run of the named workflow appears, then watches it to
# completion. When expected-sha is given, only matches runs with that head_sha
# — necessary on a busy repo where the latest run may be a stale one.
wait_for_workflow() {
  local workflow="$1"
  local initial_delay="${2:-10}"
  local expected_sha="${3:-}"
  yellow "  → waiting for $workflow (${initial_delay}s initial)…"
  sleep "$initial_delay"
  local run_id=""
  local i
  for i in $(seq 1 40); do
    if [[ -n "$expected_sha" ]]; then
      run_id=$(gh run list --repo "$OWNER/$NAME" --workflow="$workflow" --limit 10 \
        --json databaseId,headSha \
        --jq ".[] | select(.headSha == \"$expected_sha\") | .databaseId" 2>/dev/null | head -1)
    else
      run_id=$(gh run list --repo "$OWNER/$NAME" --workflow="$workflow" --limit 1 \
        --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)
    fi
    [[ -n "$run_id" ]] && break
    sleep 3
  done
  [[ -n "$run_id" ]] || die "No $workflow run appeared within timeout"
  if ! gh run watch "$run_id" --repo "$OWNER/$NAME" --exit-status >/dev/null 2>&1; then
    red "  ✗ $workflow failed (run #$run_id)"
    yellow "    Logs: gh run view $run_id --repo $OWNER/$NAME --log-failed"
    die "$workflow failed"
  fi
  ok "$workflow ran"
}

# ----- Parse flags -----
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)              NAME="$2"; shift 2 ;;
    --version)           VERSION="$2"; shift 2 ;;
    --keep)              KEEP=true; shift ;;
    --keep-on-failure)   KEEP_ON_FAILURE=true; shift ;;
    --no-pause|-n)       NO_PAUSE=true; shift ;;
    -h|--help)           usage ;;
    *)                   die "Unknown flag: $1 (try --help)" ;;
  esac
done

[[ -n "$NAME" ]] || die "Missing --name (try --help)"
[[ "$NAME" =~ ^[a-zA-Z0-9._-]+$ ]] \
  || die "Invalid --name '$NAME' (allowed: a-z A-Z 0-9 . _ -)"
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die "Invalid --version '$VERSION' (must be vX.Y.Z)"

# ----- Preflight -----
command -v gh >/dev/null 2>&1 || die "gh CLI is required. Install: https://cli.github.com"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated. Run: gh auth login"
gh project list --owner "@me" --limit 1 >/dev/null 2>&1 \
  || die "gh missing project scopes. Run: gh auth refresh -s project,read:project --hostname github.com"

OWNER=$(gh api user --jq .login 2>/dev/null) || die "Could not resolve GitHub user"
TEMPLATE_DIR=$(git rev-parse --show-toplevel 2>/dev/null) \
  || die "Must be run from within the template repo (git rev-parse failed)"
TEST_DIR="$HOME/workspace/$NAME"

[[ -d "$TEST_DIR" ]] && die "Test directory already exists: $TEST_DIR"
gh repo view "$OWNER/$NAME" >/dev/null 2>&1 \
  && die "Repo $OWNER/$NAME already exists on GitHub"

echo ""
yellow "Rehearsing the release pipeline."
echo "  Template:   $TEMPLATE_DIR"
echo "  Test repo:  $OWNER/$NAME"
echo "  Test dir:   $TEST_DIR"
echo "  Version:    $VERSION"
echo ""
cyan "What this rehearsal does:"
narrate "  Phase 1     setup.sh end-to-end on a throwaway repo"
narrate "  Phase 2     cut-release.yml (branch + milestone + draft Release)"
narrate "  Phase 3     one issue → PR → alpha → sidebar link → merge → beta → Status: Merged"
narrate "  Free play   your turn — add more issues/PRs, edit draft notes"
[[ "$NO_PAUSE" == "true" ]] \
  && narrate "              (skipped under --no-pause)"
narrate "  Phase 4     promote beta → main; Prod Deploy and Release run"
narrate "  Phase 5     close-release.sh (Project Status sweep to Released)"
echo ""

# ════════════════════════════════════════════════════════════════════════════
# Phase 1 — Spin up the test repo
# ════════════════════════════════════════════════════════════════════════════
phase "Phase 1: Spin up test repo"
narrate "Mirrors GitHub's 'Use this template' flow against the LOCAL template state:"
narrate "creates a fresh-history copy of the local template, creates the new repo"
narrate "on GitHub, pushes the single 'Initial commit from template', then runs"
narrate "setup.sh on the clone. Verifies labels, branch protection, the Project,"
narrate "the environments, and setup.sh's customization + self-deletion steps."
narrate "Doc: README.md § Using this template"

# Mirror 'Use this template' from local state. (gh repo create --template
# Ryan-Small/skuld would test the LIVE remote template, not local changes
# — bad for a regression test running pre-push.)
mkdir -p "$TEST_DIR"
cp -R "$TEMPLATE_DIR/." "$TEST_DIR/"
cd "$TEST_DIR"
rm -rf .git
git init -b main >/dev/null
git add . >/dev/null
git commit -m "Initial commit from template" --quiet
gh repo create "$OWNER/$NAME" --private --source . --push --remote origin >/dev/null
REPO_CREATED=true
ok "Repo $OWNER/$NAME created from local template (mirrors 'Use this template')"

./scripts/setup.sh --yes >/dev/null 2>&1 || die "setup.sh failed"
ok "setup.sh ran (customize + self-delete + direct-push, then labels/BP/Project/envs/discussions)"

# Sync local main with the configure-from-template commit setup.sh just pushed.
git fetch origin >/dev/null 2>&1
git reset --hard origin/main --quiet

# Relax main protection so we can self-merge the release PR later in the rehearsal.
gh api -X DELETE "repos/$OWNER/$NAME/branches/main/protection/enforce_admins" >/dev/null \
  || die "Could not disable enforce_admins"
ok "enforce_admins disabled on main (admin can self-merge for the rehearsal)"

# Find the Project setup.sh created (named after the repo).
PROJECT_NUM=$(gh project list --owner "$OWNER" --format json \
  --jq ".projects[] | select(.title==\"$NAME\") | .number" 2>/dev/null | head -1)
[[ -n "$PROJECT_NUM" ]] || die "Project '$NAME' not found after setup"
ok "Project #$PROJECT_NUM created"

# Environments exist?
gh api "repos/$OWNER/$NAME/environments" --jq '.environments[] | .name' 2>/dev/null \
  | grep -q '^prod$' || warn "prod environment missing"
gh api "repos/$OWNER/$NAME/environments" --jq '.environments[] | .name' 2>/dev/null \
  | grep -q '^beta$' || warn "beta environment missing"
ok "Environments present"

# Pause for the manual UI step that has no API surface — enabling the three
# Project workflows. Auto-add only fires on issue *creation*, so the workflows
# must be enabled before Phase 3 runs.
# Project URL path differs by owner type: /users/<login> vs /orgs/<login>.
OWNER_TYPE=$(gh api "users/$OWNER" --jq .type 2>/dev/null || echo "User")
[[ "$OWNER_TYPE" == "Organization" ]] && URL_BASE="orgs" || URL_BASE="users"
PROJECT_URL="https://github.com/$URL_BASE/$OWNER/projects/$PROJECT_NUM"
echo ""
yellow "═══ Manual step required ═══"
yellow "Enable three Project workflows (no API surface — UI only)."
echo ""
echo "  Project: $PROJECT_URL/workflows"
echo ""
echo "  Toggle on (and configure each one's action where applicable):"
echo "    • Auto-add to project       — the filter has TWO knobs:"
echo "        a. Repo chip            — set to '$NAME' (defaults to a different repo)"
echo "        b. Keyword query        — REPLACE with 'is:issue is:open'"
echo "                                  (drop the shipped ',pr' and any 'label:bug')"
echo "    • Item added to project     — sets the new item's Status to Backlog"
echo "        ⚠ Configure the action: Set Status → Backlog (Auto-add itself does not"
echo "          set field values; this companion workflow does)."
echo "    • Auto-archive items        — enable as-is (default: closed items ≥2 weeks)"
echo ""
echo "  Leave 'Pull request merged' disabled — it targets the PR card, not the linked"
echo "  issue, so it can't serve our 'In Progress → Merged' transition. That transition"
echo "  is a manual one-click in the issue's sidebar Status dropdown at PR merge time."
echo ""
if [[ "$NO_PAUSE" == "true" ]]; then
  yellow "  --no-pause: continuing without confirmation."
  yellow "  Workflow-outcome checks below will warn (not fail) if a workflow didn't fire."
else
  read -r -p "  Press Enter when the workflows are enabled (Ctrl-C to abort)…" _
fi

# ════════════════════════════════════════════════════════════════════════════
# Phase 2 — Cut a release
# ════════════════════════════════════════════════════════════════════════════
phase "Phase 2: Cut release ($VERSION)"
narrate "Opens the release for business: creates the beta branch, the milestone"
narrate "(scope record), and the draft GitHub Release (notes accumulate here)."
narrate "Doc: docs/process/release.md § Cutting a release"

gh workflow run "Cut Release" --repo "$OWNER/$NAME" -f version="$VERSION" >/dev/null
wait_for_workflow "Cut Release"

gh api "repos/$OWNER/$NAME/git/ref/heads/beta/$VERSION" >/dev/null 2>&1 \
  || die "beta/$VERSION branch not created"
ok "beta/$VERSION branch created"

MS_NUM=$(gh api "repos/$OWNER/$NAME/milestones?state=all" \
  --jq ".[] | select(.title==\"$VERSION\") | .number" 2>/dev/null)
[[ -n "$MS_NUM" ]] || die "Milestone $VERSION not created"
ok "Milestone $VERSION created (#$MS_NUM)"

IS_DRAFT=$(gh release view "$VERSION" --repo "$OWNER/$NAME" --json isDraft \
  --jq .isDraft 2>/dev/null || true)
[[ "$IS_DRAFT" == "true" ]] || die "Draft Release $VERSION not created"
ok "Draft Release $VERSION created"

# Idempotency probe: re-run Cut Release with the same version. The 2026-05-25
# fix made every creation step in cut-release.yml notice-and-continue when its
# artifact already exists, so a partially-failed cut can be retried cleanly.
# Verify here: a second run with the same version succeeds and leaves all
# three artifacts intact (branch, milestone, draft release).
gh workflow run "Cut Release" --repo "$OWNER/$NAME" -f version="$VERSION" >/dev/null
wait_for_workflow "Cut Release" 5
gh api "repos/$OWNER/$NAME/git/ref/heads/beta/$VERSION" >/dev/null 2>&1 \
  || die "Idempotency probe: beta/$VERSION branch missing after re-run"
gh api "repos/$OWNER/$NAME/milestones?state=all" \
  --jq ".[] | select(.title==\"$VERSION\")" 2>/dev/null | grep -q . \
  || die "Idempotency probe: milestone $VERSION missing after re-run"
IS_DRAFT2=$(gh release view "$VERSION" --repo "$OWNER/$NAME" --json isDraft \
  --jq .isDraft 2>/dev/null || true)
[[ "$IS_DRAFT2" == "true" ]] || die "Idempotency probe: draft Release $VERSION not preserved after re-run"
ok "Cut Release idempotency verified (re-run preserved all three artifacts)"

# ════════════════════════════════════════════════════════════════════════════
# Phase 3 — Issue + PR cycle
# ════════════════════════════════════════════════════════════════════════════
phase "Phase 3: Issue + PR cycle"
narrate "Drives one issue end-to-end: create → milestone → branch → alpha deploy"
narrate "→ sidebar link (manual) → merge → beta deploy → notes refresh →"
narrate "Status: Merged (manual). This is the per-issue loop a developer hits"
narrate "day-to-day."
narrate "Doc: docs/process/issue-lifecycle.md § Stage 3 — Implementation"

# Tag the issue `bug` so release-notes categorization is exercised end-to-end —
# anything other than the default bucket forces the label-resolution path
# (PR body → `Closes #N` → issue → labels) to actually work.
ISSUE_URL=$(gh issue create --repo "$OWNER/$NAME" \
  --title "Rehearsal: test bug" \
  --body "Rehearsal test issue." \
  --label bug)
ISSUE_NUM="${ISSUE_URL##*/}"
ok "Issue #$ISSUE_NUM created (label: bug)"

# Auto-add to project + Item added to project — two Project workflows.
# Auto-add puts the issue on the board; Item-added-to-project sets its
# Status. Neither can be toggled via API, so we just verify outcomes.
sleep 4
ON_PROJECT=$(gh issue view "$ISSUE_NUM" --repo "$OWNER/$NAME" \
  --json projectItems --jq '.projectItems | length' 2>/dev/null || echo 0)
if [[ "$ON_PROJECT" -le 0 ]]; then
  warn "Auto-add to project did NOT fire — enable it in the Project's Workflows tab"
else
  ok "Auto-add to project fired (issue is on the Project)"
  PROJECT_ITEM_STATUS=$(gh project item-list "$PROJECT_NUM" --owner "$OWNER" --format json \
    --jq ".items[] | select(.content.number == $ISSUE_NUM) | .status // empty" 2>/dev/null || true)
  if [[ "$PROJECT_ITEM_STATUS" == "Backlog" ]]; then
    ok "Item added to project fired (Status: Backlog)"
  else
    warn "Status is '$PROJECT_ITEM_STATUS' (expected Backlog)"
    warn "  Enable 'Item added to project' with action Set Status → Backlog."
  fi
fi

# Milestone tagging is intentionally the tech lead's scope decision (see
# docs/process/release.md). In interactive mode we pause and let the operator
# do it; on --no-pause we auto-tag so scripted runs stay end-to-end.
if [[ "$NO_PAUSE" == "true" ]]; then
  gh issue edit "$ISSUE_NUM" --repo "$OWNER/$NAME" --milestone "$VERSION" >/dev/null
  ok "Issue #$ISSUE_NUM milestoned to $VERSION (--no-pause auto-tag)"
else
  echo ""
  yellow "  → Scope decision (manual)"
  echo "    Tag issue #$ISSUE_NUM with the $VERSION milestone — your scope call."
  echo ""
  echo "    Open issue: https://github.com/$OWNER/$NAME/issues/$ISSUE_NUM"
  echo "    (or run: gh issue edit $ISSUE_NUM --repo $OWNER/$NAME --milestone $VERSION)"
  echo ""
  read -r -p "  Press Enter when the issue is milestoned (Ctrl-C to abort)…" _
  ACTUAL_MS=$(gh issue view "$ISSUE_NUM" --repo "$OWNER/$NAME" \
    --json milestone --jq '.milestone.title // empty')
  if [[ "$ACTUAL_MS" == "$VERSION" ]]; then
    ok "Issue #$ISSUE_NUM milestoned to $VERSION (your scope decision, verified)"
  else
    warn "Issue #$ISSUE_NUM is not milestoned to $VERSION (was: '$ACTUAL_MS'); continuing"
  fi
fi

# Issue branch off beta + commit + push
git fetch origin >/dev/null 2>&1
git checkout -b "issue/$ISSUE_NUM-rehearsal" "origin/beta/$VERSION" >/dev/null 2>&1
echo "rehearsal $(date)" > REHEARSAL.txt
git add REHEARSAL.txt
git commit -m "test: rehearsal change for #$ISSUE_NUM" >/dev/null
git push -u origin "issue/$ISSUE_NUM-rehearsal" >/dev/null 2>&1
HEAD_SHA=$(git rev-parse HEAD)

PR_URL=$(gh pr create --repo "$OWNER/$NAME" \
  --base "beta/$VERSION" --head "issue/$ISSUE_NUM-rehearsal" \
  --title "Rehearsal: test PR" --body "Closes #$ISSUE_NUM")
PR_NUM="${PR_URL##*/}"
ok "Issue PR #$PR_NUM created"

wait_for_workflow "Alpha Deploy" 10 "$HEAD_SHA"

# Sidebar-link step (manual). Creates the structured `closingIssuesReferences`
# relationship that populates the issue's `Linked pull requests` Project field —
# a code-review-ready signal on the issue's card. Closing-keywords in the PR
# body don't form this link for non-default-branch PRs (see
# docs/process/issue-lifecycle.md § Stage 3 — Implementation). UI-only — no
# API surface, so --no-pause skips it.
if [[ "$NO_PAUSE" == "true" ]]; then
  warn "  --no-pause: skipping sidebar-link step (Linked-PR Project field will stay empty)"
else
  echo ""
  yellow "  → Sidebar link (manual)"
  echo "    Link PR #$PR_NUM to issue #$ISSUE_NUM via the issue's Development sidebar."
  echo ""
  echo "    Open issue: https://github.com/$OWNER/$NAME/issues/$ISSUE_NUM"
  echo "    Right sidebar → Development → Link a pull request → select PR #$PR_NUM"
  echo ""
  echo "    This populates the issue's Linked-pull-requests Project field, surfacing"
  echo "    the PR on the issue's Project card as a code-review-ready signal."
  echo ""
  read -r -p "  Press Enter when linked (Ctrl-C to abort)…" _
  # Verify the structured link took.
  ACTUAL_LINKS=$(gh api graphql -f query="
    query { repository(owner: \"$OWNER\", name: \"$NAME\") {
      pullRequest(number: $PR_NUM) { closingIssuesReferences(first: 5) { nodes { number } } }
    } }" --jq '.data.repository.pullRequest.closingIssuesReferences.nodes[].number' 2>/dev/null || true)
  if echo "$ACTUAL_LINKS" | grep -q "^$ISSUE_NUM$"; then
    ok "PR #$PR_NUM linked to issue #$ISSUE_NUM (sidebar link verified)"
  else
    warn "PR #$PR_NUM is not linked to issue #$ISSUE_NUM — sidebar step appears skipped; continuing"
  fi
fi

gh pr merge "$PR_NUM" --repo "$OWNER/$NAME" --squash --delete-branch >/dev/null
ok "Issue PR merged"

PR_MERGE_SHA=$(gh pr view "$PR_NUM" --repo "$OWNER/$NAME" \
  --json mergeCommit --jq .mergeCommit.oid)
wait_for_workflow "Beta Deploy" 10 "$PR_MERGE_SHA"

# Verify draft notes now include the PR — and that it landed under the
# Fixes section, not somewhere else. The PR's `Closes #$ISSUE_NUM` should
# resolve to the bug-labeled issue and route through the categorization
# precedence (bug > dependencies > chore > feature). Anything else means
# release-notes.sh is broken or the label didn't apply.
#
# `awk` extracts the lines between `## 🐛 Fixes` and the next `## ` (or
# EOF). Trailing pattern in the PR-URL grep guards against pull/22
# false-matching pull/2.
sleep 2
RELEASE_BODY=$(gh release view "$VERSION" --repo "$OWNER/$NAME" --json body --jq .body)
if ! echo "$RELEASE_BODY" | grep -qE "pull/$PR_NUM([^0-9]|$)"; then
  die "PR #$PR_NUM not found in draft release notes"
fi
FIXES_SECTION=$(echo "$RELEASE_BODY" | awk '/^## 🐛 Fixes/{flag=1; next} /^## /{flag=0} flag')
if echo "$FIXES_SECTION" | grep -qE "pull/$PR_NUM([^0-9]|$)"; then
  ok "Draft release notes include PR #$PR_NUM under 🐛 Fixes (label categorization verified)"
else
  red "  ✗ PR #$PR_NUM is in the notes but not under 🐛 Fixes — categorization broken."
  red "    Section contents:"
  echo "$FIXES_SECTION" | sed 's/^/      /' >&2
  die "Categorization mismatch — expected PR under Fixes"
fi

# Dependabot-fallback probe: a PR with the `dependencies` label but NO Closes
# keyword in its body. release-notes.sh's resolution path looks for the linked
# issue first; on no match, it falls back to the PR's own labels. Dependabot's
# real-world PRs follow this shape, so the fallback path must categorize them
# under 📦 Dependencies. Without this probe the path is never exercised.
narrate "Dependabot-fallback probe — PR with dependencies label, no Closes #N."
git fetch origin >/dev/null 2>&1
git checkout -b "issue/dep-probe" "origin/beta/$VERSION" >/dev/null 2>&1
echo "dep probe $(date)" > DEPPROBE.txt
git add DEPPROBE.txt
git commit -m "build(deps): rehearsal dependency probe" >/dev/null
git push -u origin "issue/dep-probe" >/dev/null 2>&1
DEP_HEAD_SHA=$(git rev-parse HEAD)

DEP_PR_URL=$(gh pr create --repo "$OWNER/$NAME" \
  --base "beta/$VERSION" --head "issue/dep-probe" \
  --title "build(deps): rehearsal dep probe" \
  --body "Probe PR for release-notes Dependabot fallback. No Closes keyword on purpose.")
DEP_PR_NUM="${DEP_PR_URL##*/}"
gh pr edit "$DEP_PR_NUM" --repo "$OWNER/$NAME" --add-label dependencies >/dev/null
ok "Dependency probe PR #$DEP_PR_NUM created (label: dependencies, no Closes #N)"

wait_for_workflow "Alpha Deploy" 10 "$DEP_HEAD_SHA"
gh pr merge "$DEP_PR_NUM" --repo "$OWNER/$NAME" --squash --delete-branch >/dev/null
ok "Dependency probe PR merged"
DEP_MERGE_SHA=$(gh pr view "$DEP_PR_NUM" --repo "$OWNER/$NAME" \
  --json mergeCommit --jq .mergeCommit.oid)
wait_for_workflow "Beta Deploy" 10 "$DEP_MERGE_SHA"

sleep 2
RELEASE_BODY=$(gh release view "$VERSION" --repo "$OWNER/$NAME" --json body --jq .body)
DEPS_SECTION=$(echo "$RELEASE_BODY" | awk '/^## 📦 Dependencies/{flag=1; next} /^## /{flag=0} flag')
if echo "$DEPS_SECTION" | grep -qE "pull/$DEP_PR_NUM([^0-9]|$)"; then
  ok "Draft notes include PR #$DEP_PR_NUM under 📦 Dependencies (PR-label fallback verified)"
else
  red "  ✗ PR #$DEP_PR_NUM not found under 📦 Dependencies — Dependabot fallback broken."
  red "    Section contents:"
  echo "$DEPS_SECTION" | sed 's/^/      /' >&2
  die "Dependabot-fallback categorization mismatch"
fi

# Manual Status move (In Progress → Merged). GitHub's `Pull request merged`
# Project workflow targets the PR card and can't transition the linked issue
# — verified empirically. The methodology absorbs this as a one-click manual
# step. UI-only; --no-pause skips and sets Status via API so scripted runs
# still reach the expected end state.
if [[ "$NO_PAUSE" == "true" ]]; then
  STATUS_FIELD_ID=$(gh api graphql -f query="
    query { viewer { projectV2(number: $PROJECT_NUM) {
      field(name: \"Status\") { ... on ProjectV2SingleSelectField { id options { id name } } }
    } } }" --jq '.data.viewer.projectV2.field')
  FIELD_ID=$(printf '%s' "$STATUS_FIELD_ID" | jq -r '.id')
  MERGED_OPT_ID=$(printf '%s' "$STATUS_FIELD_ID" | jq -r '.options[] | select(.name=="Merged") | .id')
  ITEM_ID=$(gh api graphql -f query="
    query { viewer { projectV2(number: $PROJECT_NUM) {
      items(first: 50) { nodes { id content { ... on Issue { number } } } }
    } } }" --jq ".data.viewer.projectV2.items.nodes[] | select(.content.number == $ISSUE_NUM) | .id")
  PROJECT_ID=$(gh api graphql -f query="
    query { viewer { projectV2(number: $PROJECT_NUM) { id } } }" --jq '.data.viewer.projectV2.id')
  gh api graphql -f query='
    mutation($p: ID!, $i: ID!, $f: ID!, $v: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $p, itemId: $i, fieldId: $f,
        value: { singleSelectOptionId: $v }
      }) { projectV2Item { id } }
    }' -f p="$PROJECT_ID" -f i="$ITEM_ID" -f f="$FIELD_ID" -f v="$MERGED_OPT_ID" >/dev/null
  ok "Issue #$ISSUE_NUM Status → Merged (--no-pause API set)"
else
  echo ""
  yellow "  → Status move (manual)"
  echo "    Move issue #$ISSUE_NUM Status: In Progress → Merged."
  echo ""
  echo "    Open issue: https://github.com/$OWNER/$NAME/issues/$ISSUE_NUM"
  echo "    Right sidebar → Projects → Status → Merged"
  echo ""
  echo "    This transition is manual in this methodology — GitHub's Pull-request-merged"
  echo "    Project workflow targets the PR card rather than the linked issue, so it can't"
  echo "    serve our In Progress → Merged transition. See docs/process/issue-lifecycle.md"
  echo "    § Project workflows."
  echo ""
  read -r -p "  Press Enter when Status is set to Merged (Ctrl-C to abort)…" _
  sleep 2
  ISSUE_PROJECT_STATUS=$(gh project item-list "$PROJECT_NUM" --owner "$OWNER" --format json \
    --jq ".items[] | select(.content.number == $ISSUE_NUM) | .status // empty" 2>/dev/null || true)
  if [[ "$ISSUE_PROJECT_STATUS" == "Merged" ]]; then
    ok "Issue #$ISSUE_NUM Status: Merged (manual transition verified)"
  else
    warn "Issue #$ISSUE_NUM Status is '$ISSUE_PROJECT_STATUS' (expected Merged); continuing"
  fi
fi

# ════════════════════════════════════════════════════════════════════════════
# Free play — operator-driven experimentation before promoting to main
# ════════════════════════════════════════════════════════════════════════════
phase "Free play"
narrate "One issue cycle is done. The draft Release $VERSION is alive; the beta"
narrate "env reflects the latest beta-branch state. Now you can experiment."
narrate ""
narrate "Useful things to try before promoting to main:"
narrate "  • Open more issues (different labels, see categorization)"
narrate "  • Open more PRs against beta/$VERSION (multi-PR notes refresh)"
narrate "  • Edit the draft Release notes (will survive into publication)"
narrate "  • Try the manual milestone-skip path (a PR without milestone)"
narrate ""
narrate "Example commands:"
narrate "  gh issue create --repo $OWNER/$NAME --title 'Test feature' \\"
narrate "      --body 'Probe.' --milestone $VERSION"
narrate "      # (templates auto-apply labels; or pass --label bug|chore)"
narrate ""
narrate "  git checkout -b issue/<N>-probe origin/beta/$VERSION"
narrate "  # ... commit changes ..."
narrate "  git push -u origin issue/<N>-probe"
narrate "  gh pr create --repo $OWNER/$NAME \\"
narrate "      --base beta/$VERSION --head issue/<N>-probe \\"
narrate "      --title 'Probe' --body 'Closes #<N>'"
narrate ""
narrate "  gh release edit $VERSION --repo $OWNER/$NAME --notes-file -"
narrate "      # (overwrites the draft body; deploy-beta will overwrite YOU"
narrate "      #  on the next beta push, so edit AFTER you're done pushing)"
narrate ""
narrate "Test repo: https://github.com/$OWNER/$NAME"
narrate "Test dir:  $TEST_DIR"
echo ""
if [[ "$NO_PAUSE" == "true" ]]; then
  yellow "  --no-pause: skipping free play."
else
  read -r -p "  Press Enter when ready to promote to main (Ctrl-C to abort)…" _
fi

# ════════════════════════════════════════════════════════════════════════════
# Phase 4 — Ship the release
# ════════════════════════════════════════════════════════════════════════════
phase "Phase 4: Ship the release"
narrate "Opens beta → main PR, merges it, waits for Prod Deploy + Release."
narrate "release.yml publishes the draft Release and closes the milestone +"
narrate "every open issue in the milestone."
narrate "Doc: docs/process/release.md § Promoting to main, § Publication"

# Local main needs to be current with the beta branch's just-merged work
# before we open the release PR — otherwise gh's local checkout context
# can confuse things. Fetch and continue.
git fetch origin >/dev/null 2>&1

REL_PR_URL=$(gh pr create --repo "$OWNER/$NAME" \
  --base main --head "beta/$VERSION" \
  --title "Release $VERSION" \
  --body "Rehearsal release for $VERSION. UAT: N/A (placeholder deploys).")
REL_PR_NUM="${REL_PR_URL##*/}"
ok "Release PR #$REL_PR_NUM created"

gh pr merge "$REL_PR_NUM" --repo "$OWNER/$NAME" --squash --delete-branch --admin >/dev/null
ok "Release PR merged to main"

REL_MERGE_SHA=$(gh pr view "$REL_PR_NUM" --repo "$OWNER/$NAME" \
  --json mergeCommit --jq .mergeCommit.oid)

wait_for_workflow "Prod Deploy" 10 "$REL_MERGE_SHA"
# workflow_run chains can take 30s+ to register; give Release extra runway.
wait_for_workflow "Release" 30 "$REL_MERGE_SHA"

# Verify outcomes
sleep 2
RELEASE_INFO=$(gh release view "$VERSION" --repo "$OWNER/$NAME" --json isDraft,body)
PUBLISHED=$(printf '%s' "$RELEASE_INFO" | jq -r .isDraft)
PUBLISHED_BODY=$(printf '%s' "$RELEASE_INFO" | jq -r .body)
[[ "$PUBLISHED" == "false" ]] || die "Release $VERSION is still a draft (publish failed)"
ok "Release $VERSION published"

# Build identifier ($VERSION+<short-sha>) — release-notes.sh emits a
# "**Build:** `$VERSION+<sha>`" header line. Verify it survived publication.
if echo "$PUBLISHED_BODY" | grep -qE "\*\*Build:\*\* \`$VERSION\+[a-f0-9]{7,}\`"; then
  ok "Published notes include build identifier ($VERSION+<short-sha>)"
else
  warn "Build identifier missing from published release body"
fi

# Milestone link — release-notes.sh emits a "**Milestone:** [$VERSION](...)" header
# line. Verify the link survived publication.
if echo "$PUBLISHED_BODY" | grep -qE "\*\*Milestone:\*\* \[$VERSION\]"; then
  ok "Published notes include milestone link ($VERSION)"
else
  warn "Milestone link missing from published release body"
fi

MS_STATE=$(gh api "repos/$OWNER/$NAME/milestones?state=all" \
  --jq ".[] | select(.title==\"$VERSION\") | .state")
[[ "$MS_STATE" == "closed" ]] || die "Milestone $VERSION not closed (was '$MS_STATE')"
ok "Milestone $VERSION closed"

ISSUE_STATE=$(gh issue view "$ISSUE_NUM" --repo "$OWNER/$NAME" --json state --jq .state)
[[ "$ISSUE_STATE" == "CLOSED" ]] || die "Issue #$ISSUE_NUM not closed (was '$ISSUE_STATE')"
ok "Issue #$ISSUE_NUM closed"

# ════════════════════════════════════════════════════════════════════════════
# Phase 5 — Project Status sweep (close-release.sh)
# ════════════════════════════════════════════════════════════════════════════
phase "Phase 5: Run close-release.sh"
narrate "Sweeps the milestone's issues to Project Status: Released. Local-only"
narrate "step because user-owned Projects v2 are out of GITHUB_TOKEN's reach."
narrate "Doc: docs/process/release.md § Closing the release"

./scripts/close-release.sh "$VERSION" >/dev/null 2>&1 || die "close-release.sh failed"
ok "close-release.sh ran"

sleep 2
FINAL_STATUS=$(gh project item-list "$PROJECT_NUM" --owner "$OWNER" --format json \
  --jq ".items[] | select(.content.number == $ISSUE_NUM) | .status // empty")
[[ "$FINAL_STATUS" == "Released" ]] || die "Issue Status is '$FINAL_STATUS', expected 'Released'"
ok "Issue #$ISSUE_NUM Status: Released"

# ════════════════════════════════════════════════════════════════════════════
# Success
# ════════════════════════════════════════════════════════════════════════════
STATUS="pass"
echo ""
green "═══════════════════════════════════════════════════════════════════════"
green "  ✓ Rehearsal passed — release pipeline is green."
# Coverage summary: surfaces reduced-confidence signals to CI logs so a
# passing run that skipped UI assertions or hit benign warnings doesn't look
# identical to a fully-verified one.
if [[ "$NO_PAUSE" == "true" ]]; then
  yellow "    Run mode: --no-pause (manual UI assertions auto-simulated via API or skipped)."
else
  green   "    Run mode: interactive (all manual UI steps confirmed by the operator)."
fi
if [[ "$WARN_COUNT" -gt 0 ]]; then
  yellow "    Warnings: $WARN_COUNT (review ⚠ markers above for context)."
else
  green   "    Warnings: 0 — all assertions passed cleanly."
fi
green "═══════════════════════════════════════════════════════════════════════"
