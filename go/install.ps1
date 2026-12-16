<#
.SYNOPSIS
  Build and install the Go edition for the current user (no admin rights). Replaces the PowerShell daemon.
.PARAMETER Uninstall  Remove the logon task and the program files. Your config and state stay.
#>
[CmdletBinding()]
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$task = 'HerdrAlwaysOpen'
$app = Join-Path $env:LOCALAPPDATA 'herdr-always-open\app'
$cli = Join-Path $app 'herdr-always-open.exe'
$daemon = Join-Path $app 'herdr-always-open-daemon.exe'

function Stop-Daemon {
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe' or Name='herdr-always-open-daemon.exe'" |
        Where-Object { $_.ExecutablePath -eq $daemon -or ($_.CommandLine -like "*$app\herdr-always-open.ps1*" -and $_.CommandLine -match '\srun\s*$') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 1
}

if ($Uninstall) {
    Stop-Daemon
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $cli, $daemon -Force -ErrorAction SilentlyContinue
    Write-Host 'Removed. Config and state are kept in %APPDATA%\herdr-always-open.'
    return
}

# Build first, so a failed build leaves the current daemon running.
$build = Join-Path $env:TEMP "hao-build-$PID"
Push-Location $PSScriptRoot
try {
    go build -trimpath -ldflags '-s -w' -o "$build\herdr-always-open.exe" .
    if ($LASTEXITCODE -ne 0) { throw 'go build failed' }
    go build -trimpath -ldflags '-s -w -H windowsgui' -o "$build\herdr-always-open-daemon.exe" .
    if ($LASTEXITCODE -ne 0) { throw 'go build failed' }
} finally { Pop-Location }

Stop-Daemon
New-Item -ItemType Directory -Force -Path $app | Out-Null
Copy-Item "$build\*.exe" -Destination $app -Force
Remove-Item $build -Recurse -Force

# An existing config.json pins the old 10 s / 30 s defaults. Raise only values you never changed.
$cfg = Join-Path $env:APPDATA 'herdr-always-open\config.json'
if (Test-Path -LiteralPath $cfg) {
    $text = Get-Content -LiteralPath $cfg -Raw
    $new = $text -replace '("interval_seconds":\s*)10\b', '${1}30' -replace '("idle_check_seconds":\s*)30\b', '${1}60'
    if ($new -ne $text) {
        Copy-Item -LiteralPath $cfg -Destination "$cfg.before-go" -Force
        [IO.File]::WriteAllText($cfg, $new, (New-Object Text.UTF8Encoding($false)))
        Write-Host "  - raised the intervals in config.json (old file: $cfg.before-go)"
    }
}

$who = "$env:USERDOMAIN\$env:USERNAME"
$action = New-ScheduledTaskAction -Execute $daemon -Argument 'run'
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $who
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description 'Restarts the programs of your Herdr panes after a reboot (herdr-always-open, Go).' -Force | Out-Null
Start-ScheduledTask -TaskName $task
Write-Host "Done. Check it with:  & `"$cli`" status"
