<#
.SYNOPSIS
    Builds the Linux release file: the bash hook and resume step, with the README and changelog.

.DESCRIPTION
    Writes dist/hc-claude-resume-linux-<version>.tar.gz and dist/SHA256SUMS, for a
    GitHub release that a machine's installer (an Ansible role, say) downloads and
    checks. The archive holds hc-claude-session.sh, hc-claude-resume.sh, README.md and
    CHANGELOG.md at its top level, so it unpacks straight into the install folder.

    The files are taken from the commit, with `git archive`, not from the working
    tree: git records the scripts as executable and .gitattributes keeps them LF, so
    the archive gets mode 755 and LF whatever this checkout's line endings are.
    core.autocrlf is turned off for the archive, so nothing is converted on the way.

    It refuses to build when any of those files has uncommitted changes, so a release
    never differs from what the commit says; when CHANGELOG.md has no section for the
    version, since prepare-release adds that first; and when a shell script in the
    commit has a carriage return.

.PARAMETER Version
    The version being released, such as 1.0.0, without a leading v.
.PARAMETER Commit
    The commit to build from. Default: HEAD.

.EXAMPLE
    pwsh -NoProfile -File build-linux-release.ps1 -Version 1.0.0
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$Commit = 'HEAD'
)

$ErrorActionPreference = 'Stop'
$script:Files = @('hc-claude-session.sh', 'hc-claude-resume.sh', 'README.md', 'CHANGELOG.md')
$script:Scripts = @('hc-claude-session.sh', 'hc-claude-resume.sh')

<#
.SYNOPSIS
    Runs git in the repository and returns its output, or throws with its error.
#>
function Invoke-Git {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & git -C $PSScriptRoot @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed: $(($output | ForEach-Object { "$_" }) -join ' ')" }
    return $output
}

<#
.SYNOPSIS
    Checks that the release can be built from the commit, and throws with the reason when it can't.
#>
function Assert-ReleaseReady {
    if ($Version -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$') {
        throw "'$Version' isn't a version such as 1.0.0 (no leading v)"
    }
    $changed = @(Invoke-Git (@('status', '--porcelain', '--') + $script:Files) | Where-Object { $_ })
    if ($changed.Count -gt 0) {
        throw "commit or discard these changes first: $(($changed | ForEach-Object { "$_".Trim() }) -join ', ')"
    }
    $changelog = (Invoke-Git @('show', "${Commit}:CHANGELOG.md")) -join "`n"
    if ($changelog -notmatch "(?m)^## \[$([regex]::Escape($Version))\]") {
        throw "CHANGELOG.md has no '## [$Version]' section; prepare the release first"
    }
    foreach ($name in $script:Scripts) {
        $mode = ((Invoke-Git @('ls-tree', $Commit, '--', $name)) -split '\s+')[0]
        if ($mode -ne '100755') { throw "$name isn't executable in git (mode $mode); run git update-index --chmod=+x $name" }
        # git cat-file prints the blob exactly as stored, so a \r here would reach the archive.
        $blob = (Invoke-Git @('cat-file', '-p', "${Commit}:$name")) -join "`n"
        if ($blob.Contains("`r")) { throw "$name has carriage returns in the commit; bash would fail on them" }
    }
}

Assert-ReleaseReady

$dist = Join-Path $PSScriptRoot 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
$name = "hc-claude-resume-linux-$Version.tar.gz"
$archive = Join-Path $dist $name
# tar.umask 022 gives the scripts mode 755 and the docs 644; git's default, 002, would
# make them group-writable.
Invoke-Git (@('-c', 'core.autocrlf=false', '-c', 'tar.umask=022', 'archive', '--format=tar.gz', '-o', $archive, $Commit, '--') + $script:Files) | Out-Null

$hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
# The format sha256sum -c reads: the hash, two spaces, the file name, and LF line endings.
[IO.File]::WriteAllText((Join-Path $dist 'SHA256SUMS'), "$hash  $name`n", (New-Object System.Text.UTF8Encoding($false)))

$commitId = (Invoke-Git @('rev-parse', '--short', $Commit)) -join ''
Write-Host "Built dist/$name from commit $commitId"
Write-Host "SHA-256: $hash"
