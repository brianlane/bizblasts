#!/usr/bin/env bash
# Decide whether an open Dependabot pull request may be squash-merged, and do
# it when every safety gate passes.
#
# This replaces the old pull_request_target labeler. That event is blocked on
# public repositories unless an Actions event policy explicitly allows it
# (GitHub started rejecting those runs on 2026-12-02), so the labeler never
# ran and the merge workflow skipped every Dependabot PR.
#
# Privileged work runs here, from workflow_run (after CI) or workflow_dispatch
# (manual sweep). Both execute the workflow file on the default branch with
# this job's token. The pull request head is never checked out and never
# decides which code runs.
#
# Eligibility matches dependabot/fetch-metadata, which the old labeler used:
# the first commit must be a verified Dependabot commit, and its metadata
# update-type (highest of major/minor/patch across the dependencies in that
# commit) must be one of those three semver classes. The dependabot-automerge
# label is applied or removed as a marker. It is not a prior gate, so a sweep
# can merge PRs the old labeler never labeled.
#
# Merge gates (unchanged in substance from the previous merge workflow):
#   - open, not a draft, author dependabot[bot] or app/dependabot
#   - head branch starts with dependabot/
#   - on workflow_run, the head SHA is still the SHA CI finished, and the
#     merge is refused unless the head is still that SHA (--match-head-commit)
#   - every relevant check run on that SHA concluded success or neutral
#     (deploy, the removed labeler job, and that workflow's name are ignored;
#      a missing check list refuses the merge)
#   - legacy commit statuses are green when any exist
#   - zero unresolved review threads
#   - squash-merge and delete the branch
#
# Expects: REPO, and for workflow_run also HEAD_SHA and HEAD_BRANCH.
# Optional: PR_NUMBER (dispatch a single PR), DRY_RUN=true, REQUIRED_LABEL,
# EXCLUDE_CHECKS (JSON array of check names).

set -euo pipefail

REQUIRED_LABEL="${REQUIRED_LABEL:-dependabot-automerge}"
EXCLUDE_CHECKS="${EXCLUDE_CHECKS:-[\"deploy\",\"label-dependabot\",\"Dependabot automerge label\"]}"
DRY_RUN="${DRY_RUN:-false}"

merged_count=0
skipped_count=0
error_count=0

author_is_dependabot() {
  case "$1" in
    "dependabot[bot]" | "app/dependabot") return 0 ;;
    *) return 1 ;;
  esac
}

# Print the fetch-metadata update-type for a Dependabot commit message, or
# nothing when the commit is not an eligible semver update. fetch-metadata's
# maxSemver keeps the highest of major, minor, and patch present in the
# updated-dependencies block and ignores every other update-type. When a
# dependency omits update-type, grouped commits supply versions on matching
# "Updates `name` from A to B" lines (parseMetadataLinks). The first
# dependency still falls back to the single-package "Bumps" / "Update
# requirement" versions when that line is absent.
dependabot_update_type() {
  local message
  message=$(cat)
  UPDATE_MSG="$message" python3 - << 'PY'
import os
import re

PRIORITY = (
    "version-update:semver-major",
    "version-update:semver-minor",
    "version-update:semver-patch",
)

def calculate_update_type(last, nxt):
    # String.prototype.replace replaces the first occurrence only.
    last = (last or "").replace("v", "", 1)
    nxt = (nxt or "").replace("v", "", 1)
    if not last or not nxt or last == nxt:
        return ""
    last_parts = last.split(".")
    next_parts = nxt.split(".")
    if last_parts[0] != next_parts[0]:
        return "version-update:semver-major"
    if len(last_parts) < 2 or len(next_parts) < 2 or last_parts[1] != next_parts[1]:
        return "version-update:semver-minor"
    return "version-update:semver-patch"

def yaml_scalar(text, key):
    match = re.search(rf"(?m)^{re.escape(key)}:\s*(.*)$", text)
    if not match:
        return ""
    value = match.group(1).strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    return value

def parse_metadata_links(commit_message):
    # fetch-metadata parseMetadataLinks: grouped commits list each package as
    # "Updates `name` from A to B". The "from A" clause is optional.
    updates = {}
    updates_expr = re.compile(
        r"^Updates `(?P<dependencyName>\S+)` (?:from (?P<frm>\S+) )?to (?P<to>\S+)$",
        re.M,
    )
    for match in updates_expr.finditer(commit_message):
        name = match.group("dependencyName")
        entry = (match.group("frm") or "", match.group("to"))
        updates.setdefault(name, []).append(entry)
    return updates

msg = os.environ.get("UPDATE_MSG", "").replace("\r\n", "\n")
bump = re.search(r"^Bumps .* from (?P<frm>v?\d[^ ]*) to (?P<to>v?\d[^ ]*)\.$", msg, re.M)
update = re.search(
    r"^Update .* requirement from \S*? ?(?P<frm>v?\d\S*) to \S*? ?(?P<to>v?\d\S*)$",
    msg,
    re.M,
)
yaml_match = re.search(r"^---\n(?P<dependencies>[\s\S]*?)\n^\.\.\.(?:\n|$)", msg, re.M)
if not yaml_match:
    raise SystemExit(0)

block = yaml_match.group("dependencies")
items = []
current = None
in_list = False
for line in block.splitlines():
    if re.match(r"^updated-dependencies:\s*$", line):
        in_list = True
        continue
    if not in_list:
        continue
    if re.match(r"^[A-Za-z0-9_-]+:", line):
        break
    item_match = re.match(r"^- (.*)$", line)
    if item_match:
        if current is not None:
            items.append(current)
        current = [item_match.group(1)]
        continue
    if current is not None and (line.startswith(" ") or line.strip() == ""):
        current.append(line.strip())
if current is not None:
    items.append(current)

if not items:
    raise SystemExit(0)

prev = bump.group("frm") if bump else (update.group("frm") if update else "")
nxt = bump.group("to") if bump else (update.group("to") if update else "")
updated_versions = parse_metadata_links(msg)
name_counters = {}

found = []
for index, item_lines in enumerate(items):
    text = "\n".join(item_lines)
    name = yaml_scalar(text, "dependency-name")
    name_index = name_counters.get(name, 0)
    name_counters[name] = name_index + 1
    type_match = re.search(r"(?m)^update-type:\s*['\"]?([^'\"\s#]+)", text)
    if type_match:
        found.append(type_match.group(1))
        continue

    version_list = updated_versions.get(name) or []
    updated_version = version_list[name_index] if name_index < len(version_list) else None
    dependency_version = yaml_scalar(text, "dependency-version")

    if updated_version:
        # Mirror fetch-metadata: previous version comes from the Updates line;
        # next version prefers dependency-version, then the Updates "to".
        last_version = updated_version[0] or (prev if index == 0 else "")
        next_version = dependency_version or updated_version[1] or (nxt if index == 0 else "")
        found.append(calculate_update_type(last_version, next_version))
    elif index == 0:
        found.append(calculate_update_type(prev, nxt))
    else:
        found.append("")

for level in PRIORITY:
    if level in found:
        print(level)
        break
PY
}

ensure_label() {
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry run: would ensure label '$REQUIRED_LABEL' exists."
    return 0
  fi
  gh label create "$REQUIRED_LABEL" \
    --repo "$REPO" \
    --color 0e8a16 \
    --description "Dependabot PR eligible for strict auto-merge" \
    --force
}

add_label() {
  local number="$1"
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry run: would add label '$REQUIRED_LABEL' to PR #$number."
    return 0
  fi
  gh pr edit "$number" --repo "$REPO" --add-label "$REQUIRED_LABEL"
}

remove_label() {
  local number="$1"
  local err
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry run: would remove label '$REQUIRED_LABEL' from PR #$number if present."
    return 0
  fi
  # Absent label is the normal case for a PR that was never eligible.
  if ! err=$(gh pr edit "$number" --repo "$REPO" --remove-label "$REQUIRED_LABEL" 2>&1); then
    echo "Label remove on PR #$number: $err"
    return 0
  fi
}

skip() {
  echo "$1"
  skipped_count=$((skipped_count + 1))
  return 0
}

list_prs() {
  local numbers
  case "$MODE" in
    workflow_run)
      numbers=$(gh pr list --repo "$REPO" --head "$HEAD_BRANCH" --state open \
        --json number --jq '.[0].number // empty') || return 1
      ;;
    dispatch)
      if [[ -n "${PR_NUMBER:-}" ]]; then
        numbers="$PR_NUMBER"
      else
        numbers=$(gh api --paginate "repos/$REPO/pulls?state=open&per_page=100" \
          --jq '.[] | select(.head.ref | startswith("dependabot/")) | .number') || return 1
      fi
      ;;
    *)
      echo "Unsupported MODE '$MODE'." >&2
      return 1
      ;;
  esac
  if [[ -n "$numbers" ]]; then
    printf '%s\n' "$numbers" | sort -n -u
  fi
}

# Returns 0 when every gate passes, 2 when the PR must stay open, 1 on error.
evaluate_check_gate() {
  local sha="$1"
  local number="$2"
  local checks filtered incomplete blocking status status_total status_state
  local owner name unresolved

  checks=$(gh api --paginate "repos/$REPO/commits/$sha/check-runs" \
    --jq '.check_runs[] | {name, status, conclusion}') || return 1

  if [[ -z "$checks" ]]; then
    echo "No relevant check runs found for $sha; refusing to merge."
    return 2
  fi

  filtered=$(printf '%s\n' "$checks" | jq -c --argjson ex "$EXCLUDE_CHECKS" \
    'select((.name) as $n | ($ex | index($n)) | not)') || return 1

  if [[ -z "$filtered" ]]; then
    echo "No relevant check runs found for $sha after exclusions; refusing to merge."
    return 2
  fi

  echo "Relevant checks:"
  printf '%s\n' "$filtered" | jq -r '"  - \(.name): \(.status)/\(.conclusion // "n/a")"'

  incomplete=$(printf '%s\n' "$filtered" | jq -rc 'select(.status != "completed")') || return 1
  if [[ -n "$incomplete" ]]; then
    echo "Some checks are still running; will re-evaluate when they finish."
    printf '%s\n' "$incomplete" | jq -r '"  - \(.name): \(.status)/\(.conclusion // "n/a")"'
    return 2
  fi

  # success or neutral only. neutral is what healthy CodeQL default setup
  # reports. failure, cancelled, timed_out, skipped, action_required, stale,
  # startup_failure, and null still block.
  blocking=$(printf '%s\n' "$filtered" | jq -rc \
    'select(.conclusion != "success" and .conclusion != "neutral")') || return 1
  if [[ -n "$blocking" ]]; then
    echo "Gate failed -- the following checks are not passing (success/neutral):"
    printf '%s\n' "$blocking" | jq -r '"  - \(.name): \(.conclusion // "n/a")"'
    return 2
  fi

  status=$(gh api "repos/$REPO/commits/$sha/status" \
    --jq '{state: .state, total: .total_count}') || return 1
  status_total=$(jq -r '.total' <<<"$status")
  status_state=$(jq -r '.state' <<<"$status")
  if ! [[ "$status_total" =~ ^[0-9]+$ ]]; then
    echo "Could not read commit statuses for $sha; refusing to merge."
    return 2
  fi
  # No legacy statuses: combined state is often "pending" with total 0.
  if [[ "$status_total" -gt 0 && "$status_state" != "success" ]]; then
    echo "Commit statuses not all green (state=$status_state, total=$status_total); skipping."
    return 2
  fi

  owner="${REPO%/*}"
  name="${REPO#*/}"
  # $owner/$name/$pr/$endCursor below are GraphQL variables, not shell.
  # shellcheck disable=SC2016
  unresolved=$(gh api graphql --paginate \
    -F owner="$owner" -F name="$name" -F pr="$number" \
    -f query='
      query($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $pr) {
            reviewThreads(first: 100, after: $endCursor) {
              nodes { isResolved }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
      }' \
    --jq '.data.repository.pullRequest.reviewThreads.nodes[]
          | select(.isResolved == false) | .isResolved' \
    | wc -l | tr -d ' ') || return 1
  if ! [[ "$unresolved" =~ ^[0-9]+$ ]]; then
    echo "Could not count review threads on PR #$number; refusing to merge."
    return 2
  fi
  if [[ "$unresolved" -gt 0 ]]; then
    echo "PR #$number has $unresolved unresolved review thread(s); skipping."
    return 2
  fi
  return 0
}

evaluate_pr() {
  local number="$1"
  local meta sha state author draft branch commit_json login verified message
  local update_type eligible fresh fresh_sha fresh_state fresh_draft mergeable merge_out gate_rc

  echo "---- PR #$number ----"
  meta=$(gh pr view "$number" --repo "$REPO" \
    --json headRefOid,state,author,isDraft,headRefName \
    --jq '{sha:.headRefOid,state:.state,author:.author.login,draft:.isDraft,branch:.headRefName}') || return 1

  sha=$(jq -r '.sha' <<<"$meta")
  state=$(jq -r '.state' <<<"$meta" | tr '[:lower:]' '[:upper:]')
  author=$(jq -r '.author' <<<"$meta")
  draft=$(jq -r '.draft' <<<"$meta")
  branch=$(jq -r '.branch' <<<"$meta")

  if [[ "$state" != "OPEN" ]]; then
    skip "PR #$number is $state; skipping."
    return 0
  fi
  if ! author_is_dependabot "$author"; then
    skip "PR #$number author is $author; skipping."
    return 0
  fi
  if [[ "$branch" != dependabot/* ]]; then
    skip "PR #$number branch $branch is not a dependabot/* branch; skipping."
    return 0
  fi
  if [[ "$MODE" == "workflow_run" && "$sha" != "$HEAD_SHA" ]]; then
    skip "Stale run: PR #$number head moved ($HEAD_SHA -> $sha); skipping."
    return 0
  fi

  commit_json=$(gh api "repos/$REPO/pulls/$number/commits?per_page=100" \
    --jq '.[0] // empty | {login: (.author.login // ""), verified: (.commit.verification.verified // false), message: .commit.message}') || return 1
  if [[ -z "$commit_json" ]]; then
    remove_label "$number" || return 1
    skip "PR #$number has no commits from Dependabot; not eligible."
    return 0
  fi

  login=$(jq -r '.login' <<<"$commit_json")
  verified=$(jq -r '.verified' <<<"$commit_json")
  message=$(jq -r '.message' <<<"$commit_json")

  eligible=false
  update_type=""
  if author_is_dependabot "$login" && [[ "$verified" == "true" ]]; then
    update_type=$(printf '%s' "$message" | dependabot_update_type) || return 1
    echo "Dependabot update type: ${update_type:-<none>}"
    case "$update_type" in
      version-update:semver-patch | version-update:semver-minor | version-update:semver-major)
        eligible=true
        ;;
    esac
  else
    echo "PR #$number first commit is not a verified Dependabot commit (author=${login:-<none>} verified=$verified)."
  fi

  if [[ "$eligible" != "true" ]]; then
    remove_label "$number" || return 1
    skip "PR #$number is not a semver version update; not eligible for auto-merge."
    return 0
  fi

  echo "Semver update ($update_type) -> marking eligible for auto-merge."
  add_label "$number" || return 1

  if [[ "$draft" == "true" ]]; then
    skip "PR #$number is a draft; labeled, not merged."
    return 0
  fi

  set +e
  evaluate_check_gate "$sha" "$number"
  gate_rc=$?
  set -e
  if [[ "$gate_rc" -eq 2 ]]; then
    skip "PR #$number left open; merge gates did not pass."
    return 0
  fi
  if [[ "$gate_rc" -ne 0 ]]; then
    return "$gate_rc"
  fi

  # Re-read before merge so a push during evaluation is skipped without
  # calling the merge API. The merge itself is still bound to $sha:
  # --match-head-commit makes GitHub reject the mutation if the head moved
  # after this read. CONFLICTING is a skip: bundler updates share
  # Gemfile.lock, and a sweep should continue with the PRs that still apply.
  fresh=$(gh pr view "$number" --repo "$REPO" \
    --json headRefOid,mergeable,isDraft,state \
    --jq '{sha:.headRefOid,mergeable:.mergeable,draft:.isDraft,state:.state}') || return 1
  fresh_sha=$(jq -r '.sha' <<<"$fresh")
  fresh_state=$(jq -r '.state' <<<"$fresh" | tr '[:lower:]' '[:upper:]')
  fresh_draft=$(jq -r '.draft' <<<"$fresh")
  mergeable=$(jq -r '.mergeable' <<<"$fresh")

  if [[ "$fresh_sha" != "$sha" ]]; then
    skip "PR #$number head moved during evaluation ($sha -> $fresh_sha); skipping."
    return 0
  fi
  if [[ "$fresh_state" != "OPEN" || "$fresh_draft" == "true" ]]; then
    skip "PR #$number is no longer an open non-draft; skipping."
    return 0
  fi
  if [[ "$mergeable" == "CONFLICTING" ]]; then
    skip "PR #$number has merge conflicts; leaving it open for Dependabot to rebase."
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry run: would squash-merge PR #$number and delete $branch."
    merged_count=$((merged_count + 1))
    return 0
  fi

  echo "All checks green and no unresolved reviews. Squash-merging PR #$number at $sha."
  if ! merge_out=$(gh pr merge "$number" --repo "$REPO" --squash --delete-branch --match-head-commit "$sha" 2>&1); then
    echo "$merge_out"
    if grep -Eqi 'not mergeable|merge conflict|cannot be cleanly created|conflict' <<<"$merge_out"; then
      skip "PR #$number is not mergeable; leaving it open for Dependabot to rebase."
      return 0
    fi
    # expectedHeadOid mismatch: a commit landed after the gates passed.
    if grep -Eqi 'does not match|head sha has changed|head branch was modified|expected head' <<<"$merge_out"; then
      skip "PR #$number head changed before merge; leaving the new commit for a later run."
      return 0
    fi
    echo "Failed to merge PR #$number." >&2
    return 1
  fi
  if [[ -n "$merge_out" ]]; then
    echo "$merge_out"
  fi
  merged_count=$((merged_count + 1))
  return 0
}

main() {
  local numbers number failed event

  merged_count=0
  skipped_count=0
  error_count=0

  : "${REPO:?REPO is required}"
  export GH_REPO="${GH_REPO:-$REPO}"
  MODE="${MODE:-}"

  event="${GITHUB_EVENT_NAME:-$MODE}"
  case "$event" in
    workflow_dispatch) MODE=dispatch ;;
    workflow_run) MODE=workflow_run ;;
    # MODE was already set by a caller that did not export GITHUB_EVENT_NAME.
    dispatch) ;;
    *)
      echo "Unsupported event '${event}'. Expected workflow_run or workflow_dispatch." >&2
      return 1
      ;;
  esac

  if [[ "$MODE" == "workflow_run" ]]; then
    if [[ -z "${HEAD_SHA:-}" || -z "${HEAD_BRANCH:-}" ]]; then
      echo "workflow_run is missing HEAD_SHA or HEAD_BRANCH." >&2
      return 1
    fi
    case "$HEAD_BRANCH" in
      dependabot/*) ;;
      *)
        echo "Branch $HEAD_BRANCH is not a Dependabot branch; nothing to do."
        return 0
        ;;
    esac
  fi

  if [[ "$MODE" == "dispatch" && -n "${PR_NUMBER:-}" && ! "$PR_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "pr_number must be digits, got: $PR_NUMBER" >&2
    return 1
  fi

  if ! jq -e 'type == "array"' <<<"$EXCLUDE_CHECKS" >/dev/null; then
    echo "EXCLUDE_CHECKS must be a JSON array." >&2
    return 1
  fi

  echo "Dependabot auto-merge ($MODE, dry_run=$DRY_RUN, repo=$REPO)"
  ensure_label || return 1

  numbers=$(list_prs) || return 1
  if [[ -z "$numbers" ]]; then
    if [[ "$MODE" == "workflow_run" ]]; then
      echo "No open PR for branch $HEAD_BRANCH; nothing to do."
    else
      echo "No open Dependabot pull requests to evaluate."
    fi
    echo "Done. merged=0 skipped=0 errors=0"
    return 0
  fi

  failed=0
  while IFS= read -r number; do
    [[ -z "$number" ]] && continue
    if ! evaluate_pr "$number"; then
      error_count=$((error_count + 1))
      failed=1
      echo "PR #$number hit an error; continuing with the rest."
    fi
  done <<<"$numbers"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Done. would_merge=$merged_count skipped=$skipped_count errors=$error_count"
  else
    echo "Done. merged=$merged_count skipped=$skipped_count errors=$error_count"
  fi
  return "$failed"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
