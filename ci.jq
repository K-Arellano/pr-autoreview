# CI state of one PR, from `gh pr view --json statusCheckRollup`. Used by review.sh
# and dashboard/serve.py. Returns {state: pass|fail|pending|none, names: [...]}.
def state:
  if .__typename == "StatusContext" then
    (if .state == "SUCCESS" then "pass" elif .state == "PENDING" or .state == "EXPECTED" then "pending" else "fail" end)
  elif .status != "COMPLETED" then "pending"
  elif .conclusion == "SUCCESS" or .conclusion == "NEUTRAL" or .conclusion == "SKIPPED" then "pass"
  else "fail" end;
# A queued check has no start time yet, so it counts as the newest.
def started: (.startedAt // "") | if . == "" or startswith("0001") then "9999" else . end;
[(.statusCheckRollup // []) | group_by([.workflowName // "", .name // .context // ""])[]
  | max_by(started) | {name: (.name // .context // "check"), state: state}] as $checks
| (["fail", "pending", "pass"] | map(. as $s | select(any($checks[]; .state == $s))) | .[0] // "none") as $worst
| {state: $worst, names: (if $worst == "fail" or $worst == "pending" then [$checks[] | select(.state == $worst) | .name][:5] else [] end)}
