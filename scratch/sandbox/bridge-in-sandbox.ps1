<#
.SYNOPSIS
    Runs scripts the host drops into the bridge folder, inside Windows Sandbox, and writes back their output.

.DESCRIPTION
    The Sandbox has no other way in from the host. The host (Invoke-HcSandbox.ps1)
    writes in\<id>.ps1, renaming it into place only once it's complete. This runs it
    with PowerShell 7 in the Sandbox user's session, so it can use hc and herdr-app,
    writes everything it printed to out\<id>.txt, then out\<id>.done, and deletes the
    job. It runs only what is in the bridge folder, which only the host can write to
    from outside, and stops when the Sandbox closes.

.PARAMETER Bridge
    The bridge folder, as mapped in the Sandbox.
#>
param([Parameter(Mandatory)][string]$Bridge)

$inbox = Join-Path $Bridge 'in'
$outbox = Join-Path $Bridge 'out'
while ($true) {
    foreach ($job in @(Get-ChildItem -LiteralPath $inbox -Filter '*.ps1' | Sort-Object Name)) {
        $output = Join-Path $outbox "$($job.BaseName).txt"
        try {
            & pwsh -NoProfile -File $job.FullName *> $output
            Add-Content -LiteralPath $output -Value "[exit $LASTEXITCODE]"
        } catch {
            Add-Content -LiteralPath $output -Value "[runner error] $_"
        }
        Remove-Item -LiteralPath $job.FullName -Force
        Set-Content -LiteralPath (Join-Path $outbox "$($job.BaseName).done") -Value ''
    }
    Start-Sleep -Milliseconds 500
}
