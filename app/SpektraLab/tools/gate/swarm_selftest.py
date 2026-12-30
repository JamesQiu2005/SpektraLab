"""Small deterministic checks. Never open the app, change the clock or induce swap."""
import datetime as dt
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

import swarm


class Schedule(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.cfg = json.loads(Path(swarm.__file__).with_name("swarm.resources.json").read_text())
        self.state = dict(config=self.cfg, slots=4, cutoff=1000, delivery=3400,
                          tasks={"A1": {"state": "active"}}, baselineFree=250)
        self.host = dict(cores=14, ram=36, free=250, pressure=1, swap=0, out=0, hot=False)

    def test_deadline(self):
        end = "2030-01-01T00:25:00+08:00"
        self.assertEqual(swarm.deadline(end, 40)[0],
                         dt.datetime.fromisoformat("2029-12-31T23:45:00+08:00").timestamp())
        with self.assertRaises(ValueError):
            swarm.deadline("08:00", 40)
        self.assertEqual(swarm.phase(self.state, 999), "develop")
        self.assertEqual(swarm.phase(self.state, 1000), "final")
        self.assertEqual(swarm.phase(self.state, 3400), "closed")
        self.assertFalse(swarm.admit(self.state, 950, 1, False))
        self.assertTrue(swarm.admit(self.state, 1000, 0, True))
        self.assertFalse(swarm.admit(self.state, 1000, 0, False))
        self.assertFalse(swarm.admit(self.state, 3400, 0, True))
        swarm.freeze(self.state)
        self.assertEqual(self.state["tasks"]["A1"]["state"], "deferred")
        self.assertFalse(swarm.admit(self.state, 999, 0, False))

    def test_limits(self):
        a = swarm.budget(self.cfg, self.host, 4)
        self.assertEqual((a["workers"], a["compile"], a["cpu"], a["memory"]), (3, 4, 12, 28))
        self.assertEqual(swarm.budget(self.cfg, self.host, 7)["workers"], 6)
        self.assertEqual(swarm.budget(self.cfg, dict(self.host, ram=8), 4)["workers"], 0)
        self.assertEqual(swarm.level(self.state, dict(self.host, swap=12_000_000_000), 0), 1)
        for field, value in (("swap",15_000_000_000), ("pressure",4), ("free",79)):
            self.assertEqual(swarm.level(self.state, dict(self.host, **{field:value}), 0), 2)
        self.assertEqual(swarm.level(self.state, self.host, 513), 2)
        for t, swap, mode in [(0, 15_000_000_000, "pause"), (1, 0, "pause"), (120, 0, "pause"), (121, 0, "normal")]:
            self.assertEqual(swarm.monitor(self.state, dict(self.host, swap=swap), t)["mode"], mode)
        self.state.update(slots=7, baselineAt=121)
        self.assertEqual(swarm.monitor(self.state, self.host, 181)["workers"], 4)

    def test_crash_scope(self):
        from check_health import Reports
        ids = self.root / "ids"
        ids.write_text("com.spektralab.mac.check.abc\n")
        payload = '{"bundleID":"com.spektralab.mac.check.abc"}'
        (self.root / "SpektraLab-old.ips").write_text(payload)
        reports = Reports(ids, [self.root])
        (self.root / "SpektraLab-user.ips").write_text(payload.replace("abc", "abcdef"))
        self.assertFalse(reports.failed())
        (self.root / "SpektraLab-new.ips").write_text(payload)
        with contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertTrue(reports.failed())
        self.assertIn("SpektraLab-new.ips", log.getvalue())

    def test_only_the_crashed_process_counts(self):
        from check_health import Reports
        ids = self.root / "ids"
        own = "com.spektralab.mac.check.trial"
        ids.write_text(own + "\n")
        reports = Reports(ids, [self.root])
        # A user's instance may mention the check in diagnostic text.
        (self.root / "SpektraLab-other.ips").write_text(
            json.dumps(dict(bundleID="com.spektralab.mac", note=own)))
        self.assertFalse(reports.failed())
        # A legacy report has an Identifier line, not JSON metadata.
        (self.root / "SpektraLab-trial.crash").write_text("Identifier:    " + own + "\n")
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertTrue(reports.failed())
            self.assertTrue(reports.failed())

    def test_reports_while_being_written(self):
        from check_health import Reports
        ids = self.root / "ids"
        own = "com.spektralab.mac.check.fragment"
        ids.write_text(own + "\n")
        reports = Reports(ids, [self.root])
        report = self.root / "SpektraLab-fragment.ips"
        report.write_text('{"app_name":"SpektraLab"}\n{"bundleInfo":')
        self.assertFalse(reports.failed())
        with report.open("a") as f:
            f.write(json.dumps({"CFBundleIdentifier": own}) + ',"threads":[')
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertTrue(reports.failed())

    def test_plan_and_history(self):
        from swarm_dashboard import report
        path = self.root / "plan.json"
        a = dict(id="A1", lane="A", after=["C1"])
        c = dict(id="C1", lane="C")
        path.write_text(json.dumps(dict(tasks=[a, c])))
        tasks = swarm.load_plan(path, ["A", "C"])
        self.assertEqual(tasks["A1"]["after"], ["C1"])
        path.write_text(json.dumps(dict(tasks=[a, dict(c, after=["A1"])])))
        with self.assertRaises(ValueError):
            swarm.load_plan(path, ["A", "C"])
        path.write_text(json.dumps(dict(format="spektralab-swarm-1", note="</script><script>alert(0)")))
        with contextlib.redirect_stdout(io.StringIO()) as page:
            report(path)
        self.assertIn('id="snapshot"', page.getvalue())
        self.assertNotIn("</script><script>alert(0)", page.getvalue())

    def test_queue(self):
        from swarm_dashboard import owner
        lock = self.root / "test.lock"
        code = "import swarm,sys,pathlib; p=pathlib.Path(sys.argv[1])\nwith swarm.queue(p,lambda:True): print('held')"
        with swarm.queue(lock, lambda: True):
            self.assertIn("pid", owner(lock))
            p = subprocess.Popen([sys.executable, "-c", code, str(lock)], cwd=Path(swarm.__file__).parent,
                                 stdout=subprocess.PIPE, text=True)
            try:
                time.sleep(.25)
                self.assertIsNone(p.poll())
                with self.assertRaises(swarm.Deferred):
                    with swarm.queue(lock, lambda: False):
                        self.fail("expired work obtained lock")
            except BaseException:
                p.kill()
                p.communicate()
                raise
        self.assertEqual(p.communicate(timeout=5)[0].strip(), "held")
        self.assertIsNone(owner(lock))


if __name__ == "__main__":
    unittest.main()
