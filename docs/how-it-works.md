# How herdr-always-open works

## The problem, precisely

Herdr has two layers:

- **herdr-core (`hc`)** runs every terminal. Terminals survive closing or updating the app, but not a reboot.
- The **desktop app** (and the `hc` picker) is a client of the core.

After a reboot the core restarts each kept terminal as a *new shell in the last known folder* (`keep: true`, `last_cwd`, `restart_env` in its `terminals.json`). The program that was running is gone, and nothing relaunches it.

## What the core already tells us

`hc get <pane> --json` returns, for every pane:

```
pid                 the pane's own shell (changes when the shell is recreated)
created_ms          stable pane identity (with the address)
foreground.pid      the running program; equal to pid when the shell is idle
foreground.argv     exact command line
foreground.cwd      its folder
```

That is enough to detect *what ran* and *that the shell was recreated*, with no hooks in any agent.

## The state machine (per pane)

Key: `address@created_ms`. Entry: `shell_pid`, `cwd`, `program`, `idle_since`, `pending`.

```
every pass (10 s)
  hc ls                                 # one cheap call: every pane's address and agent
  skip `hc get` for a pane only if: nothing saved, not pending, inspected < idle_check_seconds ago,
                                    and `ls` shows just a shell
  read pane                             # hc get
  program = foreground, unless it is the shell itself (idle) or not allowed to restart

  if shell pid != saved shell pid:            # reboot / core restart
        if saved program and nothing runs now -> pending = true   (keep the program!)
        elif something runs now               -> adopt it, do nothing
  if pending:
        wait settle_seconds, wait for a prompt
        type the resume line with `hc send`   (retry if hc fails; give up after 10 min)
  else:
        program present  -> save/refresh it
        program absent   -> start an idle clock; forget it only after clear_grace_seconds
```

The important property: while a pane is `pending`, the daemon never *learns* from it. A freshly recreated idle shell cannot overwrite the saved program.

## Why each safety rule exists

| Rule | Reason |
|---|---|
| Keep a vanished program for 45 s | Shutdown kills programs first, then the daemon. Without this the last snapshot would be "everything idle". |
| Shell pid decides "recreated" | Works for reboots, core crashes and `hc server stop/start`, not only reboots. Boot-time comparison would miss the latter two. |
| Allow-list + deny-list for plain programs | Replaying the command that happened to run at shutdown (`php artisan migrate:fresh`) would be destructive. Dev servers are what people expect back. |
| `min_uptime_seconds` | A 3-second build that happened to be running at shutdown is not a service. Stored as a persisted `long_lived` flag, because `last_seen` is no longer written every pass. |
| Idle panes are checked every 30 s, not 10 s | `hc ls` names only programs Herdr recognises as agents. A plain `npm run dev` still shows as the shell (checked against a live core), so a pane that looks idle cannot be trusted to be idle: it is re-read on a slower cycle instead of never. The cost is that a dev server started in an idle pane is noticed up to `idle_check_seconds` late. |
| Write `state.json` only on change | A fingerprint ignores volatile fields (`last_seen`, `last_full`, `updated`). A quiet system writes once per `save_heartbeat_seconds`. |
| Flush to disk before the rename | Writing to a temp file, `fsync`/`Flush(true)`, then an atomic replace means a power cut leaves either the old file or the new one, never an empty one. The previous copy is also kept as `state.json.bak`. |
| Prompts are never replayed | `claude --resume <id>` already restores the conversation; replaying "fix the bug" would send it twice. |
| Wait for a prompt, then type | PSReadLine can garble input pasted while the profile loads. |
| Never start the core | Starting it from a hidden daemon could tie the core's lifetime to the daemon's. The Herdr app starts the core; the daemon waits. |
| `ensure_keep` off by default | Herdr turns keep off for parked panes and sub-agents deliberately. |

## Where the exact session id comes from

- **Claude Code** writes `<config>/sessions/<pid>.json` for each running interactive session, containing `sessionId`, `cwd` and `kind`. The pane's foreground pid is the file name. This is exact, even with several sessions in one folder, and follows `/clear` and `/resume` because the file is updated.
- **Codex** writes `sessions/YYYY/MM/DD/rollout-*.jsonl` whose first line is `{type: session_meta, payload: {id, cwd}}`. The daemon reads only that first line (cached), keeps files in the pane's folder written since the process started, prefers the session it already knew, and avoids giving two panes the same id in one pass. This is a heuristic.

## Files

| File | Purpose |
|---|---|
| `%APPDATA%\herdr-always-open\state.json` | saved panes (atomic write, `.bak` kept) |
| `%APPDATA%\herdr-always-open\config.json` | your settings |
| `%APPDATA%\herdr-always-open\log.txt` | every decision, rotated at 1 MB |
| `%LOCALAPPDATA%\herdr-always-open\app\` | installed copy of the program |

Override the data folder with the `HERDR_AO_HOME` environment variable (the tests do).

## The Linux port

[`linux/herdr_always_open.py`](../linux/herdr_always_open.py) is the same state machine in Python (standard library only), with the same state keys, config keys and safety rules. What differs: POSIX quoting (`shlex.quote`) instead of PowerShell quoting, `/proc` for process start time, and a systemd user unit (`KillMode=process`) instead of a scheduled task. If you change the logic in one edition, change the other: both test suites replay the same reboot scenario.

## Test seam

`Set-HaoBackend` replaces the `hc` calls with scriptblocks and fixes the clock. `tests\Run-Tests.ps1` uses it to replay a whole reboot in milliseconds without touching real panes.
