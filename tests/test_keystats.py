"""Run with python3 -B -m unittest discover -s tests."""
import base64
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "keystats"
sys.path.insert(0, str(TOOLS))
import server


class KeystatsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.db = Path(directory.name) / "sample #1.db"
        self.output = self.db.with_name("snapshot.html")
        self.con = sqlite3.connect(self.db)
        self.addCleanup(self.con.close)
        schema = re.search(r"local SCHEMA = \[\[(.*?)\]\]", (ROOT / "keystats.lua").read_text(), re.S)[1]
        self.con.executescript(schema)
        self.con.executescript("""
            INSERT INTO app VALUES (1, 'local.editor', 'Editor'), (2, 'local.mail', 'Mail'),
                                   (3, 'local.files', 'Files');
            INSERT INTO keyname VALUES (0, 'a'), (1, 's');
        """)

    def cli(self, *args):
        subprocess.run([TOOLS / "keystats", *args], check=True, capture_output=True,
                       env={**os.environ, "KEYSTATS_DB": str(self.db)})

    def report(self, *options):
        self.cli("report", "--since", "all", "--out", str(self.output), *options)
        page = self.output.read_text()
        return json.loads(page.split("let DATA = ", 1)[1].split(";\nconst API", 1)[0])

    def seed(self):
        self.con.executemany("INSERT INTO event VALUES (?, 1, ?, ?, ?, ?)", [
            (36005, "cmd", 0, 2, 2), (36006, "cmd", 0, 1, 2), (36007, "cmd", 0, 4, 3),
            (36008, "cmd", 0, 5, None), (72005, "alt", 1, 6, 2)])
        self.con.commit()

    def test_populated_report_and_filters(self):
        self.seed()
        data = self.report("--app", "local.edi", "--mods", "cmd", "--key", "a", "--until", "1970-01-03")
        self.assertEqual(data["meta"]["total"], 12)
        self.assertEqual(data["combos"], [{"app": "Editor", "mods": "cmd", "key": "a", "n": 12}])
        self.assertEqual(data["timeline"], [{"h": 36000, "app": "Editor", "n": 12}])
        self.assertEqual([(s["target"], s["n"]) for s in data["switches"]], [("Files", 4), ("Mail", 3)])

        for flag, value, expected in [("--app", "Mail", 0), ("--key", "s", 6),
                                      ("--mods", "alt", 6), ("--since", "1971-01-01", 0)]:
            with self.subTest(flag=flag):
                self.assertEqual(self.report(flag, value)["meta"]["total"], expected)

    def test_empty_and_no_switch_reports(self):
        empty = self.report()
        for key in ("combos", "timeline", "switches"):
            self.assertEqual(empty[key], [])
        self.con.execute("INSERT INTO event VALUES (36005, 1, 'cmd', 0, 1, NULL)")
        self.con.commit()
        result = self.report()
        self.assertEqual(result["meta"]["total"], 1)
        self.assertEqual(result["switches"], [])
        self.assertEqual(self.report("--until", "all")["meta"]["total"], 0)

    def test_live_and_static_agree(self):
        self.seed()
        # The dashboard groups builds with the same visible name into one app.
        self.con.execute("INSERT INTO app VALUES (4, 'local.editor.beta', 'Editor')")
        self.con.execute("INSERT INTO event VALUES (36005, 4, 'cmd', 0, 1, NULL)")
        self.con.commit()
        with server.ThreadingHTTPServer(("127.0.0.1", 0), server.Handler) as httpd:
            httpd.db, httpd.verbose = str(self.db), False
            httpd.template = TOOLS / "report.html"
            worker = threading.Thread(target=httpd.serve_forever, daemon=True)
            worker.start()
            try:
                with urlopen(f"http://127.0.0.1:{httpd.server_port}/", timeout=5) as response:
                    live_page = response.read().decode("utf-8")
                with urlopen(f"http://127.0.0.1:{httpd.server_port}/api/stats?since=all", timeout=5) as response:
                    live = json.load(response)
            finally:
                httpd.shutdown()
                worker.join()
        snapshot = self.report()
        logo = base64.b64encode((TOOLS / "keystats-logo.png").read_bytes()).decode("ascii")
        for page in (live_page, self.output.read_text()):
            self.assertTrue(f'src="data:image/png;base64,{logo}"' in page, "missing embedded logo")
        self.assertTrue(live["meta"]["live"])
        self.assertNotIn("live", snapshot["meta"])
        for key in ("combos", "timeline", "switches"):
            self.assertEqual(snapshot[key], live[key])
        self.assertEqual(snapshot["meta"]["total"], live["meta"]["total"])
        for data in (live, snapshot):
            self.assertEqual({r["app"] for r in data["combos"]}, {"Editor"})
            self.assertEqual(data["meta"]["apps"], 1)
            self.assertEqual(data["meta"]["total"], 19)

    def test_prune_preserves_targets_and_is_repeatable(self):
        self.seed()
        self.con.execute("INSERT INTO event VALUES (3700000000, 1, 'cmd', 0, 1, 3)")
        self.con.commit()
        for _ in range(2):
            self.cli("prune", "--older-than", "90d")
            rows = self.con.execute("SELECT ts, n, switch_to FROM event ORDER BY ts, switch_to")
            self.assertEqual(rows.fetchall(), [(36000, 5, None), (36000, 3, 2), (36000, 4, 3),
                                               (72000, 6, 2), (3700000000, 1, 3)])

    def test_prune_legacy_database(self):
        self.con.execute("ALTER TABLE event DROP COLUMN switch_to")
        self.con.executemany("INSERT INTO event VALUES (?, 1, 'cmd', 0, 1)", [(36005,), (36006,)])
        self.con.commit()
        self.cli("prune", "--older-than", "90d")
        self.assertEqual(self.con.execute("SELECT ts, n FROM event").fetchall(), [(36000, 2)])


    def test_prune_rolls_back_failed_reinsert(self):
        self.seed()
        before = self.con.execute("SELECT * FROM event ORDER BY rowid").fetchall()
        self.con.execute("""CREATE TRIGGER stop_insert BEFORE INSERT ON event
                            BEGIN SELECT RAISE(ABORT, 'simulated failure'); END""")
        self.con.commit()
        with self.assertRaises(subprocess.CalledProcessError):
            self.cli("prune", "--older-than", "90d")
        self.assertEqual(self.con.execute("SELECT * FROM event ORDER BY rowid").fetchall(), before)
