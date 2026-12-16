# herdr-always-open: revive the exact programs of every Herdr pane after a reboot.
#
# Works against herdr-core (`hc`), the engine behind the Herdr desktop app and
# the `hc` terminal picker. See docs/how-it-works.md.
#
# Compatible with Windows PowerShell 5.1 and PowerShell 7.

$script:Backend      = $null   # test seam: scriptblocks standing in for hc
$script:NowOverride  = $null   # test seam: fixed clock (unix seconds)
$script:HcExe        = $null
$script:LogToHost    = $false
$script:CodexMetaCache = @{}   # rollout path -> cwd (first line is read once)

# ---------------------------------------------------------------- paths / config

function Get-HaoHome {
    if ($env:HERDR_AO_HOME) { return $env:HERDR_AO_HOME }
    $base = if ($env:APPDATA) { $env:APPDATA } else { Join-Path $HOME '.config' }
    return (Join-Path $base 'herdr-always-open')
}

function Get-HaoDefaultConfig {
    return @{
        # How often panes with a saved program (and panes showing an agent) are inspected.
        interval_seconds       = 10
        # How often an idle pane with nothing saved is inspected. A new plain program (a dev
        # server) is noticed within this long; a new Claude/Codex pane is noticed within one pass.
        idle_check_seconds     = 30
        # state.json is only rewritten when something meaningful changed, plus at least this often.
        save_heartbeat_seconds = 300
        # After a pane's shell is recreated, wait this long before typing into it.
        settle_seconds         = 5
        # Wait this long for a prompt before typing anyway.
        ready_timeout_seconds  = 25
        # A program must be gone this long before it is forgotten. This is what keeps
        # Windows shutdown (which kills your programs first) from erasing the snapshot.
        clear_grace_seconds    = 45
        # Give up reviving a pane after this long.
        revive_give_up_seconds = 600
        # Forget panes that no longer exist after this long.
        prune_after_seconds    = 1800
        # Pause between two revivals, so 30 agents do not start in the same second.
        stagger_ms             = 1500
        # If a pane's agent session cannot be identified: "picker" opens the agent's own
        # session picker, "skip" leaves a plain shell.
        on_unknown_session     = 'picker'
        # Paths. Empty means: find them.
        hc_path                = ''
        herdr_app_path         = ''
        # Launch the Herdr desktop app when the daemon starts (it also starts herdr-core).
        start_app              = $false
        # Turn on core "keep" for panes that lack it. Off by default: Herdr turns keep
        # off on purpose for parked panes and sub-agents.
        ensure_keep            = $false
        # Panes never touched, e.g. @('t7').
        exclude_addresses      = @()
        claude = @{
            enabled          = $true
            config_dir       = ''
            keep_flags       = @('--dangerously-skip-permissions', '--allow-dangerously-skip-permissions', '--chrome', '--ide', '--verbose')
            keep_value_flags = @('--model', '--permission-mode', '--effort', '--agent')
        }
        codex = @{
            enabled          = $true
            home             = ''
            keep_flags       = @('--dangerously-bypass-approvals-and-sandbox', '--dangerously-bypass-hook-trust', '--search', '--full-auto')
            keep_value_flags = @('-m', '--model', '-s', '--sandbox', '-a', '--ask-for-approval', '-p', '--profile', '-c', '--config')
        }
        generic = @{
            enabled = $true
            # A command line (program and arguments joined by spaces) must match one of
            # these regular expressions to be restarted, and none of the deny ones.
            # Dev servers and watchers only: restarting anything else on boot is unsafe.
            min_uptime_seconds = 20
            allow = @(
                'npm-cli\.js"?\s+(run(-script)?\s+)?(dev|start|serve|watch|preview|storybook)\b',
                '\bpnpm(\.cjs|\.exe)?"?\s+(run\s+)?(dev|start|serve|watch)\b',
                '\byarn(\.js|\.cjs)?"?\s+(run\s+)?(dev|start|serve|watch)\b',
                '\bbun(\.exe)?"?\s+(run\s+)?(dev|start)\b',
                'artisan"?\s+(serve|queue:work|queue:listen|horizon|reverb:start|schedule:work|pail)\b',
                '\bvite(\.js|\.cmd)?"?(\s+(dev|serve|preview))?(\s+--\S+)*\s*$',
                '\bcomposer(\.phar)?"?\s+(run(-script)?\s+)?dev\b',
                'flutter_tools\.snapshot"?\s+run\b',
                '\btail(\.exe)?\s+-[fF]\b'
            )
            deny = @(
                '(?i)\b(migrate|db:seed|seed|fresh|drop|reset|rm|del|delete|remove|publish|deploy|push|install|uninstall|format|wipe|truncate)\b'
            )
        }
    }
}

function ConvertTo-HaoHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-HaoHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-HaoHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        return , @($InputObject | ForEach-Object { ConvertTo-HaoHashtable $_ })
    }
    return $InputObject
}

function Merge-HaoConfig {
    param([hashtable]$Base, [hashtable]$Over)
    foreach ($k in $Over.Keys) {
        if ($Base.ContainsKey($k) -and $Base[$k] -is [hashtable] -and $Over[$k] -is [hashtable]) {
            Merge-HaoConfig -Base $Base[$k] -Over $Over[$k] | Out-Null
        } else {
            $Base[$k] = $Over[$k]
        }
    }
    return $Base
}

function Get-HaoConfig {
    $cfg = Get-HaoDefaultConfig
    $file = Join-Path (Get-HaoHome) 'config.json'
    if (Test-Path -LiteralPath $file) {
        try {
            $raw = Get-Content -LiteralPath $file -Raw -Encoding UTF8
            if ($raw.Trim()) {
                $user = ConvertTo-HaoHashtable ($raw | ConvertFrom-Json)
                Merge-HaoConfig -Base $cfg -Over $user | Out-Null
            }
        } catch {
            Write-HaoLog 'WARN' "config.json is invalid, using defaults: $($_.Exception.Message)"
        }
    }
    return $cfg
}

# ---------------------------------------------------------------- logging / time

function Write-HaoLog {
    param([string]$Level, [string]$Message)
    $line = '{0} {1,-5} {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogToHost) { Write-Host $line }
    try {
        $dir = Get-HaoHome
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $log = Join-Path $dir 'log.txt'
        if ((Test-Path -LiteralPath $log) -and ((Get-Item -LiteralPath $log).Length -gt 1MB)) {
            Move-Item -LiteralPath $log -Destination "$log.1" -Force
        }
        Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    } catch { }
}

function Set-HaoLogToHost { param([bool]$On) $script:LogToHost = $On }

function Get-HaoNow {
    if ($null -ne $script:NowOverride) { return [long]$script:NowOverride }
    return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

# ---------------------------------------------------------------- running hc

function ConvertTo-HaoArg {
    param([string]$Arg)
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $s = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $s = [regex]::Replace($s, '(\\+)$', '$1$1')
    return '"' + $s + '"'
}

function Invoke-HaoProcess {
    param([string]$Exe, [string[]]$Arguments, [int]$TimeoutMs = 20000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-HaoArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch { }
        return @{ ok = $false; code = -1; out = ''; err = 'timeout' }
    }
    $p.WaitForExit()
    return @{ ok = ($p.ExitCode -eq 0); code = $p.ExitCode; out = $o.Result; err = $e.Result }
}

function Find-HaoHc {
    param([hashtable]$Cfg)
    if ($Cfg.hc_path -and (Test-Path -LiteralPath $Cfg.hc_path)) { return $Cfg.hc_path }
    $cmd = Get-Command hc -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    if ($env:LOCALAPPDATA) {
        $p = Join-Path $env:LOCALAPPDATA 'Programs\herdr-core\hc.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Get-HaoBackend {
    param([hashtable]$Cfg)
    if ($script:Backend) { return $script:Backend }
    if (-not $script:HcExe) { $script:HcExe = Find-HaoHc $Cfg }
    if (-not $script:HcExe) { throw 'hc.exe (herdr-core) was not found. Set "hc_path" in config.json.' }
    return @{
        ServerRunning = {
            $r = Invoke-HaoProcess $script:HcExe @('server', 'status', '--json') 8000
            if (-not $r.ok) { return $false }
            try { return [bool](($r.out | ConvertFrom-Json).pid) } catch { return $false }
        }
        ListPanes = {
            # The cheap call: one row per pane (address, agent, cwd, state). No pid or created_ms.
            $r = Invoke-HaoProcess $script:HcExe @('ls', '--json') 15000
            if (-not $r.ok) { return $null }
            try { $j = $r.out | ConvertFrom-Json } catch { return $null }
            $items = if ($j.PSObject.Properties['terminals']) { $j.terminals } else { $j }
            $out = @()
            foreach ($it in @($items)) { if ($it.state -eq 'live') { $out += , $it } }
            return , $out
        }
        GetPane = {
            param($addr)
            $g = Invoke-HaoProcess $script:HcExe @('get', [string]$addr, '--json') 15000
            if (-not $g.ok) { return $null }
            try { return ($g.out | ConvertFrom-Json) } catch { return $null }
        }
        ReadScreen = {
            param($addr)
            $r = Invoke-HaoProcess $script:HcExe @('read', $addr, '--lines', '0') 10000
            if ($r.ok) { return $r.out } else { return $null }
        }
        Send = {
            param($addr, $text)
            $r = Invoke-HaoProcess $script:HcExe @('send', $addr, $text) 90000
            return $r.ok
        }
        Keep = {
            param($addr)
            return (Invoke-HaoProcess $script:HcExe @('keep', $addr) 10000).ok
        }
    }
}

# Test seam.
function Set-HaoBackend { param($Backend, $Now) $script:Backend = $Backend; $script:NowOverride = $Now }

# ---------------------------------------------------------------- state file

function Get-HaoStatePath { Join-Path (Get-HaoHome) 'state.json' }

function Get-HaoState {
    $path = Get-HaoStatePath
    $state = @{ version = 1; terminals = @{} }
    foreach ($candidate in @($path, "$path.bak")) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        try {
            $raw = Get-Content -LiteralPath $candidate -Raw -Encoding UTF8
            $j = ConvertTo-HaoHashtable ($raw | ConvertFrom-Json)
            if ($j -and $j.terminals) { $state.terminals = $j.terminals; return $state }
        } catch {
            Write-HaoLog 'WARN' "could not read $candidate, trying the backup: $($_.Exception.Message)"
        }
    }
    return $state
}

function Save-HaoState {
    param([hashtable]$State)
    $path = Get-HaoStatePath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $State.updated = [DateTime]::UtcNow.ToString('o')
    $json = $State | ConvertTo-Json -Depth 10
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    $tmp = "$path.tmp"
    # Write, then force the bytes onto the physical disk (not just the OS cache) BEFORE the rename,
    # so a power cut can never leave a renamed-but-empty file.
    $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    if (Test-Path -LiteralPath $path) {
        # Keep the previous good copy; one backup per 5 minutes is enough.
        $bak = "$path.bak"
        if (-not (Test-Path -LiteralPath $bak) -or ((Get-Date) - (Get-Item -LiteralPath $bak).LastWriteTime).TotalMinutes -ge 5) {
            Copy-Item -LiteralPath $path -Destination $bak -Force
        }
        [System.IO.File]::Replace($tmp, $path, [NullString]::Value)   # atomic swap, no .NET backup file ([NullString]: a plain $null becomes "")
    } else {
        [System.IO.File]::Move($tmp, $path)
    }
}

# What would be lost if the daemon died now. Volatile bookkeeping (last_seen, last_full, updated)
# is left out on purpose, so a quiet system does not rewrite the file every pass.
function Get-HaoFingerprint {
    param([hashtable]$State)
    $sb = New-Object System.Text.StringBuilder
    foreach ($k in ($State.terminals.Keys | Sort-Object)) {
        $e = $State.terminals[$k]; $p = $e.program
        [void]$sb.Append("$k|$($e.shell_pid)|$($e.pending)|$($e.pending_since)|$($e.idle_since)|$($e.missing_since)|")
        if ($p) { [void]$sb.Append("$($p.sig)|$($p.since)|$($p.session_id)|$($p.session_name)|$($p.long_lived)|$($p.cwd)|$($e.cwd)") }
        [void]$sb.Append("`n")
    }
    return $sb.ToString()
}

$script:LastFingerprint = $null
$script:LastSaveAt = 0

# Writes only when something meaningful changed, plus a heartbeat so `updated` still shows the daemon is alive.
function Save-HaoStateIfChanged {
    param([hashtable]$State, [hashtable]$Cfg)
    $fp = Get-HaoFingerprint $State
    $now = Get-HaoNow
    if ($fp -eq $script:LastFingerprint -and ($now - $script:LastSaveAt) -lt $Cfg.save_heartbeat_seconds) { return $false }
    Save-HaoState $State
    $script:LastFingerprint = $fp
    $script:LastSaveAt = $now
    return $true
}

# ---------------------------------------------------------------- recognising programs

$script:ShellExes = @('powershell.exe', 'pwsh.exe', 'cmd.exe', 'bash.exe', 'wsl.exe', 'nu.exe', 'zsh.exe', 'fish.exe')

function Get-HaoLeaf { param([string]$Path) if (-not $Path) { return '' }; return ([System.IO.Path]::GetFileName(($Path -replace '"', ''))).ToLowerInvariant() }

function Get-HaoClaudeDir {
    param([hashtable]$Cfg)
    if ($Cfg.claude.config_dir) { return $Cfg.claude.config_dir }
    if ($env:CLAUDE_CONFIG_DIR) { return $env:CLAUDE_CONFIG_DIR }
    return (Join-Path $HOME '.claude')
}

function Get-HaoCodexHome {
    param([hashtable]$Cfg)
    if ($Cfg.codex.home) { return $Cfg.codex.home }
    if ($env:CODEX_HOME) { return $env:CODEX_HOME }
    return (Join-Path $HOME '.codex')
}

# Claude Code writes <config>/sessions/<pid>.json for every running interactive session.
function Get-HaoClaudeSession {
    param([int]$ProcessId, [hashtable]$Cfg)
    $f = Join-Path (Join-Path (Get-HaoClaudeDir $Cfg) 'sessions') "$ProcessId.json"
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try {
        $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([int]$j.pid -ne $ProcessId -or -not $j.sessionId) { return $null }
        if ($j.PSObject.Properties['kind'] -and $j.kind -and $j.kind -ne 'interactive') { return $null }
        $name = $null
        if ($j.PSObject.Properties['name']) { $name = [string]$j.name }
        return @{ id = [string]$j.sessionId; name = $name }
    } catch { return $null }
}

# Codex has no per-process file. It writes sessions/YYYY/MM/DD/rollout-*.jsonl whose first
# line holds {cwd,id}. We pick rollouts in this cwd that were written since the process
# started, preferring the session we already knew, then the newest one not yet claimed.
function Get-HaoCodexSession {
    param([int]$ProcessId, [string]$Cwd, $Prev, [hashtable]$Claimed, [hashtable]$Cfg)
    $root = Join-Path (Get-HaoCodexHome $Cfg) 'sessions'
    if (-not (Test-Path -LiteralPath $root)) { return $null }
    $start = $null
    try { $start = (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime } catch { return $null }
    $since = $start.AddSeconds(-3)
    $cands = @()
    $files = Get-ChildItem -LiteralPath $root -Recurse -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime -Descending
    foreach ($f in $files) {
        if (-not $script:CodexMetaCache.ContainsKey($f.FullName)) {
            $meta = $null
            try {
                $sr = New-Object System.IO.StreamReader($f.FullName)
                try { $first = $sr.ReadLine() } finally { $sr.Dispose() }
                $o = $first | ConvertFrom-Json
                if ($o.type -eq 'session_meta') { $meta = @{ cwd = [string]$o.payload.cwd; id = [string]$o.payload.id } }
            } catch { }
            $script:CodexMetaCache[$f.FullName] = $meta
        }
        $m = $script:CodexMetaCache[$f.FullName]
        if ($m -and ($m.cwd.TrimEnd('\', '/') -ieq $Cwd.TrimEnd('\', '/'))) { $cands += $m.id }
    }
    if ($Prev -and $Prev.session_id -and ($cands -contains $Prev.session_id)) { return @{ id = $Prev.session_id; name = $null } }
    foreach ($id in $cands) { if (-not $Claimed.ContainsKey($id)) { return @{ id = $id; name = $null } } }
    return $null
}

# Returns $null when the pane is at an idle shell prompt or runs something we must not restart.
function Get-HaoProgram {
    param($Terminal, $Prev, [hashtable]$Claimed, [hashtable]$Cfg, [long]$Now)
    $fg = $Terminal.foreground
    if (-not $fg -or -not $fg.pid) { return $null }
    if ([int]$fg.pid -eq [int]$Terminal.pid) { return $null }   # the pane's own shell: idle
    $argv = @($fg.argv | ForEach-Object { [string]$_ })
    if ($argv.Count -eq 0) { return $null }

    $leaf0 = Get-HaoLeaf $argv[0]
    $leaf1 = if ($argv.Count -gt 1) { Get-HaoLeaf $argv[1] } else { '' }
    $kind = 'generic'
    if ($leaf0 -match '^claude(\.exe|\.cmd)?$') { $kind = 'claude' }
    elseif ($leaf0 -match '^codex(\.exe|\.cmd)?$' -or ($leaf0 -match '^node(\.exe)?$' -and $leaf1 -match '^codex(\.js)?$')) { $kind = 'codex' }

    $cwd = if ($fg.cwd) { [string]$fg.cwd } else { [string]$Terminal.cwd }
    $sig = "$kind|$($argv -join ' ')"
    $since = $Now
    if ($Prev -and $Prev.sig -eq $sig -and $Prev.since) { $since = [long]$Prev.since }
    $prog = @{
        kind = $kind; exe = $argv[0]; argv = $argv; cwd = $cwd; sig = $sig
        since = $since; last_seen = $Now; session_id = $null; session_name = $null
    }
    # Persisted instead of relying on last_seen (which is no longer written every pass).
    $prog.long_lived = [bool](($Prev -and $Prev.sig -eq $sig -and $Prev.long_lived) -or (($Now - $since) -ge [int]$Cfg.generic.min_uptime_seconds))

    switch ($kind) {
        'claude' {
            if (-not $Cfg.claude.enabled) { return $null }
            $s = Get-HaoClaudeSession -ProcessId ([int]$fg.pid) -Cfg $Cfg
            if ($s) { $prog.session_id = $s.id; $prog.session_name = $s.name }
            elseif ($Prev -and $Prev.kind -eq 'claude' -and $Prev.session_id) {
                # Right after we revived it the new process has no file yet: keep what we knew.
                $prog.session_id = $Prev.session_id; $prog.session_name = $Prev.session_name
            }
        }
        'codex' {
            if (-not $Cfg.codex.enabled) { return $null }
            $s = Get-HaoCodexSession -ProcessId ([int]$fg.pid) -Cwd $cwd -Prev $Prev -Claimed $Claimed -Cfg $Cfg
            if ($s) { $prog.session_id = $s.id; $Claimed[$s.id] = $true }
            elseif ($Prev -and $Prev.kind -eq 'codex' -and $Prev.session_id) { $prog.session_id = $Prev.session_id }
        }
        default {
            if (-not $Cfg.generic.enabled) { return $null }
            if (-not (Test-HaoGenericAllowed -Argv $argv -Cfg $Cfg)) { return $null }
        }
    }
    return $prog
}

function Test-HaoGenericAllowed {
    param([string[]]$Argv, [hashtable]$Cfg)
    $line = $Argv -join ' '
    foreach ($d in @($Cfg.generic.deny)) { if ($d -and ($line -match $d)) { return $false } }
    foreach ($a in @($Cfg.generic.allow)) { if ($a -and ($line -match $a)) { return $true } }
    return $false
}

# ---------------------------------------------------------------- building the resume line

function ConvertTo-HaoPsQuoted { param([string]$s) return "'" + ($s -replace "'", "''") + "'" }

# Keep only flags worth keeping, never prompts, never the old resume/continue flags.
# Returns $null for non-interactive (print mode) runs.
function Convert-HaoAgentArgs {
    param([string[]]$Tokens, [string[]]$KeepFlags, [string[]]$KeepValueFlags, [string[]]$DropValueFlags, [string[]]$Abort)
    $out = New-Object System.Collections.ArrayList
    $i = 0
    $keepF = @($KeepFlags | ForEach-Object { $_.ToLowerInvariant() })
    $keepV = @($KeepValueFlags | ForEach-Object { $_.ToLowerInvariant() })
    $dropV = @($DropValueFlags | ForEach-Object { $_.ToLowerInvariant() })
    $abort = @($Abort | ForEach-Object { $_.ToLowerInvariant() })
    while ($i -lt $Tokens.Count) {
        $a = $Tokens[$i]; $l = $a.ToLowerInvariant()
        $name = $l; $inline = $null
        if ($l.StartsWith('-') -and $l.Contains('=')) { $name = $l.Substring(0, $l.IndexOf('=')); $inline = $true }
        if ($abort -contains $name) { return $null }
        if ($dropV -contains $name) {
            # optional value: skip it when the next token is not a flag
            if (-not $inline -and ($i + 1) -lt $Tokens.Count -and -not $Tokens[$i + 1].StartsWith('-')) { $i += 2 } else { $i += 1 }
            continue
        }
        if ($keepF -contains $name) { [void]$out.Add($a); $i++; continue }
        if ($keepV -contains $name) {
            if ($inline) { [void]$out.Add($a); $i++; continue }
            if (($i + 1) -lt $Tokens.Count) { [void]$out.Add($a); [void]$out.Add($Tokens[$i + 1]); $i += 2; continue }
            $i++; continue
        }
        $i++   # unknown flag or positional prompt: dropped
    }
    return , @($out.ToArray())
}

function New-HaoResumeLine {
    param($Prog, [string]$ShellExe, [string]$Cwd, [hashtable]$Cfg)
    $shell = Get-HaoLeaf $ShellExe
    $dir = if ($Prog.cwd) { $Prog.cwd } else { $Cwd }
    $tokens = @(); if ($Prog.argv.Count -gt 1) { $tokens = @($Prog.argv[1..($Prog.argv.Count - 1)]) }
    $exe = $Prog.exe
    $argsOut = $null

    switch ($Prog.kind) {
        'claude' {
            $kept = Convert-HaoAgentArgs -Tokens $tokens -KeepFlags $Cfg.claude.keep_flags -KeepValueFlags $Cfg.claude.keep_value_flags `
                -DropValueFlags @('--resume', '-r', '-resume', '--session-id', '--fork-session') -Abort @('-p', '--print')
            if ($null -eq $kept) { return $null }
            # -c / --continue are not kept (unknown flags are dropped), the explicit id wins.
            $argsOut = @($kept)
            if ($Prog.session_id) { $argsOut += @('--resume', $Prog.session_id) }
            elseif ($Cfg.on_unknown_session -eq 'picker') { $argsOut += '--resume' }
            else { return $null }
            if (-not (Test-Path -LiteralPath $exe)) { $exe = 'claude' }
        }
        'codex' {
            $kept = Convert-HaoAgentArgs -Tokens $tokens -KeepFlags $Cfg.codex.keep_flags -KeepValueFlags $Cfg.codex.keep_value_flags `
                -DropValueFlags @() -Abort @('exec', 'e', 'review', 'mcp', 'login', 'logout')
            if ($null -eq $kept) { return $null }
            $argsOut = @('resume') + @($kept)
            if ($Prog.session_id) { $argsOut += $Prog.session_id }
            elseif ($Cfg.on_unknown_session -ne 'picker') { return $null }
            if (-not (Test-Path -LiteralPath $exe)) { $exe = 'codex' }
        }
        default {
            if (-not (Test-Path -LiteralPath $exe)) { return $null }
            $argsOut = $tokens
        }
    }

    if ($shell -eq 'powershell.exe' -or $shell -eq 'pwsh.exe') {
        $parts = @("& $(ConvertTo-HaoPsQuoted $exe)") + @($argsOut | ForEach-Object { ConvertTo-HaoPsQuoted $_ })
        $line = $parts -join ' '
        if ($dir) { $line = "Set-Location -LiteralPath $(ConvertTo-HaoPsQuoted $dir); $line" }
        return $line
    }
    if ($shell -eq 'cmd.exe') {
        foreach ($t in (@($exe, $dir) + @($argsOut))) { if ($t -match '["%^&|<>]') { return $null } }
        $line = (@("`"$exe`"") + @($argsOut | ForEach-Object { "`"$_`"" })) -join ' '
        if ($dir) { $line = "cd /d `"$dir`" && $line" }
        return $line
    }
    return $null   # unknown shell: do not guess
}

function Get-HaoDisplay {
    param($Prog)
    if (-not $Prog) { return '' }
    switch ($Prog.kind) {
        'claude' { $d = 'claude'; if ($Prog.session_id) { $d += " $($Prog.session_id.Substring(0, [Math]::Min(8, $Prog.session_id.Length)))" }; if ($Prog.session_name) { $d += " ""$($Prog.session_name)""" }; return $d }
        'codex'  { $d = 'codex'; if ($Prog.session_id) { $d += " $($Prog.session_id.Substring(0, [Math]::Min(8, $Prog.session_id.Length)))" }; return $d }
        default  { $t = @($Prog.argv | Select-Object -Skip 1 -First 3) -join ' '; return ((Get-HaoLeaf $Prog.exe) + ' ' + $t).Trim() }
    }
}

# ---------------------------------------------------------------- the reconcile loop

function Test-HaoShellReady {
    param($Backend, [string]$Address)
    $screen = & $Backend.ReadScreen $Address
    if ($null -eq $screen) { return $true }          # cannot tell: do not block forever
    $last = ($screen -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    if (-not $last) { return $false }
    return [bool]($last -match '[>$#%]\s*$')
}

function Invoke-HaoRevive {
    param($Backend, [string]$Address, $Entry, [string]$ShellExe, [hashtable]$Cfg, [switch]$DryRun)
    # Returns 'sent', 'unsafe' (nothing we may type; do not retry) or 'failed' (retry next pass).
    $line = New-HaoResumeLine -Prog $Entry.program -ShellExe $ShellExe -Cwd $Entry.cwd -Cfg $Cfg
    if (-not $line) {
        Write-HaoLog 'WARN' "$Address : nothing safe to restart for $(Get-HaoDisplay $Entry.program)"
        return 'unsafe'
    }
    if ($DryRun) {
        Write-HaoLog 'INFO' "$Address : would restart $(Get-HaoDisplay $Entry.program)"
        return 'sent'
    }
    if ([bool](& $Backend.Send $Address $line)) {
        Write-HaoLog 'INFO' "$Address : restarted $(Get-HaoDisplay $Entry.program)"
        return 'sent'
    }
    Write-HaoLog 'WARN' "$Address : hc send failed, will retry"
    return 'failed'
}

# A pane is "idle" when herdr-core reports one of these as its program. NOTE: `hc ls` only names
# programs Herdr recognises as agents (claude-code, codex, ...); a plain `npm run dev` still
# shows as the shell. So this is a hint for *how often to look*, never proof that nothing runs.
function Test-HaoIdleAgent {
    param($Agent)
    if (-not $Agent) { return $false }
    $l = (Get-HaoLeaf ([string]$Agent)).TrimStart('-') -replace '\.exe$', ''
    return (@('powershell', 'pwsh', 'cmd', 'bash', 'zsh', 'fish', 'sh', 'nu') -contains $l)
}

# One pass over every pane. Returns the list of actions taken. Mutates $State.
function Invoke-HaoTick {
    param([hashtable]$State, [hashtable]$Cfg, [switch]$DryRun, [switch]$ForceRevive, [string[]]$OnlyAddress)
    $backend = Get-HaoBackend $Cfg
    $now = Get-HaoNow
    $actions = @()

    $rows = & $backend.ListPanes
    if ($null -eq $rows) { Write-HaoLog 'WARN' 'could not list terminals; skipping this pass'; return $actions }

    # address -> newest entry key (the cheap list call carries no created_ms)
    $byAddr = @{}
    foreach ($k in $State.terminals.Keys) {
        $a = $State.terminals[$k].address
        if (-not $byAddr.ContainsKey($a) -or [long]$State.terminals[$k].created_ms -gt [long]$State.terminals[$byAddr[$a]].created_ms) { $byAddr[$a] = $k }
    }
    $canSkip = -not ($ForceRevive -or $Cfg.ensure_keep)

    $claimed = @{}
    $seenKeys = @{}
    foreach ($row in @($rows)) {
        $addr = [string]$row.address
        try {
            if ($Cfg.exclude_addresses -contains $addr) { continue }
            if ($OnlyAddress -and ($OnlyAddress -notcontains $addr)) { continue }

            # Cheap path: an idle pane with nothing saved is only inspected every idle_check_seconds.
            # Panes with a saved program, a pending restart, or an agent showing are inspected every pass.
            if ($canSkip -and $byAddr.ContainsKey($addr)) {
                $e0 = $State.terminals[$byAddr[$addr]]
                if (-not $e0.program -and -not $e0.pending -and $e0.last_full -and
                    (($now - [long]$e0.last_full) -lt $Cfg.idle_check_seconds) -and (Test-HaoIdleAgent $row.agent)) {
                    $seenKeys[$byAddr[$addr]] = $true
                    $e0.missing_since = $null
                    continue
                }
            }

            $g = & $backend.GetPane $addr
            if ($null -eq $g) {
                if ($byAddr.ContainsKey($addr)) { $seenKeys[$byAddr[$addr]] = $true }   # a failed call is not a vanished pane
                continue
            }
            $key = "$addr@$($g.created_ms)"
            $seenKeys[$key] = $true
            $shellPid = [int]$g.pid
            $shellExe = if ($g.argv -and @($g.argv).Count) { [string]@($g.argv)[0] } else { 'powershell.exe' }

            if ($Cfg.ensure_keep -and $g.PSObject.Properties['keep'] -and -not $g.keep -and -not $DryRun) {
                if (& $backend.Keep $addr) { Write-HaoLog 'INFO' "$addr : keep turned on" }
            }

            $entry = $State.terminals[$key]
            if (-not $entry) {
                $entry = @{ address = $addr; created_ms = $g.created_ms; shell_pid = $shellPid; shell_seen_at = $now
                            cwd = [string]$g.cwd; program = $null; idle_since = $null; pending = $false; pending_since = $null; missing_since = $null; last_full = $now }
                $State.terminals[$key] = $entry
            }
            $entry.missing_since = $null
            $entry.address = $addr
            $entry.last_full = $now
            $cwdNow = if ($g.foreground -and $g.foreground.cwd) { [string]$g.foreground.cwd } else { [string]$g.cwd }
            if ($cwdNow) { $entry.cwd = $cwdNow }

            $prog = Get-HaoProgram -Terminal $g -Prev $entry.program -Claimed $claimed -Cfg $Cfg -Now $now

            # The shell was recreated (reboot, core restart): this pane lost its program.
            if ([int]$entry.shell_pid -ne $shellPid) {
                $entry.shell_pid = $shellPid
                $entry.shell_seen_at = $now
                $entry.idle_since = $null
                $entry.pending = $false
                $entry.pending_since = $null
                if ($entry.program -and -not $prog) {
                    $entry.pending = $true; $entry.pending_since = $now
                    Write-HaoLog 'INFO' "$addr : shell was recreated; $(Get-HaoDisplay $entry.program) will be restarted"
                } elseif ($prog) {
                    $entry.program = $prog   # something already runs here (the core resumed it, or you did)
                }
            }

            if ($ForceRevive -and $entry.program -and -not $prog) { $entry.pending = $true; $entry.pending_since = $now; $entry.shell_seen_at = $now - $Cfg.settle_seconds }

            if ($entry.pending) {
                if ($prog) {
                    $entry.pending = $false; $entry.program = $prog
                    Write-HaoLog 'INFO' "$addr : $(Get-HaoDisplay $prog) is already running, nothing to restart"
                } elseif (($now - [long]$entry.pending_since) -gt $Cfg.revive_give_up_seconds) {
                    $entry.pending = $false
                    Write-HaoLog 'WARN' "$addr : gave up restarting $(Get-HaoDisplay $entry.program)"
                } else {
                    $age = $now - [long]$entry.shell_seen_at
                    $ready = $age -ge $Cfg.settle_seconds
                    if ($ready -and $age -lt ($Cfg.settle_seconds + $Cfg.ready_timeout_seconds)) { $ready = Test-HaoShellReady $backend $addr }
                    $upLong = $true
                    if ($entry.program.kind -eq 'generic') {
                        $p = $entry.program   # long_lived is new; older state files fall back to last_seen - since
                        $upLong = [bool]$p.long_lived -or ((([long]$p.last_seen) - ([long]$p.since)) -ge $Cfg.generic.min_uptime_seconds)
                    }
                    if (-not $upLong) {
                        $entry.pending = $false
                        Write-HaoLog 'INFO' "$addr : $(Get-HaoDisplay $entry.program) ran too briefly to be restarted"
                    } elseif ($ready) {
                        $res = Invoke-HaoRevive -Backend $backend -Address $addr -Entry $entry -ShellExe $shellExe -Cfg $Cfg -DryRun:$DryRun
                        if ($res -ne 'failed') {
                            $entry.pending = $false
                            if ($res -eq 'sent') {
                                $actions += "$addr $(Get-HaoDisplay $entry.program)"
                                if (-not $DryRun -and $Cfg.stagger_ms -gt 0) { Start-Sleep -Milliseconds $Cfg.stagger_ms }
                            }
                        }
                    }
                }
                continue   # never learn from a pane while it is being revived
            }

            if ($prog) {
                $entry.program = $prog
                $entry.idle_since = $null
            } elseif ($entry.program) {
                if (-not $entry.idle_since) { $entry.idle_since = $now }
                if (($now - [long]$entry.idle_since) -ge $Cfg.clear_grace_seconds) {
                    Write-HaoLog 'INFO' "$addr : $(Get-HaoDisplay $entry.program) has ended, forgotten"
                    $entry.program = $null; $entry.idle_since = $null
                }
            }
        } catch {
            Write-HaoLog 'ERROR' "$addr : $($_.Exception.Message)"
        }
    }

    # Panes that vanished are kept for a while (the core may still be starting), then pruned.
    foreach ($key in @($State.terminals.Keys)) {
        if ($seenKeys.ContainsKey($key)) { continue }
        $e = $State.terminals[$key]
        if (-not $e.missing_since) { $e.missing_since = $now }
        elseif (($now - [long]$e.missing_since) -ge $Cfg.prune_after_seconds) { $State.terminals.Remove($key) }
    }
    return $actions
}

# ---------------------------------------------------------------- daemon

function Start-HaoDaemon {
    $cfg = Get-HaoConfig
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, 'Local\herdr-always-open', [ref]$created)
    if (-not $created) { Write-HaoLog 'INFO' 'another daemon is already running; exiting'; return }
    try {
        Write-HaoLog 'INFO' 'daemon started'
        if ($cfg.start_app) { Start-HaoApp $cfg }
        # Herdr may be installed, or start, after us: keep looking instead of exiting.
        $backend = $null; $warned = $false
        while (-not $backend) {
            try { $backend = Get-HaoBackend (Get-HaoConfig) }
            catch {
                if (-not $warned) { Write-HaoLog 'WARN' "$($_.Exception.Message) Will keep looking."; $warned = $true }
                Start-Sleep -Seconds 30
            }
        }
        $state = Get-HaoState
        $announced = $false
        while ($true) {
            $cfg = Get-HaoConfig
            $running = $false
            try { $running = [bool](& $backend.ServerRunning) } catch { }
            if (-not $running) {
                if (-not $announced) { Write-HaoLog 'INFO' 'waiting for herdr-core to start'; $announced = $true }
                Start-Sleep -Seconds 5
                continue
            }
            $announced = $false
            try {
                Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
                Save-HaoStateIfChanged -State $state -Cfg $cfg | Out-Null
            } catch { Write-HaoLog 'ERROR' "pass failed: $($_.Exception.Message)" }
            Start-Sleep -Seconds ([Math]::Max(3, [int]$cfg.interval_seconds))
        }
    } finally {
        $mutex.ReleaseMutex(); $mutex.Dispose()
    }
}

function Start-HaoApp {
    param([hashtable]$Cfg)
    if (Get-Process -Name 'herdr-app' -ErrorAction SilentlyContinue) { return }
    $p = $Cfg.herdr_app_path
    if (-not $p -and $env:LOCALAPPDATA) { $p = Join-Path $env:LOCALAPPDATA 'Programs\herdr-app\herdr-app.exe' }
    if ($p -and (Test-Path -LiteralPath $p)) { Start-Process -FilePath $p; Write-HaoLog 'INFO' 'started the Herdr app' }
    else { Write-HaoLog 'WARN' 'start_app is on but herdr-app.exe was not found; set herdr_app_path' }
}

# ---------------------------------------------------------------- CLI helpers

function Get-HaoStatusRows {
    $state = Get-HaoState
    $rows = foreach ($e in $state.terminals.Values) {
        [pscustomobject]@{
            Pane    = $e.address
            Folder  = $e.cwd
            Program = if ($e.program) { Get-HaoDisplay $e.program } else { '-' }
            State   = if ($e.pending) { 'restarting' } elseif ($e.missing_since) { 'missing' } elseif ($e.program) { 'saved' } else { 'idle' }
        }
    }
    return @($rows | Sort-Object Pane)
}

Export-ModuleMember -Function Get-HaoHome, Get-HaoDefaultConfig, Get-HaoConfig, Merge-HaoConfig, ConvertTo-HaoHashtable,
    Write-HaoLog, Set-HaoLogToHost, Set-HaoBackend, Get-HaoState, Save-HaoState, Save-HaoStateIfChanged, Get-HaoStatePath,
    Get-HaoProgram, Test-HaoGenericAllowed, New-HaoResumeLine, Convert-HaoAgentArgs, Get-HaoDisplay,
    Invoke-HaoTick, Start-HaoDaemon, Get-HaoStatusRows, ConvertTo-HaoArg, Get-HaoNow
