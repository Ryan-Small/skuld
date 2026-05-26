#!/usr/bin/env bash
# close-release.sh — Sweep a released milestone's issues to Project Status: Released.
#
# Run once, locally, after a release publishes. The `release.yml` workflow
# already publishes the GitHub Release, closes the milestone, and closes the
# milestone's issues — all repository-owned actions it performs with the
# built-in token. The one thing a workflow token cannot do is write a GitHub
# Project: Projects v2 are account-owned, out of a repo-scoped token's reach.
#
# This script fills that gap. It runs with your local `gh` session, which
# authenticates as you and therefore *can* write your Projects.
#
# Usage:
#   ./scripts/close-release.sh vX.Y.Z [--project N]
#
# Project selection:
#   By default, the script picks the Project linked to this repo whose title
#   matches the repo name (the convention scripts/setup.sh establishes).
#   If no such Project exists, or if multiple linked Projects share that title,
#   the script fails loudly listing the candidates and pointing at --project.
#
#   --project N    Override: target Project number N directly. Useful when
#                  the team renamed the Project, or when multiple Projects
#                  are linked to the repo.
#
# Requires `gh`, authenticated, with the `project` scope:
#   gh auth refresh -s project,read:project --hostname github.com
#
# Run it from inside a clone of the repo (the repo is inferred from the
# directory's git remote).

set -euo pipefail

red()    { printf "\033[31m%s\033[0m\n" "$*"; }
green()  { printf "\033[32m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }
die()    { red "ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
close-release.sh — Sweep a released milestone's issues to Project Status: Released.

Usage:
  ./scripts/close-release.sh vX.Y.Z [--project N]

  vX.Y.Z         (required) the release tag whose milestone should be swept.
  --project N    (optional) target Project number N directly, bypassing the
                 default title-match lookup. Use when the team renamed the
                 Project or links multiple Projects to the repo.

By default, the script picks the linked Project whose title matches the repo
name. It fails loudly if no such Project exists or if multiple Projects share
that title.

Requires gh authenticated with the `project` scope:
  gh auth refresh -s project,read:project --hostname github.com
EOF
  exit 0
}

# ----- Parse args -----
TAG=""
PROJECT_NUMBER_OVERRIDE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project=*)  PROJECT_NUMBER_OVERRIDE="${1#*=}"; shift ;;
    --project)
      [[ -n "${2:-}" ]] || die "--project requires a value (the Project number)."
      PROJECT_NUMBER_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)    usage ;;
    *)
      if [[ -z "$TAG" ]]; then
        TAG="$1"
      else
        die "Unexpected argument: $1 (try --help)"
      fi
      shift
      ;;
  esac
done

[[ -n "$TAG" ]] || die "Usage: ./scripts/close-release.sh vX.Y.Z [--project N]"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Version '$TAG' is not in vX.Y.Z form."
if [[ -n "$PROJECT_NUMBER_OVERRIDE" ]]; then
  [[ "$PROJECT_NUMBER_OVERRIDE" =~ ^[0-9]+$ ]] \
    || die "--project value must be a positive integer (got '$PROJECT_NUMBER_OVERRIDE')."
fi

command -v gh >/dev/null 2>&1 || die "gh CLI is required. Install: https://cli.github.com"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated. Run: gh auth login"

# Repo / owner, inferred from the current directory's git remote.
REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner) \
  || die "Not inside a GitHub repo clone, or gh cannot resolve the repo."
OWNER="${REPO%/*}"
NAME="${REPO#*/}"

# Resolve the milestone for this tag.
MS_NUMBER=$(gh api "repos/$REPO/milestones?state=all" \
  --jq ".[] | select(.title == \"$TAG\") | .number")
[[ -n "$MS_NUMBER" ]] || die "No milestone named '$TAG' in $REPO."

# ----- Resolve the Project -----
# Two paths: explicit override by number, or title-match against linked Projects.
if [[ -n "$PROJECT_NUMBER_OVERRIDE" ]]; then
  # Explicit override. Owner can be a User or an Organization — query both
  # forms and take whichever returns the Project. Inline fragments via the
  # ProjectV2Owner interface would be cleaner but require knowing the owner
  # type upfront, which costs an extra round trip.
  PROJECT_JSON=$(gh api graphql -f query='
    query($owner: String!, $number: Int!) {
      user(login: $owner) {
        projectV2(number: $number) {
          id title
          field(name: "Status") {
            ... on ProjectV2SingleSelectField { id options { id name } }
          }
        }
      }
      organization(login: $owner) {
        projectV2(number: $number) {
          id title
          field(name: "Status") {
            ... on ProjectV2SingleSelectField { id options { id name } }
          }
        }
      }
    }' -f owner="$OWNER" -F number="$PROJECT_NUMBER_OVERRIDE" 2>/dev/null || true)
  PROJECT_NODE=$(echo "$PROJECT_JSON" | jq -c '.data.user.projectV2 // .data.organization.projectV2 // empty')
  [[ -n "$PROJECT_NODE" && "$PROJECT_NODE" != "null" ]] \
    || die "Project #$PROJECT_NUMBER_OVERRIDE not found for owner '$OWNER'."
else
  # Default: find linked Projects, filter by exact title match against repo name.
  PROJECT_JSON=$(gh api graphql -f query='
    query($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        projectsV2(first: 20) {
          nodes {
            id title
            field(name: "Status") {
              ... on ProjectV2SingleSelectField { id options { id name } }
            }
          }
        }
      }
    }' -f owner="$OWNER" -f name="$NAME")
  MATCHES=$(echo "$PROJECT_JSON" | jq -c ".data.repository.projectsV2.nodes[]? | select(.title == \"$NAME\")")
  MATCH_COUNT=$(echo "$MATCHES" | grep -c . || true)

  if [[ "$MATCH_COUNT" -eq 0 ]]; then
    ALL_TITLES=$(echo "$PROJECT_JSON" | jq -r '.data.repository.projectsV2.nodes[]?.title' | paste -sd, -)
    die "No linked Project with title '$NAME' on $REPO. Linked Projects: [${ALL_TITLES:-none}]. Use --project N to target by number."
  elif [[ "$MATCH_COUNT" -gt 1 ]]; then
    die "Multiple linked Projects have title '$NAME' on $REPO ($MATCH_COUNT matches). Use --project N to disambiguate."
  fi
  PROJECT_NODE="$MATCHES"
fi

PROJECT_ID=$(echo "$PROJECT_NODE" | jq -r '.id // empty')
PROJECT_TITLE=$(echo "$PROJECT_NODE" | jq -r '.title // empty')
FIELD_ID=$(echo "$PROJECT_NODE" | jq -r '.field.id // empty')
OPTION_ID=$(echo "$PROJECT_NODE" | jq -r '.field.options[]? | select(.name == "Released") | .id')

[[ -n "$PROJECT_ID" ]] || die "Project resolution failed (no id)."
[[ -n "$FIELD_ID"   ]] || die "Project '$PROJECT_TITLE' has no 'Status' single-select field."
[[ -n "$OPTION_ID"  ]] || die "Project '$PROJECT_TITLE' Status field has no 'Released' option."

green "Project: $PROJECT_TITLE"

# Sweep issues in the milestone. By release-close time release.yml has closed
# them, so query state=all.
ISSUES=$(gh api --paginate "repos/$REPO/issues?milestone=$MS_NUMBER&state=all" \
  --jq '.[] | select(.pull_request == null) | .number')
[[ -n "$ISSUES" ]] || { yellow "No issues in milestone '$TAG'. Nothing to sweep."; exit 0; }

swept=0
skipped=0
for N in $ISSUES; do
  ITEM_ID=$(gh api graphql -f query='
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        issue(number: $number) {
          projectItems(first: 10) { nodes { id project { id } } }
        }
      }
    }' -f owner="$OWNER" -f name="$NAME" -F number="$N" \
    --jq ".data.repository.issue.projectItems.nodes[]? | select(.project.id == \"$PROJECT_ID\") | .id")

  if [[ -z "$ITEM_ID" ]]; then
    yellow "Issue #$N is not on the Project — skipping."
    skipped=$((skipped + 1))
    continue
  fi

  if gh api graphql -f query='
    mutation($project: ID!, $item: ID!, $field: ID!, $option: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $project, itemId: $item, fieldId: $field,
        value: { singleSelectOptionId: $option }
      }) { projectV2Item { id } }
    }' -f project="$PROJECT_ID" -f item="$ITEM_ID" \
       -f field="$FIELD_ID" -f option="$OPTION_ID" >/dev/null; then
    green "Issue #$N → Status: Released"
    swept=$((swept + 1))
  else
    red "Issue #$N — failed to set Status (continuing)."
    skipped=$((skipped + 1))
  fi
done

echo ""
green "Done — $swept issue(s) swept to Released for $TAG ($skipped skipped)."
