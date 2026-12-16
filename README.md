# herdr-always-open

**Reboot your PC and every Herdr pane comes back running what it was running.**
Same pane, same folder, and Claude Code and Codex reopen the *exact conversation*.

Herdr already restores your layout after a restart, but its own FAQ says the catch: "If the machine reboots or herdr-core stops, the programs stop too. Their panes come back with a shell in the same folder, but Herdr doesn't restart an agent or resume its work in progress."
This project closes that gap. An agent workspace like Orca keeps agents running when you close the app; this brings them back after a reboot.

```
before the reboot                      after the reboot (nothing typed by you)
┌──────────────┬──────────────┐        ┌──────────────┬──────────────┐
│ claude       │ npm run dev  │        │ claude       │ npm run dev  │
│ session a1b2…│ in E:\web    │   →    │ --resume a1b2│ in E:\web    │
├──────────────┼──────────────┤        ├──────────────┼──────────────┤
│ codex        │ (plain shell)│        │ codex resume │ (plain shell)│
│ session c3d4…│              │        │ c3d4…        │              │
└──────────────┴──────────────┘        └──────────────┴──────────────┘
```

| You use | Go to |
|---|---|
| **Windows**, lighter and with more agents (needs Go) | **[go/README.md](go/README.md)** |
| **Windows**, Herdr desktop app / herdr-core (`hc`) | this page (`herdr-always-open.ps1`) |
| **Linux** (and, untested, macOS) | **[linux/README.md](linux/README.md)**: Python 3 + systemd, same behaviour |
| **Herdr terminal UI** (`herdr`), any OS | [`tui/`](tui/), see [the TUI section](#the-herdr-terminal-ui-herdr) |

> **Status (Windows edition).** Tested on Windows 11, Windows PowerShell 5.1, herdr-core 0.1.23. 52 automated tests pass, and capture and restart were verified against a live core. One real reboot has also been observed with it running (see [What was verified](#what-was-verified)). Do the [first-reboot check](#first-reboot-check) once on your own machine.

## Go edition (Windows)

The same tool rewritten in Go: about 19 MB of private memory on the author's machine instead of about 67 MB, longer intervals, fewer `hc` calls, and OpenCode and Antigravity on top of Claude Code and Codex. It needs Go 1.27 or newer.

```powershell
powershell -ExecutionPolicy Bypass -File go\install.ps1
```

Details and limits are in [go/README.md](go/README.md). The rest of this page describes the PowerShell edition.

## How it works, in four lines

1. A small background daemon asks herdr-core what is running in each pane (`hc ls`, then `hc get`): the program, its arguments and its folder. Panes that run something worth restoring are looked at every 10 s; idle panes with nothing saved every 30 s.
2. For Claude Code it reads the exact session id from `~/.claude/sessions/<pid>.json`. For Codex it matches the session file in `~/.codex/sessions`. Dev servers are saved if they are on an allow-list.
3. That snapshot lives in `%APPDATA%\herdr-always-open\state.json`. It is written only when something meaningful changed (plus a heartbeat every 5 min), flushed to the physical disk before it replaces the old file, with a backup copy to fall back on. Worst case after a power cut you lose the last 10 s of changes (30 s for a plain dev server started in an idle pane).
4. After a reboot herdr-core brings each pane back as a fresh shell. The daemon sees the shell was recreated, waits for a prompt, and types the resume command into that same pane. Nothing is typed if something already runs there.

Details and design reasoning: [docs/how-it-works.md](docs/how-it-works.md).

## What comes back

| Pane was running | After reboot | How |
|---|---|---|
| **Claude Code** | `claude --resume <exact session id>`, your safe flags kept (`--model`, `--dangerously-skip-permissions`, …) | session id from Claude's own per-process file, so even 4 sessions in one folder come back as the right 4 |
| **Codex** | `codex resume <session id>` | session file match by folder and start time. Best effort, see [limits](#limits) |
| **Dev server / watcher** (`npm run dev`, `php artisan serve`, `vite`, `flutter run`, `queue:work`, …) | same command, same folder | allow-list in `config.json`, with a deny-list that overrides it |
| **Anything else** (`git push`, `rm`, a one-off script, a migration) | **not** restarted, a plain shell in the same folder | on purpose: replaying arbitrary commands at boot is dangerous |
| **Idle shell** | plain shell in the same folder | Herdr does this itself |

Not restored: what was on screen, unsaved in-memory state of a program, or a program's own progress. An agent resumes its *conversation*, not a half-finished tool call.

## Install

Requirements: Windows 10/11, Windows PowerShell 5.1 or newer (already there), the Herdr desktop app (it ships `hc.exe`). No admin rights.

```powershell
git clone https://github.com/rocketpuncher1000/herdr-always-open
cd herdr-always-open
powershell -ExecutionPolicy Bypass -File scripts\install.ps1
```

Add `-StartApp` to also open the Herdr app at every logon. Without it the daemon waits quietly until you open Herdr yourself. Add `-DryRun` to see what the installer would do.

The installer copies the program to `%LOCALAPPDATA%\herdr-always-open\app` (you can delete the clone afterwards), writes `%APPDATA%\herdr-always-open\config.json` without overwriting yours, and registers a hidden logon task `HerdrAlwaysOpen` that restarts itself if it ever stops.

Check it is working, any time:

```powershell
powershell -File "$env:LOCALAPPDATA\herdr-always-open\app\herdr-always-open.ps1" status
```

```
Pane Folder                          Program                        State
t2q  E:\projects\my-app              claude 0a1b2c3d "Fix login bug"  saved
t2w  E:\projects\my-app              -                                idle
```

### First-reboot check

1. Open a few panes: a Claude Code, a dev server, a plain shell.
2. Run `status` and make sure they show as `saved`.
3. Reboot. Open Herdr (or use `-StartApp`).
4. Within about 30 s the panes should start the programs by themselves. If not, read `%APPDATA%\herdr-always-open\log.txt`. Every decision is logged there, e.g. `t2v : restarted claude 9f3e2c1a`.

## Everyday commands

```powershell
.\herdr-always-open.ps1 status               # what is saved for each pane
.\herdr-always-open.ps1 once -DryRun         # look, change nothing
.\herdr-always-open.ps1 revive -Address t5   # restart pane t5's saved program now (pane must be at a prompt)
.\herdr-always-open.ps1 revive -All
.\herdr-always-open.ps1 forget -Address t5   # stop restoring pane t5
.\herdr-always-open.ps1 config               # where everything lives + effective settings
```

`revive` is also a safe way to rehearse without rebooting: quit a program in a pane (`Ctrl+C`) and run `revive -Address <pane>` within 45 s.

## Configuration

`%APPDATA%\herdr-always-open\config.json` (a full copy of [`config.default.json`](config.default.json); you can delete any key you do not change). It is re-read every pass, so edits apply within 10 s. Upgrading keeps your existing `config.json`, so new keys fall back to their defaults until you copy them in.

| Key | Default | Meaning |
|---|---|---|
| `interval_seconds` | `10` | how often panes with a saved program, or showing an agent, are inspected |
| `idle_check_seconds` | `30` | how often an idle pane with nothing saved is inspected (this is how fast a new plain dev server is noticed) |
| `save_heartbeat_seconds` | `300` | `state.json` is rewritten only on a meaningful change, and at least this often |
| `settle_seconds` | `5` | wait after a pane's shell is recreated before typing |
| `clear_grace_seconds` | `45` | a program must be gone this long before it is forgotten (protects against the shutdown race, see below) |
| `stagger_ms` | `1500` | pause between two restarts so 30 agents do not launch at once |
| `on_unknown_session` | `"picker"` | if a session id is unknown: `"picker"` opens the agent's own session list, `"skip"` leaves a shell |
| `start_app` | `false` | open the Herdr desktop app when the daemon starts |
| `ensure_keep` | `false` | turn on core "keep" for panes without it (off: Herdr disables it on purpose for parked panes and sub-agents) |
| `exclude_addresses` | `[]` | panes never touched, e.g. `["t7"]` |
| `claude.enabled` / `codex.enabled` / `generic.enabled` | `true` | switch a kind off |
| `claude.keep_flags`, `claude.keep_value_flags` | see file | flags carried over to the restarted command; prompts are never carried over |
| `generic.allow` / `generic.deny` | see file | regular expressions over the command line; **deny wins** |
| `generic.min_uptime_seconds` | `20` | a command must have run this long to be restarted |

To restore another dev server, add a regex to `generic.allow`, for example `"\\bdotnet(\\.exe)?\"?\\s+watch\\b"`. To use another agent, open an issue or add a branch to `Get-HaoProgram` and `New-HaoResumeLine` in [`src/HerdrAlwaysOpen.psm1`](src/HerdrAlwaysOpen.psm1).

## Safety, by design

- **Never replays a prompt.** Only flags from an allow-list are kept; the original prompt text and old `--resume`/`--continue` are dropped.
- **No blind command replay.** Non-agent programs need an allow-list match, no deny-list match, and 20 s of runtime. Defaults refuse `migrate`, `seed`, `fresh`, `drop`, `rm`, `deploy`, `push`, `install` and similar words.
- **Shutdown cannot erase your snapshot.** Windows kills your programs before it stops the daemon. A program that disappears is kept for 45 s, so the snapshot taken before shutdown wins.
- **Never types over you.** If anything already runs in the new shell (you, or Herdr's own resume), the pane is left alone. It also waits for a prompt first.
- **Never starts or stops herdr-core.** It only asks `hc server status` (which never starts a core on Windows), so removing this tool can never kill your panes.
- **Local only.** Nothing is sent anywhere. `state.json` holds the command lines of allow-listed programs, so treat it as private; it is outside the repo and git-ignored.

## Limits

- **Codex session matching is a heuristic.** Codex has no per-process id file like Claude. The daemon picks the Codex session file in the same folder written since that process started. With two Codex panes in one folder it could swap them. Not exercised on a live Codex run by the author (none was open). `on_unknown_session` covers the fallback.
- **Only panes that exist after the reboot are revived.** Herdr (not this tool) recreates the panes. If you closed a pane yourself it is gone from the snapshot after 30 minutes.
- **PowerShell and cmd panes only.** Panes whose own shell is Git Bash or WSL get no typed command (it logs a warning rather than guess).
- **A sudden power cut cannot keep your programs alive, only restore them.** The processes die with the power; the snapshot of what ran does not, because it is flushed to disk before the old file is replaced and a backup copy is kept (an empty or truncated `state.json` falls back to it). You lose at most the last `interval_seconds` of changes, or `idle_check_seconds` for a plain dev server started in an idle pane. A new Claude/Codex pane is picked up on the next pass, because `hc ls` names agents. A plain program is invisible to `hc ls`, which is why idle panes get the slower cycle. Whether herdr-core itself brings the panes back cleanly after a power cut is Herdr's behaviour and was not tested here.
- **A disk or SSD that lies about flushing** (some cheap drives and some virtual disks) can still lose the last write. That is outside what any program can fix.
- **Quit-then-reboot inside 45 s:** a program you deliberately quit less than 45 s before shutting down is still restored.
- **This page is the Windows edition.** Linux has its own, see [linux/README.md](linux/README.md).

## The Herdr terminal UI (`herdr`)

The TUI is a different program from the desktop app and has its own restore: it saves workspaces, tabs, panes, cwd and layout, and resumes AI agents by their native session id once the agent hook is installed. [`tui/`](tui/) turns the right settings on:

```powershell
powershell -ExecutionPolicy Bypass -File tui\install-tui.ps1 -DryRun            # preview
powershell -ExecutionPolicy Bypass -File tui\install-tui.ps1 -InstallIntegrations -AutoStartServer
```

- writes `[session] resume_agents_on_restore`, `startup_per_agent_delay_ms = 500` and `[experimental] pane_history` into `%APPDATA%\herdr\config.toml` (backed up first; existing keys updated in place) or use [`tui/config.toml`](tui/config.toml) by hand
- `-InstallIntegrations` runs `herdr integration install <agent>` for each agent CLI found, which is what lets Herdr learn each agent's session id
- `-AutoStartServer` starts `herdr server` at logon so the session is restored before you attach. Linux: [`tui/herdr-server.service`](tui/herdr-server.service)

The TUI restores agents only; it does not restart dev servers. **This part was written from the 0.9.5 docs and the TOML merging was tested, but `herdr` was not installed on the author's machine, so the TUI commands themselves were not run.** Use `-DryRun` first.

## What was verified

On Windows 11, PowerShell 5.1, herdr-core 0.1.23 with 34 live panes:

| Check | Result |
|---|---|
| 52 unit tests: command building, quoting, allow/deny, the full simulated-reboot flow, shutdown race, retry, pruning, idle-pane skipping, quiet saves, empty/truncated `state.json` fallback, state written by the previous version (`tests\Run-Tests.ps1`) | pass |
| Upgrade in place: the installer stopped the old daemon (pid changed) and kept `config.json` | pass |
| **A real reboot, observed once:** the PC rebooted while the daemon was installed; after it, 4 Claude panes were restarted with `--resume <their own session id>` in the right panes, and no other pane was typed into | pass (one observation, one machine) |
| Live capture: 4 Claude panes sharing one folder resolved to 4 different exact session ids | pass |
| Live restart: a saved `npm run dev` was typed by `hc send` into a pane with a recreated shell, started in the right folder | pass |
| Installer / uninstaller: task registered without admin, then removed cleanly | pass |
| Daemon: runs, saves all panes, second instance refused | pass |
| A power cut (as opposed to a clean reboot) | **not run** |
| Live Codex capture | **not run** (no Codex pane was open) |
| The `herdr` TUI scripts against a real install | **not run** |

Run the tests yourself: `powershell -NoProfile -File tests\Run-Tests.ps1`

### What it costs

Measured on the author's machine (34 panes, 4 of them running Claude): the daemon uses about 1.2% of one core and about 67 MB of private memory (a bare idle Windows PowerShell 5.1 already uses 56 MB; the "working set" that Task Manager shows swings between about 50 and 140 MB because Windows trims idle processes, so look at private memory); the `hc` helper calls add about 1.3% of one core (a lower bound, because very short processes can be missed by sampling), so about 2.5% of one core in total, roughly 0.3% of an 8-core CPU. Before this change the same setup measured roughly 7-8% of one core, because every pane was inspected and the file rewritten every 15 s. `state.json` is no longer rewritten while nothing changes (one write per 5 minutes instead of every pass).

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File scripts\uninstall.ps1          # keeps your state and config
powershell -ExecutionPolicy Bypass -File scripts\uninstall.ps1 -Purge   # deletes them too
```

## Why not herdr-core's own resume protocol?

herdr-core has one (an `OSC 7577` "resume record" that kept terminals replay after a reboot). On Windows no working emitter exists yet: the agent hook runs without a console, and Claude Code does not report it. See herdrdev/herdr-core issues [#510](https://github.com/herdrdev/herdr-core/issues/510) and [#650](https://github.com/herdrdev/herdr-core/issues/650). This tool reads what the core already records instead, so it needs no hooks, and it steps aside if the core ever resumes a pane itself. Related projects: [mikhailsal/herdr-agent-resume](https://github.com/mikhailsal/herdr-agent-resume) (Linux/macOS, OSC 7577 hooks) and [syntaxerror00100/herdr-claude-resume](https://github.com/syntaxerror00100/herdr-claude-resume) (Windows, Claude only, hook-based).

## License

MIT, see [LICENSE](LICENSE).
