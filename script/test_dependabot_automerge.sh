#!/usr/bin/env bash
# Exercises the Dependabot auto-merge gate without talking to GitHub.
# A fake `gh` on PATH serves fixtures, so a regression in who may merge,
# which checks block, or which update types qualify fails here.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
source "$ROOT/.github/scripts/dependabot-automerge.sh"

passed=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local got="$1" want="$2" name="$3"
  if [[ "$got" != "$want" ]]; then
    fail "$name: expected [$want] got [$got]"
  fi
  passed=$((passed + 1))
}

assert_rc() {
  local got="$1" want="$2" name="$3"
  if [[ "$got" -ne "$want" ]]; then
    printf '%s\n' "$OUT" >&2
    fail "$name: exit $got, expected $want"
  fi
  passed=$((passed + 1))
}

assert_contains() {
  local haystack="$1" needle="$2" name="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf '%s\n' "$haystack" >&2
    fail "$name: missing [$needle]"
  fi
  passed=$((passed + 1))
}

assert_not_contains() {
  local haystack="$1" needle="$2" name="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf '%s\n' "$haystack" >&2
    fail "$name: unexpectedly found [$needle]"
  fi
  passed=$((passed + 1))
}

PG_MESSAGE=$(cat << 'EOF'
build(deps): bump pg from 1.7.0 to 1.7.1

Bumps [pg](https://github.com/ged/ruby-pg) from 1.7.0 to 1.7.1.
- [Changelog](https://github.com/ged/ruby-pg/blob/master/CHANGELOG.md)
- [Commits](https://github.com/ged/ruby-pg/compare/v1.7.0...v1.7.1)

---
updated-dependencies:
- dependency-name: pg
  dependency-version: 1.7.1
  dependency-type: direct:production
  update-type: version-update:semver-patch
...

Signed-off-by: dependabot[bot] <support@github.com>
EOF
)

message_with_type() {
  local update_type="$1"
  cat << EOF
build(deps): bump example

Bumps example from 1.2.3 to 1.2.4.

---
updated-dependencies:
- dependency-name: example
  dependency-version: 1.2.4
  dependency-type: direct:production
  update-type: ${update_type}
...
EOF
}

# --- update-type parser (fetch-metadata maxSemver) ---

got=$(printf '%s' "$PG_MESSAGE" | dependabot_update_type)
assert_eq "$got" "version-update:semver-patch" "real pg commit message"

got=$(printf '%s' "$(message_with_type version-update:semver-minor)" | dependabot_update_type)
assert_eq "$got" "version-update:semver-minor" "minor"

got=$(printf '%s' "$(message_with_type version-update:semver-major)" | dependabot_update_type)
assert_eq "$got" "version-update:semver-major" "major"

got=$(printf '%s' "$(message_with_type version-update:semver-non-semver)" | dependabot_update_type)
assert_eq "$got" "" "non-semver is not eligible"

GROUP=$(cat << 'EOF'
Bumps several dependencies.

---
updated-dependencies:
- dependency-name: foo
  dependency-version: 2.0.0
  dependency-type: direct:production
  update-type: version-update:semver-major
- dependency-name: bar
  dependency-version: 1.2.4
  dependency-type: direct:production
  update-type: version-update:semver-patch
...
EOF
)
got=$(printf '%s' "$GROUP" | dependabot_update_type)
assert_eq "$got" "version-update:semver-major" "grouped update uses the highest semver class"

MIXED=$(cat << 'EOF'
Bumps several dependencies.

---
updated-dependencies:
- dependency-name: foo
  dependency-version: 1.2.4
  dependency-type: direct:production
  update-type: version-update:semver-patch
- dependency-name: bar
  dependency-version: 9.0.0
  dependency-type: direct:production
  update-type: version-update:semver-non-semver
...
EOF
)
got=$(printf '%s' "$MIXED" | dependabot_update_type)
assert_eq "$got" "version-update:semver-patch" "a semver class still wins over an unknown type"

FALLBACK=$(cat << 'EOF'
Bumps example from 1.2.3 to 2.0.0.

---
updated-dependencies:
- dependency-name: example
  dependency-version: 2.0.0
  dependency-type: direct:production
...
EOF
)
got=$(printf '%s' "$FALLBACK" | dependabot_update_type)
assert_eq "$got" "version-update:semver-major" "missing update-type falls back to the bump range"

REQ=$(cat << 'EOF'
Update example requirement from ~> 1.2.3 to ~> 1.3.0

---
updated-dependencies:
- dependency-name: example
  dependency-version: 1.3.0
  dependency-type: direct:production
...
EOF
)
got=$(printf '%s' "$REQ" | dependabot_update_type)
assert_eq "$got" "version-update:semver-minor" "requirement bump without update-type"

# Exact first-commit message from grouped security update PR #836. Dependabot
# omitted update-type; fetch-metadata classifies it from the Updates line.
WS_GROUP=$(cat << 'EOF'
build(deps-dev): bump ws

Bumps the npm_and_yarn group with 1 update in the / directory: [ws](https://github.com/websockets/ws).


Updates `ws` from 8.21.0 to 8.23.4
- [Release notes](https://github.com/websockets/ws/releases)
- [Commits](https://github.com/websockets/ws/compare/8.21.0...8.23.4)

---
updated-dependencies:
- dependency-name: ws
  dependency-version: 8.23.4
  dependency-type: indirect
  dependency-group: npm_and_yarn
...

Signed-off-by: dependabot[bot] <support@github.com>
EOF
)
got=$(printf '%s' "$WS_GROUP" | dependabot_update_type)
assert_eq "$got" "version-update:semver-minor" "grouped #836 ws bump is a minor update"

GROUPED_MIXED=$(cat << 'EOF'
build(deps): bump the npm_and_yarn group

Bumps the npm_and_yarn group with 2 updates in the / directory: [left-pad](https://example.com/left-pad) and [ws](https://github.com/websockets/ws).


Updates `left-pad` from 1.3.0 to 1.3.1
- [Release notes](https://example.com/left-pad/releases)

Updates `ws` from 7.5.9 to 8.23.4
- [Release notes](https://github.com/websockets/ws/releases)

---
updated-dependencies:
- dependency-name: left-pad
  dependency-version: 1.3.1
  dependency-type: indirect
  dependency-group: npm_and_yarn
- dependency-name: ws
  dependency-version: 8.23.4
  dependency-type: indirect
  dependency-group: npm_and_yarn
...
EOF
)
got=$(printf '%s' "$GROUPED_MIXED" | dependabot_update_type)
assert_eq "$got" "version-update:semver-major" "grouped patch plus major uses the highest semver class"

GROUPED_EQUAL=$(cat << 'EOF'
build(deps): bump the npm_and_yarn group

Bumps the npm_and_yarn group with 1 update in the / directory: [ws](https://github.com/websockets/ws).


Updates `ws` from 8.21.0 to 8.21.0

---
updated-dependencies:
- dependency-name: ws
  dependency-version: 8.21.0
  dependency-type: indirect
  dependency-group: npm_and_yarn
...
EOF
)
got=$(printf '%s' "$GROUPED_EQUAL" | dependabot_update_type)
assert_eq "$got" "" "grouped update with equal versions is not a semver update"

GROUPED_UNPARSABLE=$(cat << 'EOF'
build(deps): bump the npm_and_yarn group

Bumps the npm_and_yarn group with 1 update in the / directory: [ws](https://github.com/websockets/ws).


Updates `ws` to 8.23.4

---
updated-dependencies:
- dependency-name: ws
  dependency-version: 8.23.4
  dependency-type: indirect
  dependency-group: npm_and_yarn
...
EOF
)
got=$(printf '%s' "$GROUPED_UNPARSABLE" | dependabot_update_type)
assert_eq "$got" "" "grouped update without a previous version is not a semver update"

GROUPED_NO_LINE=$(cat << 'EOF'
build(deps): bump the npm_and_yarn group

Bumps the npm_and_yarn group with 1 update in the / directory: [ws](https://github.com/websockets/ws).

---
updated-dependencies:
- dependency-name: ws
  dependency-version: 8.23.4
  dependency-type: indirect
  dependency-group: npm_and_yarn
...
EOF
)
got=$(printf '%s' "$GROUPED_NO_LINE" | dependabot_update_type)
assert_eq "$got" "" "grouped update without an Updates line stays ineligible"

got=$(printf '%s' "not a dependabot commit" | dependabot_update_type)
assert_eq "$got" "" "commit without metadata"

if author_is_dependabot "dependabot[bot]" && author_is_dependabot "app/dependabot"; then
  passed=$((passed + 1))
else
  fail "dependabot author logins"
fi
if author_is_dependabot "someone"; then
  fail "human author was accepted"
fi
passed=$((passed + 1))

# --- workflow files ---

# Comments may name the event. A trigger key must not.
if grep -R -n -E '^[[:space:]]*pull_request_target:' "$ROOT/.github/workflows"; then
  fail "pull_request_target trigger is still present"
fi
passed=$((passed + 1))
if [[ -e "$ROOT/.github/workflows/dependabot-automerge-label.yml" ]]; then
  fail "labeler workflow still exists"
fi
passed=$((passed + 1))
if ! grep -q "workflow_dispatch" "$ROOT/.github/workflows/dependabot-automerge.yml"; then
  fail "workflow_dispatch trigger missing"
fi
passed=$((passed + 1))
workflow="$ROOT/.github/workflows/dependabot-automerge.yml"
if ! grep -q "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)" "$workflow"; then
  fail "workflow_dispatch is not limited to the default branch"
fi
passed=$((passed + 1))
if ! grep -q 'ref: ${{ github.event.repository.default_branch }}' "$workflow"; then
  fail "checkout is not pinned to the default branch"
fi
passed=$((passed + 1))

# --- gh fixture runner ---

ORIG_PATH=$PATH
TMP=
OUT=
RC=0

cleanup() {
  if [[ -n "${TMP:-}" && -d "$TMP" ]]; then
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

install_mock() {
  cat > "$TMP/bin/gh" << 'PY'
#!/usr/bin/env python3
import json, os, re, subprocess, sys

argv = sys.argv[1:]
with open(os.environ["MOCK_LOG"], "a") as log:
    log.write(" ".join(argv) + "\n")

jq_filter = None
if "--jq" in argv:
    i = argv.index("--jq")
    jq_filter = argv[i + 1]
    del argv[i:i + 2]

def take(flag):
    if flag in argv:
        i = argv.index(flag)
        del argv[i:i + 2]

for flag in ("--repo", "--json", "--head", "--state", "--color", "--description",
             "--add-label", "--remove-label", "-F", "-f"):
    while flag in argv:
        take(flag)
while "--paginate" in argv:
    argv.remove("--paginate")
for flag in ("--force", "--squash", "--delete-branch"):
    while flag in argv:
        argv.remove(flag)

def emit(data):
    raw = data if isinstance(data, str) else json.dumps(data)
    if jq_filter is None:
        sys.stdout.write(raw)
        if not raw.endswith("\n"):
            sys.stdout.write("\n")
        return
    proc = subprocess.run(["jq", "-r", jq_filter], input=raw, text=True, capture_output=True)
    sys.stdout.write(proc.stdout)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)

def load(name):
    path = os.path.join(os.environ["FIXTURE"], name)
    with open(path) as fh:
        return json.load(fh)

fix = os.environ["FIXTURE"]
cmd = argv[0] if argv else ""

if cmd == "label":
    sys.exit(0)

if cmd == "pr" and len(argv) > 1 and argv[1] == "edit":
    with open(os.environ["LABEL_LOG"], "a") as log:
        log.write(" ".join(sys.argv[1:]) + "\n")
    sys.exit(0)

if cmd == "pr" and len(argv) > 1 and argv[1] == "merge":
    with open(os.environ["MERGE_LOG"], "a") as log:
        log.write(" ".join(sys.argv[1:]) + "\n")
    if os.environ.get("MOCK_MERGE_FAIL"):
        sys.stderr.write(os.environ.get("MOCK_MERGE_STDERR", "not mergeable\n"))
        sys.exit(1)
    sys.stdout.write("merged\n")
    sys.exit(0)

if cmd == "pr" and len(argv) > 1 and argv[1] == "view":
    number = argv[2]
    data = load(f"pr_{number}.json")
    counter = os.path.join(fix, f"views_{number}")
    seen = int(open(counter).read()) if os.path.exists(counter) else 0
    with open(counter, "w") as fh:
        fh.write(str(seen + 1))
    if seen >= 1 and os.environ.get("MOCK_MOVE_SHA"):
        data = dict(data)
        data["headRefOid"] = os.environ["MOCK_MOVE_SHA"]
    emit(data)
    sys.exit(0)

if cmd == "pr" and len(argv) > 1 and argv[1] == "list":
    emit(load("pr_list.json"))
    sys.exit(0)

if cmd == "api" and "graphql" in sys.argv[1:]:
    number = None
    for arg in sys.argv[1:]:
        if arg.startswith("pr="):
            number = arg.split("=", 1)[1]
    if number is None:
        sys.stderr.write("graphql call missing pr=\n")
        sys.exit(1)
    emit(load(f"threads_{number}.json"))
    sys.exit(0)

if cmd == "api" and len(argv) > 1:
    url = argv[1]
    pulls = re.search(r"/pulls\?", url)
    commits = re.search(r"/pulls/(\d+)/commits", url)
    checks = re.search(r"/commits/([^/]+)/check-runs", url)
    status = re.search(r"/commits/([^/]+)/status$", url)
    if pulls:
        emit(load("pulls.json"))
    elif commits:
        emit(load(f"commits_{commits.group(1)}.json"))
    elif checks:
        emit(load(f"checks_{checks.group(1)}.json"))
    elif status:
        emit(load(f"status_{status.group(1)}.json"))
    else:
        sys.stderr.write(f"unexpected api url {url}\n")
        sys.exit(1)
    sys.exit(0)

sys.stderr.write("unexpected gh command: " + " ".join(sys.argv[1:]) + "\n")
sys.exit(1)
PY
  chmod +x "$TMP/bin/gh"
}

write_json() {
  local name="$1"
  local body="$2"
  printf '%s\n' "$body" > "$FIXTURE/$name"
}

default_message() {
  printf '%s' "$PG_MESSAGE"
}

setup_case() {
  cleanup
  TMP=$(mktemp -d)
  FIXTURE="$TMP/fix"
  mkdir -p "$FIXTURE" "$TMP/bin"
  export FIXTURE TMP
  export MOCK_LOG="$TMP/mock.log"
  export LABEL_LOG="$TMP/label.log"
  export MERGE_LOG="$TMP/merge.log"
  : > "$MOCK_LOG"
  : > "$LABEL_LOG"
  : > "$MERGE_LOG"
  unset MOCK_MOVE_SHA MOCK_MERGE_FAIL MOCK_MERGE_STDERR
  install_mock
  export PATH="$TMP/bin:$ORIG_PATH"
  export REPO="brianlane/bizblasts"
  export GH_REPO="$REPO"
  export GITHUB_EVENT_NAME="workflow_run"
  export HEAD_BRANCH="dependabot/bundler/pg-1.7.1"
  export HEAD_SHA="abc111"
  export PR_NUMBER=""
  export DRY_RUN="false"
  export REQUIRED_LABEL="dependabot-automerge"
  export EXCLUDE_CHECKS='["deploy","label-dependabot","Dependabot automerge label"]'
  unset MODE
  write_pr 796 "app/dependabot" "dependabot/bundler/pg-1.7.1" "abc111" "false" "OPEN" "MERGEABLE"
  write_commits 796 "dependabot[bot]" "true" "$(default_message)"
  write_checks abc111 "$(success_checks)"
  write_status abc111 "pending" 0
  write_threads 796 "[]"
  write_json pr_list.json '[{"number":796}]'
}

write_pr() {
  local number="$1" author="$2" branch="$3" sha="$4" draft="$5" state="$6" mergeable="$7"
  python3 - "$FIXTURE/pr_${number}.json" "$author" "$branch" "$sha" "$draft" "$state" "$mergeable" << 'PY'
import json, sys
path, author, branch, sha, draft, state, mergeable = sys.argv[1:]
json.dump({
    "headRefOid": sha,
    "state": state,
    "author": {"login": author},
    "isDraft": draft == "true",
    "headRefName": branch,
    "mergeable": mergeable,
}, open(path, "w"))
PY
}

write_commits() {
  local number="$1" login="$2" verified="$3" message="$4"
  python3 - "$FIXTURE/commits_${number}.json" "$login" "$verified" "$message" << 'PY'
import json, sys
path, login, verified, message = sys.argv[1:]
author = {"login": login} if login else None
json.dump([{
    "author": author,
    "commit": {
        "message": message,
        "verification": {"verified": verified == "true", "reason": "valid" if verified == "true" else "unsigned"},
    },
}], open(path, "w"))
PY
}

write_checks() {
  local sha="$1" body="$2"
  write_json "checks_${sha}.json" "{\"check_runs\": $body}"
}

write_status() {
  local sha="$1" state="$2" total="$3"
  write_json "status_${sha}.json" "{\"state\": \"$state\", \"total_count\": $total, \"statuses\": []}"
}

write_threads() {
  local number="$1" nodes="$2"
  write_json "threads_${number}.json" "{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{\"nodes\": $nodes, \"pageInfo\":{\"hasNextPage\": false, \"endCursor\": null}}}}}}"
}

success_checks() {
  cat << 'EOF'
[
  {"name": "build", "status": "completed", "conclusion": "success"},
  {"name": "CodeQL", "status": "completed", "conclusion": "neutral"},
  {"name": "deploy", "status": "completed", "conclusion": "skipped"},
  {"name": "label-dependabot", "status": "completed", "conclusion": "failure"},
  {"name": "Dependabot automerge label", "status": "completed", "conclusion": "startup_failure"}
]
EOF
}

run_main() {
  set +e
  OUT=$(main 2>&1)
  RC=$?
  set -e
}

# Happy path: verified semver patch, neutral CodeQL, ignored labeler failures.
setup_case
run_main
assert_rc "$RC" 0 "happy path exit"
assert_contains "$OUT" "Done. merged=1 skipped=0 errors=0" "happy path summary"
assert_contains "$(cat "$LABEL_LOG")" "--add-label dependabot-automerge" "happy path labels"
assert_contains "$(cat "$MERGE_LOG")" "pr merge 796" "happy path merges"
assert_contains "$(cat "$MERGE_LOG")" "--squash" "happy path squashes"
assert_contains "$(cat "$MERGE_LOG")" "--delete-branch" "happy path deletes branch"
assert_contains "$(cat "$MERGE_LOG")" "--match-head-commit abc111" "happy path is bound to the checked SHA"
assert_contains "$(cat "$MOCK_LOG")" "--head dependabot/bundler/pg-1.7.1" "workflow_run selects the head branch"

# PR author dependabot[bot] is accepted as well as app/dependabot.
setup_case
write_pr 796 "dependabot[bot]" "dependabot/bundler/pg-1.7.1" "abc111" "false" "OPEN" "MERGEABLE"
run_main
assert_rc "$RC" 0 "dependabot[bot] author exit"
assert_contains "$OUT" "merged=1" "dependabot[bot] author merges"

# Minor and major are both in policy.
setup_case
write_commits 796 "dependabot[bot]" "true" "$(message_with_type version-update:semver-major)"
run_main
assert_contains "$OUT" "version-update:semver-major" "major is recognized"
assert_contains "$OUT" "merged=1" "major merges"

setup_case
write_commits 796 "dependabot[bot]" "true" "$(message_with_type version-update:semver-minor)"
run_main
assert_contains "$OUT" "merged=1" "minor merges"

# Grouped security updates omit update-type; the Updates line still qualifies.
setup_case
write_commits 796 "dependabot[bot]" "true" "$WS_GROUP"
run_main
assert_contains "$OUT" "version-update:semver-minor" "grouped #836 update type"
assert_contains "$OUT" "merged=1" "grouped #836 minor merges"

# Non-semver removes the marker and does not merge.
setup_case
write_commits 796 "dependabot[bot]" "true" "$(message_with_type version-update:semver-non-semver)"
run_main
assert_rc "$RC" 0 "non-semver exit"
assert_contains "$OUT" "skipped=1" "non-semver skipped"
assert_contains "$(cat "$LABEL_LOG")" "--remove-label dependabot-automerge" "non-semver removes label"
assert_eq "$(cat "$MERGE_LOG")" "" "non-semver does not merge"

# Unverified or non-Dependabot commits are not eligible.
setup_case
write_commits 796 "dependabot[bot]" "false" "$PG_MESSAGE"
run_main
assert_contains "$OUT" "not a verified Dependabot commit" "unverified commit"
assert_eq "$(cat "$MERGE_LOG")" "" "unverified does not merge"
assert_contains "$(cat "$LABEL_LOG")" "--remove-label" "unverified removes label"

setup_case
write_commits 796 "human" "true" "$PG_MESSAGE"
run_main
assert_eq "$(cat "$MERGE_LOG")" "" "foreign commit author does not merge"

# Human PRs and non-dependabot branches are ignored, labels untouched.
setup_case
write_pr 796 "octocat" "dependabot/bundler/pg-1.7.1" "abc111" "false" "OPEN" "MERGEABLE"
run_main
assert_contains "$OUT" "author is octocat" "human author skipped"
assert_eq "$(cat "$LABEL_LOG")" "" "human author does not relabel"
assert_eq "$(cat "$MERGE_LOG")" "" "human author does not merge"

setup_case
export GITHUB_EVENT_NAME="workflow_dispatch"
export PR_NUMBER="796"
write_pr 796 "app/dependabot" "feature/not-dependabot" "abc111" "false" "OPEN" "MERGEABLE"
run_main
assert_contains "$OUT" "not a dependabot/* branch" "non-dependabot branch"
assert_eq "$(cat "$MERGE_LOG")" "" "non-dependabot branch does not merge"

# Drafts are labeled and not merged.
setup_case
write_pr 796 "app/dependabot" "dependabot/bundler/pg-1.7.1" "abc111" "true" "OPEN" "MERGEABLE"
run_main
assert_contains "$OUT" "draft" "draft skipped"
assert_contains "$(cat "$LABEL_LOG")" "--add-label" "draft is labeled"
assert_eq "$(cat "$MERGE_LOG")" "" "draft is not merged"
assert_not_contains "$(cat "$MOCK_LOG")" "check-runs" "draft does not read checks"

# Stale workflow_run SHA, and a push that lands before merge.
setup_case
export HEAD_SHA="oldsha"
run_main
assert_contains "$OUT" "Stale run" "stale sha"
assert_eq "$(cat "$MERGE_LOG")" "" "stale sha does not merge"

setup_case
export MOCK_MOVE_SHA="newsha"
run_main
assert_contains "$OUT" "head moved during evaluation" "sha changed before merge"
assert_eq "$(cat "$MERGE_LOG")" "" "moved sha does not merge"

# Check conclusions.
setup_case
write_checks abc111 '[{"name":"build","status":"completed","conclusion":"failure"}]'
run_main
assert_contains "$OUT" "Gate failed" "failing check"
assert_eq "$(cat "$MERGE_LOG")" "" "failing check does not merge"

setup_case
write_checks abc111 '[{"name":"build","status":"completed","conclusion":"success"},{"name":"build","status":"completed","conclusion":"failure"}]'
run_main
assert_eq "$(cat "$MERGE_LOG")" "" "an earlier failed attempt still blocks"

setup_case
write_checks abc111 '[{"name":"build","status":"in_progress","conclusion":null}]'
run_main
assert_contains "$OUT" "still running" "incomplete check"
assert_eq "$(cat "$MERGE_LOG")" "" "incomplete check does not merge"

setup_case
write_checks abc111 '[{"name":"build","status":"completed","conclusion":"skipped"}]'
run_main
assert_eq "$(cat "$MERGE_LOG")" "" "skipped check blocks"

setup_case
write_checks abc111 '[{"name":"build","status":"completed","conclusion":"startup_failure"}]'
run_main
assert_eq "$(cat "$MERGE_LOG")" "" "startup_failure on a real check blocks"

setup_case
write_checks abc111 '[{"name":"deploy","status":"completed","conclusion":"failure"},{"name":"label-dependabot","status":"completed","conclusion":"startup_failure"}]'
run_main
assert_contains "$OUT" "after exclusions" "ignored checks alone do not count"
assert_eq "$(cat "$MERGE_LOG")" "" "empty relevant checks refuse the merge"

setup_case
write_checks abc111 '[]'
run_main
assert_contains "$OUT" "No relevant check runs" "no check runs"
assert_eq "$(cat "$MERGE_LOG")" "" "no check runs does not merge"

# Legacy commit statuses.
setup_case
write_status abc111 "failure" 2
run_main
assert_contains "$OUT" "Commit statuses not all green" "red legacy status"
assert_eq "$(cat "$MERGE_LOG")" "" "red legacy status does not merge"

setup_case
write_status abc111 "success" 2
run_main
assert_contains "$OUT" "merged=1" "green legacy statuses merge"

setup_case
write_status abc111 "pending" 0
run_main
assert_contains "$OUT" "merged=1" "pending combined status with zero statuses merges"

# Review threads.
setup_case
write_threads 796 '[{"isResolved": false}, {"isResolved": true}]'
run_main
assert_contains "$OUT" "unresolved review thread" "unresolved thread"
assert_eq "$(cat "$MERGE_LOG")" "" "unresolved thread does not merge"

setup_case
write_threads 796 '[{"isResolved": true}]'
run_main
assert_contains "$OUT" "merged=1" "resolved threads merge"

# Conflicts are reported and do not fail the sweep.
setup_case
write_pr 796 "app/dependabot" "dependabot/bundler/pg-1.7.1" "abc111" "false" "OPEN" "CONFLICTING"
run_main
assert_rc "$RC" 0 "conflict exit"
assert_contains "$OUT" "merge conflicts" "conflict message"
assert_eq "$(cat "$MERGE_LOG")" "" "conflict does not call merge"
assert_contains "$OUT" "errors=0" "conflict is not an error"

setup_case
export MOCK_MERGE_FAIL=1
export MOCK_MERGE_STDERR="GraphQL: Pull Request is not mergeable: conflict"
run_main
assert_rc "$RC" 0 "merge-command conflict exit"
assert_contains "$OUT" "not mergeable" "merge-command conflict message"
assert_contains "$OUT" "errors=0" "merge-command conflict is not an error"

# A push after the SHA re-read is rejected by --match-head-commit and is not an error.
setup_case
export MOCK_MERGE_FAIL=1
export MOCK_MERGE_STDERR="GraphQL: Head SHA has changed (expected head oid does not match)"
run_main
assert_rc "$RC" 0 "moved head during merge exit"
assert_contains "$OUT" "head changed before merge" "moved head during merge message"
assert_contains "$OUT" "errors=0" "moved head during merge is not an error"
assert_contains "$(cat "$MERGE_LOG")" "--match-head-commit abc111" "moved head merge was bound to the checked SHA"

# A non-conflict merge failure fails the run.
setup_case
export MOCK_MERGE_FAIL=1
export MOCK_MERGE_STDERR="HTTP 403: Resource not accessible by integration"
run_main
assert_rc "$RC" 1 "permission failure exit"
assert_contains "$OUT" "errors=1" "permission failure counted"

# Closed PRs are skipped.
setup_case
write_pr 796 "app/dependabot" "dependabot/bundler/pg-1.7.1" "abc111" "false" "CLOSED" "UNKNOWN"
run_main
assert_contains "$OUT" "is CLOSED" "closed pr"
assert_eq "$(cat "$MERGE_LOG")" "" "closed pr does not merge"

# Manual sweep and single-PR dispatch.
setup_case
export GITHUB_EVENT_NAME="workflow_dispatch"
export PR_NUMBER=""
export HEAD_SHA=""
export HEAD_BRANCH=""
write_pr 10 "app/dependabot" "dependabot/bundler/left" "sha10" "false" "OPEN" "MERGEABLE"
write_pr 11 "app/dependabot" "dependabot/bundler/right" "sha11" "false" "OPEN" "MERGEABLE"
write_commits 10 "dependabot[bot]" "true" "$(message_with_type version-update:semver-patch)"
write_commits 11 "dependabot[bot]" "true" "$(message_with_type version-update:semver-non-semver)"
write_checks sha10 "$(success_checks)"
write_status sha10 "pending" 0
write_threads 10 "[]"
write_json pulls.json '[
  {"number": 11, "head": {"ref": "dependabot/bundler/right"}},
  {"number": 12, "head": {"ref": "feature/human"}},
  {"number": 10, "head": {"ref": "dependabot/bundler/left"}}
]'
run_main
assert_rc "$RC" 0 "sweep exit"
assert_contains "$OUT" "merged=1 skipped=1 errors=0" "sweep merges only the semver PR"
assert_contains "$(cat "$MERGE_LOG")" "pr merge 10" "sweep merges the patch PR"
assert_contains "$(cat "$MERGE_LOG")" "--match-head-commit sha10" "sweep is bound to the checked SHA"
assert_not_contains "$(cat "$MERGE_LOG")" "pr merge 11" "sweep does not merge the non-semver PR"
assert_not_contains "$OUT" "PR #12" "sweep ignores non-dependabot branches"

setup_case
export GITHUB_EVENT_NAME="workflow_dispatch"
export PR_NUMBER="10"
write_pr 10 "app/dependabot" "dependabot/bundler/left" "sha10" "false" "OPEN" "MERGEABLE"
write_commits 10 "dependabot[bot]" "true" "$(message_with_type version-update:semver-minor)"
write_checks sha10 "$(success_checks)"
write_status sha10 "pending" 0
write_threads 10 "[]"
run_main
assert_contains "$OUT" "merged=1" "single dispatch merges"
assert_not_contains "$(cat "$MOCK_LOG")" "pulls?state=open" "single dispatch does not list every PR"

setup_case
export GITHUB_EVENT_NAME="workflow_dispatch"
export PR_NUMBER="nope"
run_main
assert_rc "$RC" 1 "bad pr number exit"
assert_contains "$OUT" "must be digits" "bad pr number message"

# Dry run prints the decision and writes nothing.
setup_case
export DRY_RUN="true"
run_main
assert_rc "$RC" 0 "dry run exit"
assert_contains "$OUT" "would squash-merge PR #796" "dry run would merge"
assert_contains "$OUT" "would_merge=1" "dry run summary"
assert_eq "$(cat "$LABEL_LOG")" "" "dry run does not edit labels"
assert_eq "$(cat "$MERGE_LOG")" "" "dry run does not merge"

# workflow_run on a non-dependabot branch is a no-op.
setup_case
export HEAD_BRANCH="feature/human"
run_main
assert_rc "$RC" 0 "non-dependabot workflow_run exit"
assert_contains "$OUT" "nothing to do" "non-dependabot workflow_run message"
assert_eq "$(cat "$MERGE_LOG")" "" "non-dependabot workflow_run does not merge"

# No open PR for the branch.
setup_case
write_json pr_list.json '[]'
run_main
assert_rc "$RC" 0 "missing pr exit"
assert_contains "$OUT" "No open PR" "missing pr message"

echo "Passed $passed assertions."
