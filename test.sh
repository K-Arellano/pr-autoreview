#!/usr/bin/env bash
# Smoke test: runs review.sh's storage helpers and approval rule against a
# throwaway MySQL database. Posts nothing, touches no real data. ./test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
[ -f "$ROOT/config.env" ] && . "$ROOT/config.env"
: "${MYSQL_ARGS:=-uroot}"
TEST_DB=pr_autoreview_test

sed "s/pr_autoreview/$TEST_DB/" "$ROOT/db.sql" | mysql $MYSQL_ARGS
trap 'mysql $MYSQL_ARGS -e "DROP DATABASE IF EXISTS $TEST_DB"' EXIT

# Load the real helpers from review.sh, pointed at the test database.
fn() { # print one function's source; one-line functions end on their own line
  awk -v n="$1()" 'index($0, n) == 1 { f = 1 } f { print; if (/^}/ || (index($0, n) == 1 && /}$/)) exit }' "$ROOT/review.sh"
}
eval "$(fn db | sed "s/pr_autoreview/$TEST_DB/")"
eval "$(fn sqlstr)"; eval "$(fn emit)"; eval "$(fn prev_review)"; eval "$(fn same_sha_review)";eval "$(fn repo_notes)"; eval "$(fn other_comments)"; eval "$(fn diff_lines)"

fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

# Hostile text must round-trip intact and never run as SQL.
repo="o/r"; num=7; url="u"; sha=abc
title=$'x\'); DROP TABLE events; -- \\ "quoted" ✅\ttab\nnewline'
emit reviewing
emit posted '{"event":"COMMENT","summary":"first","findings":[{"severity":"blocking","path":"a.php","line":3,"comment":"bad\nthing"}]}'
emit posted '{"event":"COMMENT","summary":"second","findings":[]}'
out="$(db <<<"SELECT data FROM events ORDER BY id")"
check "one line per event" '[ "$(printf "%s\n" "$out" | wc -l | tr -d " ")" = 3 ]'
check "title round-trips" '[ "$(printf "%s\n" "$out" | head -1 | jq -r .title)" = "$title" ]'
check "events table survived" '[ -n "$(db <<<"SHOW TABLES LIKE '\''events'\''")" ]'

# Previous review: the latest posted one for that PR only.
check "previous review is the latest" '[ "$(prev_review o/r 7 | head -1)" = "Summary: second" ]'
check "no previous review elsewhere" '[ -z "$(prev_review o/r 8)" ]'
check "same-commit review is reused" '[ "$(same_sha_review o/r 7 abc | jq -r .summary)" = second ]'
check "new commit is not reused" '[ -z "$(same_sha_review o/r 7 def)" ]'

# Repo notes: only that repo's, in order, hostile text intact.
db <<<"INSERT INTO repo_notes (repo, note) VALUES ($(sqlstr o/r), $(sqlstr "first")), ($(sqlstr o/r), $(sqlstr "$title")), ($(sqlstr o/other), $(sqlstr "not mine"))"
check "repo notes listed in order" '[ "$(repo_notes o/r | head -1)" = "- first" ]'
check "other repos' notes excluded" '! repo_notes o/r | grep -q "not mine"'
check "no notes for unknown repo" '[ -z "$(repo_notes o/none)" ]'

key="o/r#7@abc@t"
for _ in 1 2 3; do db <<<"INSERT INTO failures VALUES ($(sqlstr "$key"), 1) ON DUPLICATE KEY UPDATE attempts = attempts + 1"; done
check "failures counted" '[ "$(db <<<"SELECT attempts FROM failures WHERE pr_key = $(sqlstr "$key")")" = 3 ]'
db <<<"INSERT IGNORE INTO reviewed VALUES ($(sqlstr "$key"))"
db <<<"INSERT IGNORE INTO reviewed VALUES ($(sqlstr "$key"))"
check "reviewed lookup" '[ -n "$(db <<<"SELECT 1 FROM reviewed WHERE pr_key = $(sqlstr "$key")")" ]'

# Approval rule, using the exact jq program from review.sh.
prog="$(awk '/payload="\$\(jq --arg sha/{f=1} f{print} f&&/<<<"\$review"\)"$/{exit}' "$ROOT/review.sh")"
event() { sha=abc AUTO_APPROVE=$1 review="$2" valid_lines="${4:-/dev/null}" ci="{\"state\":\"${3:-pass}\",\"names\":[\"t\"]}" bash -c "$prog"'; jq -r .event <<<"$payload"'; }
clean='{"summary":"s","findings":[]}'
nits='{"summary":"s","findings":[{"severity":"non-blocking","path":"a","line":1,"comment":"x"}]}'
dirty='{"summary":"s","findings":[{"severity":"blocking","path":"a","line":1,"comment":"x"}]}'
check "clean PR approved" '[ "$(event true "$clean")" = APPROVE ]'
check "AUTO_APPROVE=false never approves" '[ "$(event false "$clean")" = COMMENT ]'
check "blocking findings never approved" '[ "$(event true "$dirty")" = COMMENT ]'
check "non-blocking only is approved" '[ "$(event true "$nits")" = APPROVE ]'
check "passing or no CI can be approved" '[ "$(event true "$clean" pass)$(event true "$clean" none)" = APPROVEAPPROVE ]'
for s in fail pending moved unknown; do
  check "CI $s is not approved" '[ "$(event true "$clean" $s)" = COMMENT ]'
done
ci() { jq -r -f "$ROOT/ci.jq" <<<"{\"statusCheckRollup\":$1}" | jq -r .state; }
run() { echo "{\"__typename\":\"CheckRun\",\"name\":\"$1\",\"workflowName\":\"w\",\"status\":\"$2\",\"conclusion\":\"$3\",\"startedAt\":\"$4\"}"; }
check "ci: none" '[ "$(ci null)$(ci "[]")" = nonenone ]'
check "ci: one failure fails" '[ "$(ci "[$(run a COMPLETED SUCCESS 2026),$(run b COMPLETED FAILURE 2026),$(run c QUEUED "" "")]")" = fail ]'
check "ci: running is pending" '[ "$(ci "[$(run a COMPLETED SUCCESS 2026),$(run b IN_PROGRESS "" 2026)]")" = pending ]'
check "ci: newest run of a check wins" '[ "$(ci "[$(run a COMPLETED SUCCESS 2026-02),$(run a COMPLETED CANCELLED 2026-01)]")" = pass ]'
check "ci: queued rerun beats old pass" '[ "$(ci "[$(run a COMPLETED SUCCESS 2026-02),$(run a QUEUED "" 0001-01-01T00:00:00Z)]")" = pending ]'
ctx='[{"__typename":"StatusContext","context":"x","state":"ERROR"}]'
check "ci: commit statuses count" '[ "$(ci "$ctx")" = fail ]'

# Inline comments: only lines inside the diff stay inline, the rest keep their location.
D="$(mktemp -d)"
( cd "$D"; git init -q; git config user.email t@t; git config user.name t
  seq 1 40 >"a b.txt"; seq 1 3 >gone; git add .; git commit -qm 1
  sed -i '' -e '20s/.*/++ b\/fake/' -e '21d' "a b.txt"; printf 'x' >"é.txt"; rm gone; git add -A; git commit -qm 2
  git -c core.quotePath=false diff -U3 HEAD~1 HEAD ) | diff_lines >"$D/valid"
check "diff lines match the hunks" '[ "$(sort "$D/valid")" = "$(for n in 17 18 19 20 21 22 23; do echo "a b.txt:$n"; done; echo "é.txt:1")" ]'
mixed='{"summary":"s","findings":[{"severity":"non-blocking","path":"a b.txt","line":20,"comment":"in"},{"severity":"non-blocking","path":"a b.txt","line":2,"comment":"out"}]}'
placed="$(sha=abc AUTO_APPROVE=true review="$mixed" ci='{"state":"pass","names":[]}' valid_lines="$D/valid" bash -c "$prog"'; jq -r "(.comments | map(.line) | join(\",\")), .body" <<<"$payload"')"
check "only the bad line leaves the diff" '[ "$(head -1 <<<"$placed")" = 20 ] && grep -qF "\`a b.txt:2\` out" <<<"$placed"'
rm -rf "$D"

# Other reviewers: mine excluded, oldest first, and the newest survive the cap.
long="$(printf 'x%.0s' {1..21000})"
thread="[{\"user\":{\"login\":\"bob\"},\"state\":\"COMMENTED\",\"body\":\"second\",\"submitted_at\":\"2026-02\"}][{\"user\":{\"login\":\"me\"},\"path\":\"a\",\"line\":1,\"body\":\"mine\",\"created_at\":\"2026-03\"},{\"user\":{\"login\":\"al\"},\"path\":\"a\",\"line\":1,\"body\":\"FIRST\",\"created_at\":\"2026-01\"}]"
check "others' comments in time order" '[ "$(other_comments me <<<"$thread")" = "$(printf "%s\n" "- @al on a:1: FIRST" "- @bob (COMMENTED): second")" ]'
check "newest comments survive the cap" 'o="$(other_comments me <<<"${thread/FIRST/$long}")"; [ "${#o}" -lt 20100 ] && [[ "$o" == *second ]]'
check "no comments is empty" '[ -z "$(other_comments me <<<"[][]")" ]'

# Whole script, with gh stubbed: a re-request on an already reviewed commit posts
# nothing, notifies once, and is not handled again on the next run.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; mysql $MYSQL_ARGS -e "DROP DATABASE IF EXISTS $TEST_DB"' EXIT
for f in review.sh db.sql; do sed "s/pr_autoreview/$TEST_DB/g" "$ROOT/$f" >"$TMP/$f"; done
cp "$ROOT/ci.jq" "$TMP/"; mkdir "$TMP/dashboard"
gh() {
  case "$*" in
    "search prs"*) echo '[{"url":"u","number":7,"title":"t","repository":{"nameWithOwner":"o/r"}}]' ;;
    "api user"*) echo me ;;
    "pr view"*) echo '{"headRefOid":"abc","baseRefName":"main","title":"t","body":"","author":{"login":"a"}}' ;;
    *timeline*) echo 2026-01-01T00:00:00Z ;;
    *) echo "$*" >>"$TMP/unexpected" ;;
  esac
}
osascript() { echo "${@: -3}" >>"$TMP/notified"; }
terminal-notifier() { return 3; }   # not permitted: must fall back to osascript
curl() { :; }
export TMP; export -f gh osascript curl terminal-notifier
for _ in 1 2; do
  DRY_RUN=0 MYSQL_ARGS="$MYSQL_ARGS" STATE_DIR="$TMP/state" CACHE_DIR="$TMP/cache" bash "$TMP/review.sh" >>"$TMP/log" 2>&1 || echo "exit $?" >>"$TMP/unexpected"
done
check "re-request on same commit posts nothing" '[ ! -e "$TMP/unexpected" ] && grep -q "already reviewed" "$TMP/log"'
check "re-request notifies exactly once" '[ "$(wc -l <"$TMP/notified" | tr -d " ")" = 1 ]'
check "PR settings are never loaded" 'grep -q -- "--setting-sources user" "$ROOT/review.sh"'

# Full review path with Claude and git stubbed: CI is read again after the review.
git() { case "$*" in *"worktree add"*) mkdir -p "${@: -2:1}" ;; esac; }
perl() { echo '{"is_error":false,"structured_output":{"summary":"s","findings":[]}}'; }
eval "real_$(declare -f gh)"
gh() {
  case "$*" in
    "pr view"*"--json headRefOid,statusCheckRollup"*)
      echo "{\"headRefOid\":\"$HEAD_AFTER\",\"statusCheckRollup\":[{\"name\":\"t\",\"status\":\"$CI_AFTER\",\"conclusion\":\"SUCCESS\"}]}" ;;
    "pr view"*) real_gh "$@" | sed 's/"abc"/"new"/' ;;
    *) real_gh "$@" ;;
  esac
}
export -f git perl gh real_gh
full() { # full <head after review> <ci status after review>: prints the event it would post
  HEAD_AFTER=$1 CI_AFTER=$2 DRY_RUN=1 MYSQL_ARGS="$MYSQL_ARGS" STATE_DIR="$TMP/state" CACHE_DIR="$TMP/cache" \
    bash "$TMP/review.sh" 2>&1 | sed -n 's/^  "event": "\(.*\)",$/\1/p'
}
check "full run approves when CI passed" '[ "$(full new COMPLETED)" = APPROVE ]'
check "full run holds while CI runs" '[ "$(full new IN_PROGRESS)" = COMMENT ]'
check "full run holds when commits were pushed" '[ "$(full newer COMPLETED)" = COMMENT ]'
check "CI badge saved for the dashboard" '[ "$(jq -r ".queue[0].ci.state" "$TMP/state/status.json")" = none ]'
# One unreadable PR must not stop the next one.
gh() {
  case "$*" in
    "search prs"*) echo '[{"url":"bad","number":6,"title":"t","repository":{"nameWithOwner":"o/r"}},{"url":"u","number":7,"title":"t","repository":{"nameWithOwner":"o/r"}}]' ;;
    "pr view bad"*) return 1 ;;
    "pr view"*"--json headRefOid,statusCheckRollup"*) echo '{"headRefOid":"new"}' ;;
    "pr view"*) real_gh "$@" | sed 's/"abc"/"new"/' ;;
    *) real_gh "$@" ;;
  esac
}
check "an unreadable PR does not stop the run" '[ "$(full new COMPLETED)" = APPROVE ]'
check "dry runs do not notify" '[ "$(wc -l <"$TMP/notified" | tr -d " ")" = 1 ]'
# A posted review notifies with its outcome (gh answers the post with a review URL).
posted() { # posted <sha> <ci status>
  gh() {
    case "$*" in
      "pr view bad"*) return 1 ;;
      "pr view"*"--json headRefOid,statusCheckRollup"*) echo "{\"headRefOid\":\"$HEAD_AFTER\",\"statusCheckRollup\":[{\"name\":\"t\",\"status\":\"$CI_AFTER\",\"conclusion\":\"SUCCESS\"}]}" ;;
      "pr view"*) real_gh "$@" | sed "s/\"abc\"/\"$HEAD_AFTER\"/" ;;
      *"--input -"*) cat >/dev/null; echo '{"html_url":"r"}' ;;
      *) real_gh "$@" ;;
    esac
  }
  export -f gh
  HEAD_AFTER=$1 CI_AFTER=$2 DRY_RUN=0 MYSQL_ARGS="$MYSQL_ARGS" STATE_DIR="$TMP/state" CACHE_DIR="$TMP/cache" \
    bash "$TMP/review.sh" >>"$TMP/log" 2>&1
  tail -1 "$TMP/notified"
}
check "approved review notifies" '[ "$(posted p1 COMPLETED)" = "✅ Approved o/r#7 t — s Glass" ]'
check "held review notifies" '[ "$(posted p2 IN_PROGRESS)" = "💬 Commented on o/r#7, not approved t — s Glass" ]'
terminal-notifier() { printf '%s|' "$@" >>"$TMP/clickable"; }
export -f terminal-notifier
posted p3 COMPLETED >/dev/null
check "clicking opens the posted review" 'grep -qF -- "-message|t — s|-open|r|" "$TMP/clickable"'
eval "$(fn notify)"; notify T "[GEEK-1] x" u
check "bracketed titles are escaped" 'grep -qF -- "-message|\\[GEEK-1] x|-open|u|" "$TMP/clickable"'
unset -f git perl gh real_gh terminal-notifier

# Dashboard approve: only the exact open commit, saved without losing the title.
sed "s/pr_autoreview/$TEST_DB/g" "$ROOT/dashboard/serve.py" >"$TMP/dashboard/serve.py"
cat >"$TMP/check.py" <<'PY'
import json, os, sys
from types import SimpleNamespace as R
sys.path.insert(0, os.environ["TMP"] + "/dashboard")
import serve
sha, posts = "a" * 40, []
pr = {"headRefOid": sha, "state": "OPEN", "title": "x'); DROP TABLE events; -- ✅", "url": "u", "ci": {"state": "fail", "names": ["t"]}}
def gh(*args, stdin=None):
    if args[0] == "pr":
        return R(returncode=0, stdout=json.dumps(pr), stderr="")
    posts.append(json.loads(stdin))
    return R(returncode=0, stdout='{"html_url":"r"}', stderr="")
serve.gh = gh
assert serve.approve("o/r", 9, "b" * 40)[0] == 409
assert serve.approve("../x", 9, "zz")[0] == 400
assert serve.approve("o/r", 9, sha, "x" * 2001)[0] == 400
pr["state"] = "MERGED"; assert serve.approve("o/r", 9, sha)[0] == 409
assert posts == []
pr["state"] = "OPEN"
assert serve.approve("o/r", 9, sha) == (412, "fail|CI failing: t")
assert serve.approve("o/r", 9, sha, "", "pending")[0] == 412  # CI got worse since the warning
assert posts == []
assert serve.approve("o/r", 9, sha, " LGTM 'ok' ", "fail") == (200, "")
assert posts == [{"commit_id": sha, "event": "APPROVE", "body": "LGTM 'ok'"}]
saved = json.loads(serve.events_jsonl().splitlines()[-1])
assert saved["status"] == "approved" and saved["title"] == pr["title"] and saved["message"] == "LGTM 'ok'"
PY
check "dashboard approves only the reviewed open commit" 'MYSQL_ARGS="$MYSQL_ARGS" /usr/bin/python3 "$TMP/check.py"'

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
