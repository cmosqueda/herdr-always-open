<#
.SYNOPSIS
  Install herdr-always-open for the current user (no admin rights needed).

.DESCRIPTION
  1. Copies the program to %LOCALAPPDATA%\herdr-always-open\app (so you can move or delete this repo).
  2. Creates %APPDATA%\herdr-always-open\config.json from the defaults (never overwrites yours).
  3. Registers a hidden logon task that runs the daemon and restarts it if it ever stops.
     Falls back to a per-user Run registry entry if Task Scheduler refuses.

.PARAMETER StartApp   Also open the Herdr desktop app at logon (it starts herdr-core).
.PARAMETER NoStart    Register but do not start the daemon right now.
.PARAMETER DryRun     Print what would happen and change nothing.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'herdr-always-open\app'),
    [string]$TaskName = 'HerdrAlwaysOpen',
    [switch]$StartApp,
    [switch]$NoStart,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\HerdrAlwaysOpen.psm1') -Force

function Step([string]$m) { Write-Host "  - $m" }

Write-Host 'herdr-always-open: install'
$hc = Get-Command hc -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $hc -and (Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\herdr-core\hc.exe'))) { $hc = $true }
if (-not $hc) { Write-Warning 'hc.exe (herdr-core) was not found. Install the Herdr app first, or set "hc_path" in config.json afterwards.' }

# 0. upgrade: stop the running daemon first. The task ignores a second start while the old one runs,
#    and the old process would keep running the old code.
$script = Join-Path $InstallDir 'herdr-always-open.ps1'
$running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($script) -and $_.CommandLine -match '\srun\s*$' })
if ($running.Count -gt 0) {
    Step "stop the running daemon (upgrade): pid $(($running | ForEach-Object { $_.ProcessId }) -join ', ')"
    if (-not $DryRun) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        foreach ($r in $running) { Stop-Process -Id $r.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Seconds 1
    }
}

# 1. program files
Step "copy program to $InstallDir"
if (-not $DryRun) {
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'herdr-always-open.ps1') -Destination $InstallDir -Force
    Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $InstallDir -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $repo 'config.default.json') -Destination $InstallDir -Force
}

# 2. config
$dataDir = Get-HaoHome
$cfgFile = Join-Path $dataDir 'config.json'
if (Test-Path -LiteralPath $cfgFile) { Step "keep your existing $cfgFile" }
else {
    Step "create $cfgFile"
    if (-not $DryRun) {
        New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
        $text = Get-Content -LiteralPath (Join-Path $repo 'config.default.json') -Raw
        if ($StartApp) { $text = $text -replace '"start_app":\s*false', '"start_app": true' }
        [System.IO.File]::WriteAllText($cfgFile, $text, (New-Object System.Text.UTF8Encoding($false)))
    }
}
if ($StartApp -and (Test-Path -LiteralPath $cfgFile) -and -not $DryRun) {
    $text = Get-Content -LiteralPath $cfgFile -Raw
    if ($text -match '"start_app":\s*false') {
        [System.IO.File]::WriteAllText($cfgFile, ($text -replace '"start_app":\s*false', '"start_app": true'), (New-Object System.Text.UTF8Encoding($false)))
        Step 'turned on start_app in your config.json'
    }
}

# 3. start at logon
$psArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" run"
# Windows Terminal, the default console on Windows 11, ignores -WindowStyle Hidden and shows a window.
# A headless conhost gives the daemon a console with no window at all.
$launchArgs = "--headless powershell.exe $psArgs"
$who = "$env:USERDOMAIN\$env:USERNAME"
Step "register logon task '$TaskName' for $who"
$registered = $false
if (-not $DryRun) {
    try {
        $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $launchArgs
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $who
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
            -Description 'Restarts the programs of your Herdr panes after a reboot (herdr-always-open).' -Force | Out-Null
        $registered = $true
    } catch {
        Write-Warning "Task Scheduler refused ($($_.Exception.Message)). Using the per-user Run key instead."
        $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        Set-ItemProperty -Path $run -Name $TaskName -Value "conhost.exe $launchArgs"
    }
}

# 4. start it
if (-not $NoStart -and -not $DryRun) {
    Step 'start the daemon now'
    if ($registered) { Start-ScheduledTask -TaskName $TaskName }
    else { Start-Process -FilePath 'conhost.exe' -ArgumentList $launchArgs }
}

Write-Host ''
Write-Host 'Done. Check it with:'
Write-Host "  powershell -File `"$script`" status"
Write-Host "Log: $(Join-Path $dataDir 'log.txt')"
