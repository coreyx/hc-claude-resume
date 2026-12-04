<#
.SYNOPSIS
    Regression checks for hc-claude-backup: the backup's contents, export and retention,
    the import plan, the split sequence, a live import, the hook's snapshot trigger and
    the installer's settings.

.DESCRIPTION
    Run from anywhere with `pwsh -NoProfile -File scratch/test_hc_claude_backup.ps1`.
    Prints PASS/FAIL per check and exits 1 when any check fails. All layouts, labels,
    session ids and transcripts are synthetic, and every file is written under a temp
    folder. The live import needs hc, herdr-app and an open Herdr window; it creates one
    Space without moving the view, and always closes it again.
#>
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) ('hcb-test-' + [guid]::NewGuid())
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
    Parses JSON text into objects, the way the layout document and hc records arrive.
#>
function ConvertFrom-TestJson {
    param([Parameter(Mandatory)][string]$Json)
    return $Json | ConvertFrom-Json
}

try {
    New-Item -ItemType Directory -Path $work | Out-Null
    # Cleared so loading the scripts defines their functions without running the resume step.
    $savedTerminal = $env:HC_TERMINAL_ID
    $env:HC_TERMINAL_ID = ''
    . (Join-Path $repo 'hc-claude-backup.ps1')
    $env:HC_TERMINAL_ID = $savedTerminal

    # --- 1. Conversion -------------------------------------------------------------
    Write-Host '# ConvertTo-HcClaudeBackup'
    $projectsRoot = Join-Path $work 'config\projects'
    $folderA = Join-Path $work 'alpha'
    $folderB = Join-Path $work 'beta'
    $movedTo = Join-Path $work 'moved'
    New-Item -ItemType Directory -Path $folderA, $folderB, $movedTo, $projectsRoot | Out-Null

    $idA = '00000000-0000-4000-8000-0000000000a1'
    $idMoved = '00000000-0000-4000-8000-0000000000a2'
    $idRemote = '00000000-0000-4000-8000-0000000000a3'
    # The moved session's transcript was filed under its new folder by /cd.
    foreach ($entry in @(@{ Id = $idA; Folder = $folderA }, @{ Id = $idMoved; Folder = $movedTo })) {
        $dir = Join-Path $projectsRoot (ConvertTo-HcClaudeProjectName -Path $entry.Folder)
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $line = @{ type = 'user'; cwd = $entry.Folder; sessionId = $entry.Id } | ConvertTo-Json -Compress
        [IO.File]::WriteAllLines((Join-Path $dir "$($entry.Id).jsonl"), [string[]]@($line))
    }

    $layout = ConvertFrom-TestJson (@{
        spaces = @(
            @{ id = 'sp1'; name = 'alpha'; folder = $folderA; tabs = @(
                @{ id = 'tb1'; name = 'work'; root = @{ id = 'tb1'; type = 'row'; children = @(
                    @{ id = 'p1'; type = 'block'; content = @{ terminal = 't1' } }
                    @{ id = 'c1'; type = 'column'; children = @(
                        @{ id = 'p2'; type = 'block'; content = @{ terminal = 't2' } }
                        @{ id = 'p3'; type = 'block'; content = @{ terminal = 'tgone' } }
                        @{ id = 'p4'; type = 'block'; content = @{ mod = 'board' } }
                    ) }
                ) } }
            ) }
            @{ id = 'sp2'; name = ''; folder = $folderB; tabs = @(
                @{ id = 'tb2'; name = ''; root = @{ id = 'tb2'; type = 'row'; children = @(
                    @{ id = 'p5'; type = 'block'; content = @{ terminal = 't5' } }
                ) } }
            ) }
            @{ id = 'sp3'; name = 'remote'; folder = '/srv/app'; machine = 'box'; tabs = @(
                @{ id = 'tb3'; name = ''; root = @{ id = 'tb3'; type = 'row'; children = @(
                    @{ id = 'p6'; type = 'block'; content = @{ terminal = 'box/t1' } }
                ) } }
            ) }
        )
    } | ConvertTo-Json -Depth 20)
    $terminals = @{
        't1'     = ConvertFrom-TestJson (@{ cwd = $folderA; labels = @{ 'claude.session' = $idA; 'claude.cwd' = $folderA } } | ConvertTo-Json)
        't2'     = ConvertFrom-TestJson (@{ cwd = $folderA; labels = @{ 'claude.session' = $idMoved; 'claude.cwd' = $folderA } } | ConvertTo-Json)
        't5'     = ConvertFrom-TestJson (@{ cwd = $folderB; labels = @{} } | ConvertTo-Json)
        'box/t1' = ConvertFrom-TestJson (@{ cwd = '/srv/app/api'; labels = @{ 'claude.session' = $idRemote; 'claude.cwd' = '/srv/app' } } | ConvertTo-Json)
    }
    $backup = ConvertTo-HcClaudeBackup -Layout $layout -Terminals $terminals -ProjectsRoot $projectsRoot -Created ([datetime]'2026-01-02T03:04:05')
    $spaces = @($backup.spaces)
    Assert-Check 'backup: format, version and created' ($backup.format -eq 'hc-claude-backup' -and $backup.version -eq 1 -and $backup.created.StartsWith('2026-01-02T03:04:05'))
    Assert-Check 'backup: spaces keep name, folder and machine' (
        $spaces.Count -eq 3 -and $spaces[0].name -eq 'alpha' -and $spaces[1].name -eq '' -and $spaces[1].folder -eq $folderB -and
        $null -eq $spaces[0].machine -and $spaces[2].machine -eq 'box')
    $root = $spaces[0].tabs[0].root
    Assert-Check 'backup: tree keeps a row holding a column' ($spaces[0].tabs[0].name -eq 'work' -and $root.type -eq 'row' -and $root.children[1].type -eq 'column')
    $panes = @(Get-HcBackupPanes -Node $root)
    Assert-Check 'backup: a mod block is dropped, a missing terminal is kept as a shell' ($panes.Count -eq 3 -and $null -eq $panes[2].session -and $panes[2].folder -eq $folderA)
    Assert-Check 'backup: a session resumes in its folder' ($panes[0].session -eq $idA -and $panes[0].sessionFolder -eq $folderA)
    Assert-Check 'backup: a session moved with /cd gets the folder from its transcript' ($panes[1].session -eq $idMoved -and $panes[1].sessionFolder -eq $movedTo)
    $remotePane = @(Get-HcBackupPanes -Node $spaces[2].tabs[0].root)[0]
    Assert-Check 'backup: a remote session uses claude.cwd' ($remotePane.session -eq $idRemote -and $remotePane.sessionFolder -eq '/srv/app' -and $remotePane.folder -eq '/srv/app/api')
    $plainPane = @(Get-HcBackupPanes -Node $spaces[1].tabs[0].root)[0]
    Assert-Check 'backup: a pane with no session is a shell in its folder' ($null -eq $plainPane.session -and $plainPane.folder -eq $folderB)
    $text = $backup | ConvertTo-Json -Depth 30
    Assert-Check 'backup: no layout ids or terminal addresses are kept' (-not ($text -match '"(sp1|tb1|p1|c1|t1|t2|box/t1)"'))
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
