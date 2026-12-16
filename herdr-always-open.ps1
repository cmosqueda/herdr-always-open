<#
.SYNOPSIS
  Revive the exact programs of every Herdr pane after a reboot.

.DESCRIPTION
  run      Run the background daemon (what the logon task starts).
  once     One pass: save what runs in each pane, restart what is missing. Add -DryRun to only look.
  status   Show what is saved for each pane.
  revive   Restart saved programs now, in panes that are at an idle prompt (-Address t1,t2 or -All).
  forget   Drop the saved program of a pane (-Address t1).
  config   Print where config.json and state.json live and the settings in effect.

.EXAMPLE
  .\herdr-always-open.ps1 status
  .\herdr-always-open.ps1 once -DryRun
  .\herdr-always-open.ps1 revive -All
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('run', 'once', 'status', 'revive', 'forget', 'config')]
    [string]$Command = 'status',
    [string[]]$Address,
    [switch]$All,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'src\HerdrAlwaysOpen.psm1') -Force

switch ($Command) {
    'run' {
        Start-HaoDaemon
    }
    'once' {
        Set-HaoLogToHost $true
        $cfg = Get-HaoConfig
        $state = Get-HaoState
        $acts = Invoke-HaoTick -State $state -Cfg $cfg -DryRun:$DryRun
        if (-not $DryRun) { Save-HaoState $state }
        Get-HaoStatusRows | Format-Table -AutoSize
    }
    'status' {
        $rows = Get-HaoStatusRows
        if (-not $rows) { Write-Host 'Nothing saved yet. Run: herdr-always-open.ps1 once' } else { $rows | Format-Table -AutoSize }
    }
    'revive' {
        if (-not $All -and -not $Address) { throw 'Give -Address t1,t2 or -All.' }
        Set-HaoLogToHost $true
        $cfg = Get-HaoConfig
        $cfg.stagger_ms = [Math]::Min($cfg.stagger_ms, 1500)
        $state = Get-HaoState
        $only = if ($All) { $null } else { $Address }
        Invoke-HaoTick -State $state -Cfg $cfg -DryRun:$DryRun -ForceRevive -OnlyAddress $only | Out-Null
        if (-not $DryRun) { Save-HaoState $state }
    }
    'forget' {
        if (-not $Address) { throw 'Give -Address t1,t2.' }
        $state = Get-HaoState
        foreach ($k in @($state.terminals.Keys)) {
            if ($Address -contains $state.terminals[$k].address) { $state.terminals[$k].program = $null; $state.terminals[$k].pending = $false }
        }
        Save-HaoState $state
        Write-Host "Forgot the saved program of: $($Address -join ', ')"
    }
    'config' {
        Write-Host "Data folder : $(Get-HaoHome)"
        Write-Host "config.json : $(Join-Path (Get-HaoHome) 'config.json')"
        Write-Host "state.json  : $(Get-HaoStatePath)"
        Write-Host "log.txt     : $(Join-Path (Get-HaoHome) 'log.txt')"
        Write-Host ''
        Get-HaoConfig | ConvertTo-Json -Depth 6
    }
}
