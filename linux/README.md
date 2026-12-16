# herdr-always-open for Linux

Reboot your machine and every Herdr pane comes back running what it was running: same pane, same folder, and Claude Code and Codex reopen the **exact conversation**.

This is the Linux (and, untested, macOS) edition of [herdr-always-open](../README.md). The idea, the safety rules and the config keys are identical to the Windows edition; only the runtime differs:

| | Windows | Linux |
|---|---|---|
| Language | PowerShell 5.1+ | **Python 3.8+, standard library only** (no pip, no jq) |
| Starts at login | Task Scheduler logon task | **systemd user service** (XDG autostart if there is no systemd user session) |
| Quoting into the pane | PowerShell / cmd | **POSIX** (`shlex`): bash, zsh, sh, dash, ksh, fish |
| Process start time (Codex) | `Get-Process` | `/proc` (falls back to `ps`) |

How it works in four lines: a daemon asks herdr-core (`hc ls`, then `hc get`) what runs in each pane (every 10 s for panes with something saved or an agent showing, every 30 s for idle ones) and saves it, only when it changed, flushed to disk with `fsync` before the rename; for Claude it reads the exact session id from `~/.claude/sessions/<pid>.json`; after a reboot herdr-core brings each pane back as a fresh shell, the daemon notices the shell was recreated, waits for a prompt, and types the resume command into that same pane. Full design: [../docs/how-it-works.md](../docs/how-it-works.md).

## What comes back

| Pane was running | After reboot |
|---|---|
| **Claude Code** | `claude --resume <exact session id>`, safe flags kept (`--model`, `--dangerously-skip-permissions`, …) |
| **Codex** | `codex resume <session id>` (matched by folder and start time; best effort) |
| **Dev server / watcher** (`npm run dev`, `php artisan serve`, `vite`, `flutter run`, `manage.py runserver`, `uvicorn`, `flask run`, `cargo watch`, `tail -f`, …) | same command, same folder (allow-list) |
| Anything else (`git push`, `rm`, migrations, one-off scripts) | **not** restarted: a plain shell in the same folder |

## Install

Requirements: Linux with Python 3.8+, the Herdr app / herdr-core (`hc`) installed. No root.

```bash
git clone https://github.com/rocketpuncher1000/herdr-always-open
cd herdr-always-open/linux
./install.sh
```

Options: `--linger` (start at boot, before you log in: `loginctl enable-linger`), `--no-start`, `--dry-run`, `--files-only` (write files, run no systemctl).

It copies the program to `~/.local/share/herdr-always-open/`, links `~/.local/bin/herdr-always-open`, writes `~/.config/herdr-always-open/config.json` (never overwrites yours, and records the absolute `hc` path because systemd's `PATH` is shorter than your shell's), installs `~/.config/systemd/user/herdr-always-open.service` and starts it.

```bash
herdr-always-open status
```
```
Pane  Folder                  Program                         State
t2q   /home/u/my-app  claude 0a1b2c3d "Fix login bug"  saved
t2w   /home/u/my-app  -                                idle
```

**First-reboot check:** open a Claude pane, a dev server and a plain shell → `herdr-always-open status` shows them `saved` → reboot → open Herdr → within about 30 s the panes start by themselves. If not: `journalctl --user -u herdr-always-open -e` and `~/.local/state/herdr-always-open/log.txt` (every decision is logged, e.g. `t2v : restarted claude 9f3e2c1a`).

## Everyday commands

```bash
herdr-always-open status                   # what is saved per pane
herdr-always-open once --dry-run           # look, change nothing
herdr-always-open revive --address t5      # restart pane t5's saved program now (it must be at a prompt)
herdr-always-open revive --all
herdr-always-open forget --address t5
herdr-always-open config                   # paths + effective settings
herdr-always-open config --defaults        # all defaults as JSON
```

`revive` doubles as a rehearsal without rebooting: quit a program in a pane (`Ctrl+C`), then `revive --address <pane>` within 45 s.

## Configuration

`~/.config/herdr-always-open/config.json`, a full copy of [`config.default.json`](config.default.json); delete the keys you do not change. Re-read every pass.

Same keys as the [Windows table](../README.md#configuration), minus the Windows-only `start_app`/`herdr_app_path`. The ones you will actually touch: `interval_seconds`, `idle_check_seconds`, `save_heartbeat_seconds`, `clear_grace_seconds`, `on_unknown_session` (`picker`/`skip`), `exclude_addresses`, `generic.allow` / `generic.deny` (regexes over the command line; **deny wins**), `claude.config_dir` / `codex.home` (needed if you set `CLAUDE_CONFIG_DIR` or `CODEX_HOME` in your shell rc, because a systemd service does not read it).

Paths follow XDG: config `~/.config/herdr-always-open/`, state and log `~/.local/state/herdr-always-open/` (`state.json` is mode `0600`: it holds command lines). Set `HERDR_AO_HOME` to keep everything in one folder.

## Safety, by design

Same as Windows: prompts are never replayed; plain programs need an allow-list match, no deny-list match and 20 s of runtime; a vanished program is kept 45 s so the shutdown that kills your programs cannot erase the snapshot; nothing is typed if something already runs in the new shell; it waits for a prompt first. Linux specifics:

- **Quoting is shell-safe.** Folder names and session ids go through `shlex.quote`. The tests run the generated line in real shells against a folder whose name contains a quote, `$(touch PWNED)`, double quotes and backticks, with a session id and an argument of `...; touch PWNED`. Nothing is executed.
- **Unknown shells get nothing typed** (nushell, elvish, …): it logs a warning rather than guess. Login shells (`-bash`) are recognised.
- **`KillMode=process`** in the unit, so stopping or restarting this service can never take herdr-core's panes with it.
- The daemon never starts herdr-core on purpose; it waits for it. If `hc` is missing it keeps looking (every 30 s) instead of exiting, so installing before Herdr is fine.

## Limits

- **Not run against a real Linux herdr-core.** The author's machine has none. The code reads the JSON that `hc get --json` documents and returns on Windows (`pid`, `foreground.{pid,argv,cwd}`, `created_ms`); if the Linux core words something differently the daemon will log it, and an issue with `hc get <pane> --json` output is all that is needed to fix it.
- **Claude's per-pid session file and the Codex rollout layout were verified on Windows.** They are the same files on Linux, but have not been looked at there.
- **Codex session matching is a heuristic** (the newest rollout in the pane's folder written since the process started). Two Codex panes in one folder could swap.
- **zsh and fish quoting is untested** (neither was installed on the test machine); bash, sh and dash were run for real. `shlex.quote` output is valid in all of them.
- **macOS** may work (the code falls back to `ps` for process start time) but has no launchd job; run `herdr_always_open.py run` from a login item. Untested.
- A power cut cannot keep programs alive, only restore them. The snapshot is `fsync`ed (file, then directory) before the atomic rename, with a `.bak` fallback, so you lose at most `interval_seconds` of changes (`idle_check_seconds` for a plain dev server started in an idle pane; a new agent pane is picked up on the next pass). Not tested with a real power cut. A program you quit less than 45 s before shutting down is still restored.
- Re-running `install.sh` upgrades in place: it restarts the service so the new code runs, and keeps your `config.json`.
- If you have **no systemd user session** (some containers, WSL without systemd) the installer falls back to an XDG autostart entry, which needs a graphical login.

## What was verified

On WSL2 Ubuntu (Linux 6.6, Python 3.14, bash/sh/dash), no `hc` installed:

| Check | Result |
|---|---|
| 39 tests (`python3 -m unittest discover -s linux/tests -v`): command lines, allow/deny, simulated reboot, shutdown race, retry, pruning, config, state file mode, idle-pane skipping, quiet saves, `fsync` before rename, empty/truncated `state.json` fallback, state from the previous version | pass |
| Generated lines executed in real `bash`, `sh`, `dash` with hostile folder names | pass, no injection |
| Codex matching against real `/proc` start times | pass |
| Real CLI and daemon against a fake `hc` executable: two `once` passes across a simulated reboot, daemon lock, SIGTERM exit 0, wait-for-hc | pass |
| `install.sh` / `uninstall.sh` (dry run, files-only, re-install keeps config, `--purge` leaves nothing) | pass |
| Real `systemctl --user`: install → active → install again (upgrade) → the daemon pid changed → uninstall leaves nothing | pass |
| Against a real Linux `hc` · a real reboot · zsh / fish · macOS | **not run** |

The same logic ran against a live Windows herdr-core with 34 panes; see the [Windows report](../README.md#what-was-verified).

## Uninstall

```bash
./uninstall.sh            # keeps your config and saved state
./uninstall.sh --purge    # deletes them too
```
