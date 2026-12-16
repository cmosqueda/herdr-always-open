<#
  Self-contained tests, no Pester needed. Uses a fake `hc` so nothing touches your real panes.
  Run:  powershell -NoProfile -File tests\Run-Tests.ps1
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'src\HerdrAlwaysOpen.psm1') -Force

$work = Join-Path ([IO.Path]::GetTempPath()) ("hao-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $work | Out-Null
$env:HERDR_AO_HOME = Join-Path $work 'home'
$claudeDir = Join-Path $work 'claude'
New-Item -ItemType Directory -Force (Join-Path $claudeDir 'sessions') | Out-Null

$script:fail = 0; $script:pass = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  ok   $name" } else { $script:fail++; Write-Host "  FAIL $name" -ForegroundColor Red }
}

function New-Cfg {
    $c = Get-HaoDefaultConfig
    $c.claude.config_dir = $claudeDir
    $c.codex.home = Join-Path $work 'codex-none'
    $c.stagger_ms = 0
    $c.settle_seconds = 5
    return $c
}

# ---- fake hc ------------------------------------------------------------------
$script:terms = @()
$script:sent = New-Object System.Collections.ArrayList
$script:screen = 'PS E:\proj> '
$script:sendOk = $true
function Set-Fake {
    Set-HaoBackend -Now $script:clock -Backend @{
        ServerRunning = { $true }
        ListTerminals = { , $script:terms }
        ReadScreen    = { param($a) $script:screen }
        Send          = { param($a, $t) [void]$script:sent.Add(@{ addr = $a; text = $t }); $script:sendOk }
        Keep          = { param($a) $true }
    }
}
function SetClock($v) { $script:clock = $v; Set-Fake }
function Advance($s) { $script:clock += $s; Set-Fake }
function New-Term($addr, $shellPid, $fgPid, $fgArgv, $cwd = 'E:\proj') {
    $name = if ($fgArgv) { [IO.Path]::GetFileName($fgArgv[0]) } else { 'powershell.exe' }
    $fg = [pscustomobject]@{ pid = $fgPid; name = $name; argv = @($fgArgv); cwd = $cwd }
    if ($fgPid -eq $shellPid) { $fg = [pscustomobject]@{ pid = $shellPid; name = 'powershell.exe'; argv = @('powershell.exe'); cwd = $cwd } }
    [pscustomobject]@{ address = $addr; created_ms = 1000; pid = $shellPid; argv = @('powershell.exe', '-NoExit'); cwd = $cwd; keep = $true; foreground = $fg }
}
function Write-ClaudeSession($procId, $sid, $name) {
    @{ pid = $procId; sessionId = $sid; cwd = 'E:\proj'; kind = 'interactive'; name = $name } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $claudeDir "sessions\$procId.json") -Encoding UTF8
}

# ---- 1. building command lines ------------------------------------------------
Write-Host 'command lines'
$cfg = New-Cfg
$prog = @{ kind = 'claude'; exe = 'C:\nope\claude.exe'; argv = @('C:\nope\claude.exe', '--dangerously-skip-permissions', '--model', 'opus', '-resume', 'oldid', 'fix the bug please'); cwd = "E:\it's here"; session_id = 'aaaa-bbbb' }
$line = New-HaoResumeLine -Prog $prog -ShellExe 'powershell.exe' -Cwd 'E:\x' -Cfg $cfg
Assert ($line -eq "Set-Location -LiteralPath 'E:\it''s here'; & 'claude' '--dangerously-skip-permissions' '--model' 'opus' '--resume' 'aaaa-bbbb'") 'claude: keeps safe flags, drops old resume + prompt, quotes apostrophes'
$prog.argv = @('claude.exe', '-p', 'summarise')
Assert ($null -eq (New-HaoResumeLine -Prog $prog -ShellExe 'powershell.exe' -Cwd 'E:\x' -Cfg $cfg)) 'claude -p (print mode) is never restarted'
$prog.argv = @('claude.exe', '--resume'); $prog.session_id = $null
Assert ((New-HaoResumeLine -Prog $prog -ShellExe 'pwsh.exe' -Cwd 'E:\x' -Cfg $cfg) -like "*'--resume'") 'claude with unknown session opens the picker'
$cfg.on_unknown_session = 'skip'
Assert ($null -eq (New-HaoResumeLine -Prog $prog -ShellExe 'pwsh.exe' -Cwd 'E:\x' -Cfg $cfg)) 'on_unknown_session=skip leaves a shell'
$cx = @{ kind = 'codex'; exe = 'codex'; argv = @('codex', '--model', 'gpt-x', '--dangerously-bypass-approvals-and-sandbox', 'do a thing'); cwd = 'E:\proj'; session_id = '01a2-ffff' }
$cl = New-HaoResumeLine -Prog $cx -ShellExe 'powershell.exe' -Cwd 'E:\proj' -Cfg (New-Cfg)
Assert ($cl -like "*& 'codex' 'resume' '--model' 'gpt-x' '--dangerously-bypass-approvals-and-sandbox' '01a2-ffff'") 'codex: resume <flags> <id>, prompt dropped'
$cx.argv = @('codex', 'exec', 'x')
Assert ($null -eq (New-HaoResumeLine -Prog $cx -ShellExe 'powershell.exe' -Cwd 'E:\proj' -Cfg (New-Cfg))) 'codex exec is not restarted'
Assert ($null -eq (New-HaoResumeLine -Prog $prog -ShellExe 'bash.exe' -Cwd 'E:\x' -Cfg (New-Cfg))) 'unknown shell: nothing typed'

Write-Host 'generic allow / deny'
$cfg = New-Cfg
$npm = @('C:\Program Files\nodejs\node.exe', 'C:\Program Files\nodejs/node_modules/npm/bin/npm-cli.js', 'run', 'dev')
Assert (Test-HaoGenericAllowed -Argv $npm -Cfg $cfg) 'npm run dev is allowed'
Assert (Test-HaoGenericAllowed -Argv @('php', 'artisan', 'serve', '--port=8080') -Cfg $cfg) 'php artisan serve is allowed'
Assert (-not (Test-HaoGenericAllowed -Argv @('php', 'artisan', 'migrate:fresh') -Cfg $cfg)) 'php artisan migrate:fresh is refused'
Assert (-not (Test-HaoGenericAllowed -Argv @('node.exe', 'npm-cli.js', 'run', 'deploy') -Cfg $cfg)) 'npm run deploy is refused'
Assert (-not (Test-HaoGenericAllowed -Argv @('git', 'push') -Cfg $cfg)) 'git push is refused'
Assert (-not (Test-HaoGenericAllowed -Argv @('powershell.exe', '-File', 'wipe.ps1') -Cfg $cfg)) 'unknown programs are refused'

Write-Host 'argument quoting'
Assert ((ConvertTo-HaoArg 'a b') -eq '"a b"') 'space gets quotes'
Assert ((ConvertTo-HaoArg 'say "hi"') -eq '"say \"hi\""') 'inner quotes are escaped'
Assert ((ConvertTo-HaoArg 'C:\dir with space\') -eq '"C:\dir with space\\"') 'trailing backslash is doubled'

# ---- 2. the reboot scenario ---------------------------------------------------
Write-Host 'reboot scenario'
$cfg = New-Cfg
SetClock 1000000
Set-Fake
$state = @{ version = 1; terminals = @{} }
Write-ClaudeSession 500 '11111111-aaaa-bbbb-cccc-000000000001' 'parity test'
$script:terms = @(
    (New-Term 't1' 100 500 @('C:\nope\claude.exe', '--resume')),
    (New-Term 't2' 101 101 $null),
    (New-Term 't3' 102 502 $npm 'E:\web')
)
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Advance 30
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null   # t3 has now run 30s
Assert ($state.terminals['t1@1000'].program.session_id -eq '11111111-aaaa-bbbb-cccc-000000000001') 'exact claude session id captured from the pid file'
Assert ($null -eq $state.terminals['t2@1000'].program) 'idle shell has no program'
Assert ($state.terminals['t3@1000'].program.kind -eq 'generic') 'npm run dev captured'
Assert ($script:sent.Count -eq 0) 'nothing typed while everything is healthy'

# Save + reload round trip (what survives the reboot is state.json).
Save-HaoState $state
$state = Get-HaoState
Assert ($state.terminals['t1@1000'].program.argv.Count -eq 2) 'state.json round-trips'

# PC rebooted: every shell has a new pid and sits at a prompt.
Advance 600
$script:terms = @(
    (New-Term 't1' 900 900 $null),
    (New-Term 't2' 901 901 $null),
    (New-Term 't3' 902 902 $null 'E:\web')
)
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null    # detects the new shells, waits for settle_seconds
Assert ($script:sent.Count -eq 0) 'waits for the new shell to settle before typing'
Assert ($state.terminals['t1@1000'].program -ne $null) 'program is NOT erased by the reboot'
Advance 6
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Assert ($script:sent.Count -eq 2) 'restarted exactly the two panes that had programs'
$t1 = $script:sent | Where-Object { $_.addr -eq 't1' }
$t3 = $script:sent | Where-Object { $_.addr -eq 't3' }
Assert ($t1.text -like "*'--resume' '11111111-aaaa-bbbb-cccc-000000000001'") 't1 resumes the exact Claude session'
Assert ($t3.text -like "Set-Location -LiteralPath 'E:\web'; & 'C:\Program Files\nodejs\node.exe'*'run' 'dev'") 't3 restarts npm run dev in its folder'
Advance 15
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Assert ($script:sent.Count -eq 2) 'never typed twice'

# The revived program now runs; the daemon must keep the session.
$script:terms = @((New-Term 't1' 900 910 @('C:\nope\claude.exe', '--resume', '11111111-aaaa-bbbb-cccc-000000000001')), (New-Term 't2' 901 901 $null), (New-Term 't3' 902 902 $null 'E:\web'))
Write-ClaudeSession 910 '11111111-aaaa-bbbb-cccc-000000000001' 'parity test'
Advance 15
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Assert ($state.terminals['t1@1000'].program.session_id -eq '11111111-aaaa-bbbb-cccc-000000000001') 'session survives the revival'

# ---- 3. safety ----------------------------------------------------------------
Write-Host 'safety'
# Shutdown kills programs before the daemon dies: the snapshot must not be wiped.
$script:terms = @((New-Term 't1' 900 900 $null), (New-Term 't2' 901 901 $null), (New-Term 't3' 902 902 $null 'E:\web'))
Advance 15
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Assert ($state.terminals['t1@1000'].program -ne $null) 'a program that just vanished is kept (shutdown race)'
Advance 60
Invoke-HaoTick -State $state -Cfg $cfg | Out-Null
Assert ($state.terminals['t1@1000'].program -eq $null) 'a program gone for over 45 s is forgotten (you quit it)'

# A program that ran for 3 seconds (a build, a one-off) must not be restarted on boot.
$short = @{ version = 1; terminals = @{} }
$script:sent.Clear(); SetClock 2000000
$script:terms = @((New-Term 'a1' 10 11 $npm))
Invoke-HaoTick -State $short -Cfg $cfg | Out-Null
Advance 3
$script:terms = @((New-Term 'a1' 10 10 $null))     # gone after 3 s, same shell
Invoke-HaoTick -State $short -Cfg $cfg | Out-Null
Advance 20
$script:terms = @((New-Term 'a1' 77 77 $null))     # shell recreated
Invoke-HaoTick -State $short -Cfg $cfg | Out-Null
Advance 10
Invoke-HaoTick -State $short -Cfg $cfg | Out-Null
Assert ($script:sent.Count -eq 0) 'short-lived command is not restarted'

# The core resumed the program itself: we must stay out of the way.
$both = @{ version = 1; terminals = @{} }
$script:sent.Clear(); SetClock 3000000
Write-ClaudeSession 600 '22222222-aaaa-bbbb-cccc-000000000002' 'x'
$script:terms = @((New-Term 'b1' 20 600 @('claude.exe', '--resume')))
Invoke-HaoTick -State $both -Cfg $cfg | Out-Null
Advance 100
$script:terms = @((New-Term 'b1' 21 700 @('claude.exe', '--resume', '22222222-aaaa-bbbb-cccc-000000000002')))
Invoke-HaoTick -State $both -Cfg $cfg | Out-Null
Advance 20
Invoke-HaoTick -State $both -Cfg $cfg | Out-Null
Assert ($script:sent.Count -eq 0) 'does not type when something already runs in the new shell'

# hc send failing is retried, not forgotten.
$retry = @{ version = 1; terminals = @{} }
$script:sent.Clear(); SetClock 4000000
Write-ClaudeSession 650 '33333333-aaaa-bbbb-cccc-000000000003' 'y'
$script:terms = @((New-Term 'c1' 30 650 @('claude.exe', '--resume')))
Invoke-HaoTick -State $retry -Cfg $cfg | Out-Null
Advance 100
$script:terms = @((New-Term 'c1' 31 31 $null))
Invoke-HaoTick -State $retry -Cfg $cfg | Out-Null
Advance 6; $script:sendOk = $false
Invoke-HaoTick -State $retry -Cfg $cfg | Out-Null
$script:sendOk = $true; Advance 15
Invoke-HaoTick -State $retry -Cfg $cfg | Out-Null
Assert ($script:sent.Count -eq 2) 'a failed send is retried on the next pass'

# Panes that disappear are kept for a while, then pruned; a failed listing changes nothing.
$prune = @{ version = 1; terminals = @{} }
SetClock 5000000
$script:terms = @((New-Term 'd1' 40 40 $null))
Invoke-HaoTick -State $prune -Cfg $cfg | Out-Null
$script:terms = @()
Advance 60
Invoke-HaoTick -State $prune -Cfg $cfg | Out-Null
Assert ($prune.terminals.Count -eq 1) 'a vanished pane is kept at first'
Advance 2000
Invoke-HaoTick -State $prune -Cfg $cfg | Out-Null
Assert ($prune.terminals.Count -eq 0) 'and pruned after prune_after_seconds'

# ---- 4. config ----------------------------------------------------------------
Write-Host 'config'
$def = ConvertTo-HaoHashtable ((Get-Content (Join-Path $root 'config.default.json') -Raw) | ConvertFrom-Json)
$merged = Merge-HaoConfig -Base (Get-HaoDefaultConfig) -Over $def
Assert (($merged.generic.allow.Count) -eq (Get-HaoDefaultConfig).generic.allow.Count) 'config.default.json matches the built-in defaults'
Assert ($merged.interval_seconds -eq 15 -and $merged.claude.enabled) 'config.default.json is valid'

Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }

