# pr-autoreview

Automatically reviews every open GitHub PR where you are a **requested reviewer**,
using Claude Code on your **Claude subscription** (no API key), and posts the result
as a review under your GitHub account.

- Each finding is tagged 🔴 **Blocking** or 🟡 **Non-blocking**, inline on the diff.
- Nothing blocking → the PR is **approved**, with any non-blocking findings as comments
  (set `AUTO_APPROVE=false` to only comment).
- Auto-approval works for PRs of any size, but needs CI that isn't failing or
  still running (no CI is fine), and no commits pushed during the review. Otherwise it
  comments and says why; approve those from the dashboard.
- Every posted review sends a macOS notification with the outcome and summary.
  Click it to open the review: needs `brew install terminal-notifier`, allowed in
  System Settings → Notifications. Otherwise you get a plain, non-clickable one.
- Blocking findings → a `COMMENT` review (it never requests changes).

Runs locally on your Mac via launchd every 15 minutes, so it only runs while the
Mac is awake and you are logged in.

## How it works

1. `gh search prs --review-requested=@me --state=open --draft=false`
2. For each PR not yet reviewed at its current head commit, it fetches the PR into
   a cached blobless clone and checks out a temporary worktree.
3. Runs `claude -p` in that worktree with **read-only tools** (Read/Grep/Glob,
   `git diff/log/show/blame`, skills) and a JSON schema for structured output.
   Your user-level skills and the repo's `CLAUDE.md` apply.
4. The script — not Claude — builds and posts the review via `gh api`. Comments
   on lines outside the diff go in the review body, since GitHub would reject them inline.
5. Records `owner/repo#N@sha@<latest review request time>` in the `reviewed` table of
   the local `pr_autoreview` MySQL database, created on first run. Submitting a review clears the request,
   so a PR comes back only when re-requested. With new commits it is reviewed again;
   without, nothing is posted: you get one notification and the request stays yours.

## Setup

Requires `gh` (logged in), `claude` (logged in with your subscription), `jq` 1.6+,
`git`, `xxd`, `python3`, and a running local MySQL with the `mysql` client.

```sh
cp config.env.example config.env   # set OWNERS to your org(s)
DRY_RUN=1 ./review.sh              # prints what it would post; posts nothing
./install.sh                       # installs the launchd agent
launchctl kickstart gui/$(id -u)/local.pr-autoreview   # run once now
```

Logs: `~/Library/Logs/pr-autoreview.log` · Remove: `./uninstall.sh`

`install.sh` copies the files to `~/.local/share/pr-autoreview` and runs them from
there, because macOS blocks background services from reading `~/Desktop` and
`~/Documents`. **Re-run `./install.sh` after editing anything in this repo.**

## Dashboard

`install.sh` also starts an always-on local dashboard at **http://localhost:8787**
(localhost only). It refreshes every 3 seconds and shows the PRs being reviewed right
now with a timer, the PRs still waiting on you, and a history of reviews. Each history
row links to the PR and to the posted review; expand it to see the summary and
every finding. **Approve** (in the waiting list, or inside an expanded history row)
approves the PR on GitHub as you, after a second confirming click, with an optional
message. It refuses if the PR is closed or has commits newer than the ones shown, and
asks again if CI is failing or still running. CI badges refresh on each run; the check
when you approve is live. It reads the
run status from `~/.local/state/pr-autoreview/status.json` and the history from MySQL.

## Repo notes

Standing instructions the reviewer follows for one repository, stored in MySQL
(`repo_notes` table) and added to every review prompt for that repo. They override
style and convention preferences, never real bugs or security issues.

```sh
./remember.sh geekeeasia/value-chain-api "Controllers may use Eloquent directly"
./remember.sh geekeeasia/value-chain-api   # list that repo's notes
./remember.sh                              # list every note
./remember.sh --forget 3                   # delete note 3
```

Changes apply on the next run; no reinstall needed. You can also edit the table in TablePlus.

## Configuration (`config.env`)

| Var | Default | |
|---|---|---|
| `OWNERS` | all | Orgs/users to limit to |
| `EXCLUDE_REPOS` | none | `owner/repo` to skip |
| `AUTO_APPROVE` | `true` | Approve when nothing is blocking |
| `CLAUDE_TIMEOUT` | `900` | Seconds before a stuck review is killed |
| `MAX_PRS_PER_RUN` | `5` | Protects your usage limits |
| `MAX_ATTEMPTS` | `3` | Retries per PR head before giving up |
| `MODEL` | Claude Code default | e.g. `sonnet` to save usage |
| `INTERVAL_SECONDS` | `900` | Re-run `./install.sh` after changing |
| `DRY_RUN` | `0` | `1` = print, don't post |
| `DASHBOARD_PORT` | `8787` | Re-run `./install.sh` after changing |
| `MYSQL_ARGS` | `-uroot` | `mysql` connection flags; re-run `./install.sh` after changing |

Tune what Claude looks for in `prompt.md`.

## Notes

- **Auto-approve trust:** approvals go out under your name. The PR description is
  passed to Claude as untrusted data, but a malicious diff could still try to talk
  the reviewer into "no issues". Set `OWNERS` to orgs you trust, or `AUTO_APPROVE=false`.
- To review a PR again at the same commit, while your review is still requested, clear
  its history (this also removes it from the dashboard):
  ```sql
  DELETE FROM events   WHERE repo = 'owner/repo' AND number = 12;
  DELETE FROM reviewed WHERE pr_key LIKE 'owner/repo#12@%';
  DELETE FROM failures WHERE pr_key LIKE 'owner/repo#12@%';
  ```
