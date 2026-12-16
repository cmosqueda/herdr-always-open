<#
.SYNOPSIS
  Make the Herdr terminal UI (`herdr`, the TUI, not the desktop app) restore your session after a reboot.

.DESCRIPTION
  The TUI already saves workspaces, tabs, panes, cwd and layout, and can resume AI agents by their
  native session id. This script turns the relevant settings on:
    [session]      resume_agents_on_restore = true, startup_per_agent_delay_ms = 500
    [experimental] pane_history = true
  Optionally (-InstallIntegrations) installs the agent hooks that let Herdr learn each agent's session id,
  and (-AutoStartServer) starts `herdr server` at logon so the restore happens before you attach.

  Your config.toml is backed up first. Existing keys are updated in place; nothing else is touched.

  Written from the Herdr 0.9.5 docs. NOT run against a real `herdr` install by the author: use -DryRun first.

.PARAMETER ConfigPath          Default: $env:HERDR_CONFIG_PATH, else %APPDATA%\herdr\config.toml
.PARAMETER InstallIntegrations Run `herdr integration install <agent>` for each agent found on PATH.
.PARAMETER AutoStartServer     Register a hidden logon task that runs `herdr server`.
.PARAMETER DryRun              Show the result, write nothing.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$InstallIntegrations,
    [switch]$AutoStartServer,
    [string]$TaskName = 'HerdrTuiServer',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

$wanted = [ordered]@{
    'session'      = [ordered]@{ resume_agents_on_restore = 'true'; startup_per_agent_delay_ms = '500' }
    'experimental' = [ordered]@{ pane_history = 'true' }
}

# Update scalar keys in place, add missing keys under their [section], add missing sections at the end.
function Set-TomlValues {
    param([string]$Text, $Wanted)
    $lines = New-Object System.Collections.Generic.List[string]
    if ($Text) { foreach ($l in ($Text -split "`r?`n")) { $lines.Add($l) } }
    while ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -eq '') { $lines.RemoveAt($lines.Count - 1) }
    foreach ($section in $Wanted.Keys) {
        $header = "[$section]"
        $start = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -eq $header) { $start = $i; break } }
        if ($start -lt 0) {
            if ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -ne '') { $lines.Add('') }
            $lines.Add($header)
            foreach ($k in $Wanted[$section].Keys) { $lines.Add("$k = $($Wanted[$section][$k])") }
            continue
        }
        $end = $lines.Count
        for ($i = $start + 1; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -match '^\[') { $end = $i; break } }
        foreach ($k in $Wanted[$section].Keys) {
            $found = $false
            for ($i = $start + 1; $i -lt $end; $i++) {
                if ($lines[$i] -match "^\s*$([regex]::Escape($k))\s*=") { $lines[$i] = "$k = $($Wanted[$section][$k])"; $found = $true; break }
            }
            if (-not $found) { $lines.Insert($start + 1, "$k = $($Wanted[$section][$k])"); $end++ }
        }
    }
    return (($lines -join "`r`n").TrimEnd() + "`r`n")
}

if (-not $ConfigPath) {
    $ConfigPath = if ($env:HERDR_CONFIG_PATH) { $env:HERDR_CONFIG_PATH } else { Join-Path $env:APPDATA 'herdr\config.toml' }
}
Write-Host "Herdr TUI config: $ConfigPath"
$old = ''
if (Test-Path -LiteralPath $ConfigPath) { $old = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 }
$new = Set-TomlValues -Text $old -Wanted $wanted

if ($DryRun) {
    Write-Host '--- resulting config.toml ---'; Write-Host $new
} else {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ConfigPath) | Out-Null
    if (Test-Path -LiteralPath $ConfigPath) {
        $bak = "$ConfigPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
        Copy-Item -LiteralPath $ConfigPath -Destination $bak
        Write-Host "  - backup: $bak"
    }
    [System.IO.File]::WriteAllText($ConfigPath, $new, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '  - settings written. Restart the server to apply: herdr server stop (then herdr)'
}

if ($InstallIntegrations) {
    $herdr = Get-Command herdr -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $herdr) { Write-Warning 'herdr is not on PATH; skipping integrations.' }
    else {
        # agent CLI on PATH -> integration name, from the Herdr docs
        $map = [ordered]@{ claude = 'claude'; codex = 'codex'; opencode = 'opencode'; copilot = 'copilot'; 'cursor-agent' = 'cursor'; grok = 'grok'; pi = 'pi'; omp = 'omp'; kimi = 'kimi'; qwen = 'qwen' }
        foreach ($exe in $map.Keys) {
            if (Get-Command $exe -ErrorAction SilentlyContinue) {
                if ($DryRun) { Write-Host "  - would run: herdr integration install $($map[$exe])" }
                else { Write-Host "  - herdr integration install $($map[$exe])"; & $herdr.Source integration install $map[$exe] }
            }
        }
        if (-not $DryRun) { & $herdr.Source integration status }
    }
}

if ($AutoStartServer) {
    $herdr = Get-Command herdr -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $herdr) { Write-Warning 'herdr is not on PATH; cannot register the server task.' }
    elseif ($DryRun) { Write-Host "  - would register logon task '$TaskName' running: $($herdr.Source) server" }
    else {
        $who = "$env:USERDOMAIN\$env:USERNAME"
        $action = New-ScheduledTaskAction -Execute $herdr.Source -Argument 'server'
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $who
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
        Write-Host "  - logon task '$TaskName' registered (remove: Unregister-ScheduledTask -TaskName $TaskName -Confirm:`$false)"
    }
}
