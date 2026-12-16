"""End to end: the real CLI and daemon against a fake `hc` executable (POSIX only).

The fake serves JSON in the shape herdr-core's `hc get --json` returns, from files this test rewrites,
so a reboot is simulated by changing a pane's shell pid.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "herdr_always_open.py"

FAKE_HC = '''#!/usr/bin/env python3
import json, os, sys
d = os.environ["FAKE_DIR"]; a = sys.argv[1:]
if a[:2] == ["server", "status"]:
    print(json.dumps({"pid": 1, "live": 2}))
elif a[0] == "ls":
    print(open(d + "/ls.json").read())
elif a[0] == "get":
    open(d + "/get.log", "a").write(a[1] + "\\n")
    print(open("%s/%s.json" % (d, a[1])).read())
elif a[0] == "read":
    print(open(d + "/screen.txt").read())
elif a[0] == "send":
    open(d + "/sent.log", "a").write(json.dumps([a[1], a[2]]) + "\\n")
elif a[0] == "keep":
    pass
'''


@unittest.skipIf(os.name == "nt", "POSIX only")
class EndToEnd(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="hao-int-")
        self.fake = Path(self.tmp, "fake")
        self.fake.mkdir()
        hc = Path(self.tmp, "hc")
        hc.write_text(FAKE_HC)
        hc.chmod(0o755)
        self.home = Path(self.tmp, "home")
        self.home.mkdir()
        claude = Path(self.tmp, "claude", "sessions")
        claude.mkdir(parents=True)
        Path(claude, "500.json").write_text(json.dumps({"pid": 500, "sessionId": "sid-int-1", "kind": "interactive", "name": "int"}))
        self.workdir = Path(self.tmp, "my project")
        self.workdir.mkdir()
        cfg = {"hc_path": str(hc), "settle_seconds": 1, "stagger_ms": 0, "interval_seconds": 3,
               "claude": {"config_dir": str(Path(self.tmp, "claude"))}}
        (self.home / "config.json").write_text(json.dumps(cfg))
        self.env = dict(os.environ, HERDR_AO_HOME=str(self.home), FAKE_DIR=str(self.fake), PYTHONDONTWRITEBYTECODE="1")
        (self.fake / "ls.json").write_text(json.dumps({"terminals": [{"address": "t1", "state": "live", "agent": "claude-code"}, {"address": "t2", "state": "live", "agent": "bash"}]}))
        (self.fake / "screen.txt").write_text("user@host:~$ \n")
        self.set_panes(shell_pid=100, claude=True)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def pane(self, addr, shell_pid, fg):
        return {"address": addr, "created_ms": 7, "pid": shell_pid, "argv": ["/bin/bash", "-l"], "cwd": str(self.workdir),
                "keep": True, "foreground": fg}

    def set_panes(self, shell_pid, claude):
        if claude:
            fg = {"pid": 500, "name": "claude", "argv": ["/opt/claude/bin/claude", "--model", "opus", "--resume"], "cwd": str(self.workdir)}
        else:
            fg = {"pid": shell_pid, "name": "bash", "argv": ["/bin/bash"], "cwd": str(self.workdir)}
        (self.fake / "t1.json").write_text(json.dumps(self.pane("t1", shell_pid, fg)))
        idle = {"pid": 101, "name": "bash", "argv": ["/bin/bash"], "cwd": str(self.workdir)}
        (self.fake / "t2.json").write_text(json.dumps(self.pane("t2", 101, idle)))

    def cli(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT)] + list(args), env=self.env, capture_output=True, text=True, timeout=60)

    def sent(self):
        p = self.fake / "sent.log"
        return [json.loads(l) for l in p.read_text().splitlines()] if p.exists() else []

    def test_reboot_through_the_real_cli(self):
        r = self.cli("once")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("claude", r.stdout)                # the status table shows the saved claude pane
        self.assertEqual(self.sent(), [])

        self.set_panes(shell_pid=900, claude=False)      # reboot: new shell, idle
        self.cli("once")
        time.sleep(1.5)                                  # settle_seconds = 1
        r = self.cli("once")
        self.assertEqual(r.returncode, 0, r.stderr)
        sent = self.sent()
        self.assertEqual(len(sent), 1, sent)
        self.assertEqual(sent[0][0], "t1")
        self.assertEqual(sent[0][1], f"cd '{self.workdir}' && /opt/claude/bin/claude --model opus --resume sid-int-1")

        # revive of an already-running pane types nothing more
        self.cli("once")
        self.assertEqual(len(self.sent()), 1)

    def test_idle_pane_is_not_inspected_again_within_idle_check_seconds(self):
        self.cli("once")
        log = self.fake / "get.log"
        self.assertEqual(sorted(log.read_text().split()), ["t1", "t2"], "first pass inspects both")
        log.unlink()
        self.cli("once")
        self.assertEqual(log.read_text().split(), ["t1"], "second pass inspects only the pane with a saved program")

    def test_dry_run_changes_nothing(self):
        self.cli("once", "--dry-run")
        self.assertFalse((self.home / "state.json").exists())

    def test_status_forget_and_config(self):
        self.cli("once")
        self.assertIn("t1", self.cli("status").stdout)
        self.cli("forget", "--address", "t1")
        out = self.cli("status").stdout
        self.assertRegex(out, r"t1\s+.*\s-\s+idle")
        self.assertIn('"interval_seconds": 3', self.cli("config").stdout)

    def test_daemon_waits_instead_of_exiting_when_hc_is_missing(self):
        if shutil.which("hc") or Path("/usr/local/bin/hc").exists():
            self.skipTest("a real hc is installed on this machine")
        (self.home / "config.json").write_text(json.dumps({"hc_path": "/nonexistent/hc"}))
        env = dict(self.env, PATH="/usr/bin:/bin", HOME=self.tmp)
        d = subprocess.Popen([sys.executable, str(SCRIPT), "run"], env=env)
        try:
            time.sleep(3)
            self.assertIsNone(d.poll(), "must keep running, not exit (systemd would restart-loop)")
            d.send_signal(signal.SIGTERM)
            self.assertEqual(d.wait(timeout=15), 0)
        finally:
            if d.poll() is None:
                d.kill()
        self.assertIn("will keep looking", (self.home / "log.txt").read_text())

    def test_daemon_runs_locks_and_stops_on_sigterm(self):
        d = subprocess.Popen([sys.executable, str(SCRIPT), "run"], env=self.env)
        try:
            deadline = time.time() + 15
            while time.time() < deadline and not (self.home / "state.json").exists():
                time.sleep(0.3)
            self.assertTrue((self.home / "state.json").exists(), "daemon should save state")
            second = subprocess.run([sys.executable, str(SCRIPT), "run"], env=self.env, timeout=15)
            self.assertEqual(second.returncode, 0, "second instance must exit quietly")
            self.assertIsNone(d.poll(), "first daemon must still be running")
            d.send_signal(signal.SIGTERM)
            self.assertEqual(d.wait(timeout=15), 0)
        finally:
            if d.poll() is None:
                d.kill()
        log = (self.home / "log.txt").read_text()
        self.assertIn("daemon started", log)
        self.assertIn("another daemon is already running", log)
        self.assertIn("daemon stopped", log)


if __name__ == "__main__":
    unittest.main(verbosity=2)
