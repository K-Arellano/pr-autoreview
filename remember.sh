#!/usr/bin/env bash
# Standing notes the reviewer follows for a repo. Changes apply on the next run.
#   ./remember.sh owner/repo "note"   add a note
#   ./remember.sh owner/repo          list that repo's notes
#   ./remember.sh                     list every note
#   ./remember.sh --forget ID         delete a note
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
[ -f "$ROOT/config.env" ] && . "$ROOT/config.env"
: "${MYSQL_ARGS:=-uroot}"
mysql $MYSQL_ARGS <"$ROOT/db.sql"
eval "$(grep '^sqlstr()' "$ROOT/review.sh")"
sql() { mysql $MYSQL_ARGS -t pr_autoreview; }

case "${1:-}" in
  "") sql <<<"SELECT id, repo, note FROM repo_notes ORDER BY repo, id" ;;
  --forget)
    [[ "${2:-}" =~ ^[0-9]+$ ]] || { echo "usage: $0 --forget ID" >&2; exit 1; }
    sql <<<"DELETE FROM repo_notes WHERE id = $2"; echo "forgot note $2" ;;
  *)
    [[ "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "repo must look like owner/repo" >&2; exit 1; }
    if [ -n "${2:-}" ]; then
      sql <<<"INSERT INTO repo_notes (repo, note) VALUES ($(sqlstr "$1"), $(sqlstr "$2"))"
      echo "remembered for $1"
    fi
    sql <<<"SELECT id, note FROM repo_notes WHERE repo = $(sqlstr "$1") ORDER BY id" ;;
esac
