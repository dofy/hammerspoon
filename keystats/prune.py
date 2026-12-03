"""Roll old events into hourly counts, preserving app-switch targets."""
from contextlib import closing
from pathlib import Path
import sqlite3
import sys


def prune(path, cutoff):
    uri = Path(path).resolve().as_uri() + "?mode=rw"
    with closing(sqlite3.connect(uri, uri=True)) as con:
        con.execute("BEGIN IMMEDIATE")
        # Older collector databases have no switch_to column. Check under the
        # write lock so a concurrent migration cannot change the grouping.
        dimensions = "app_id, mods, keycode"
        if any(row[1] == "switch_to" for row in con.execute("PRAGMA table_info(event)")):
            dimensions += ", switch_to"
        con.execute(f"""
            CREATE TEMP TABLE rolled AS
            SELECT (ts / 3600) * 3600 AS ts, {dimensions}, sum(n) AS n
            FROM event WHERE ts < ? GROUP BY 1, {dimensions}
        """, (cutoff,))
        con.execute("DELETE FROM event WHERE ts < ?", (cutoff,))
        con.execute(f"INSERT INTO event (ts, {dimensions}, n) SELECT ts, {dimensions}, n FROM rolled")
        con.commit()
        con.execute("VACUUM")


if __name__ == "__main__":
    prune(sys.argv[1], int(sys.argv[2]))
