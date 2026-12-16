"""Self-contained tests (unittest, no dependencies). Uses a fake `hc`; nothing touches real panes.

    python3 -m unittest discover -s linux/tests -v        (from the repo root)
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.dont_write_bytecode = True
import herdr_always_open as hao  # noqa: E402


class FakeHc:
    def __init__(self):
        self.terms, self.sent, self.get_calls = [], [], []
        self.screen = "user@host:~/proj$ "
        self.send_ok = True
        self.get_fails = False

    def server_running(self): return True

    def list_panes(self):
        # Like the real `hc ls`: it names Herdr-recognised agents (claude-code) but shows a plain
        # program such as `npm run dev` as the shell. terms = None means the call failed.
        if self.terms is None:
            return None
        rows = []
        for t in self.terms:
            fg = t["foreground"]
            is_claude = fg["pid"] != t["pid"] and os.path.basename(fg["argv"][0]).startswith("claude")
            rows.append({"address": t["address"], "state": "live", "agent": "claude-code" if is_claude else "bash"})
        return rows

    def get_pane(self, addr):
        self.get_calls.append(addr)
        if self.get_fails:
            return None
        return next((t for t in self.terms if t["address"] == addr), None)

    def read_screen(self, addr): return self.screen

    def send(self, addr, text):
        self.sent.append((addr, text))
        return self.send_ok

    def keep(self, addr): return True


def term(addr, shell_pid, fg_pid, fg_argv=None, cwd="/home/u/proj"):
    if fg_pid == shell_pid or not fg_argv:
        fg = {"pid": shell_pid, "name": "bash", "argv": ["/bin/bash"], "cwd": cwd}
    else:
        fg = {"pid": fg_pid, "name": os.path.basename(fg_argv[0]), "argv": list(fg_argv), "cwd": cwd}
    return {"address": addr, "created_ms": 1000, "pid": shell_pid, "argv": ["/bin/bash", "-l"], "cwd": cwd, "keep": True, "foreground": fg}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="hao-test-")
        os.environ["HERDR_AO_HOME"] = os.path.join(self.tmp, "home")
        self.claude = os.path.join(self.tmp, "claude")
        os.makedirs(os.path.join(self.claude, "sessions"))
        self.cfg = hao.load_config()
        self.cfg["claude"]["config_dir"] = self.claude
        self.cfg["codex"]["home"] = os.path.join(self.tmp, "codex")
        self.cfg["stagger_ms"] = 0
        self.hc = FakeHc()
        self.clock = 1_000_000
        hao._now_override = self.clock

    def tearDown(self):
        hao._now_override = None
        shutil.rmtree(self.tmp, ignore_errors=True)

    def advance(self, s):
        self.clock += s
        hao._now_override = self.clock

    def claude_session(self, pid, sid, name="n"):
        Path(self.claude, "sessions", f"{pid}.json").write_text(json.dumps({"pid": pid, "sessionId": sid, "kind": "interactive", "name": name}))

    def tick(self, state, **kw):
        return hao.tick(state, self.cfg, self.hc, **kw)


class CommandLines(Base):
    def prog(self, **kw):
        p = {"kind": "claude", "exe": "/nope/claude", "pre": [], "cwd": "/home/u/it's here", "session_id": "aaaa-bbbb",
             "argv": ["/nope/claude", "--dangerously-skip-permissions", "--model", "opus", "-resume", "oldid", "fix the bug please"]}
        p.update(kw)
        return p

    def test_claude_keeps_safe_flags_drops_prompt_and_old_resume(self):
        line = hao.new_resume_line(self.prog(), "/bin/bash", "/x", self.cfg)
        self.assertEqual(line, "cd '/home/u/it'\"'\"'s here' && /nope/claude --dangerously-skip-permissions --model opus --resume aaaa-bbbb")

    def test_print_mode_is_never_restarted(self):
        self.assertIsNone(hao.new_resume_line(self.prog(argv=["/nope/claude", "-p", "summarise"]), "bash", "/x", self.cfg))

    def test_unknown_session_picker_or_skip(self):
        p = self.prog(session_id=None, argv=["/nope/claude", "--resume"])
        self.assertTrue(hao.new_resume_line(p, "bash", "/x", self.cfg).endswith("--resume"))
        self.cfg["on_unknown_session"] = "skip"
        self.assertIsNone(hao.new_resume_line(p, "bash", "/x", self.cfg))

    def test_codex_resume_with_flags_prompt_dropped(self):
        p = {"kind": "codex", "exe": "/nope/codex", "pre": [], "cwd": "/p", "session_id": "01a2-ffff",
             "argv": ["/nope/codex", "--model", "gpt-x", "--dangerously-bypass-approvals-and-sandbox", "do a thing"]}
        line = hao.new_resume_line(p, "zsh", "/p", self.cfg)
        self.assertEqual(line, "cd /p && /nope/codex resume --model gpt-x --dangerously-bypass-approvals-and-sandbox 01a2-ffff")
        p["argv"] = ["/nope/codex", "exec", "x"]
        self.assertIsNone(hao.new_resume_line(p, "zsh", "/p", self.cfg))

    def test_node_launched_claude_keeps_the_script(self):
        p = {"kind": "claude", "exe": "node", "pre": ["/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js"], "cwd": "/p",
             "session_id": "s1", "argv": ["node", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js", "--model", "opus"]}
        line = hao.new_resume_line(p, "bash", "/p", self.cfg)
        self.assertTrue(line.endswith("cli.js --model opus --resume s1"), line)

    def test_unknown_shell_types_nothing(self):
        self.assertIsNone(hao.new_resume_line(self.prog(), "/usr/bin/nu", "/x", self.cfg))

    def test_login_shell_name_is_understood(self):
        self.assertIsNotNone(hao.new_resume_line(self.prog(), "-bash", "/x", self.cfg))


class RealShells(Base):
    """Run the generated line in real shells with a fake `claude`, hostile paths included."""

    def _run_in(self, shell, workdir, sid):
        fake = os.path.join(self.tmp, "fakebin", "claude")
        os.makedirs(os.path.dirname(fake), exist_ok=True)
        Path(fake).write_text('#!/bin/sh\nprintf "%s\\n" "$PWD" "$@" > "$HAO_OUT"\n')
        os.chmod(fake, os.stat(fake).st_mode | stat.S_IEXEC)
        p = {"kind": "claude", "exe": fake, "pre": [], "cwd": workdir, "session_id": sid,
             "argv": [fake, "--model", "opus", "do something; touch PWNED"]}
        line = hao.new_resume_line(p, shell, "/", self.cfg)
        out = os.path.join(self.tmp, "out.txt")
        env = dict(os.environ, HAO_OUT=out)
        r = subprocess.run([shell, "-c", line], cwd=self.tmp, env=env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, f"{shell}: {r.stderr}")
        return Path(out).read_text().splitlines()

    def test_every_installed_shell(self):
        shells = [s for s in ("bash", "sh", "dash", "zsh", "fish") if shutil.which(s)]
        if not shells:
            self.skipTest("no POSIX shell available")
        for name in shells:
            with self.subTest(shell=name):
                workdir = os.path.join(self.tmp, "it's $(touch PWNED) a \"dir\" `x`")
                os.makedirs(workdir, exist_ok=True)
                lines = self._run_in(shutil.which(name), workdir, "sess; touch PWNED")
                self.assertEqual(os.path.realpath(lines[0]), os.path.realpath(workdir))
                self.assertEqual(lines[1:], ["--model", "opus", "--resume", "sess; touch PWNED"])
                self.assertFalse(os.path.exists(os.path.join(self.tmp, "PWNED")), "injection!")
                self.assertFalse(os.path.exists(os.path.join(workdir, "PWNED")), "injection!")


class GenericAllowDeny(Base):
    def test_allowed(self):
        for argv in (["node", "/usr/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"],
                     ["node", "/usr/bin/npm", "start"],
                     ["/usr/bin/php", "artisan", "serve", "--port=8080"],
                     ["python3", "manage.py", "runserver"],
                     ["node", "/x/node_modules/.bin/vite"],
                     ["tail", "-f", "/var/log/syslog"]):
            self.assertTrue(hao.generic_allowed(argv, self.cfg), argv)

    def test_refused(self):
        for argv in (["php", "artisan", "migrate:fresh"], ["node", "npm-cli.js", "run", "deploy"], ["git", "push"],
                     ["rm", "-rf", "/tmp/x"], ["bash", "-c", "echo hi"], ["vim", "notes.md"], ["python3", "wipe.py"]):
            self.assertFalse(hao.generic_allowed(argv, self.cfg), argv)


class RebootScenario(Base):
    NPM = ["node", "/usr/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]

    def test_full_reboot(self):
        state = {"version": 1, "terminals": {}}
        os.makedirs(os.path.join(self.tmp, "bin"), exist_ok=True)
        fake = os.path.join(self.tmp, "bin", "claude")
        Path(fake).write_text("#!/bin/sh\n")
        os.chmod(fake, 0o755)
        node = shutil.which("node") or sys.executable   # must exist on disk for generic replay
        npm = [node] + self.NPM[1:]
        self.claude_session(500, "11111111-aaaa-bbbb-cccc-000000000001", "parity test")
        self.hc.terms = [term("t1", 100, 500, [fake, "--resume"]), term("t2", 101, 101), term("t3", 102, 502, npm, "/home/u/web")]
        self.tick(state)
        self.advance(30)
        self.tick(state)
        self.assertEqual(state["terminals"]["t1@1000"]["program"]["session_id"], "11111111-aaaa-bbbb-cccc-000000000001")
        self.assertIsNone(state["terminals"]["t2@1000"]["program"])
        self.assertEqual(state["terminals"]["t3@1000"]["program"]["kind"], "generic")
        self.assertEqual(self.hc.sent, [], "nothing typed while healthy")

        hao.save_state(state)
        state = hao.load_state()      # round trip: what survives the reboot

        self.advance(600)             # PC rebooted: new shell pids, idle prompts
        self.hc.terms = [term("t1", 900, 900), term("t2", 901, 901), term("t3", 902, 902, None, "/home/u/web")]
        self.tick(state)
        self.assertEqual(self.hc.sent, [], "waits for the shell to settle")
        self.assertIsNotNone(state["terminals"]["t1@1000"]["program"], "reboot must not erase the saved program")
        self.advance(6)
        self.tick(state)
        self.assertEqual(len(self.hc.sent), 2)
        sent = dict(self.hc.sent)
        self.assertTrue(sent["t1"].endswith("--resume 11111111-aaaa-bbbb-cccc-000000000001"), sent["t1"])
        self.assertTrue(sent["t3"].startswith("cd /home/u/web && "), sent["t3"])
        self.advance(15)
        self.tick(state)
        self.assertEqual(len(self.hc.sent), 2, "never typed twice")

        # the revived program runs; the session must survive
        self.claude_session(910, "11111111-aaaa-bbbb-cccc-000000000001")
        self.hc.terms = [term("t1", 900, 910, [fake, "--resume", "11111111-aaaa-bbbb-cccc-000000000001"]), term("t2", 901, 901), term("t3", 902, 902, None, "/home/u/web")]
        self.advance(15)
        self.tick(state)
        self.assertEqual(state["terminals"]["t1@1000"]["program"]["session_id"], "11111111-aaaa-bbbb-cccc-000000000001")

    def test_shutdown_race_keeps_snapshot_then_forgets_after_grace(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(500, "sid-1")
        self.hc.terms = [term("t1", 100, 500, ["/x/claude", "--resume"])]
        self.tick(state)
        self.advance(15)
        self.hc.terms = [term("t1", 100, 100)]     # programs killed by shutdown, same shell
        self.tick(state)
        self.assertIsNotNone(state["terminals"]["t1@1000"]["program"])
        self.advance(60)
        self.tick(state)
        self.assertIsNone(state["terminals"]["t1@1000"]["program"], "quit by you >45 s ago: forgotten")

    def test_short_lived_command_is_not_restarted(self):
        state = {"version": 1, "terminals": {}}
        node = sys.executable
        npm = [node, "/usr/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]
        self.hc.terms = [term("a1", 10, 11, npm)]
        self.tick(state)
        self.advance(3)
        self.hc.terms = [term("a1", 10, 10)]
        self.tick(state)
        self.advance(20)
        self.hc.terms = [term("a1", 77, 77)]
        self.tick(state)
        self.advance(10)
        self.tick(state)
        self.assertEqual(self.hc.sent, [])

    def test_does_not_type_when_something_already_runs(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(600, "sid-2")
        self.hc.terms = [term("b1", 20, 600, ["/x/claude", "--resume"])]
        self.tick(state)
        self.advance(100)
        self.claude_session(700, "sid-2")
        self.hc.terms = [term("b1", 21, 700, ["/x/claude", "--resume", "sid-2"])]   # the core resumed it itself
        self.tick(state)
        self.advance(20)
        self.tick(state)
        self.assertEqual(self.hc.sent, [])

    def test_failed_send_is_retried(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(650, "sid-3")
        self.hc.terms = [term("c1", 30, 650, ["/x/claude", "--resume"])]
        self.tick(state)
        self.advance(100)
        self.hc.terms = [term("c1", 31, 31)]
        self.tick(state)
        self.advance(6)
        self.hc.send_ok = False
        self.tick(state)
        self.hc.send_ok = True
        self.advance(15)
        self.tick(state)
        self.assertEqual(len(self.hc.sent), 2)

    def test_vanished_panes_are_pruned_late_and_failed_listing_changes_nothing(self):
        state = {"version": 1, "terminals": {}}
        self.hc.terms = [term("d1", 40, 40)]
        self.tick(state)
        self.hc.terms = None                         # hc unreachable
        self.advance(5000)
        self.tick(state)
        self.assertEqual(len(state["terminals"]), 1)
        self.hc.terms = []
        self.advance(60)
        self.tick(state)
        self.assertEqual(len(state["terminals"]), 1)
        self.advance(2000)
        self.tick(state)
        self.assertEqual(len(state["terminals"]), 0)

    def test_dry_run_types_nothing(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(500, "sid-4")
        self.hc.terms = [term("e1", 50, 500, ["/x/claude", "--resume"])]
        self.tick(state)
        self.advance(100)
        self.hc.terms = [term("e1", 51, 51)]
        self.tick(state, dry_run=True)
        self.advance(6)
        self.tick(state, dry_run=True)
        self.assertEqual(self.hc.sent, [])

    def test_force_revive_restarts_an_idle_pane(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(500, "sid-5")
        self.hc.terms = [term("f1", 60, 500, ["/x/claude", "--resume"])]
        self.tick(state)
        self.advance(15)
        self.hc.terms = [term("f1", 60, 60)]          # you quit it
        self.tick(state, force=True, only={"f1"})
        self.assertEqual(len(self.hc.sent), 1)
        self.assertIn("--resume sid-5", self.hc.sent[0][1])


class Sessions(Base):
    @unittest.skipIf(os.name == "nt", "POSIX file modes")
    def test_state_file_is_private_and_round_trips(self):
        st = {"version": 1, "terminals": {"t1@1": {"address": "t1", "program": None}}}
        hao.save_state(st)
        self.assertEqual(hao.load_state()["terminals"]["t1@1"]["address"], "t1")
        self.assertEqual(stat.S_IMODE(os.stat(hao.state_path()).st_mode), 0o600)

    def test_corrupt_state_falls_back_to_backup(self):
        st = {"version": 1, "terminals": {"t9@1": {"address": "t9", "program": None}}}
        hao.save_state(st)
        hao.save_state(st)                      # second save creates .bak
        Path(hao.state_path()).write_text("{ not json")
        self.assertIn("t9@1", hao.load_state()["terminals"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "needs /proc")
    def test_codex_session_matching(self):
        home = Path(self.cfg["codex"]["home"], "sessions", "2026", "12", "16")
        home.mkdir(parents=True)
        for name, cwd in (("rollout-a-ids1.jsonl", "/p/one"), ("rollout-b-ids2.jsonl", "/p/one"), ("rollout-c-ids3.jsonl", "/p/other")):
            sid = name.split("-")[-1].split(".")[0]
            (home / name).write_text(json.dumps({"type": "session_meta", "payload": {"id": sid, "cwd": cwd}}) + "\n{}\n")
            time.sleep(0.02)
        claimed = {}
        a = hao.codex_session(os.getpid(), "/p/one", None, claimed, self.cfg)
        self.assertEqual(a["id"], "ids2")                       # newest in that folder
        claimed[a["id"]] = True
        b = hao.codex_session(os.getpid(), "/p/one", None, claimed, self.cfg)
        self.assertEqual(b["id"], "ids1")                       # two panes never share an id
        c = hao.codex_session(os.getpid(), "/p/one", {"session_id": "ids1"}, {}, self.cfg)
        self.assertEqual(c["id"], "ids1")                       # a known id is preferred
        self.assertIsNone(hao.codex_session(os.getpid(), "/nowhere", None, {}, self.cfg))

    @unittest.skipUnless(sys.platform.startswith("linux"), "needs /proc")
    def test_process_start_time(self):
        s = hao.proc_start_epoch(os.getpid())
        self.assertTrue(time.time() - 3600 < s <= time.time())


class CostControl(Base):
    NPM = ["/usr/bin/node", "/usr/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]

    def test_idle_panes_are_inspected_less_often(self):
        state = {"version": 1, "terminals": {}}
        self.claude_session(513, "sid-cost")
        self.hc.terms = [term("i1", 11, 11), term("i2", 12, 12), term("i3", 13, 513, ["/x/claude", "--resume"])]
        self.tick(state)
        self.assertEqual(self.hc.get_calls, ["i1", "i2", "i3"], "first pass inspects every pane")
        self.hc.get_calls.clear()
        self.advance(10)
        self.tick(state)
        self.assertEqual(self.hc.get_calls, ["i3"], "then only the pane with a saved program")
        self.advance(25)
        self.hc.get_calls.clear()
        self.tick(state)
        self.assertEqual(sorted(self.hc.get_calls), ["i1", "i2", "i3"], "idle panes are re-inspected after idle_check_seconds")

    def test_plain_program_in_idle_pane_is_found_on_the_slow_cycle_and_agents_immediately(self):
        state = {"version": 1, "terminals": {}}
        self.hc.terms = [term("i1", 11, 11), term("i2", 12, 12)]
        self.tick(state)
        self.advance(10)
        self.hc.terms = [term("i1", 11, 611, self.NPM), term("i2", 12, 12)]    # dev server starts in i1: `hc ls` cannot see it
        self.tick(state)
        self.assertIsNone(state["terminals"]["i1@1000"]["program"], "documented latency: not seen before idle_check_seconds")
        self.advance(10)
        self.claude_session(712, "sid-new")
        self.hc.terms = [term("i1", 11, 611, self.NPM), term("i2", 12, 712, ["/x/claude", "--resume"])]
        self.tick(state)
        self.assertEqual(state["terminals"]["i2@1000"]["program"]["session_id"], "sid-new", "an agent pane is picked up on the next pass")
        self.advance(15)
        self.tick(state)
        self.assertIsNotNone(state["terminals"]["i1@1000"]["program"], "the dev server is found once idle_check_seconds has passed")

    def test_failed_get_does_not_prune_a_pane(self):
        state = {"version": 1, "terminals": {}}
        self.hc.terms = [term("j1", 21, 21)]
        self.tick(state)
        self.hc.get_fails = True
        self.advance(2000)
        self.tick(state)
        self.assertEqual(len(state["terminals"]), 1)

    def test_long_lived_flag_is_persisted(self):
        state = {"version": 1, "terminals": {}}
        self.hc.terms = [term("k1", 31, 32, self.NPM)]
        self.tick(state)
        self.assertFalse(state["terminals"]["k1@1000"]["program"]["long_lived"])
        self.advance(25)
        self.tick(state)
        self.assertTrue(state["terminals"]["k1@1000"]["program"]["long_lived"])


class DurableSaves(Base):
    def state(self):
        return {"version": 1, "terminals": {"x@1": {"address": "x", "created_ms": 1, "shell_pid": 5, "pending": False, "pending_since": None,
                "idle_since": None, "missing_since": None, "cwd": "/p",
                "program": {"kind": "generic", "sig": "s", "since": 100, "last_seen": 120, "session_id": None, "session_name": None,
                            "long_lived": True, "cwd": "/p", "exe": "a", "argv": ["a"]}}}}

    def setUp(self):
        super().setUp()
        hao._last_fp, hao._last_save_at = None, 0

    def test_quiet_system_does_not_rewrite_the_file(self):
        st = self.state()
        self.assertTrue(hao.save_state_if_changed(st, self.cfg), "first save writes")
        self.advance(10)
        st["terminals"]["x@1"]["program"]["last_seen"] = 999999
        st["terminals"]["x@1"]["last_full"] = 999999
        self.assertFalse(hao.save_state_if_changed(st, self.cfg), "volatile bookkeeping alone does not write")
        st["terminals"]["x@1"]["program"]["session_id"] = "changed"
        self.assertTrue(hao.save_state_if_changed(st, self.cfg), "a real change writes")
        self.assertFalse(hao.save_state_if_changed(st, self.cfg), "nothing changed: no write")
        self.advance(301)
        self.assertTrue(hao.save_state_if_changed(st, self.cfg), "the heartbeat still writes now and then")

    def test_bytes_are_flushed_to_disk_before_the_rename(self):
        calls = []
        real_fsync, real_replace = os.fsync, os.replace
        order = []
        os.fsync = lambda fd: (order.append("fsync"), real_fsync(fd))[1]
        os.replace = lambda a, b: (order.append("replace"), real_replace(a, b))[1]
        try:
            hao.save_state(self.state())
        finally:
            os.fsync, os.replace = real_fsync, real_replace
        self.assertIn("fsync", order)
        self.assertLess(order.index("fsync"), order.index("replace"), "fsync must come before the rename")
        self.assertEqual(list(Path(hao.state_path()).parent.glob("state.*.tmp")), [], "no temp file left behind")

    def test_empty_or_truncated_state_falls_back_to_the_backup(self):
        st = self.state()
        hao.save_state(st)
        hao.save_state(st)                                # creates state.json.bak
        p = hao.state_path()
        p.write_text("")
        self.assertIn("x@1", hao.load_state()["terminals"], "empty main (power cut after rename)")
        p.write_text('{ "version": 1, "terminals": { "x@1": { "addr')
        self.assertIn("x@1", hao.load_state()["terminals"], "truncated main")


class OldState(Base):
    def test_state_written_by_the_previous_version_still_restores(self):
        node = sys.executable   # any exe that exists
        npm = [node, "/usr/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]
        old = {"version": 1, "terminals": {"o1@1000": {"address": "o1", "created_ms": 1000, "shell_pid": 1, "shell_seen_at": 1, "cwd": "/web",
               "idle_since": None, "pending": False, "pending_since": None, "missing_since": None,   # no last_full
               "program": {"kind": "generic", "exe": node, "argv": npm, "cwd": "/web", "sig": "x", "since": 1000, "last_seen": 1100,
                           "session_id": None, "session_name": None}}}}                                # no long_lived
        self.hc.terms = [term("o1", 2, 2, None, "/web")]
        hao.tick(old, self.cfg, self.hc)
        self.advance(6)
        hao.tick(old, self.cfg, self.hc)
        self.assertEqual(len(self.hc.sent), 1)


class Config(Base):
    def test_default_json_matches_code(self):
        f = HERE.parent / "config.default.json"
        self.assertEqual(json.loads(f.read_text()), hao.DEFAULTS)

    def test_user_config_overrides_one_key_only(self):
        d = Path(os.environ["HERDR_AO_HOME"])
        d.mkdir(parents=True, exist_ok=True)
        (d / "config.json").write_text(json.dumps({"interval_seconds": 5, "claude": {"enabled": False}}))
        c = hao.load_config()
        self.assertEqual(c["interval_seconds"], 5)
        self.assertFalse(c["claude"]["enabled"])
        self.assertTrue(c["claude"]["keep_flags"])            # untouched siblings survive the merge

    def test_broken_config_falls_back_to_defaults(self):
        d = Path(os.environ["HERDR_AO_HOME"])
        d.mkdir(parents=True, exist_ok=True)
        (d / "config.json").write_text("{ oops")
        self.assertEqual(hao.load_config()["interval_seconds"], 10)


if __name__ == "__main__":
    unittest.main(verbosity=2)
