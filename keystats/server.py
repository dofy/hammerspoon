#!/usr/bin/env python3
"""Live keystats dashboard.

Serves report.html together with a JSON API over the SQLite database the
Hammerspoon collector writes. The page polls the API, so numbers follow the
collector's flush interval instead of a one-off static snapshot.

The database is opened read-only; the collector keeps writing to it in WAL mode
and concurrent readers are fine. Binds to 127.0.0.1 only: this data is a record
of every shortcut pressed, and it has no business on the network.
"""

import argparse
import json
import os
import re
import sqlite3
import threading
import time
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

from report import open_report_db, report_data


def exit_with_parent(interval: float = 2.0) -> None:
    """Exit once the parent process is gone.

    Hammerspoon supervises this server as a child task, but a SIGTERM or
    SIGKILL to Hammerspoon never reaches its Lua shutdown callback, so the
    server would outlive it and keep the port. Watching getppid() covers every
    way the parent can die. Opt-in, because a server started from a shell with
    `keystats serve &` is reparented immediately and would exit at once.
    """
    original = os.getppid()

    def watch():
        while True:
            time.sleep(interval)
            if os.getppid() != original:
                os._exit(0)

    threading.Thread(target=watch, daemon=True).start()


def epoch_of(value: str) -> int:
    """Accepts: all | today | yesterday | now | 7d | 24h | 90m | 4w | 3mo | YYYY-MM-DD."""
    v = (value or "").strip()
    now = datetime.now()
    if v in ("", "all"):
        return 0
    if v == "now":
        return int(now.timestamp())
    if v == "today":
        return int(now.replace(hour=0, minute=0, second=0, microsecond=0).timestamp())
    if v == "yesterday":
        base = now.replace(hour=0, minute=0, second=0, microsecond=0) - timedelta(days=1)
        return int(base.timestamp())
    m = re.fullmatch(r"(\d+)(mo|[dwhm])", v)
    if m:
        n, unit = int(m.group(1)), m.group(2)
        delta = {
            "d": timedelta(days=n),
            "w": timedelta(weeks=n),
            "h": timedelta(hours=n),
            "m": timedelta(minutes=n),
            "mo": timedelta(days=30 * n),
        }[unit]
        return int((now - delta).timestamp())
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", v):
        return int(datetime.strptime(v, "%Y-%m-%d").timestamp())
    raise ValueError(f"cannot parse time {value!r}")


def payload(con, since: str) -> dict:
    data = report_data(con, since, epoch_of(since), int(time.time()))
    data["meta"].update(live=True, generated=int(time.time()))
    return data


class Handler(BaseHTTPRequestHandler):
    server_version = "keystats"

    def log_message(self, fmt, *args):  # quiet by default
        if self.server.verbose:
            super().log_message(fmt, *args)

    def _send(self, code, body: bytes, ctype: str):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path in ("/", "/index.html"):
            with open(self.server.template, encoding="utf-8") as fh:
                page = fh.read()
            page = page.replace("/*__KEYSTATS_API__*/null", '"/api/stats"')
            return self._send(200, page.encode("utf-8"), "text/html; charset=utf-8")

        if url.path == "/api/stats":
            q = parse_qs(url.query)
            since = (q.get("since") or ["7d"])[0]
            try:
                with open_report_db(self.server.db) as con:
                    body = json.dumps(payload(con, since)).encode("utf-8")
            except ValueError as exc:
                return self._send(400, json.dumps({"error": str(exc)}).encode(),
                                  "application/json; charset=utf-8")
            except sqlite3.Error as exc:
                return self._send(500, json.dumps({"error": str(exc)}).encode(),
                                  "application/json; charset=utf-8")
            return self._send(200, body, "application/json; charset=utf-8")

        if url.path == "/favicon.ico":          # keep the console clean
            return self._send(204, b"", "image/x-icon")

        self._send(404, b"not found", "text/plain; charset=utf-8")


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="serve the live keystats dashboard")
    ap.add_argument("--db", default=os.path.expanduser("~/.local/share/keystats/keystats.db"))
    ap.add_argument("--template", default=os.path.join(here, "report.html"))
    ap.add_argument("--port", type=int, default=8787)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--exit-with-parent", action="store_true",
                    help="stop as soon as the parent process goes away")
    args = ap.parse_args()

    if not os.path.exists(args.db):
        raise SystemExit(f"keystats: no database at {args.db}")

    if args.exit_with_parent:
        exit_with_parent()

    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    httpd.db, httpd.template, httpd.verbose = args.db, args.template, args.verbose
    print(f"keystats: serving http://{args.host}:{args.port}  (db: {args.db})", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nkeystats: stopped")


if __name__ == "__main__":
    main()
