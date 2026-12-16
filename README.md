# herdr-always-open

**Reboot your PC and every Herdr pane comes back running what it was running.**
Same pane, same folder, and Claude Code and Codex reopen the *exact conversation*.

Herdr already restores your layout after a restart, but its own FAQ says the catch: "If the machine reboots or herdr-core stops, the programs stop too. Their panes come back with a shell in the same folder, but Herdr doesn't restart an agent or resume its work in progress."
This project closes that gap, the way an agent workspace like Orca keeps terminals across a shutdown.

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
| **Windows**, Herdr desktop app / herdr-core (`hc`) | this page (`herdr-always-open.ps1`) |
| **Linux** (and, untested, macOS) | **[linux/README.md](linux/README.md)**: Python 3 + systemd, same behaviour |
| **Herdr terminal UI** (`herdr`), any OS | [`tui/`](tui/), see [the TUI section](#the-herdr-terminal-ui-herdr) |

> **Status (Windows edition).** Tested on Windows 11, Windows PowerShell 5.1, herdr-core 0.1.23. 37 automated tests pass, and capture and restart were verified against a live core (see [What was verified](#what-was-verified)). A full reboot is the one thing the author could not run from inside a session, so do the [first-reboot check](#first-reboot-check) once.

## How it works, in four lines

1. A small background daemon looks at every pane every 15 s and asks herdr-core what is running there (`hc get`): the program, its arguments and its folder.
2. For Claude Code it reads the exact session id from `~/.claude/sessions/<pid>.json`. For Codex it matches the session file in `~/.codex/sessions`. Dev servers are saved if they are on an allow-list.
3. That snapshot lives in `%APPDATA%\herdr-always-open\state.json`, so it survives power loss. Worst case you lose the last 15 s.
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
git clone https://github.com/cmosqueda/herdr-always-open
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
t2q  E:\projects\my-app              claude 4a4607d1 "Fix login bug"  saved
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

`%APPDATA%\herdr-always-open\config.json` (a full copy of [`config.default.json`](config.default.json); you can delete any key you do not change). It is re-read every pass, so edits apply within 15 s.

| Key | Default | Meaning |
|---|---|---|
| `interval_seconds` | `15` | how often panes are inspected and saved |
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
- **A forced power cut loses at most `interval_seconds`** of changes (a program you started in the last 15 s).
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
| 37 unit tests: command building, quoting, allow/deny, the full simulated-reboot flow, shutdown race, retry, pruning (`tests\Run-Tests.ps1`) | pass |
| Live capture: 4 Claude panes sharing one folder resolved to 4 different exact session ids | pass |
| Live restart: a saved `npm run dev` was typed by `hc send` into a pane with a recreated shell, started in the right folder | pass |
| Installer / uninstaller: task registered without admin, then removed cleanly | pass |
| Daemon: runs, saves all panes, second instance refused | pass |
| A real reboot | **not run** (cannot be done from inside a session) |
| Live Codex capture | **not run** (no Codex pane was open) |
| The `herdr` TUI scripts against a real install | **not run** |

Run the tests yourself: `powershell -NoProfile -File tests\Run-Tests.ps1`

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File scripts\uninstall.ps1          # keeps your state and config
powershell -ExecutionPolicy Bypass -File scripts\uninstall.ps1 -Purge   # deletes them too
```

## Why not herdr-core's own resume protocol?

herdr-core has one (an `OSC 7577` "resume record" that kept terminals replay after a reboot). On Windows no working emitter exists yet: the agent hook runs without a console, and Claude Code does not report it. See herdrdev/herdr-core issues [#510](https://github.com/herdrdev/herdr-core/issues/510) and [#650](https://github.com/herdrdev/herdr-core/issues/650). This tool reads what the core already records instead, so it needs no hooks, and it steps aside if the core ever resumes a pane itself. Related projects: [mikhailsal/herdr-agent-resume](https://github.com/mikhailsal/herdr-agent-resume) (Linux/macOS, OSC 7577 hooks) and [syntaxerror00100/herdr-claude-resume](https://github.com/syntaxerror00100/herdr-claude-resume) (Windows, Claude only, hook-based).

## License

MIT, see [LICENSE](LICENSE).
