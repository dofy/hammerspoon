"""Shortcut aggregates shared by the dashboard and the static report."""

import argparse
import base64
from contextlib import closing, contextmanager
import json
from pathlib import Path
import sqlite3


LOCAL = ("unixepoch", "localtime")

FROM = """
  FROM event e
  JOIN app a ON a.id = e.app_id
  LEFT JOIN keyname k ON k.keycode = e.keycode
"""


def read_template(path):
    html = Path(path).read_text(encoding="utf-8")
    logo = Path(__file__).with_name("keystats-logo.png")
    src = f'src="{logo.name}"'
    if src in html:
        # Both offline reports and the SVG used to export PNGs need inline images.
        encoded = base64.b64encode(logo.read_bytes()).decode("ascii")
        html = html.replace(src, f'src="data:image/png;base64,{encoded}"')
    return html


@contextmanager
def open_report_db(path):
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as con:
        # All four aggregates must see the same collector flush.
        con.execute("BEGIN")
        yield con


def rows(con, sql, params=()):
    cur = con.execute(sql, params)
    cols = [c[0] for c in cur.description]
    return [dict(zip(cols, r)) for r in cur.fetchall()]


def report_data(con, since, ts_from, ts_to, *, app="", mods="", key=""):
    where = "e.ts >= ? AND e.ts <= ?"
    params = [ts_from, ts_to]
    if app:
        where += " AND (a.name LIKE ? OR a.bundle_id LIKE ?)"
        params.extend([f"%{app}%", f"%{app}%"])
    if mods:
        where += " AND e.mods = ?"
        params.append(mods)
    if key:
        where += " AND k.name = ?"
        params.append(key)

    meta = rows(con, f"""
        SELECT coalesce(sum(e.n), 0) AS total,
               count(DISTINCT e.mods || '/' || e.keycode) AS combos,
               count(DISTINCT a.name) AS apps,
               strftime('%Y-%m-%d %H:%M', min(e.ts), ?, ?) AS first_event,
               strftime('%Y-%m-%d %H:%M', max(e.ts), ?, ?) AS last_event
        {FROM} WHERE {where}""", (*LOCAL, *LOCAL, *params))[0]
    meta.update(since=since, ts_from=ts_from, ts_to=ts_to)

    return {
        "meta": meta,
        "combos": rows(con, f"""
            SELECT a.name AS app, e.mods AS mods, k.name AS key, sum(e.n) AS n
            {FROM} WHERE {where} GROUP BY 1, 2, 3 ORDER BY n DESC""", params),
        "timeline": rows(con, f"""
            SELECT (e.ts / 3600) * 3600 AS h, a.name AS app, sum(e.n) AS n
            {FROM} WHERE {where} GROUP BY 1, 2 ORDER BY 1""", params),
        "switches": rows(con, f"""
            SELECT e.mods AS mods, k.name AS key, s.name AS target, sum(e.n) AS n
            {FROM} JOIN app s ON s.id = e.switch_to
            WHERE {where} GROUP BY 1, 2, 3 ORDER BY n DESC""", params),
    }


def main():
    parser = argparse.ArgumentParser(description="write a static keystats dashboard")
    parser.add_argument("db")
    parser.add_argument("template", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("since")
    parser.add_argument("ts_from", type=int)
    parser.add_argument("ts_to", type=int)
    parser.add_argument("--app", default="")
    parser.add_argument("--mods", default="")
    parser.add_argument("--key", default="")
    args = parser.parse_args()

    template = read_template(args.template)
    marker = "/*__KEYSTATS_DATA__*/null"
    if marker not in template:
        parser.exit(1, "keystats: template lost its data marker\n")
    with open_report_db(args.db) as con:
        data = report_data(con, args.since, args.ts_from, args.ts_to,
                           app=args.app, mods=args.mods, key=args.key)
    # JSON embedded in a script element must not contain a literal closing tag.
    encoded = json.dumps(data, separators=(",", ":")).replace("<", r"\u003c")
    args.out.write_text(template.replace(marker, encoded), encoding="utf-8")


if __name__ == "__main__":
    main()
