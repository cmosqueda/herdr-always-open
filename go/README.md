# herdr-always-open, Go edition (Windows)

Same job as the PowerShell edition in the folder above, with less memory and more agents.
Needs Go 1.27+ to build.

```powershell
powershell -ExecutionPolicy Bypass -File go\install.ps1              # build, install, start
powershell -ExecutionPolicy Bypass -File go\install.ps1 -Uninstall
& "$env:LOCALAPPDATA\herdr-always-open\app\herdr-always-open.exe" status
```

It uses the same config, state file, log and logon task as the PowerShell edition, so only one of the two runs.

## What differs

| | PowerShell edition | Go edition |
|---|---|---|
| Pass every | 10 s | 30 s (5 s while a restart is waiting) |
| Unchanged pane re-inspected | 10 s with a program, 30 s idle | every 60 s |
| `hc server status` | every pass | only when herdr-core's process is gone |
| Agents | Claude, Codex | Claude, Codex, OpenCode, Antigravity |

The trade-off: a change that `hc ls` does not show (a dev server starting or stopping) can take up to 60 s to be noticed.

## Prompts after a restart

A restored program can stop at its own question, such as Codex offering an update. About 20 and 60 seconds after a restart the daemon reads the pane and, if it sees a question or menu, logs `... is waiting at a prompt`. It never answers it. The detection is a text match, so it can miss a prompt or flag one that is not there.

## Session matching

- **Claude Code:** exact, from its per-process file. A session with no saved conversation (nothing was sent in it) starts as a fresh `claude`.
- **Codex:** best effort, by folder and file time.
- **OpenCode:** best effort, from `opencode session list` in the pane's folder, resumed with `--session`.
- **Antigravity:** best effort, from its folder-to-conversation map, resumed with `--conversation`.

Two OpenCode or Codex panes in one folder can be swapped. Two Antigravity panes in one folder share one map entry, so only one resumes its conversation; the other starts fresh.
One real reboot restored Claude Code and Antigravity sessions, and resumed Codex, which then waited at its own update prompt. OpenCode restore is covered by unit tests only.
