<#
.SYNOPSIS
    Runs a PowerShell script inside the hc-claude-resume Windows Sandbox and prints what it printed.

.DESCRIPTION
    Writes the script into the bridge folder that New-HcSandboxKit.ps1 shares with the
    Sandbox, where bridge-in-sandbox.ps1 runs it with PowerShell 7 in the Sandbox
    user's session, then waits for its output. The script is written under a
    temporary name and renamed when complete, so the runner never reads half of it.

.PARAMETER Command
    The script's text.
.PARAMETER BridgeDir
    The bridge folder. Default: hcr-sandbox-bridge in the temp folder.
.PARAMETER TimeoutSeconds
    How long the script may run before the runner ends it. Default: 120.

.EXAMPLE
    pwsh -NoProfile -File scratch/sandbox/Invoke-HcSandbox.ps1 -Command 'hc ls'
#>
param(
    [Parameter(Mandatory)][string]$Command,
    [string]$BridgeDir = (Join-Path ([IO.Path]::GetTempPath()) 'hcr-sandbox-bridge'),
    [int]$TimeoutSeconds = 120
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath (Join-Path $BridgeDir 'out\setup.done'))) { throw "The Sandbox isn't set up yet: no setup.done in $BridgeDir\out." }
$id = 'job-{0:yyyyMMdd-HHmmss-fff}' -f (Get-Date)
$temp = Join-Path $BridgeDir "in\$id.tmp"
# The runner ends the job at this limit; the host waits a little longer for its output.
Set-Content -LiteralPath $temp -Value ("# timeout: $TimeoutSeconds`n" + $Command) -Encoding utf8
Rename-Item -LiteralPath $temp -NewName "$id.ps1"

$done = Join-Path $BridgeDir "out\$id.done"
$deadline = (Get-Date).AddSeconds($TimeoutSeconds + 15)
while (-not (Test-Path -LiteralPath $done)) {
    if ((Get-Date) -gt $deadline) { throw "No answer from the Sandbox within $TimeoutSeconds s (job $id)." }
    Start-Sleep -Milliseconds 300
}
Get-Content -LiteralPath (Join-Path $BridgeDir "out\$id.txt")
