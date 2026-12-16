#!/usr/bin/env python3
"""herdr-always-open for Linux (and macOS): revive the programs of every Herdr pane after a reboot.

Works against herdr-core (`hc`). Python 3.8+, standard library only.
Same behaviour and config keys as the Windows version; see ../docs/how-it-works.md.

    herdr_always_open.py run        daemon (what the systemd user service runs)
    herdr_always_open.py once       one pass; add --dry-run to only look
    herdr_always_open.py status     what is saved for each pane
    herdr_always_open.py revive     restart saved programs now (--address t1 | --all)
    herdr_always_open.py forget     drop a pane's saved program (--address t1)
    herdr_always_open.py config     paths and effective settings (--defaults prints the defaults as JSON)
"""
import argparse
import copy
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEFAULTS = {
    "interval_seconds": 10,          # how often panes with a saved program (and panes showing an agent) are inspected
    # How often an idle pane with nothing saved is inspected. A new plain program (a dev server) is
    # noticed within this long; a new Claude/Codex pane is noticed within one pass.
    "idle_check_seconds": 30,
    # state.json is only rewritten when something meaningful changed, plus at least this often.
    "save_heartbeat_seconds": 300,
    "settle_seconds": 5,             # wait after a pane's shell is recreated before typing
    "ready_timeout_seconds": 25,     # wait this long for a prompt, then type anyway
    "clear_grace_seconds": 45,       # a vanished program is kept this long (shutdown race)
    "revive_give_up_seconds": 600,
    "prune_after_seconds": 1800,
    "stagger_ms": 1500,              # pause between two restarts
    "on_unknown_session": "picker",  # "picker" opens the agent's session list, "skip" leaves a shell
    "hc_path": "",
    "ensure_keep": False,            # off: Herdr disables keep on purpose for parked panes
    "exclude_addresses": [],
    "claude": {
        "enabled": True,
        "config_dir": "",
        "keep_flags": ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--chrome", "--ide", "--verbose"],
        "keep_value_flags": ["--model", "--permission-mode", "--effort", "--agent"],
    },
    "codex": {
        "enabled": True,
        "home": "",
        "keep_flags": ["--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust", "--search", "--full-auto"],
        "keep_value_flags": ["-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval", "-p", "--profile", "-c", "--config"],
    },
    "generic": {
        "enabled": True,
        "min_uptime_seconds": 20,
        # Regexes over the command line (arguments joined by spaces). Deny wins.
        "allow": [
            r"\bnpm(-cli\.js)?\s+(run(-script)?\s+)?(dev|start|serve|watch|preview|storybook)\b",
            r"\bpnpm(\.cjs|\.js)?\s+(run\s+)?(dev|start|serve|watch)\b",
            r"\byarn(\.js|\.cjs)?\s+(run\s+)?(dev|start|serve|watch)\b",
            r"\bbun\s+(run\s+)?(dev|start)\b",
            r"artisan\s+(serve|queue:work|queue:listen|horizon|reverb:start|schedule:work|pail)\b",
            r"\bvite(\.js)?(\s+(dev|serve|preview))?(\s+--\S+)*\s*$",
            r"\bcomposer(\.phar)?\s+(run(-script)?\s+)?dev\b",
            r"flutter_tools\.snapshot\s+run\b|\bflutter\s+run\b",
            r"manage\.py\s+runserver\b",
            r"\buvicorn\b",
            r"\bflask\s+(--app\s+\S+\s+)?run\b",
            r"\bcargo\s+watch\b",
            r"\btail\s+-[fF]\b",
        ],
        "deny": [
            r"(?i)\b(migrate|db:seed|seed|fresh|drop|reset|rm|del|delete|remove|publish|deploy|push|install|uninstall|format|wipe|truncate)\b",
        ],
    },
}

SHELLS_OK = {"bash", "zsh", "sh", "dash", "ksh", "fish"}   # shells we may type into
_now_override = None                                        # test seam
_codex_meta_cache = {}


# ------------------------------------------------------------------ paths / config / log

def config_dir():
    if os.environ.get("HERDR_AO_HOME"):
        return Path(os.environ["HERDR_AO_HOME"])
    base = os.environ.get("XDG_CONFIG_HOME") or str(Path.home() / ".config")
    return Path(base) / "herdr-always-open"


def state_dir():
    if os.environ.get("HERDR_AO_HOME"):
        return Path(os.environ["HERDR_AO_HOME"])
    base = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    return Path(base) / "herdr-always-open"


def merge(base, over):
    for k, v in over.items():
        if isinstance(base.get(k), dict) and isinstance(v, dict):
            merge(base[k], v)
        else:
            base[k] = v
    return base


def load_config():
    cfg = copy.deepcopy(DEFAULTS)
    f = config_dir() / "config.json"
    if f.exists():
        try:
            text = f.read_text(encoding="utf-8").strip()
            if text:
                merge(cfg, json.loads(text))
        except Exception as e:  # a broken config must never stop the daemon
            log("WARN", f"config.json is invalid, using defaults: {e}")
    return cfg


_log_to_stderr = False


def log(level, msg):
    line = "%s %-5s %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), level, msg)
    if _log_to_stderr:
        print(line, file=sys.stderr)
    try:
        d = state_dir()
        d.mkdir(parents=True, exist_ok=True)
        p = d / "log.txt"
        if p.exists() and p.stat().st_size > 1_000_000:
            os.replace(p, str(p) + ".1")
        with open(p, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def now():
    return int(_now_override) if _now_override is not None else int(time.time())


# ------------------------------------------------------------------ talking to hc

def find_hc(cfg):
    if cfg.get("hc_path") and os.path.exists(cfg["hc_path"]):
        return cfg["hc_path"]
    found = shutil.which("hc")
    if found:
        return found
    for cand in (Path.home() / ".local" / "bin" / "hc", Path.home() / ".herdr" / "bin" / "hc", Path("/usr/local/bin/hc")):
        if cand.exists():
            return str(cand)
    return None


class Hc:
    """The only place that runs hc. Tests replace it with a fake."""

    def __init__(self, exe):
        self.exe = exe

    def _run(self, args, timeout=20):
        try:
            r = subprocess.run([self.exe] + args, capture_output=True, text=True, timeout=timeout, encoding="utf-8", errors="replace")
            return r.returncode == 0, r.stdout
        except (subprocess.TimeoutExpired, OSError):
            return False, ""

    def server_running(self):
        ok, out = self._run(["server", "status", "--json"], 8)
        if not ok:
            return False
        try:
            return bool(json.loads(out).get("pid"))
        except ValueError:
            return False

    def list_panes(self):
        """The cheap call: one row per live pane (address, agent, cwd, state). No pid or created_ms."""
        ok, out = self._run(["ls", "--json"], 15)
        if not ok:
            return None
        try:
            j = json.loads(out)
        except ValueError:
            return None
        items = j.get("terminals", []) if isinstance(j, dict) else j
        return [it for it in items if it.get("state") == "live"]

    def get_pane(self, addr):
        ok, out = self._run(["get", str(addr), "--json"], 15)
        if not ok:
            return None
        try:
            return json.loads(out)
        except ValueError:
            return None

    def read_screen(self, addr):
        ok, out = self._run(["read", addr, "--lines", "0"], 10)
        return out if ok else None

    def send(self, addr, text):
        ok, _ = self._run(["send", addr, text], 90)
        return ok

    def keep(self, addr):
        return self._run(["keep", addr], 10)[0]


# ------------------------------------------------------------------ state file

def state_path():
    return state_dir() / "state.json"


def load_state():
    p = state_path()
    for cand in (p, Path(str(p) + ".bak")):
        if not cand.exists():
            continue
        try:
            j = json.loads(cand.read_text(encoding="utf-8"))
            if isinstance(j.get("terminals"), dict):
                return {"version": 1, "terminals": j["terminals"]}
        except Exception as e:
            log("WARN", f"could not read {cand}, trying the backup: {e}")
    return {"version": 1, "terminals": {}}


def save_state(state):
    p = state_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    state["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix="state.", suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(state, fh, indent=1)
        fh.flush()
        os.fsync(fh.fileno())   # force the bytes onto the disk BEFORE the rename, so a power cut cannot leave a renamed-but-empty file
    os.chmod(tmp, 0o600)        # command lines may be sensitive
    if p.exists():
        bak = Path(str(p) + ".bak")
        if not bak.exists() or time.time() - bak.stat().st_mtime >= 300:
            shutil.copy2(p, bak)
    os.replace(tmp, p)
    if os.name == "posix":      # make the rename itself durable
        try:
            dfd = os.open(str(p.parent), os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError:
            pass


def fingerprint(state):
    """What would be lost if the daemon died now. Volatile bookkeeping (last_seen, last_full, updated)
    is left out on purpose, so a quiet system does not rewrite the file every pass."""
    parts = []
    for k in sorted(state["terminals"]):
        e = state["terminals"][k]
        p = e.get("program")
        row = [k, e.get("shell_pid"), e.get("pending"), e.get("pending_since"), e.get("idle_since"), e.get("missing_since")]
        if p:
            row += [p.get("sig"), p.get("since"), p.get("session_id"), p.get("session_name"), p.get("long_lived"), p.get("cwd"), e.get("cwd")]
        parts.append("|".join(str(x) for x in row))
    return "\n".join(parts)


_last_fp = None
_last_save_at = 0


def save_state_if_changed(state, cfg):
    """Write only when something meaningful changed, plus a heartbeat so `updated` still shows the daemon is alive."""
    global _last_fp, _last_save_at
    fp = fingerprint(state)
    t = now()
    if fp == _last_fp and t - _last_save_at < cfg["save_heartbeat_seconds"]:
        return False
    save_state(state)
    _last_fp, _last_save_at = fp, t
    return True


# ------------------------------------------------------------------ recognising programs

def leaf(path):
    return os.path.basename((path or "").strip('"')).lower()


def claude_dir(cfg):
    return Path(cfg["claude"]["config_dir"] or os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")


def codex_home(cfg):
    return Path(cfg["codex"]["home"] or os.environ.get("CODEX_HOME") or Path.home() / ".codex")


def claude_session(pid, cfg):
    """Claude Code writes <config>/sessions/<pid>.json for each running interactive session."""
    f = claude_dir(cfg) / "sessions" / f"{pid}.json"
    try:
        j = json.loads(f.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if int(j.get("pid", -1)) != int(pid) or not j.get("sessionId"):
        return None
    if j.get("kind") and j["kind"] != "interactive":
        return None
    return {"id": str(j["sessionId"]), "name": j.get("name")}


def proc_start_epoch(pid):
    """Start time of a process (unix seconds), or None."""
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        ticks = int(stat.rsplit(")", 1)[1].split()[19])
        btime = next(int(l.split()[1]) for l in Path("/proc/stat").read_text().splitlines() if l.startswith("btime"))
        return btime + ticks / os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, IndexError, StopIteration):
        pass
    try:  # macOS and others: [[dd-]hh:]mm:ss elapsed
        out = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout.strip()
        days = 0
        if "-" in out:
            d, out = out.split("-", 1)
            days = int(d)
        parts = [int(x) for x in out.split(":")]
        while len(parts) < 3:
            parts.insert(0, 0)
        return time.time() - (days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2])
    except Exception:
        return None


def codex_session(pid, cwd, prev, claimed, cfg):
    """Codex has no per-process file: pick the rollout in this folder written since the process started."""
    root = codex_home(cfg) / "sessions"
    if not root.is_dir():
        return None
    start = proc_start_epoch(pid)
    if start is None:
        return None
    since = start - 3
    cands = []
    files = []
    for f in root.rglob("rollout-*.jsonl"):
        try:
            m = f.stat().st_mtime
        except OSError:
            continue
        if m >= since:
            files.append((m, f))
    for _, f in sorted(files, key=lambda t: t[0], reverse=True):
        key = str(f)
        if key not in _codex_meta_cache:
            meta = None
            try:
                with open(f, encoding="utf-8") as fh:
                    o = json.loads(fh.readline())
                if o.get("type") == "session_meta":
                    meta = {"cwd": str(o["payload"].get("cwd", "")), "id": str(o["payload"].get("id", ""))}
            except (OSError, ValueError, KeyError):
                pass
            _codex_meta_cache[key] = meta
        meta = _codex_meta_cache[key]
        if meta and meta["id"] and meta["cwd"].rstrip("/") == cwd.rstrip("/"):
            cands.append(meta["id"])
    if prev and prev.get("session_id") in cands:
        return {"id": prev["session_id"]}
    for i in cands:
        if i not in claimed:
            return {"id": i}
    return None


def generic_allowed(argv, cfg):
    line = " ".join(argv)
    for d in cfg["generic"]["deny"]:
        if d and re.search(d, line):
            return False
    return any(a and re.search(a, line) for a in cfg["generic"]["allow"])


def which_or(name):
    if os.path.isabs(name):
        return name
    return shutil.which(name) or name


def get_program(term, prev, claimed, cfg, t):
    """Return the restartable program in this pane, or None when it is idle or must not be restarted."""
    fg = term.get("foreground") or {}
    if not fg.get("pid"):
        return None
    if int(fg["pid"]) == int(term["pid"]):
        return None  # the pane's own shell: idle
    argv = [str(a) for a in (fg.get("argv") or [])]
    if not argv:
        return None
    l0 = leaf(argv[0])
    l1 = leaf(argv[1]) if len(argv) > 1 else ""
    kind, pre = "generic", []
    if re.fullmatch(r"claude(\.exe|\.cmd)?", l0):
        kind = "claude"
    elif l0 in ("node", "nodejs") and len(argv) > 1 and "claude-code" in argv[1]:
        kind, pre = "claude", [argv[1]]
    elif re.fullmatch(r"codex(\.exe|\.cmd)?", l0):
        kind = "codex"
    elif l0 in ("node", "nodejs") and len(argv) > 1 and re.fullmatch(r"codex(\.js)?", l1):
        kind, pre = "codex", [argv[1]]

    cwd = str(fg.get("cwd") or term.get("cwd") or "")
    sig = kind + "|" + " ".join(argv)
    since = int(prev["since"]) if prev and prev.get("sig") == sig and prev.get("since") else t
    prog = {"kind": kind, "exe": argv[0], "pre": pre, "argv": argv, "cwd": cwd, "sig": sig, "since": since,
            "last_seen": t, "session_id": None, "session_name": None}
    # Persisted instead of relying on last_seen (which is no longer written every pass).
    prog["long_lived"] = bool((prev and prev.get("sig") == sig and prev.get("long_lived"))
                              or (t - since) >= int(cfg["generic"]["min_uptime_seconds"]))

    if kind == "claude":
        if not cfg["claude"]["enabled"]:
            return None
        s = claude_session(int(fg["pid"]), cfg)
        if s:
            prog["session_id"], prog["session_name"] = s["id"], s["name"]
        elif prev and prev.get("kind") == "claude" and prev.get("session_id"):
            prog["session_id"], prog["session_name"] = prev["session_id"], prev.get("session_name")
    elif kind == "codex":
        if not cfg["codex"]["enabled"]:
            return None
        s = codex_session(int(fg["pid"]), cwd, prev, claimed, cfg)
        if s:
            prog["session_id"] = s["id"]
            claimed[s["id"]] = True
        elif prev and prev.get("kind") == "codex" and prev.get("session_id"):
            prog["session_id"] = prev["session_id"]
    else:
        if not cfg["generic"]["enabled"] or not generic_allowed(argv, cfg):
            return None
    return prog


# ------------------------------------------------------------------ building the resume line

def convert_args(tokens, keep_flags, keep_value_flags, drop_value_flags, abort):
    """Keep only flags worth keeping; never prompts nor the old resume/continue. None = do not restart."""
    out, i = [], 0
    kf = {x.lower() for x in keep_flags}
    kv = {x.lower() for x in keep_value_flags}
    dv = {x.lower() for x in drop_value_flags}
    ab = {x.lower() for x in abort}
    while i < len(tokens):
        a = tokens[i]
        low = a.lower()
        name, inline = low, False
        if low.startswith("-") and "=" in low:
            name, inline = low.split("=", 1)[0], True
        if name in ab:
            return None
        if name in dv:
            if not inline and i + 1 < len(tokens) and not tokens[i + 1].startswith("-"):
                i += 2
            else:
                i += 1
            continue
        if name in kf:
            out.append(a)
            i += 1
            continue
        if name in kv:
            if inline:
                out.append(a)
                i += 1
            elif i + 1 < len(tokens):
                out += [a, tokens[i + 1]]
                i += 2
            else:
                i += 1
            continue
        i += 1  # unknown flag or positional prompt: dropped
    return out


def new_resume_line(prog, shell_exe, cwd, cfg):
    shell = leaf(shell_exe).lstrip("-")
    if shell not in SHELLS_OK:
        return None  # unknown shell: do not guess
    directory = prog.get("cwd") or cwd
    argv = prog["argv"]
    pre = list(prog.get("pre") or [])
    tokens = argv[1 + len(pre):]
    exe = which_or(argv[0])

    if prog["kind"] == "claude":
        kept = convert_args(tokens, cfg["claude"]["keep_flags"], cfg["claude"]["keep_value_flags"],
                            ["--resume", "-r", "-resume", "--session-id", "--fork-session"], ["-p", "--print"])
        if kept is None:
            return None
        if prog.get("session_id"):
            kept += ["--resume", prog["session_id"]]
        elif cfg["on_unknown_session"] == "picker":
            kept += ["--resume"]
        else:
            return None
        args = pre + kept
    elif prog["kind"] == "codex":
        kept = convert_args(tokens, cfg["codex"]["keep_flags"], cfg["codex"]["keep_value_flags"], [],
                            ["exec", "e", "review", "mcp", "login", "logout"])
        if kept is None:
            return None
        args = pre + ["resume"] + kept
        if prog.get("session_id"):
            args.append(prog["session_id"])
        elif cfg["on_unknown_session"] != "picker":
            return None
    else:
        if not os.path.exists(exe):
            return None
        args = tokens

    line = " ".join(shlex.quote(p) for p in [exe] + args)
    if directory:
        line = f"cd {shlex.quote(directory)} && {line}"
    return line


def display(prog):
    if not prog:
        return ""
    if prog["kind"] in ("claude", "codex"):
        d = prog["kind"]
        if prog.get("session_id"):
            d += " " + prog["session_id"][:8]
        if prog.get("session_name"):
            d += ' "%s"' % prog["session_name"]
        return d
    return (leaf(prog["exe"]) + " " + " ".join(prog["argv"][1:4])).strip()


# ------------------------------------------------------------------ the reconcile loop

PROMPT_RE = re.compile(r"[$#%>❯➜λ»]\s*$")


def shell_ready(hc, addr):
    screen = hc.read_screen(addr)
    if screen is None:
        return True  # cannot tell: do not block forever
    lines = [l for l in screen.splitlines() if l.strip()]
    return bool(lines) and bool(PROMPT_RE.search(lines[-1]))


def revive(hc, addr, entry, shell_exe, cfg, dry_run):
    """Returns 'sent', 'unsafe' (nothing we may type; do not retry) or 'failed' (retry next pass)."""
    line = new_resume_line(entry["program"], shell_exe, entry.get("cwd", ""), cfg)
    if not line:
        log("WARN", f"{addr} : nothing safe to restart for {display(entry['program'])}")
        return "unsafe"
    if dry_run:
        log("INFO", f"{addr} : would restart {display(entry['program'])}")
        return "sent"
    if hc.send(addr, line):
        log("INFO", f"{addr} : restarted {display(entry['program'])}")
        return "sent"
    log("WARN", f"{addr} : hc send failed, will retry")
    return "failed"


IDLE_NAMES = {"powershell", "pwsh", "cmd", "bash", "zsh", "fish", "sh", "dash", "ksh", "nu"}


def idle_agent(agent):
    """`hc ls` only names programs Herdr recognises as agents (claude-code, codex, ...); a plain
    `npm run dev` still shows as the shell. So this is a hint for how often to look, never proof."""
    if not agent:
        return False
    name = leaf(str(agent)).lstrip("-")
    if name.endswith(".exe"):
        name = name[:-4]
    return name in IDLE_NAMES


def tick(state, cfg, hc, dry_run=False, force=False, only=None):
    t = now()
    actions = []
    rows = hc.list_panes()
    if rows is None:
        log("WARN", "could not list terminals; skipping this pass")
        return actions

    # address -> newest entry key (the cheap list call carries no created_ms)
    by_addr = {}
    for k, e in state["terminals"].items():
        a = e["address"]
        if a not in by_addr or int(e.get("created_ms") or 0) > int(state["terminals"][by_addr[a]].get("created_ms") or 0):
            by_addr[a] = k
    can_skip = not (force or cfg["ensure_keep"])

    claimed, seen = {}, set()
    for row in rows:
        addr = str(row["address"])
        try:
            if addr in cfg["exclude_addresses"] or (only and addr not in only):
                continue

            # Cheap path: an idle pane with nothing saved is only inspected every idle_check_seconds.
            # Panes with a saved program, a pending restart, or an agent showing are inspected every pass.
            if can_skip and addr in by_addr:
                e0 = state["terminals"][by_addr[addr]]
                if (not e0.get("program") and not e0.get("pending") and e0.get("last_full")
                        and t - int(e0["last_full"]) < cfg["idle_check_seconds"] and idle_agent(row.get("agent"))):
                    seen.add(by_addr[addr])
                    e0["missing_since"] = None
                    continue

            g = hc.get_pane(addr)
            if g is None:
                if addr in by_addr:
                    seen.add(by_addr[addr])   # a failed call is not a vanished pane
                continue
            key = f"{addr}@{g.get('created_ms')}"
            seen.add(key)
            shell_pid = int(g["pid"])
            gargv = g.get("argv") or []
            shell_exe = str(gargv[0]) if gargv else "bash"

            if cfg["ensure_keep"] and g.get("keep") is False and not dry_run:
                if hc.keep(addr):
                    log("INFO", f"{addr} : keep turned on")

            entry = state["terminals"].get(key)
            if not entry:
                entry = {"address": addr, "created_ms": g.get("created_ms"), "shell_pid": shell_pid, "shell_seen_at": t,
                         "cwd": str(g.get("cwd") or ""), "program": None, "idle_since": None, "pending": False,
                         "pending_since": None, "missing_since": None, "last_full": t}
                state["terminals"][key] = entry
            entry["missing_since"] = None
            entry["address"] = addr
            entry["last_full"] = t
            cwd_now = str((g.get("foreground") or {}).get("cwd") or g.get("cwd") or "")
            if cwd_now:
                entry["cwd"] = cwd_now

            prog = get_program(g, entry["program"], claimed, cfg, t)

            if int(entry["shell_pid"]) != shell_pid:   # shell recreated: reboot or core restart
                entry.update(shell_pid=shell_pid, shell_seen_at=t, idle_since=None, pending=False, pending_since=None)
                if entry["program"] and not prog:
                    entry["pending"], entry["pending_since"] = True, t
                    log("INFO", f"{addr} : shell was recreated; {display(entry['program'])} will be restarted")
                elif prog:
                    entry["program"] = prog   # something already runs here (the core resumed it, or you did)

            if force and entry["program"] and not prog:
                entry["pending"], entry["pending_since"] = True, t
                entry["shell_seen_at"] = t - cfg["settle_seconds"]

            if entry["pending"]:
                if prog:
                    entry["pending"], entry["program"] = False, prog
                    log("INFO", f"{addr} : {display(prog)} is already running, nothing to restart")
                elif t - int(entry["pending_since"]) > cfg["revive_give_up_seconds"]:
                    entry["pending"] = False
                    log("WARN", f"{addr} : gave up restarting {display(entry['program'])}")
                else:
                    age = t - int(entry["shell_seen_at"])
                    ready = age >= cfg["settle_seconds"]
                    if ready and age < cfg["settle_seconds"] + cfg["ready_timeout_seconds"]:
                        ready = shell_ready(hc, addr)
                    p = entry["program"]
                    long_enough = True
                    if p["kind"] == "generic":
                        # long_lived is new; older state files fall back to last_seen - since
                        long_enough = bool(p.get("long_lived")) or \
                            (int(p.get("last_seen") or 0) - int(p.get("since") or 0)) >= cfg["generic"]["min_uptime_seconds"]
                    if not long_enough:
                        entry["pending"] = False
                        log("INFO", f"{addr} : {display(p)} ran too briefly to be restarted")
                    elif ready:
                        res = revive(hc, addr, entry, shell_exe, cfg, dry_run)
                        if res != "failed":
                            entry["pending"] = False
                            if res == "sent":
                                actions.append(f"{addr} {display(p)}")
                                if not dry_run and cfg["stagger_ms"] > 0:
                                    time.sleep(cfg["stagger_ms"] / 1000.0)
                continue   # never learn from a pane while it is being revived

            if prog:
                entry["program"], entry["idle_since"] = prog, None
            elif entry["program"]:
                if not entry["idle_since"]:
                    entry["idle_since"] = t
                if t - int(entry["idle_since"]) >= cfg["clear_grace_seconds"]:
                    log("INFO", f"{addr} : {display(entry['program'])} has ended, forgotten")
                    entry["program"], entry["idle_since"] = None, None
        except Exception as e:  # one bad pane must not stop the others
            log("ERROR", f"{addr} : {e!r}")

    for key in list(state["terminals"]):
        if key in seen:
            continue
        e = state["terminals"][key]
        if not e.get("missing_since"):
            e["missing_since"] = t
        elif t - int(e["missing_since"]) >= cfg["prune_after_seconds"]:
            del state["terminals"][key]
    return actions


# ------------------------------------------------------------------ daemon and CLI

class _Stop(Exception):
    pass


def run_daemon():
    import fcntl  # POSIX only; imported here so the rest of the module loads anywhere
    d = state_dir()
    d.mkdir(parents=True, exist_ok=True)
    lock = open(d / "daemon.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("INFO", "another daemon is already running; exiting")
        return 0

    def _term(signum, frame):
        raise _Stop()

    signal.signal(signal.SIGTERM, _term)
    state = load_state()
    log("INFO", "daemon started")
    hc = None
    announced = warned_hc = False
    try:
        while True:
            cfg = load_config()
            if hc is None:   # Herdr may be installed, or start, after us: keep looking
                exe = find_hc(cfg)
                if not exe:
                    if not warned_hc:
                        log("WARN", 'hc (herdr-core) was not found; will keep looking. Set "hc_path" in config.json if it is somewhere unusual.')
                        warned_hc = True
                    time.sleep(30)
                    continue
                hc, warned_hc = Hc(exe), False
            if not hc.server_running():
                if not announced:
                    log("INFO", "waiting for herdr-core to start")
                    announced = True
                time.sleep(5)
                continue
            announced = False
            try:
                tick(state, cfg, hc)
                save_state_if_changed(state, cfg)
            except Exception as e:
                log("ERROR", f"pass failed: {e!r}")
            time.sleep(max(3, int(cfg["interval_seconds"])))
    except (_Stop, KeyboardInterrupt):
        try:
            save_state(state)
        except Exception:
            pass
        log("INFO", "daemon stopped")
        return 0


def status_rows():
    rows = []
    for e in load_state()["terminals"].values():
        st = "restarting" if e.get("pending") else "missing" if e.get("missing_since") else "saved" if e.get("program") else "idle"
        rows.append((e["address"], e.get("cwd", ""), display(e["program"]) if e.get("program") else "-", st))
    return sorted(rows)


def main(argv=None):
    global _log_to_stderr
    ap = argparse.ArgumentParser(description="Revive the programs of every Herdr pane after a reboot.")
    ap.add_argument("command", nargs="?", default="status", choices=["run", "once", "status", "revive", "forget", "config"])
    ap.add_argument("--address", action="append", default=[], help="pane address, e.g. t5 (repeatable)")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--defaults", action="store_true", help="with config: print the default settings as JSON")
    a = ap.parse_args(argv)

    if a.command == "run":
        return run_daemon()
    if a.command == "config":
        if a.defaults:
            print(json.dumps(DEFAULTS, indent=2))
            return 0
        print(f"config.json : {config_dir() / 'config.json'}\nstate.json  : {state_path()}\nlog.txt     : {state_dir() / 'log.txt'}\n")
        print(json.dumps(load_config(), indent=2))
        return 0
    if a.command == "status":
        rows = status_rows()
        if not rows:
            print("Nothing saved yet. Run: herdr_always_open.py once")
            return 0
        w = [max(len(str(r[i])) for r in rows + [("Pane", "Folder", "Program", "State")]) for i in range(4)]
        for r in [("Pane", "Folder", "Program", "State")] + rows:
            print("  ".join(str(c).ljust(w[i]) for i, c in enumerate(r)))
        return 0
    if a.command == "forget":
        if not a.address:
            ap.error("give --address t1")
        st = load_state()
        for e in st["terminals"].values():
            if e["address"] in a.address:
                e["program"], e["pending"] = None, False
        save_state(st)
        print("Forgot the saved program of: " + ", ".join(a.address))
        return 0

    # once / revive
    _log_to_stderr = True
    cfg = load_config()
    exe = find_hc(cfg)
    if not exe:
        print('hc (herdr-core) was not found. Set "hc_path" in config.json.', file=sys.stderr)
        return 1
    hc = Hc(exe)
    state = load_state()
    if a.command == "revive":
        if not a.all and not a.address:
            ap.error("give --address t1 or --all")
        cfg["stagger_ms"] = min(cfg["stagger_ms"], 1500)
        tick(state, cfg, hc, dry_run=a.dry_run, force=True, only=None if a.all else set(a.address))
    else:
        tick(state, cfg, hc, dry_run=a.dry_run)
    if not a.dry_run:
        save_state(state)
    return main(["status"])


if __name__ == "__main__":
    sys.exit(main())
