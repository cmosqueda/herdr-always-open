<#
.SYNOPSIS  Remove the logon task and stop the daemon. Add -Purge to delete saved state, config and logs too.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'herdr-always-open\app'),
    [string]$TaskName = 'HerdrAlwaysOpen',
    [switch]$Purge
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\HerdrAlwaysOpen.psm1') -Force

Write-Host 'herdr-always-open: uninstall'
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "  - removed logon task '$TaskName'"
}
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Get-ItemProperty -Path $run -Name $TaskName -ErrorAction SilentlyContinue) {
    Remove-ItemProperty -Path $run -Name $TaskName
    Write-Host '  - removed Run key'
}

# Stop only the daemon started from this install, never other PowerShell windows.
$script = Join-Path $InstallDir 'herdr-always-open.ps1'
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($script) -and $_.CommandLine -match '\srun\s*$' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "  - stopped daemon (pid $($_.ProcessId))" }

if ($Purge) {
    foreach ($d in @((Get-HaoHome), (Split-Path -Parent $InstallDir))) {
        if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force; Write-Host "  - deleted $d" }
    }
} else {
    Write-Host "  (kept your saved state and config in $(Get-HaoHome); add -Purge to delete them)"
}
