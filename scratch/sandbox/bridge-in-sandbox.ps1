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

    A job that runs longer than its time limit is ended with everything it started,
    so one stuck command (a program waiting on a dialog, say) can't block the jobs
    after it. The limit is 300 seconds, or the number on a first line written
    `# timeout: <seconds>`.

.PARAMETER Bridge
    The bridge folder, as mapped in the Sandbox.
#>
param([Parameter(Mandatory)][string]$Bridge)

$inbox = Join-Path $Bridge 'in'
$outbox = Join-Path $Bridge 'out'
while ($true) {
    foreach ($job in @(Get-ChildItem -LiteralPath $inbox -Filter '*.ps1' | Sort-Object Name)) {
        $output = Join-Path $outbox "$($job.BaseName).txt"
        $errors = Join-Path $outbox "$($job.BaseName).err"
        $limit = 300
        $first = Get-Content -LiteralPath $job.FullName -TotalCount 1
        if ($first -match '^#\s*timeout:\s*(\d+)') { $limit = [int]$Matches[1] }
        try {
            $process = Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-File', "`"$($job.FullName)`"" -RedirectStandardOutput $output -RedirectStandardError $errors -WindowStyle Hidden -PassThru
            if ($process.WaitForExit($limit * 1000)) {
                $status = "[exit $($process.ExitCode)]"
            } else {
                & taskkill.exe /PID $process.Id /T /F | Out-Null
                $status = "[ended after $limit s]"
            }
            if ((Test-Path -LiteralPath $errors) -and (Get-Item -LiteralPath $errors).Length -gt 0) { Get-Content -LiteralPath $errors | Add-Content -LiteralPath $output }
            Add-Content -LiteralPath $output -Value $status
        } catch {
            Add-Content -LiteralPath $output -Value "[runner error] $_"
        }
        Remove-Item -LiteralPath $job.FullName, $errors -Force -ErrorAction SilentlyContinue
        Set-Content -LiteralPath (Join-Path $outbox "$($job.BaseName).done") -Value ''
    }
    Start-Sleep -Milliseconds 500
}
