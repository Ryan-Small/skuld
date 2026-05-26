#!/usr/bin/env bash
# setup.sh — Configure a new project spawned from this template.
#
# Assumes the repo has already been created via GitHub's "Use this template"
# button (or `gh repo create <name> --template Ryan-Small/skuld`).
# Visibility (public/private) is chosen at template-instantiation time, not here.
#
# Usage:
#   gh repo create my-new-project --template Ryan-Small/skuld --private --clone
#   cd my-new-project
#   ./scripts/setup.sh
#
# What this script does (with a confirmation before each step):
#   1. Customizes template placeholders (CODEOWNERS @-handle, README.md skeleton).
#   2. Removes the template-only scripts (`scripts/setup.sh` and `scripts/rehearse.sh`).
#   3. Commits steps 1+2 and direct-pushes "chore: configure from template" to main.
#   4. Resets labels to the curated set (bug, feature, chore, dependencies — drives release-notes categorization).
#   5. Configures branch protection on `main` (CODEOWNER review, linear history, signed commits).
#   6. Creates a GitHub Project with the workflow fields (Status, Priority, Complexity, Block reason).
#   7. Creates `prod` and `beta` GitHub Environments with branch-deploy policies.
#   8. Enables Discussions on the repo (activates the shipped Ideas template).
#
# Step 3 (the direct push) runs BEFORE step 5 (branch protection). This closes
# the bootstrap loop: the configure commit lands without requiring a PR + self-
# approval (which a single-CODEOWNER spawning can't merge). All subsequent
# changes go through the methodology's PR-to-main flow.

set -euo pipefail

# ----- Configuration -----
DEFAULT_BRANCH="main"
AUTO_YES=false
TEMPLATE_REPO="Ryan-Small/skuld"   # detect-and-refuse to run if `origin` is this

# GitHub default labels to remove. Workflow-state metadata (priority, status,
# complexity, block reason) lives on Project fields, not labels. The only
# labels we keep are the minimal content-classification set defined below,
# used by release-notes categorization. `bug` stays — it's part of that set.
LABELS_TO_REMOVE=(
  "documentation" "duplicate" "enhancement"
  "good first issue" "help wanted" "invalid" "question" "wontfix"
)

# Curated content-classification labels. Drives release-notes categorization
# (see docs/process/release.md § Release notes). Four labels, fixed precedence
# (first match wins when multiple apply):
#   1. bug          — applied automatically by bug_report.yml             → Fixes
#   2. dependencies — applied automatically by Dependabot/Renovate on PRs → Dependencies
#   3. chore        — applied automatically by task.yml                   → Internal
#   4. feature      — applied automatically by feature_request.yml,
#                     and the default for issues/PRs with no other
#                     classification label                                → Features
#
# Format: "name|color|description" (hex without leading #, GitHub label-color form).
# Colors match GitHub's conventional palette: bug = red, feature = the
# enhancement teal, chore = neutral gray, dependencies = Dependabot blue.
CURATED_LABELS=(
  "bug|d73a4a|Something isn't working as it should"
  "feature|a2eeef|User-visible behavior change"
  "chore|cfd3d7|Internal work — refactor, infra, docs, methodology"
  "dependencies|0366d6|Dependency update (typically Dependabot/Renovate)"
)

# ----- Helpers -----
red()    { printf "\033[31m%s\033[0m\n" "$*"; }
green()  { printf "\033[32m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }

# Portable in-place sed (GNU vs BSD)
sed_inplace() {
  if sed --version >/dev/null 2>&1; then
    sed -i "$@"
  else
    sed -i '' "$@"
  fi
}

confirm() {
  local prompt="$1"
  if [[ "$AUTO_YES" == "true" ]]; then
    printf "\033[33m%s [y/N]:\033[0m yes (--yes)\n" "$prompt"
    return 0
  fi
  local reply
  read -r -p "$(printf "\033[33m%s [y/N]: \033[0m" "$prompt")" reply
  [[ "$reply" =~ ^[yY]([eE][sS])?$ ]]
}

die() { red "ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
setup.sh — Configure a new project spawned from this template.

Assumes the repo has already been created via GitHub's "Use this template"
button (or `gh repo create <name> --template Ryan-Small/skuld`).

Usage:
  gh repo create my-new-project --template Ryan-Small/skuld --private --clone
  cd my-new-project
  ./scripts/setup.sh [--yes]

Pass --yes (or -y) to auto-accept all confirmation prompts (for scripted runs).

What this script does (with a confirmation before each step):
  1. Customizes template placeholders (CODEOWNERS @-handle, README.md skeleton).
  2. Removes the template-only scripts (scripts/setup.sh and scripts/rehearse.sh).
  3. Commits steps 1+2 and direct-pushes "chore: configure from template" to main.
  4. Resets labels to the curated set (bug, feature, chore, dependencies — drives release-notes categorization).
  5. Configures branch protection on `main` (CODEOWNER review, linear history, signed commits).
  6. Creates a GitHub Project with the workflow fields (Status, Priority, Complexity, Block reason).
     Requires `project` and `read:project` gh scopes — skipped silently if missing.
  7. Creates `prod` and `beta` GitHub Environments with branch-deploy policies.
     Branch policies require GitHub Pro on private repos; degraded gracefully if not.
  8. Enables Discussions on the repo (activates the shipped Ideas template).

Step 3 (direct push) runs BEFORE step 5 (branch protection) so the bootstrap
commit lands without requiring a PR + self-approval (a single-CODEOWNER
spawning can't merge that PR). All subsequent changes go through the
methodology's PR-to-main flow.
EOF
  exit 0
}

# ----- Parse flags -----
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y)  AUTO_YES=true ;;
    -h|--help) usage ;;
    *)         die "Unknown flag: $1 (try --help)" ;;
  esac
  shift
done

# ----- Preflight -----
command -v gh >/dev/null 2>&1 || die "gh CLI is required. Install: https://cli.github.com"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated. Run: gh auth login"

# We expect to be inside a clone of a Template-instantiated repo. Resolve the
# repo's name and owner from the local git remote rather than the cwd basename
# (the user may have cloned into any directory name).
git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || die "Not inside a git repository. Did you clone the template-instantiated repo?"

REPO_FULL="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || die "No GitHub remote detected. Create the repo via 'Use this template' first, then clone it."

[[ "$REPO_FULL" != "$TEMPLATE_REPO" ]] \
  || die "This appears to be the template itself ($TEMPLATE_REPO). Run setup.sh in a Template-instantiated repo, not the template."

OWNER="${REPO_FULL%/*}"
PROJECT_NAME="${REPO_FULL#*/}"

# Resolve owner type once — used by both the Project-existence lookup
# (Step 6) and the post-Project URL (Step 6) to route /users/ vs /orgs/.
# GitHub's `users/<login>` endpoint handles both namespaces and returns
# "User" or "Organization" explicitly.
OWNER_TYPE=$(gh api "users/$OWNER" --jq .type 2>/dev/null || echo "User")
if [[ "$OWNER_TYPE" == "Organization" ]]; then
  URL_BASE="orgs"
  OWNER_GRAPHQL_TYPE="organization"
else
  URL_BASE="users"
  OWNER_GRAPHQL_TYPE="user"
fi

PROJECT_CAPABLE=true
gh project list --owner "$OWNER" --limit 1 >/dev/null 2>&1 || PROJECT_CAPABLE=false

# Warn (don't block) if commit-signing isn't configured. Step 5 enables
# `required_signatures` on branch protection; without a configured signing
# key, the operator's first post-setup commit will be rejected at push time
# with an opaque GitHub error. Surface the heads-up now so they can either
# Ctrl-C + configure signing + re-run (every step is idempotent), proceed
# knowing they'll need to set it up before their next commit, or plan to
# disable required_signatures in the branch-protection rule later.
SIGNING_KEY="$(git config --get user.signingkey 2>/dev/null || true)"
if [[ -z "$SIGNING_KEY" ]]; then
  echo ""
  yellow "⚠ No commit-signing key configured (git config user.signingkey is empty)."
  yellow "  Step 5 enables required_signatures on branch protection. Your next commit"
  yellow "  after setup will be rejected at push time until you configure signing:"
  yellow "    https://docs.github.com/en/authentication/managing-commit-signature-verification"
  yellow "  Alternatively, disable required_signatures in branch-protection settings later."
  yellow "  Continuing — every setup step is idempotent, so you can Ctrl-C now and re-run."
fi

# ----- Step 1: Customize template placeholders -----
# Split into two confirms so a re-run can preserve a customized README while
# still re-running the CODEOWNERS substitution if needed.
echo ""
if confirm "Substitute template @-handle in .github/CODEOWNERS (@OWNER → @$OWNER)?"; then
  sed_inplace "s/@OWNER/@${OWNER}/g" .github/CODEOWNERS
  green "Customized CODEOWNERS (@$OWNER)."
else
  yellow "Skipped CODEOWNERS substitution."
fi

echo ""
if confirm "Rewrite README.md to the project skeleton? (overwrites the current README.md content)"; then
  cat > README.md <<EOF
# ${PROJECT_NAME}

> One-line description. TODO: replace this.

## Documentation

Design artifacts, acceptance criteria, and workflow conventions live in [\`docs/\`](docs/README.md).

## Process

This project follows:

- **Issue lifecycle** (intake → refinement → queued → in-progress → merged → released) — see [\`docs/process/issue-lifecycle.md\`](docs/process/issue-lifecycle.md).
- **Spec-Driven Development** with Gherkin acceptance criteria — see [\`docs/README.md\`](docs/README.md).
- **First-person-attestation PR reviews** — see [\`.github/PULL_REQUEST_TEMPLATE.md\`](.github/PULL_REQUEST_TEMPLATE.md).
EOF
  green "Rewrote README.md to the project skeleton."
else
  yellow "Skipped README rewrite — current README.md preserved."
fi

# ----- Step 2: Remove template-only scripts -----
# Done now (before branch protection in Step 5) so the deletion can be part of
# the same direct-push configure commit. close-release.sh ships — keep it.
echo ""
if confirm "Remove the template-only scripts (scripts/setup.sh, scripts/rehearse.sh)?"; then
  # Bash has setup.sh loaded; deleting the file mid-run doesn't kill this
  # process — the kernel keeps the inode alive until the process exits.
  rm -f scripts/setup.sh scripts/rehearse.sh
  green "Removed scripts/setup.sh and scripts/rehearse.sh (kept scripts/close-release.sh)."
else
  yellow "Skipped script removal."
fi

# ----- Step 3: Commit + push configure-from-template -----
# Critical ordering: this runs BEFORE branch protection (Step 5). A direct
# push to main works at this point. After Step 5 enables branch protection
# with CODEOWNER review, this push would require a PR — which a single-
# CODEOWNER spawning can't merge (GitHub blocks self-approval). Landing the
# configure commit here closes the bootstrap loop without that snag.
#
# Stages exactly the paths Steps 1+2 touch — explicit paths instead of
# `git add -A` so OS artifacts (.DS_Store), editor swap files, or any other
# stray working-tree noise don't get swept into the bootstrap commit.
SETUP_PATHS=(.github/CODEOWNERS README.md scripts/setup.sh scripts/rehearse.sh)
echo ""
if git diff --quiet --cached -- "${SETUP_PATHS[@]}" \
   && git diff --quiet -- "${SETUP_PATHS[@]}"; then
  yellow "No customizations to commit — skipping configure-commit step."
elif confirm "Commit and push the configure-from-template changes directly to main?"; then
  git add -- "${SETUP_PATHS[@]}"
  if git commit -m "chore: configure from template" --quiet \
     && git push --quiet 2>/dev/null; then
    green "Pushed 'chore: configure from template' to main."
  else
    red "Commit or push failed. Branch protection in Step 5 will lock direct pushes —"
    red "  resolve manually before Step 5, or skip Step 5 and configure protection later."
  fi
else
  yellow "Skipped configure commit. Branch protection (Step 5) will lock direct pushes —"
  yellow "  commit + push manually before Step 5, or accept that the next change requires a PR."
fi

# ----- Step 4: Labels -----
echo ""
if confirm "Reset labels to the curated content-classification set?"; then
  for label in "${LABELS_TO_REMOVE[@]}"; do
    gh label delete "$label" --repo "$OWNER/$PROJECT_NAME" --yes >/dev/null 2>&1 || true
  done
  for spec in "${CURATED_LABELS[@]}"; do
    name="${spec%%|*}"
    rest="${spec#*|}"
    color="${rest%%|*}"
    description="${rest#*|}"
    # `gh label create` errors if the label already exists (e.g., GitHub
    # ships a `bug` by default that survived our removal pass). `--force`
    # makes it create-or-update so color/description are normalized either way.
    gh label create "$name" --repo "$OWNER/$PROJECT_NAME" \
      --color "$color" --description "$description" --force >/dev/null 2>&1 \
      || yellow "  Could not create/update label '$name'."
  done
  green "Default labels removed; curated labels (bug, feature, chore, dependencies) present."
else
  yellow "Skipped label setup."
fi

# ----- Step 5: Branch protection -----
echo ""
if confirm "Configure branch protection on '$DEFAULT_BRANCH'?"; then
  if gh api "repos/$OWNER/$PROJECT_NAME/branches/$DEFAULT_BRANCH/protection" \
    -X PUT --input - >/dev/null 2>&1 <<EOF
{
  "required_status_checks": null,
  "enforce_admins": true,
  "required_pull_request_reviews": {
    "required_approving_review_count": 1,
    "require_code_owner_reviews": true,
    "dismiss_stale_reviews": true
  },
  "restrictions": null,
  "required_linear_history": true,
  "allow_force_pushes": false,
  "allow_deletions": false
}
EOF
  then
    # Required signed commits is a separate endpoint, not part of the main protection PUT.
    if gh api -X POST "repos/$OWNER/$PROJECT_NAME/branches/$DEFAULT_BRANCH/protection/required_signatures" >/dev/null 2>&1; then
      green "Branch protection configured (including required signed commits)."
    else
      yellow "Branch protection configured, but failed to require signed commits. Configure manually in Settings → Branches if desired."
    fi
  else
    red "Failed to set branch protection. Private repos require GitHub Pro for this feature; configure manually if needed."
  fi
else
  yellow "Skipped branch protection."
fi

# ----- Step 6: Project setup -----
echo ""
if [[ "$PROJECT_CAPABLE" == "false" ]]; then
  yellow "Skipping Project setup — gh missing 'project' / 'read:project' scopes."
  yellow "To enable: gh auth refresh -s project,read:project --hostname github.com"
elif confirm "Create a GitHub Project with workflow fields (Status, Priority, Complexity, Block reason)?"; then
  # Find an existing Project that's BOTH titled $PROJECT_NAME AND linked to
  # *this* repo. Title-only matching is fragile: the owner may already have a
  # same-named Project linked to a different repo (e.g., a previous repo with
  # the same name that was renamed or deleted). The .repositories check
  # disambiguates so we don't silently skip creation when no Project actually
  # serves this repo.
  EXISTING_PROJECT=$(gh api graphql -f query="
    query(\$owner: String!) {
      $OWNER_GRAPHQL_TYPE(login: \$owner) {
        projectsV2(first: 100) {
          nodes {
            number
            title
            repositories(first: 20) { nodes { nameWithOwner } }
          }
        }
      }
    }" -f owner="$OWNER" --jq "
      .data.$OWNER_GRAPHQL_TYPE.projectsV2.nodes[]?
        | select(.title == \"$PROJECT_NAME\")
        | select([.repositories.nodes[]?.nameWithOwner] | any(. == \"$OWNER/$PROJECT_NAME\"))
        | .number
    " 2>/dev/null | head -1)
  if [[ -n "$EXISTING_PROJECT" ]]; then
    yellow "Project '$PROJECT_NAME' (#$EXISTING_PROJECT) already exists for $OWNER and is linked to this repo. Skipping."
  else
    PROJECT_NUMBER=$(gh project create --owner "$OWNER" --title "$PROJECT_NAME" --format json --jq .number)

    gh project link "$PROJECT_NUMBER" --owner "$OWNER" --repo "$OWNER/$PROJECT_NAME" >/dev/null

    STATUS_FIELD_ID=$(gh project field-list "$PROJECT_NUMBER" --owner "$OWNER" --format json --jq '.fields[] | select(.name == "Status") | .id')

    gh api graphql -f query='mutation($id: ID!) {
      updateProjectV2Field(input: {
        fieldId: $id
        singleSelectOptions: [
          {name: "Backlog", color: GRAY, description: "Issue created; awaiting refinement"},
          {name: "Refining", color: YELLOW, description: "Tech lead enriching scope with stakeholder"},
          {name: "Queued", color: BLUE, description: "Refinement approved; awaiting developer pickup"},
          {name: "In Progress", color: PURPLE, description: "Implementation PR open against beta branch"},
          {name: "Merged", color: ORANGE, description: "Merged to beta branch; awaiting release"},
          {name: "Released", color: GREEN, description: "Deployed to production"}
        ]
      }) { projectV2Field { ... on ProjectV2SingleSelectField { id } } }
    }' -f id="$STATUS_FIELD_ID" >/dev/null

    gh project field-create "$PROJECT_NUMBER" --owner "$OWNER" --name "Priority" \
      --data-type SINGLE_SELECT --single-select-options "P1,P2,P3,P4" >/dev/null
    gh project field-create "$PROJECT_NUMBER" --owner "$OWNER" --name "Complexity" \
      --data-type SINGLE_SELECT --single-select-options "C1,C2,C3,C4" >/dev/null
    gh project field-create "$PROJECT_NUMBER" --owner "$OWNER" --name "Block reason" \
      --data-type SINGLE_SELECT --single-select-options "Needs clarification,Awaiting approval,External system" >/dev/null

    green "Project created and configured: https://github.com/$URL_BASE/$OWNER/projects/$PROJECT_NUMBER"
    echo ""
    yellow "Manual follow-up (GitHub Project UI — these aren't yet automatable via gh):"
    yellow "  Enable three Project workflows in the Workflows tab:"
    yellow "    1. Auto-add to project       — the filter has TWO knobs:"
    yellow "         a. Repo chip            — set to '$PROJECT_NAME' (defaults to a different repo)"
    yellow "         b. Keyword query        — REPLACE with 'is:issue is:open'"
    yellow "                                   (drop the shipped ',pr' and any 'label:bug')"
    yellow "    2. Item added to project     — configure action: Set Status → Backlog"
    yellow "    3. Auto-archive items        — enable as-is (default: closed items ≥2 weeks)"
    yellow "  Leave 'Pull request merged' disabled — it targets the PR card, not the"
    yellow "  linked issue. 'In Progress → Merged' is a manual step at PR merge."
    yellow "  See docs/process/issue-lifecycle.md § Project workflows for the why."
  fi
else
  yellow "Skipped Project setup."
fi

# ----- Step 7: GitHub Environments -----
echo ""
if confirm "Create 'prod' and 'beta' GitHub Environments with branch-deploy policies?"; then
  for env_pair in "prod:main" "beta:beta/*"; do
    env_name="${env_pair%%:*}"
    branch_pattern="${env_pair#*:}"

    # Try to create the environment with custom-branch-policies enabled.
    # On private repos without Pro, the deployment_branch_policy body is rejected;
    # we then fall back to creating the environment as a plain policy holder.
    if gh api -X PUT "repos/$OWNER/$PROJECT_NAME/environments/$env_name" --input - >/dev/null 2>&1 <<JSON
{
  "deployment_branch_policy": {
    "protected_branches": false,
    "custom_branch_policies": true
  }
}
JSON
    then
      # Idempotency: the deployment-branch-policies POST API accepts duplicate
      # entries for the same pattern. Check first, skip if the rule already
      # exists; only POST if it's actually new.
      existing_policy=$(gh api "repos/$OWNER/$PROJECT_NAME/environments/$env_name/deployment-branch-policies" \
        --jq '.branch_policies[].name' 2>/dev/null || true)
      if printf '%s\n' "$existing_policy" | grep -qFx "$branch_pattern"; then
        green "'$env_name' environment + branch policy '$branch_pattern' already present — left as is."
      elif gh api -X POST "repos/$OWNER/$PROJECT_NAME/environments/$env_name/deployment-branch-policies" \
        -f "name=$branch_pattern" >/dev/null 2>&1; then
        green "Created '$env_name' environment with branch policy '$branch_pattern'."
      else
        yellow "Created '$env_name' environment; failed to add branch policy '$branch_pattern' (re-run or configure manually)."
      fi
    else
      if gh api -X PUT "repos/$OWNER/$PROJECT_NAME/environments/$env_name" >/dev/null 2>&1; then
        yellow "Created '$env_name' environment without branch policy — likely requires GitHub Pro on private repos."
      else
        red "Failed to create '$env_name' environment."
      fi
    fi
  done

  echo ""
  yellow "Manual follow-up:"
  yellow "  - Add environment secrets/variables as deploys are wired up"
  yellow "  - Configure required reviewers if a manual gate before deploys is desired"
  yellow "  - These GitHub Environments are policy holders; deployed-instance naming and"
  yellow "    provisioning live in the project's IaC (see docs/process/environments.md)"
else
  yellow "Skipped Environment setup."
fi

# ----- Step 8: Discussions -----
echo ""
if confirm "Enable Discussions on this repo?"; then
  if gh repo edit "$OWNER/$PROJECT_NAME" --enable-discussions >/dev/null 2>&1; then
    green "Discussions enabled. The 'Ideas' template (.github/DISCUSSION_TEMPLATE/ideas.yml) is ready to use."
  else
    red "Failed to enable Discussions. Enable manually in Settings → General → Features."
  fi
else
  yellow "Skipped Discussions."
fi

# ----- Done -----
echo ""
green "Setup complete."
echo "Next step: edit README.md to add a project description (skeleton is in place)."
echo "Subsequent changes follow the methodology's PR-to-main flow (branch protection is now active)."
