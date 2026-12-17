"""Serve the dashboard page and the reviewer's state files on localhost only."""
import datetime
import http.server
import json
import os
import pathlib
import re
import shlex
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
STATE = pathlib.Path(os.environ.get("STATE_DIR", pathlib.Path.home() / ".local/state/pr-autoreview"))
PORT = int(os.environ.get("DASHBOARD_PORT", "8787"))
CI_JQ = (HERE.parent / "ci.jq").read_text()
FILES = {
    "/": (HERE / "index.html", "text/html; charset=utf-8"),
    "/status.json": (STATE / "status.json", "application/json"),
    "/events.jsonl": (None, "text/plain; charset=utf-8"),
}
MYSQL = ["mysql", *shlex.split(os.environ.get("MYSQL_ARGS", "-uroot")), "-N", "-B", "-r", "pr_autoreview"]


def events_jsonl():
    """Every event as one JSON line, oldest first, the format index.html reads."""
    return subprocess.run([*MYSQL, "-e", "SELECT data FROM events ORDER BY id"],
                          capture_output=True, check=True).stdout


def gh(*args, stdin=None):
    return subprocess.run(["gh", *args], input=stdin, capture_output=True, text=True, timeout=30)


def approve(repo, number, sha, message="", accepted_ci=None):
    """Approve exactly the commit shown on the dashboard. Returns (http status, message).

    412 means CI is failing or running; its message starts with the state, and sending
    that state back as accepted_ci approves anyway (but not if CI got worse since).
    """
    if not (isinstance(repo, str) and re.fullmatch(r"[\w.-]+/[\w.-]+", repo) and type(number) is int
            and number > 0 and isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha)
            and isinstance(message, str) and len(message) <= 2000):
        return 400, "Invalid request"
    message = message.strip()
    r = gh("pr", "view", str(number), "-R", repo, "--json", "headRefOid,state,title,url,statusCheckRollup",
           "--jq", "{headRefOid, state, title, url, ci: (" + CI_JQ + "\n)}")
    if r.returncode:
        return 502, r.stderr.strip()[:300] or "Could not read the PR"
    pr = json.loads(r.stdout)
    if pr["state"] != "OPEN":
        return 409, f"This PR is already {pr['state'].lower()}"
    if pr["headRefOid"] != sha:
        return 409, "New commits were pushed since this review. Not approved."
    ci = pr["ci"]["state"]
    if ci in ("fail", "pending") and accepted_ci != ci:
        return 412, f"{ci}|CI {'failing' if ci == 'fail' else 'still running'}: {', '.join(pr['ci']['names'])}"
    r = gh("api", f"repos/{repo}/pulls/{number}/reviews", "--input", "-",
           stdin=json.dumps({"commit_id": sha, "event": "APPROVE", "body": message}))
    if r.returncode:
        return 502, r.stderr.strip()[:300] or "GitHub rejected the approval"
    event = {"time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
             "status": "approved", "event": "APPROVE", "repo": repo, "number": number, "sha": sha, "message": message,
             "title": pr["title"], "url": pr["url"], "review_url": json.loads(r.stdout).get("html_url")}
    # Hex-encoded like sqlstr() in review.sh, so a PR title can't break out of the SQL.
    sql = f"INSERT INTO events (data) VALUES (CONVERT(UNHEX('{json.dumps(event).encode().hex()}') USING utf8mb4))"
    r = subprocess.run([*MYSQL, "-e", sql], capture_output=True, text=True)
    if r.returncode:
        print(f"mysql failed: {r.stderr[:300]}", flush=True)
        return 200, "Approved on GitHub, but not saved to the dashboard history"
    return 200, ""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        route = self.path.split("?")[0]
        if route not in FILES:
            return self.send_error(404)
        path, ctype = FILES[route]
        try:
            body = events_jsonl() if path is None else path.read_bytes() if path.exists() else b""
        except subprocess.CalledProcessError as e:
            print(f"mysql failed: {e.stderr.decode()[:300]}", flush=True)
            return self.send_error(503, "MySQL unavailable")
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        # Only accept same-origin requests so other sites can't trigger runs.
        origin = self.headers.get("Origin", "")
        if self.path not in ("/run", "/approve") or origin not in (f"http://localhost:{PORT}", f"http://127.0.0.1:{PORT}"):
            return self.send_error(403)
        if self.path == "/approve":
            try:
                body = json.loads(self.rfile.read(min(int(self.headers.get("Content-Length", 0)), 16384)))
                code, message = approve(body.get("repo"), body.get("number"), body.get("sha"),
                                        body.get("message", ""), body.get("accepted_ci"))
            except (ValueError, AttributeError):
                code, message = 400, "Invalid request"
            except subprocess.TimeoutExpired:
                code, message = 504, "GitHub timed out. Check the PR before trying again."
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(message.encode())
            return
        uid = os.getuid()
        ok = subprocess.run(["launchctl", "kickstart", f"gui/{uid}/local.pr-autoreview"]).returncode == 0
        self.send_response(204 if ok else 500)
        self.end_headers()

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    print(f"pr-autoreview dashboard on http://localhost:{PORT}", flush=True)
    http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
