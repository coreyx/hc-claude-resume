<#
.SYNOPSIS
    Regression checks for build-linux-release.ps1: what it refuses, and what the archive holds.

.DESCRIPTION
    Run with `pwsh -NoProfile -File scratch/test_build_linux_release.ps1`. Prints PASS/FAIL
    per check and exits 1 when any check fails. It works in a throwaway clone of this
    repository in a temp folder, with the current build script copied in, so neither
    this checkout nor its history is touched. The clone's test commits are deleted with it.
#>
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) ('hcr-release-test-' + [guid]::NewGuid())
$script:Failures = 0

<#
.SYNOPSIS
    Records one check: prints PASS or FAIL with its name and, on failure, what was seen.
#>
function Assert-Check {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        Write-Host "PASS  $Name"
    } else {
        $script:Failures++
        Write-Host "FAIL  $Name $Detail"
    }
}

<#
.SYNOPSIS
    Runs the build script in the clone and returns its exit code and output.
#>
function Invoke-Build {
    param([string]$Version)
    $output = & pwsh -NoProfile -File (Join-Path $clone 'build-linux-release.ps1') -Version $Version 2>&1
    return @{ Code = $LASTEXITCODE; Text = ($output | ForEach-Object { "$_" }) -join "`n" }
}

try {
    $clone = Join-Path $work 'clone'
    git clone --quiet $repo $clone 2>&1 | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'build-linux-release.ps1') -Destination $clone
    $commit = { param([string]$Message) git -C $clone -c user.name=test -c user.email=test@example.com commit --quiet -am $Message 2>&1 | Out-Null }

    $result = Invoke-Build -Version 'v1.0.0'
    Assert-Check 'build: a version with a leading v is refused' ($result.Code -ne 0 -and $result.Text -like "*isn't a version*")
    $result = Invoke-Build -Version '9.9.9'
    Assert-Check 'build: a version with no changelog section is refused' ($result.Code -ne 0 -and $result.Text -like '*no ''## `[9.9.9`]'' section*') "($($result.Text))"

    $changelog = Join-Path $clone 'CHANGELOG.md'
    (Get-Content -LiteralPath $changelog -Raw) -replace '## \[Unreleased\]', "## [Unreleased]`n`n## [9.9.9] - 2026-01-01" | Set-Content -LiteralPath $changelog -NoNewline
    $result = Invoke-Build -Version '9.9.9'
    Assert-Check 'build: an uncommitted change to a released file is refused' ($result.Code -ne 0 -and $result.Text -like '*commit or discard*CHANGELOG.md*') "($($result.Text))"

    & $commit 'test: release section'
    $result = Invoke-Build -Version '9.9.9'
    $archive = Join-Path $clone 'dist/hc-claude-resume-linux-9.9.9.tar.gz'
    Assert-Check 'build: a committed release is built' ($result.Code -eq 0 -and (Test-Path -LiteralPath $archive)) "($($result.Text))"

    $listing = @(tar -tvzf $archive 2>&1 | ForEach-Object { "$_" })
    $names = @($listing | ForEach-Object { ($_ -split '\s+')[-1] } | Sort-Object)
    Assert-Check 'archive: it holds the two scripts, the README and the changelog, at its top level' (($names -join ',') -eq 'CHANGELOG.md,hc-claude-resume.sh,hc-claude-session.sh,README.md') "(got $($names -join ', '))"
    $modes = @($listing | ForEach-Object { '{0} {1}' -f ($_ -split '\s+')[-1], ($_ -split '\s+')[0] } | Sort-Object)
    Assert-Check 'archive: the scripts are mode 755 and the docs 644' (($modes -join ',') -ceq 'CHANGELOG.md -rw-r--r--,hc-claude-resume.sh -rwxr-xr-x,hc-claude-session.sh -rwxr-xr-x,README.md -rw-r--r--') "(got $($modes -join ', '))"

    $unpacked = Join-Path $work 'unpacked'
    New-Item -ItemType Directory -Path $unpacked | Out-Null
    tar -xzf $archive -C $unpacked
    $crlf = @(foreach ($name in 'hc-claude-session.sh', 'hc-claude-resume.sh') {
        if ([IO.File]::ReadAllText((Join-Path $unpacked $name)).Contains("`r")) { $name }
    })
    Assert-Check 'archive: the scripts have LF line endings' ($crlf.Count -eq 0) "(CRLF in $($crlf -join ', '))"
    $sameAsCommit = [IO.File]::ReadAllText((Join-Path $unpacked 'hc-claude-resume.sh')) -eq ((git -C $clone cat-file -p HEAD:hc-claude-resume.sh) -join "`n") + "`n"
    Assert-Check 'archive: a script is byte for byte the committed one' $sameAsCommit

    $sums = [IO.File]::ReadAllText((Join-Path $clone 'dist/SHA256SUMS'))
    $hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Check 'sums: SHA256SUMS has the archive''s hash in sha256sum format, with LF' ($sums -eq "$hash  hc-claude-resume-linux-9.9.9.tar.gz`n") "(got $sums)"
    Assert-Check 'build: it prints the hash' ($result.Text -like "*SHA-256: $hash*")

    git -C $clone update-index --chmod=-x hc-claude-session.sh
    & $commit 'test: not executable'
    $result = Invoke-Build -Version '9.9.9'
    Assert-Check 'build: a script that isn''t executable in git is refused' ($result.Code -ne 0 -and $result.Text -like '*hc-claude-session.sh isn''t executable*') "($($result.Text))"
} catch {
    $script:Failures++
    Write-Host "FAIL  unexpected error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "$script:Failures check(s) failed"
    exit 1
}
Write-Host 'All checks passed'
exit 0
