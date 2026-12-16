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
                        @{ id = 'p2'; type = 'block'; title = 'notes'; content = @{ terminal = 't2' } }
                        @{ id = 'p3'; type = 'block'; content = @{ terminal = 'tgone' } }
                        @{ id = 'p4'; type = 'block'; content = @{ mod = 'board' } }
                    ) }
                ) } }
            ) }
            @{ name = ''; folder = $folderB; tabs = @(
                @{ name = ''; root = @{ id = 'tb2'; type = 'row'; children = @(
                    @{ id = 'p5'; type = 'block'; content = @{ terminal = 't5' } }
                ) } }
            ) }
            @{ id = 'box/sp3'; name = 'remote'; folder = '/srv/app'; machine = 'box'; tabs = @(
                @{ id = 'box/tb3'; name = ''; root = @{ id = 'tb3'; type = 'row'; children = @(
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
    Assert-Check 'backup: a named pane keeps its name, and an unnamed one has no name' ($panes[1].name -eq 'notes' -and -not $panes[0].Contains('name') -and -not $panes[2].Contains('name'))
    $renamed = ($backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $renamed.spaces[0].tabs[0].root.children[1].children[0].name = 'renamed'
    Assert-Check 'backup: renaming a pane changes the fingerprint' ((Get-HcBackupFingerprint -Backup $renamed) -ne (Get-HcBackupFingerprint -Backup $backup))
    $text = $backup | ConvertTo-Json -Depth 30
    Assert-Check 'backup: no pane or split ids are kept' (-not ($text -match '"(p1|p2|c1|tb3)"') -and -not $root.Contains('id') -and -not $panes[0].Contains('id'))
    Assert-Check 'ids: each Space and tab keeps its id, first, and a remote one keeps its machine prefix' (
        $spaces[0].id -eq 'sp1' -and $spaces[0].tabs[0].id -eq 'tb1' -and $spaces[2].id -eq 'box/sp3' -and $spaces[2].tabs[0].id -eq 'box/tb3' -and
        @($spaces[0].Keys)[0] -eq 'id' -and @($spaces[0].tabs[0].Keys)[0] -eq 'id') "(keys $(@($spaces[0].Keys) -join ','))"
    Assert-Check 'ids: a Space or tab with no id in the layout gets no id' (-not $spaces[1].Contains('id') -and -not $spaces[1].tabs[0].Contains('id'))
    $noIds = ($backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $noIds.spaces[0].PSObject.Properties.Remove('id')
    Assert-Check 'ids: a Space id counts in the fingerprint' ((Get-HcBackupFingerprint -Backup $noIds) -ne (Get-HcBackupFingerprint -Backup $backup))
    Assert-Check "backup: each pane keeps its terminal, a closed one's included" ($panes[0].terminal -eq 't1' -and $panes[2].terminal -eq 'tgone' -and $remotePane.terminal -eq 'box/t1')
    $moved = ($backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $moved.spaces[0].tabs[0].root.children[0].terminal = 't99'
    Assert-Check 'backup: a pane on a new terminal changes the fingerprint' ((Get-HcBackupFingerprint -Backup $moved) -ne (Get-HcBackupFingerprint -Backup $backup))

    # A shell that ran Set-Location: hc reports where it started as cwd, and where it is
    # now as foreground.cwd.
    $block = ConvertFrom-TestJson (@{ id = 'pf'; type = 'block'; content = @{ terminal = 'tf' } } | ConvertTo-Json)
    $folderPane = {
        param($Record)
        ConvertTo-HcBackupNode -Node $block -Terminals @{ 'tf' = (ConvertFrom-TestJson ($Record | ConvertTo-Json)) } -SpaceFolder $folderA -ProjectsRoot $projectsRoot
    }
    $pane = & $folderPane @{ cwd = $folderA; foreground = @{ cwd = $folderB } }
    Assert-Check 'folders: a shell that moved is saved where it is, with startFolder where it started' (
        $pane.folder -eq $folderB -and $pane.startFolder -eq $folderA -and (@($pane.Keys) -join ',') -eq 'type,folder,startFolder,terminal,session,sessionFolder') "(keys $(@($pane.Keys) -join ','))"
    $pane = & $folderPane @{ cwd = $folderA; foreground = @{ cwd = ($folderA.ToUpper() + '\') } }
    Assert-Check 'folders: a shell still in its starting folder gets no startFolder' (-not $pane.Contains('startFolder'))
    $pane = & $folderPane @{ cwd = $folderA }
    Assert-Check 'folders: a record with no foreground keeps cwd and gets no startFolder' ($pane.folder -eq $folderA -and -not $pane.Contains('startFolder'))
    $pane = & $folderPane @{ cwd = $folderA; foreground = @{ cwd = $folderB }; labels = @{ 'claude.session' = '00000000-0000-4000-8000-0000000000f1' } }
    Assert-Check 'folders: a session pane with no folder label keeps its starting folder as sessionFolder' ($pane.sessionFolder -eq $folderA -and $pane.folder -eq $folderB)

    # --- 1b. Remote layouts --------------------------------------------------------
    Write-Host '# Get-HcAllLayouts'
    # A stand-in hc: three machines (one answers, one fails, one is disconnected), and
    # this computer's document. Each machine's document uses its own bare ids.
    $remoteDoc = @{ spaces = @(
        @{ id = 'spr'; name = 'api'; folder = '/srv/app'; tabs = @(
            @{ id = 'tbr'; name = ''; root = @{ id = 'rr'; type = 'row'; children = @(
                @{ id = 'pr1'; type = 'block'; content = @{ terminal = 't1' } }
                @{ id = 'pr2'; type = 'block'; content = @{ mod = 'board' } }
            ) } }
        ) }
    ) } | ConvertTo-Json -Depth 20 -Compress
    $prefixedDoc = @{ spaces = @(
        @{ id = 'pre/sp9'; name = 'done'; folder = '/home'; tabs = @(@{ id = 'pre/tb9'; root = @{ id = 'pre/p9'; type = 'block'; content = @{ terminal = 'pre/t9' } } }) }
    ) } | ConvertTo-Json -Depth 20 -Compress
    $execCalls = [System.Collections.Generic.List[string]]::new()
    $savedHc = $script:InvokeHc
    $savedConnect = $script:InvokeHcConnect
    $savedExec = $script:InvokeHcExec
    $script:InvokeHc = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        if ($Arguments[0] -eq 'machine') {
            '{"machines":[{"name":"box","state":"connected"},{"name":"dead","state":"connected"},{"name":"off","state":"disconnected"},{"name":"pre","state":"connected"}]}'
        }
    }
    $script:InvokeHcConnect = { param([string]$Request) '{"id":1,"jsonrpc":"2.0","result":{"value":{"spaces":[{"id":"sp1","name":"here","folder":"C:\\x","tabs":[]}]},"version":1}}' }
    $script:InvokeHcExec = {
        param([string]$Machine, [string]$Request)
        $execCalls.Add($Machine)
        switch ($Machine) {
            'box' { $global:LASTEXITCODE = 0; '{"id":1,"jsonrpc":"2.0","result":{"value":' + $remoteDoc + ',"version":5}}' }
            'pre' { $global:LASTEXITCODE = 0; '{"id":1,"jsonrpc":"2.0","result":{"value":' + $prefixedDoc + ',"version":5}}' }
            default { $global:LASTEXITCODE = 1; 'hc: timed out after 20s' }
        }
    }
    try {
        $sources = @(Get-HcAllLayouts)
        Assert-Check 'remote: this computer first, then every machine in hc machine ls order' ((($sources | ForEach-Object { if ($_.Machine) { $_.Machine } else { '(here)' } }) -join ',') -eq '(here),box,dead,off,pre')
        Assert-Check 'remote: a disconnected machine isn''t contacted' (-not $execCalls.Contains('off') -and $execCalls.Count -eq 3)
        $box = $sources[1]
        $space = @($box.Layout.spaces)[0]
        $tab = @($space.tabs)[0]
        Assert-Check 'remote: a machine''s Space, tab, node ids and terminals get its prefix, and machine is set' (
            $box.Reachable -and $space.id -eq 'box/spr' -and $space.machine -eq 'box' -and $tab.id -eq 'box/tbr' -and $tab.root.id -eq 'box/rr' -and
            $tab.root.children[0].id -eq 'box/pr1' -and $tab.root.children[0].content.terminal -eq 'box/t1' -and -not $tab.root.children[1].content.PSObject.Properties['terminal'])
        Assert-Check 'remote: the layout''s terminal list gives the prefixed addresses' ((@(Get-HcLayoutTerminals -Node $tab.root) -join ',') -eq 'box/t1')
        Assert-Check 'remote: a failing machine is unreachable, with the reason' (-not $sources[2].Reachable -and $null -eq $sources[2].Layout -and $sources[2].Error -like '*no answer*')
        Assert-Check 'remote: a disconnected machine is unreachable, with its state' (-not $sources[3].Reachable -and $sources[3].Error -eq 'it is disconnected')
        $pre = @($sources[4].Layout.spaces)[0]
        Assert-Check 'remote: ids that already have the prefix are left as they are' ($pre.id -eq 'pre/sp9' -and $pre.tabs[0].root.content.terminal -eq 'pre/t9' -and $pre.machine -eq 'pre')
        Assert-Check 'remote: this computer''s document is unchanged' ($sources[0].Reachable -and $null -eq $sources[0].Machine -and @($sources[0].Layout.spaces)[0].id -eq 'sp1' -and -not @($sources[0].Layout.spaces)[0].PSObject.Properties['machine'])
        $script:InvokeHc = { param([string[]]$Arguments) $global:LASTEXITCODE = 1 }
        Assert-Check 'remote: when hc can''t list machines, only this computer is read' (@(Get-HcAllLayouts).Count -eq 1)
    } finally {
        $script:InvokeHc = $savedHc
        $script:InvokeHcConnect = $savedConnect
        $script:InvokeHcExec = $savedExec
    }

    # --- 2. Settings ---------------------------------------------------------------
    Write-Host '# Get-HcClaudeBackupSettings'
    $configPath = Join-Path $work 'config.json'
    $settings = Get-HcClaudeBackupSettings -ConfigPath $configPath
    Assert-Check 'settings: a missing file gives 5, 10 and 7 with no warning' ($settings.SnapshotMinutes -eq 5 -and $settings.KeepSnapshots -eq 10 -and $settings.KeepDailySnapshots -eq 7 -and $settings.Warnings.Count -eq 0)
    Set-Content -LiteralPath $configPath -Value '{ "mode": "ask", "snapshotMinutes": 0, "keepSnapshots": 3, "keepDailySnapshots": 0 }'
    $settings = Get-HcClaudeBackupSettings -ConfigPath $configPath
    Assert-Check 'settings: values in range are read back' ($settings.SnapshotMinutes -eq 0 -and $settings.KeepSnapshots -eq 3 -and $settings.KeepDailySnapshots -eq 0 -and $settings.Warnings.Count -eq 0)
    Set-Content -LiteralPath $configPath -Value '{ "snapshotMinutes": 2.5, "keepSnapshots": 0, "keepDailySnapshots": "seven" }'
    $settings = Get-HcClaudeBackupSettings -ConfigPath $configPath
    Assert-Check 'settings: a fraction, out of range or text gives the default with a warning' ($settings.SnapshotMinutes -eq 5 -and $settings.KeepSnapshots -eq 10 -and $settings.KeepDailySnapshots -eq 7 -and $settings.Warnings.Count -eq 3) "(got $($settings.SnapshotMinutes), $($settings.KeepSnapshots), $($settings.KeepDailySnapshots); $($settings.Warnings.Count) warnings)"
    Set-Content -LiteralPath $configPath -Value '{ not json'
    $settings = Get-HcClaudeBackupSettings -ConfigPath $configPath
    Assert-Check 'settings: bad JSON gives the defaults with a warning' ($settings.SnapshotMinutes -eq 5 -and $settings.Warnings.Count -eq 1)

    # --- 3. Export and retention ---------------------------------------------------
    Write-Host '# Export-HcClaudeBackup'
    $backupDir = Join-Path $work 'backups'
    Remove-Item -LiteralPath $configPath
    $now = [datetime]'2026-03-10T12:00:00'
    $runExport = { param([switch]$Auto, $Backup = $backup, [datetime]$At = $now) Export-HcClaudeBackup -Auto:$Auto -BackupDir $backupDir -ConfigPath $configPath -Backup $Backup -Now $At }
    $result = & $runExport
    Assert-Check 'export: a manual export writes manual-<time>.json' ($result.Status -eq 'written' -and (Split-Path -Leaf $result.Path) -eq 'manual-20260310-120000.json' -and (Test-Path -LiteralPath $result.Path))
    $readBack = Get-Content -LiteralPath $result.Path -Raw | ConvertFrom-Json
    Assert-Check 'export: the file reads back with its spaces and counts' ($readBack.format -eq 'hc-claude-backup' -and @($readBack.spaces).Count -eq 3 -and $result.Counts.Sessions -eq 3 -and $result.Counts.Panes -eq 5)
    Assert-Check 'export: no temp file is left behind' (@(Get-ChildItem -LiteralPath $backupDir -Filter '.tmp-*').Count -eq 0)

    $result = & $runExport -Auto
    Assert-Check 'auto: the first snapshot is written' ($result.Status -eq 'written' -and (Split-Path -Leaf $result.Path) -eq 'auto-20260310-120000.json')
    (Get-Item -LiteralPath $result.Path).LastWriteTime = $now
    Assert-Check 'auto: a snapshot within snapshotMinutes is skipped' ((& $runExport -Auto -At $now.AddMinutes(4)).Status -eq 'recent')
    $result = & $runExport -Auto -At $now.AddMinutes(6)
    Assert-Check 'auto: an unchanged layout writes nothing and restarts the clock' ($result.Status -eq 'unchanged' -and @(Get-HcAutoSnapshots -BackupDir $backupDir).Count -eq 1 -and (& $runExport -Auto -At $now.AddMinutes(8)).Status -eq 'recent')
    $changed = ($backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $changed.spaces[0].name = 'alpha renamed'
    Assert-Check 'auto: a changed layout is written' ((& $runExport -Auto -Backup $changed -At $now.AddMinutes(20)).Status -eq 'written' -and @(Get-HcAutoSnapshots -BackupDir $backupDir).Count -eq 2)
    Set-Content -LiteralPath $configPath -Value '{ "snapshotMinutes": 0 }'
    Assert-Check 'auto: snapshotMinutes 0 turns snapshots off' ((& $runExport -Auto -Backup $backup -At $now.AddDays(1)).Status -eq 'off')

    # Retention: 30 snapshots, 3 a day over 10 days, the newest on the 10th at 20:00.
    $pruneDir = Join-Path $work 'prune'
    New-Item -ItemType Directory -Path $pruneDir | Out-Null
    $makeSnapshots = {
        Get-ChildItem -LiteralPath $pruneDir | Remove-Item -Force
        foreach ($day in 1..10) { foreach ($hour in 8, 14, 20) { Set-Content -LiteralPath (Join-Path $pruneDir ('auto-202603{0:D2}-{1:D2}0000.json' -f $day, $hour)) -Value '{}' } }
        Set-Content -LiteralPath (Join-Path $pruneDir 'auto-notes.json') -Value '{}'
    }
    & $makeSnapshots
    Remove-HcOldSnapshots -BackupDir $pruneDir -KeepSnapshots 10 -KeepDailySnapshots 7 -Now ([datetime]'2026-03-10T21:00:00')
    $kept = @(Get-HcAutoSnapshots -BackupDir $pruneDir | ForEach-Object { $_.File.Name })
    # The newest 10 reach back to the 7th at 08:00. Days 4, 5 and 6 add their 20:00 snapshot.
    $expected = @('auto-20260310-200000.json', 'auto-20260310-140000.json', 'auto-20260310-080000.json', 'auto-20260309-200000.json', 'auto-20260309-140000.json', 'auto-20260309-080000.json', 'auto-20260308-200000.json', 'auto-20260308-140000.json', 'auto-20260308-080000.json', 'auto-20260307-200000.json', 'auto-20260306-200000.json', 'auto-20260305-200000.json', 'auto-20260304-200000.json')
    Assert-Check 'prune: newest 10 plus each of the last 7 days' (($kept -join ',') -eq ($expected -join ',')) "(kept $($kept -join ', '))"
    Assert-Check 'prune: a file whose name has no time is never deleted' (Test-Path -LiteralPath (Join-Path $pruneDir 'auto-notes.json'))
    & $makeSnapshots
    Remove-HcOldSnapshots -BackupDir $pruneDir -KeepSnapshots 3 -KeepDailySnapshots 0 -Now ([datetime]'2026-03-10T21:00:00')
    Assert-Check 'prune: keepSnapshots 3 and keepDailySnapshots 0 keep exactly 3' (@(Get-HcAutoSnapshots -BackupDir $pruneDir).Count -eq 3)

    # --- 3a. Remote Spaces in the export ------------------------------------------
    Write-Host '# Export-HcClaudeBackup with machines'
    # A stand-in hc: this computer has one Space; machine box has one (its pane holds a
    # Claude session), machine cat has one. $downMachine stops answering.
    $remoteDir = Join-Path $work 'remote-backups'
    $remoteConfig = Join-Path $work 'remote-config.json'
    $downMachine = ''
    $docFor = {
        param([string]$Name, [string]$Folder)
        $doc = @{ spaces = @(@{ id = 'sp1'; name = $Name; folder = $Folder; tabs = @(@{ id = 'tb1'; name = ''; root = @{ id = 'p1'; type = 'block'; content = @{ terminal = 't1' } } }) }) }
        '{"id":1,"jsonrpc":"2.0","result":{"value":' + ($doc | ConvertTo-Json -Depth 20 -Compress) + ',"version":1}}'
    }
    $remoteRecords = @{
        't1' = @{ cwd = $folderA }
        'box/t1' = @{ cwd = '/srv/app'; labels = @{ 'claude.session' = $idRemote; 'claude.cwd' = '/srv/app' } }
        'cat/t1' = @{ cwd = '/var/www' }
    }
    $savedHc = $script:InvokeHc
    $savedConnect = $script:InvokeHcConnect
    $savedExec = $script:InvokeHcExec
    $script:InvokeHc = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        switch ($Arguments[0]) {
            'machine' { '{"machines":[{"name":"box","state":"connected"},{"name":"cat","state":"connected"}]}' }
            'get' { if ($remoteRecords.ContainsKey($Arguments[1])) { $remoteRecords[$Arguments[1]] | ConvertTo-Json -Depth 5 -Compress } else { $global:LASTEXITCODE = 1 } }
        }
    }
    $script:InvokeHcConnect = { param([string]$Request) & $docFor 'here' $folderA }
    $script:InvokeHcExec = {
        param([string]$Machine, [string]$Request)
        if ($Machine -eq $downMachine) { $global:LASTEXITCODE = 1; return }
        $global:LASTEXITCODE = 0
        if ($Machine -eq 'box') { & $docFor 'api' '/srv/app' } else { & $docFor 'web' '/var/www' }
    }
    try {
        $result = Export-HcClaudeBackup -BackupDir $remoteDir -ConfigPath $remoteConfig -Now $now
        $saved = Get-Content -LiteralPath $result.Path -Raw | ConvertFrom-Json
        $order = (@($saved.spaces) | ForEach-Object { "$($_.name)@$($_.machine)" }) -join ','
        Assert-Check 'export: this computer''s Spaces come first, then each machine''s in order' ($order -eq 'here@,api@box,web@cat') "(got $order)"
        $remotePane = @($saved.spaces)[1].tabs[0].root
        Assert-Check 'export: a remote pane keeps its prefixed terminal, its session and claude.cwd' ($remotePane.terminal -eq 'box/t1' -and $remotePane.session -eq $idRemote -and $remotePane.sessionFolder -eq '/srv/app' -and $remotePane.folder -eq '/srv/app') "(got $($remotePane | ConvertTo-Json -Compress))"
        Assert-Check 'export: with every machine reachable there is no warning' ($result.Warnings.Count -eq 0)

        $first = Export-HcClaudeBackup -Auto -BackupDir $remoteDir -ConfigPath $remoteConfig -Now $now.AddMinutes(1)
        (Get-Item -LiteralPath $first.Path).LastWriteTime = $now.AddMinutes(1)
        $downMachine = 'box'
        $result = Export-HcClaudeBackup -Auto -BackupDir $remoteDir -ConfigPath $remoteConfig -Now $now.AddMinutes(10)
        Assert-Check 'export: a snapshot with only box''s Spaces carried over counts as unchanged' ($first.Status -eq 'written' -and $result.Status -eq 'unchanged') "(got $($first.Status), $($result.Status))"
        Assert-Check 'export: the carry-over is a warning naming the machine, the count and the file' ($result.Warnings.Count -eq 1 -and $result.Warnings[0] -like "box couldn't be reached (*); kept its 1 Spaces from *.json") "(got $($result.Warnings -join ' | '))"

        $result = Export-HcClaudeBackup -BackupDir $remoteDir -ConfigPath $remoteConfig -Now $now.AddMinutes(11)
        $saved = Get-Content -LiteralPath $result.Path -Raw | ConvertFrom-Json
        $order = (@($saved.spaces) | ForEach-Object { "$($_.name)@$($_.machine)" }) -join ','
        Assert-Check 'export: carried-over Spaces keep their place between the others' ($order -eq 'here@,api@box,web@cat' -and @($saved.spaces)[1].tabs[0].root.session -eq $idRemote) "(got $order)"

        $emptyDir = Join-Path $work 'remote-empty'
        $result = Export-HcClaudeBackup -BackupDir $emptyDir -ConfigPath $remoteConfig -Now $now
        $saved = Get-Content -LiteralPath $result.Path -Raw | ConvertFrom-Json
        $order = (@($saved.spaces) | ForEach-Object { "$($_.name)@$($_.machine)" }) -join ','
        Assert-Check 'export: with no earlier backup nothing is carried, and the warning says so' ($order -eq 'here@,web@cat' -and $result.Warnings.Count -eq 1 -and $result.Warnings[0] -like '*no earlier backup has Spaces on it') "(got $order; $($result.Warnings -join ' | '))"

        $found = Get-HcCarriedSpaces -Machine 'cat' -BackupDir $remoteDir
        Assert-Check 'carry: a machine''s Spaces are found in the newest backup that has them' ($found.Spaces.Count -eq 1 -and $found.Spaces[0].name -eq 'web' -and $found.File -like '*.json')
        Assert-Check 'carry: a machine no backup has gives nothing' ((Get-HcCarriedSpaces -Machine 'nobody' -BackupDir $remoteDir).Spaces.Count -eq 0)
    } finally {
        $script:InvokeHc = $savedHc
        $script:InvokeHcConnect = $savedConnect
        $script:InvokeHcExec = $savedExec
    }

    # --- 3b. Snapshot helper -------------------------------------------------------
    Write-Host '# Start-HcAutoSnapshot'
    . (Join-Path $repo 'hc-claude-snapshot.ps1')
    # A folder holding a stand-in backup script that records how it was started.
    $snapRoot = Join-Path $work 'snap'
    $snapBackups = Join-Path $work 'snap-backups'
    New-Item -ItemType Directory -Path $snapRoot | Out-Null
    $snapMarker = Join-Path $snapRoot 'started.txt'
    Set-Content -LiteralPath (Join-Path $snapRoot 'hc-claude-backup.ps1') -Value "Set-Content -LiteralPath '$snapMarker' -Value (`$args -join ' ')"
    $snapLock = Join-Path $snapBackups '.snapshot.lock'
    $snapLog = [System.Collections.Generic.List[string]]::new()
    $startSnapshot = {
        Remove-Item -LiteralPath $snapMarker -ErrorAction SilentlyContinue
        $started = Start-HcAutoSnapshot -ScriptRoot $snapRoot -BackupDir $snapBackups -Log { param($m) $snapLog.Add($m) }
        if ($started) {
            $deadline = (Get-Date).AddSeconds(8)
            while (-not (Test-Path -LiteralPath $snapMarker) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        }
        @{ Started = $started; Ran = (Test-Path -LiteralPath $snapMarker) }
    }
    $run = & $startSnapshot
    Assert-Check 'snapshot: with no snapshot yet, one is started and the lock is claimed' ($run.Started -and $run.Ran -and (Test-Path -LiteralPath $snapLock) -and $snapLog -contains 'snapshot started')
    $snapArgs = [string](Get-Content -LiteralPath $snapMarker -Raw)
    Assert-Check 'snapshot: the caller''s PATH is passed on with -SearchPath' ($snapArgs.Contains('-SearchPath ' + $env:PATH.TrimEnd('\')))
    $searchProbe = 'C:\hcb-probe-dir;C:\hcb probe two'
    $seenPath = & ([Environment]::ProcessPath) -NoProfile -Command "& '$(Join-Path $repo 'hc-claude-backup.ps1')' -SearchPath '$searchProbe'; `$env:PATH"
    Assert-Check 'snapshot: the backup script finds programs on -SearchPath' ($seenPath -eq $searchProbe)
    Assert-Check 'snapshot: while the lock is fresh, nothing is started' (-not (& $startSnapshot).Started)
    (Get-Item -LiteralPath $snapLock).LastWriteTime = (Get-Date).AddMinutes(-3)
    Assert-Check 'snapshot: a lock older than 2 minutes is replaced' ((& $startSnapshot).Started -and (Get-Item -LiteralPath $snapLock).LastWriteTime -gt (Get-Date).AddMinutes(-1))
    Remove-Item -LiteralPath $snapLock
    $snapRecent = Join-Path $snapBackups 'auto-20260101-000000.json'
    Set-Content -LiteralPath $snapRecent -Value '{}'
    Assert-Check 'snapshot: a recent snapshot means none is started' (-not (& $startSnapshot).Started -and -not (Test-Path -LiteralPath $snapLock))
    Remove-Item -LiteralPath $snapRecent
    Set-Content -LiteralPath (Join-Path $snapRoot 'config.json') -Value '{ "snapshotMinutes": 0 }'
    Assert-Check 'snapshot: snapshotMinutes 0 never starts one' (-not (& $startSnapshot).Started)
    # The snapshot removes the lock however it ends. The export and log are stand-ins,
    # so nothing reads the real layout or writes beside the repo's scripts.
    $savedExport = ${function:Export-HcClaudeBackup}
    $savedBackupLog = ${function:Write-HcBackupLog}
    $savedBackupDir = $script:BackupDir
    $script:BackupDir = $snapBackups
    ${function:Write-HcBackupLog} = { param($Message) $snapLog.Add($Message) }
    try {
        foreach ($case in @(@{ Name = 'written'; Body = { @{ Status = 'written'; Path = 'auto-x.json'; Warnings = @() } } }, @{ Name = 'failed'; Body = { throw 'layout unreadable' } })) {
            Set-Content -LiteralPath $snapLock -Value 'held'
            ${function:Export-HcClaudeBackup} = $case.Body
            Invoke-HcClaudeBackupExport -Auto
            Assert-Check "snapshot: the export removes the lock when it has $($case.Name)" (-not (Test-Path -LiteralPath $snapLock))
        }
    } finally {
        ${function:Export-HcClaudeBackup} = $savedExport
        ${function:Write-HcBackupLog} = $savedBackupLog
        $script:BackupDir = $savedBackupDir
    }
    Set-Content -LiteralPath (Join-Path $snapRoot 'config.json') -Value '{ "snapshotMinutes": "often" }'
    $snapLog.Clear()
    $minutes = Get-HcSnapshotMinutes -ConfigPath (Join-Path $snapRoot 'config.json') -Log { param($m) $snapLog.Add($m) }
    Assert-Check 'snapshot: a bad snapshotMinutes is logged and 5 used' ($minutes -eq 5 -and $snapLog.Count -eq 1)

    # --- 4. Import plan ------------------------------------------------------------
    Write-Host '# Get-HcClaudeImportPlan'
    # The backup as read back from a file, with a second tab in alpha: one session whose
    # transcript is gone, and one whose transcript exists.
    $idNotes = '00000000-0000-4000-8000-0000000000a4'
    $idGone = '00000000-0000-4000-8000-0000000000a5'
    $notesDir = Join-Path $projectsRoot (ConvertTo-HcClaudeProjectName -Path $folderA)
    [IO.File]::WriteAllLines((Join-Path $notesDir "$idNotes.jsonl"), [string[]]@((@{ type = 'user'; cwd = $folderA } | ConvertTo-Json -Compress)))
    $fromFile = ($backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $notesTab = ConvertFrom-TestJson (@{ name = 'notes'; root = @{ type = 'row'; children = @(
        @{ type = 'pane'; folder = $folderA; session = $idNotes; sessionFolder = $folderA }
        @{ type = 'pane'; folder = $folderA; session = $idGone; sessionFolder = $folderA }
    ) } } | ConvertTo-Json -Depth 20)
    $fromFile.spaces[0].tabs = @($fromFile.spaces[0].tabs) + $notesTab

    $openLayout = {
        param([object[]]$Spaces)
        ConvertFrom-TestJson (@{ spaces = @($Spaces) } | ConvertTo-Json -Depth 20)
    }
    $openAlpha = {
        param([string[]]$Terminals, [string[]]$TabNames = @('work'), [hashtable]$Titles = @{})
        $tabs = foreach ($name in $TabNames) {
            @{ id = "tb-$name"; name = $name; root = @{ id = "tb-$name"; type = 'row'; children = @(
                foreach ($t in $Terminals) { @{ id = "p-$t"; type = 'block'; title = [string]$Titles[$t]; content = @{ terminal = $t } } }
            ) } }
        }
        @{ id = 'sp-open'; name = 'alpha'; folder = ($folderA + '\'); tabs = @($tabs) }
    }
    $liveRecord = { param([string]$Session) ConvertFrom-TestJson (@{ state = 'live'; labels = @{ 'claude.session' = $Session } } | ConvertTo-Json) }
    $plan = { param($Open, [hashtable]$Live = @{}, [switch]$All) @(Get-HcClaudeImportPlan -Backup $fromFile -Open $Open -Live $Live -ProjectsRoot $projectsRoot -All:$All) }

    $result = & $plan (& $openLayout @())
    $alpha = $result[0]
    $kinds = @($alpha.Tabs[0].Panes | ForEach-Object { $_.Kind }) -join ','
    Assert-Check 'plan: with nothing open, every Space is created' (($result | ForEach-Object { $_.Action }) -join ',' -eq 'create,create,create')
    Assert-Check 'plan: a created tab resumes its sessions and keeps its shells' ($kinds -eq 'resume,resume,shell' -and $alpha.Tabs[0].Panes[1].Folder -eq $movedTo) "(got $kinds)"
    $notes = $alpha.Tabs[1].Panes
    Assert-Check 'plan: a session with no transcript gets a new session in its folder' ($notes[0].Kind -eq 'resume' -and $notes[1].Kind -eq 'new' -and $notes[1].Folder -eq $folderA -and $notes[1].Session -eq $idGone)
    Assert-Check 'plan: a remote session is resumed through the remote shell' ($result[2].Tabs[0].Panes[0].Kind -eq 'remote-resume' -and $result[2].Tabs[0].Panes[0].Folder -eq '/srv/app')

    # alpha is open with both tabs, and every session in it is running.
    $live = @{ 't1' = (& $liveRecord $idA); 't2' = (& $liveRecord $idMoved); 't7' = (& $liveRecord $idNotes); 't8' = (& $liveRecord $idGone) }
    $open = & $openLayout @((& $openAlpha @('t1', 't2', 't7', 't8') @('work', 'notes') @{ 't2' = 'notes' }))
    $result = & $plan $open $live
    Assert-Check 'plan: an open Space with everything running is skipped (folder case and trailing slash ignored)' ($result[0].Action -eq 'skip' -and $result[0].Present -eq 4 -and $result[0].Missing -eq 0)
    $open = & $openLayout @((& $openAlpha @('t1', 't2', 't7', 't8') @('work', 'notes')))
    $result = & $plan $open $live
    Assert-Check 'plan: an open Space whose only loss is a pane name is filled, to name the pane' ($result[0].Action -eq 'fill' -and @($result[0].Fills | ForEach-Object { $_.Renames }).Count -eq 1 -and @($result[0].Fills | ForEach-Object { $_.Restore }).Count -eq 0)
    Assert-Check 'plan: the other Spaces are still created' ($result[1].Action -eq 'create' -and $result[2].Action -eq 'create')

    # alpha is open with only its first tab, and only one of that tab's sessions running.
    $open = & $openLayout @((& $openAlpha @('t1')))
    $result = & $plan $open @{ 't1' = (& $liveRecord $idA) }
    $fill = $result[0]
    Assert-Check 'plan: an open Space with something missing is filled' ($fill.Action -eq 'fill' -and $fill.Present -eq 1 -and $fill.Missing -eq 3)
    $restoredKinds = @($fill.Fills[0].Restore | ForEach-Object { $_.Action.Kind }) -join ','
    Assert-Check 'plan: fill restores the lost session and the lost shell into its open tab' ($fill.Fills.Count -eq 1 -and $fill.Fills[0].OpenTab.name -eq 'work' -and $restoredKinds -eq 'resume,shell' -and $fill.Fills[0].Restore[0].Action.Session -eq $idMoved) "(got $restoredKinds)"
    Assert-Check 'plan: fill recreates the missing tab whole' ($fill.Tabs.Count -eq 1 -and $fill.Tabs[0].Tab.name -eq 'notes' -and $fill.Tabs[0].Panes.Count -eq 2)

    # A session waiting at the ask prompt is carried by its live terminal, so it's present.
    $open = & $openLayout @((& $openAlpha @('t1', 't2') @('renamed')))
    $result = & $plan $open @{ 't1' = (& $liveRecord $idA); 't2' = (& $liveRecord $idMoved) }
    # The renamed tab holds both sessions; only its third pane, a shell, is gone.
    Assert-Check 'plan: a tab is matched by a running session when its name changed' (
        $result[0].Tabs.Count -eq 1 -and $result[0].Tabs[0].Tab.name -eq 'notes' -and
        $result[0].Fills.Count -eq 1 -and $result[0].Fills[0].OpenTab.name -eq 'renamed' -and @($result[0].Fills[0].Restore).Count -eq 1 -and $result[0].Fills[0].Restore[0].Action.Kind -eq 'shell')

    $result = & $plan $open @{ 't1' = (& $liveRecord $idA); 't2' = (& $liveRecord $idMoved) } -All
    $kinds = @($result[0].Tabs[0].Panes | ForEach-Object { $_.Kind }) -join ','
    Assert-Check 'plan: -All creates an open Space, but never resumes a running session' ($result[0].Action -eq 'create' -and $kinds -eq 'shell,shell,shell' -and $result[0].Tabs[0].Panes[0].Note -like '*already running in t1*') "(got $kinds)"

    $unnamed = @{ id = 'sp-b'; name = ''; folder = $folderB; tabs = @(@{ id = 'tb-b'; name = ''; root = @{ id = 'tb-b'; type = 'row'; children = @(@{ id = 'p-b'; type = 'block'; content = @{ terminal = 't9' } }) } }) }
    $result = & $plan (& $openLayout @($unnamed)) @{}
    Assert-Check 'plan: an unnamed Space and tab are matched by folder and position' ($result[1].Action -eq 'skip')

    # Remote Spaces: box's own document, read there with bare ids, joined to this computer's.
    $boxDoc = ConvertFrom-TestJson (@{ spaces = @(@{ id = 'sp-r'; name = 'remote'; folder = '/srv/app'; tabs = @(
        @{ id = 'tb-r'; name = ''; root = @{ id = 'tb-r'; type = 'row'; children = @(@{ id = 'p-r'; type = 'block'; content = @{ terminal = 't1' } }) } }
    ) }) } | ConvertTo-Json -Depth 20)
    $joined = Join-HcLayouts -Sources @(
        @{ Machine = $null; Layout = (& $openLayout @()); Reachable = $true; Error = $null }
        @{ Machine = 'box'; Layout = (ConvertTo-HcMachineLayout -Layout $boxDoc -Machine 'box'); Reachable = $true; Error = $null }
        @{ Machine = 'off'; Layout = $null; Reachable = $false; Error = 'it is disconnected' }
    )
    Assert-Check 'join: the joined layout holds every reachable Space, and each machine''s state' (
        @($joined.Layout.spaces).Count -eq 1 -and $joined.Layout.spaces[0].id -eq 'box/sp-r' -and $joined.Machines.ContainsKey('box') -and $null -eq $joined.Machines['box'] -and $joined.Machines['off'] -eq 'it is disconnected')
    $remoteLive = @{ 'box/t1' = ConvertFrom-TestJson (@{ state = 'live'; cwd = '/srv/app/api'; labels = @{ 'claude.session' = $idRemote } } | ConvertTo-Json) }
    $result = @(Get-HcClaudeImportPlan -Backup $fromFile -Open $joined.Layout -Live $remoteLive -ProjectsRoot $projectsRoot -Machines $joined.Machines)
    Assert-Check 'plan: an open remote Space is matched, not created again' ($result[2].Action -eq 'skip' -and $result[2].OpenSpace.id -eq 'box/sp-r' -and $result[2].Present -eq 1) "(got $($result[2].Action))"
    $result = @(Get-HcClaudeImportPlan -Backup $fromFile -Open (& $openLayout @()) -Live @{} -ProjectsRoot $projectsRoot -Machines @{ box = $null })
    Assert-Check 'plan: a remote Space on a reachable machine with nothing open is created' ($result[2].Action -eq 'create' -and $result[2].Tabs[0].Panes[0].Kind -eq 'remote-resume')
    $result = @(Get-HcClaudeImportPlan -Backup $fromFile -Open (& $openLayout @()) -Live @{} -ProjectsRoot $projectsRoot -Machines @{ box = 'it is disconnected' } -All)
    $line = @(Format-HcClaudeImportPlan -Plan $result)[-1]
    Assert-Check 'plan: a Space on an unreachable machine is skipped with the reason, even with -All' (
        $result[2].Action -eq 'unavailable' -and $result[2].Tabs.Count -eq 0 -and $line -eq "Space 'remote' in /srv/app on box: skip: box can't be reached (it is disconnected)") "(got $line)"
    $result = @(Get-HcClaudeImportPlan -Backup $fromFile -Open (& $openLayout @()) -Live @{} -ProjectsRoot $projectsRoot -Machines @{})
    $line = @(Format-HcClaudeImportPlan -Plan $result)[-1]
    Assert-Check 'plan: a Space on a machine that isn''t added is skipped, saying so' ($result[2].Action -eq 'unavailable' -and $line -eq "Space 'remote' in /srv/app on box: skip: box isn't added (hc machine ls)" -and $result[0].Action -eq 'create') "(got $line)"

    # Renamed and moved Spaces. alpha was backed up with id sp1, in folderA, on t1 and t2.
    Write-Host '# Find-HcOpenSpace and -MatchRenamed'
    $openSpace = {
        param([string]$Id, [string]$Name, [string]$Folder, [string[]]$Terminals, [string]$Machine)
        $space = @{ id = $Id; name = $Name; folder = $Folder; tabs = @(@{ id = "$Id-tab"; name = 'work'; root = @{ id = "$Id-tab"; type = 'row'; children = @(
            foreach ($t in $Terminals) { @{ id = "p-$t"; type = 'block'; content = @{ terminal = $t } } }
        ) } }) }
        if ($Machine) { $space.machine = $Machine }
        $space
    }
    $startedIn = { param([string]$Folder, [string]$Session) ConvertFrom-TestJson (@{ state = 'live'; cwd = $Folder; labels = @{ 'claude.session' = $Session } } | ConvertTo-Json) }
    $planWith = {
        param($Backup, $Open, [hashtable]$Live = @{}, [switch]$MatchRenamed, [switch]$All)
        @(Get-HcClaudeImportPlan -Backup $Backup -Open $Open -Live $Live -ProjectsRoot $projectsRoot -MatchRenamed:$MatchRenamed -All:$All)
    }
    $renamedOpen = & $openLayout @((& $openSpace 'sp1' 'alpha-v2' $folderA @('t1', 't2')))

    $result = & $planWith $fromFile $renamedOpen
    Assert-Check 'default: a renamed Space is still created, with the open one as a hint' (
        $result[0].Action -eq 'create' -and $null -eq $result[0].MatchedBy -and $result[0].Hint.name -eq 'alpha-v2') "(got $($result[0].Action), hint $($result[0].Hint.name))"
    $result = & $planWith $fromFile (& $openLayout @())
    Assert-Check 'default: a Space with nothing like it open gets no hint' ($result[0].Action -eq 'create' -and $null -eq $result[0].Hint)
    $result = & $planWith $fromFile $renamedOpen -MatchRenamed
    Assert-Check 'match: a renamed Space is matched by id and filled' (
        $result[0].Action -eq 'fill' -and $result[0].MatchedBy -eq 'id' -and $result[0].OpenSpace.name -eq 'alpha-v2' -and $result[0].Tabs.Count -eq 1 -and $result[0].Tabs[0].Tab.name -eq 'notes') "(got $($result[0].Action) by $($result[0].MatchedBy))"
    $result = & $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha' $folderB @('t1', 't2')))) -MatchRenamed
    Assert-Check 'match: a Space moved to another folder is matched by id' ($result[0].Action -eq 'fill' -and $result[0].MatchedBy -eq 'id' -and $result[0].OpenSpace.folder -eq $folderB)

    # A backup from before ids were recorded.
    $noIds = ($fromFile | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    foreach ($space in $noIds.spaces) { $space.PSObject.Properties.Remove('id'); foreach ($tab in $space.tabs) { $tab.PSObject.Properties.Remove('id') } }
    $otherOpen = & $openLayout @((& $openSpace 'sp-x' 'other' $folderB @('t1')))
    $result = & $planWith $noIds $otherOpen @{ 't1' = (& $startedIn $folderA '') } -MatchRenamed
    Assert-Check 'match: without ids, a Space is matched by a terminal that started in its pane''s folder' ($result[0].MatchedBy -eq 'terminals' -and $result[0].OpenSpace.id -eq 'sp-x') "(got $($result[0].Action) by $($result[0].MatchedBy))"
    $result = & $planWith $noIds (& $openLayout @((& $openSpace 'sp-x' 'other' $folderB @('t7')))) @{ 't7' = (& $startedIn $folderB $idA) } -MatchRenamed
    Assert-Check 'match: without ids, a Space is matched by a running session' ($result[0].MatchedBy -eq 'terminals' -and $result[0].OpenSpace.id -eq 'sp-x')
    $result = & $planWith $noIds $otherOpen @{ 't1' = (& $startedIn $folderB '') } -MatchRenamed
    Assert-Check 'match: a terminal that started somewhere else, with no session, doesn''t match' ($result[0].Action -eq 'create' -and $null -eq $result[0].MatchedBy)
    $result = & $planWith $noIds $otherOpen @{ 't1' = (& $startedIn $folderB '') }
    Assert-Check 'default: no hint when nothing would match' ($result[0].Action -eq 'create' -and $null -eq $result[0].Hint)

    # alpha renamed to alpha-v2, then a new, empty Space named alpha in the same folder.
    $bothOpen = & $openLayout @((& $openSpace 'sp1' 'alpha-v2' $folderA @('t1', 't2')), (& $openSpace 'sp-new' 'alpha' $folderA @('t20')))
    $result = & $planWith $fromFile $bothOpen -MatchRenamed
    Assert-Check 'match: the renamed Space wins by id over a new Space with the old name' ($result[0].OpenSpace.id -eq 'sp1' -and $result[0].MatchedBy -eq 'id')
    $result = & $planWith $fromFile $bothOpen
    Assert-Check 'default: the new Space with the old name is matched by name, as before' ($result[0].OpenSpace.id -eq 'sp-new' -and $result[0].MatchedBy -eq 'name')

    $twice = ($fromFile | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $copy = ($twice.spaces[0] | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $copy.name = 'alpha-copy'
    $twice.spaces = @($twice.spaces[0], $copy)
    $result = & $planWith $twice $renamedOpen -MatchRenamed
    Assert-Check 'match: an open Space is matched to one backed-up Space only' ($result[0].MatchedBy -eq 'id' -and $result[1].Action -eq 'create' -and $null -eq $result[1].OpenSpace)
    $result = & $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha-v2' $folderA @('box/t1') 'box'))) -MatchRenamed
    Assert-Check 'match: the same id on another machine doesn''t match' ($result[0].Action -eq 'create')
    $result = & $planWith $fromFile $renamedOpen @{ 't1' = (& $liveRecord $idA) } -MatchRenamed -All
    Assert-Check 'match: -All still creates every Space, and a running session comes back as a shell' (
        $result[0].Action -eq 'create' -and $null -eq $result[0].MatchedBy -and $result[0].Tabs[0].Panes[0].Kind -eq 'shell')

    # What the preview says about it.
    $firstLine = { param([object[]]$Result) @(Format-HcClaudeImportPlan -Plan @($Result[0]))[0] }
    $line = & $firstLine (& $planWith $fromFile $renamedOpen)
    Assert-Check 'preview: without the switch, a create points at the renamed Space and the switch' ($line -eq "Space 'alpha' in ${folderA}: create (open as 'alpha-v2'? add -MatchRenamed to fill it instead)") "(got $line)"
    $line = & $firstLine (& $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha' $folderB @('t1')))))
    Assert-Check 'preview: the hint for a moved Space names its folder' ($line -eq "Space 'alpha' in ${folderA}: create (open in ${folderB}? add -MatchRenamed to fill it instead)") "(got $line)"
    $line = & $firstLine (& $planWith $fromFile $renamedOpen -MatchRenamed)
    Assert-Check 'preview: a renamed match says open as its new name' ($line -like "Space 'alpha' in ${folderA}: open as 'alpha-v2', 0 of * sessions running; add 1 tab(s)*") "(got $line)"
    $line = & $firstLine (& $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha' $folderB @('t1', 't2')))) -MatchRenamed)
    Assert-Check 'preview: a moved match says open in its new folder' ($line -like "Space 'alpha' in ${folderA}: open in ${folderB}, *") "(got $line)"
    $line = & $firstLine (& $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha-v2' $folderB @('t1', 't2')))) -MatchRenamed)
    Assert-Check 'preview: a renamed and moved match says both' ($line -like "Space 'alpha' in ${folderA}: open as 'alpha-v2' in ${folderB}, *") "(got $line)"
    $line = & $firstLine (& $planWith $fromFile (& $openLayout @((& $openSpace 'sp1' 'alpha' ($folderA.ToUpper() + '\') @('t1', 't2')))) -MatchRenamed)
    Assert-Check 'preview: a match by name says just open, as before' ($line -like "Space 'alpha' in ${folderA}: open, *") "(got $line)"

    # The switch on the command line: refused without -Import, before anything is read or written.
    $cliOut = pwsh -NoProfile -File (Join-Path $repo 'hc-claude-backup.ps1') -Export -MatchRenamed -BackupDir (Join-Path $work 'cli-backups') 2>&1 | Out-String
    Assert-Check 'cli: -MatchRenamed without -Import is refused' (
        $LASTEXITCODE -eq 1 -and $cliOut -match '-MatchRenamed works only with -Import' -and -not (Test-Path (Join-Path $work 'cli-backups'))) "(got $cliOut)"

    Write-Host '# Get-HcRemoteSessionInfo'
    # A stand-in for `hc exec --on`: records the argv and answers as the Linux --check does.
    $idBlank = '00000000-0000-4000-8000-0000000000b1'
    $remoteArgv = $null
    $remoteAnswer = @("$idRemote`t/home/u/.claude/projects/-srv-app/$idRemote.jsonl`t/srv/app/moved", "$idBlank`tnone`t", 'stray line', "11111111-1111-4111-8111-111111111111`tnone`t")
    $remoteExit = 0
    $savedRemote = $script:InvokeHcRemote
    $script:InvokeHcRemote = { param([string]$Machine, [string[]]$Argv) $script:remoteArgv = @($Machine) + $Argv; $global:LASTEXITCODE = $remoteExit; $remoteAnswer }
    try {
        $info = Get-HcRemoteSessionInfo -Machine 'box' -SessionIds @($idRemote, $idBlank, $idRemote, 'not-an-id')
        Assert-Check 'check: one hc exec with the script, --check and each well-formed id once' (($script:remoteArgv -join ' ') -eq "box bash .claude/hooks/hc-claude-resume/hc-claude-resume.sh --check $idRemote $idBlank") "(got $($script:remoteArgv -join ' '))"
        Assert-Check 'check: each line gives the transcript (or none) and the folder; others are ignored' (
            $info.Count -eq 2 -and $info[$idRemote].Transcript -like '*.jsonl' -and $info[$idRemote].Folder -eq '/srv/app/moved' -and $info[$idBlank].Transcript -eq '' -and $info[$idBlank].Folder -eq '')
        $remoteExit = 127
        Assert-Check 'check: a failed check gives $null' ($null -eq (Get-HcRemoteSessionInfo -Machine 'box' -SessionIds @($idRemote)))
        $remoteExit = 0

        $remotePane = ConvertFrom-TestJson (@{ type = 'pane'; folder = '/srv/app/api'; terminal = 'box/t1'; session = $idRemote; sessionFolder = '/srv/app' } | ConvertTo-Json)
        $blankPane = ConvertFrom-TestJson (@{ type = 'pane'; folder = '/srv/web'; terminal = 'box/t2'; session = $idBlank; sessionFolder = '/srv/web' } | ConvertTo-Json)
        $answers = @{ box = $info }
        $action = Get-HcPaneAction -Pane $remotePane -Machine 'box' -Present @{} -ProjectsRoot $projectsRoot -RemoteSessions $answers
        Assert-Check 'action: a remote session with a transcript resumes in the folder its machine reports' ($action.Kind -eq 'remote-resume' -and $action.Folder -eq '/srv/app/moved' -and -not $action.Note)
        $action = Get-HcPaneAction -Pane $blankPane -Machine 'box' -Present @{} -ProjectsRoot $projectsRoot -RemoteSessions $answers
        Assert-Check 'action: a remote session with no transcript gets a new Claude session in its folder' ($action.Kind -eq 'remote-new' -and $action.Folder -eq '/srv/web' -and $action.Session -eq $idBlank)
        Assert-Check 'action: its plan line says so' ((Format-HcPaneAction -Action $action) -eq "new Claude session in /srv/web (remote; session 00000000 had no conversation to resume)")
        $action = Get-HcPaneAction -Pane $remotePane -Machine 'box' -Present @{} -ProjectsRoot $projectsRoot -RemoteSessions @{ box = $null }
        Assert-Check 'action: when the check failed, the session is resumed and noted as not checked' ($action.Kind -eq 'remote-resume' -and $action.Folder -eq '/srv/app' -and (Format-HcPaneAction -Action $action) -like '*(not checked on box)')

        $grouped = Get-HcBackupRemoteSessions -Backup $fromFile -Machines @{ box = $null; off = 'down' } -Present @{}
        Assert-Check 'check: the import asks each reachable machine about its missing sessions' ($grouped.Count -eq 1 -and $grouped.ContainsKey('box') -and ($script:remoteArgv -join ' ') -like "box bash * --check $idRemote")
        $grouped = Get-HcBackupRemoteSessions -Backup $fromFile -Machines @{ box = $null } -Present @{ $idRemote = 'box/t1' }
        Assert-Check 'check: a machine whose sessions are all running isn''t asked' ($grouped.Count -eq 0)

        # An open remote tab: its pane's shell is in /srv/web, and Claude there was blank.
        $blankTab = ConvertFrom-TestJson (@{ name = ''; root = @{ type = 'row'; children = @($remotePane, $blankPane) } } | ConvertTo-Json -Depth 20)
        $openTab = ConvertFrom-TestJson (@{ id = 'box/tb'; name = ''; root = @{ id = 'box/tb'; type = 'row'; children = @(
            @{ id = 'box/p2'; type = 'block'; content = @{ terminal = 'box/t2' } }
        ) } } | ConvertTo-Json -Depth 20)
        $tabLive = @{ 'box/t2' = ConvertFrom-TestJson (@{ state = 'live'; cwd = '/srv/web' } | ConvertTo-Json) }
        $tabPlan = Get-HcTabRestorePlan -BackupTab $blankTab -OpenTab $openTab -Live $tabLive -Present @{} -Machine 'box' -ProjectsRoot $projectsRoot -RemoteSessions $answers
        Assert-Check 'tab plan: a blank remote Claude pane is matched to its open shell, and only the other pane is restored' (
            $tabPlan.Restore.Count -eq 1 -and $tabPlan.Restore[0].Action.Session -eq $idRemote -and $tabPlan.Matched.Count -eq 1 -and $tabPlan.Matched[0].Open.Terminal -eq 'box/t2')
    } finally {
        $script:InvokeHcRemote = $savedRemote
    }

    $lines = @(Format-HcClaudeImportPlan -Plan (& $plan (& $openLayout @((& $openAlpha @('t1')))) @{ 't1' = (& $liveRecord $idA) }))
    Assert-Check 'plan: -WhatIf lines describe each Space, tab and pane' (
        $lines[0] -like "Space 'alpha' in *: open, 1 of 4 sessions running; add 1 tab(s), resume 1 session(s) in open tabs" -and
        @($lines | Where-Object { $_ -like "*new Claude session in $folderA (session 00000000 had no conversation to resume)" }).Count -eq 1 -and
        @($lines | Where-Object { $_ -like "Space (unnamed) in*: create" }).Count -eq 1) "(lines: $($lines -join ' | '))"

    Write-Host '# Get-HcTabRestorePlan'
    # Synthetic tabs: a backed-up tab tree, an open tab whose blocks show terminals, and
    # those terminals' live records (folder and session).
    $backupTab = {
        param($Root)
        ConvertFrom-TestJson (@{ name = 'tab'; root = $Root } | ConvertTo-Json -Depth 20)
    }
    $shellPane = { param([string]$Folder, [string]$Name, [string]$Terminal) $p = @{ type = 'pane'; folder = $Folder; session = $null; sessionFolder = $null }; if ($Name) { $p.name = $Name }; if ($Terminal) { $p.terminal = $Terminal }; $p }
    $sessionPane = { param([string]$Folder, [string]$Session) @{ type = 'pane'; folder = $Folder; session = $Session; sessionFolder = $Folder } }
    $openTab = {
        param([object[]]$Blocks, [string]$Type = 'row')
        ConvertFrom-TestJson (@{ id = 'tb-x'; name = 'tab'; root = @{ id = 'tb-x'; type = $Type; children = @(
            foreach ($b in $Blocks) { @{ id = "p-$($b.T)"; type = 'block'; title = [string]$b.Title; content = @{ terminal = $b.T } } }
        ) } } | ConvertTo-Json -Depth 20)
    }
    $liveAt = { param([string]$Cwd, [string]$Session) ConvertFrom-TestJson (@{ state = 'live'; cwd = $Cwd; labels = @{ 'claude.session' = $Session } } | ConvertTo-Json) }
    $tabPlan = {
        param($Backup, $Open, [hashtable]$Live)
        Get-HcTabRestorePlan -BackupTab $Backup -OpenTab $Open -Live $Live -Present (Get-HcPresentSessions -Live $Live) -ProjectsRoot $projectsRoot
    }
    $folderC = Join-Path $work 'gamma'
    New-Item -ItemType Directory -Path $folderC | Out-Null

    # Today's case: Claude sat unused in folder A, and the pane is now a shell in folder B.
    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $sessionPane $folderA $idGone)) }) (& $openTab @(@{ T = 'tx' })) @{ 'tx' = (& $liveAt $folderB) }
    Assert-Check 'tab plan: a blank Claude pane whose shell moved folder restores nothing' ($result.Restore.Count -eq 0 -and $result.Matched.Count -eq 1)

    $threeShells = & $backupTab @{ type = 'row'; children = @((& $shellPane $folderA), (& $shellPane $folderB), (& $shellPane $folderC)) }
    $result = & $tabPlan $threeShells (& $openTab @(@{ T = 'ta' }, @{ T = 'tc' })) @{ 'ta' = (& $liveAt $folderA); 'tc' = (& $liveAt $folderC) }
    $r = $result.Restore
    Assert-Check 'tab plan: a tab that lost one of three shells gets that one back, right of its neighbor' ($r.Count -eq 1 -and $r[0].Action.Kind -eq 'shell' -and $r[0].Action.Folder -eq $folderB -and $r[0].Anchor.Pane -eq 'p-ta' -and $r[0].Direction -eq 'right' -and -not $r[0].Before)

    $result = & $tabPlan (& $backupTab @{ type = 'column'; children = @((& $shellPane $folderA), (& $shellPane $folderB)) }) (& $openTab @(@{ T = 'tb' }) 'column') @{ 'tb' = (& $liveAt $folderB) }
    $r = $result.Restore
    Assert-Check 'tab plan: a pane whose neighbor came after it goes above it, with Before' ($r.Count -eq 1 -and $r[0].Action.Folder -eq $folderA -and $r[0].Anchor.Pane -eq 'p-tb' -and $r[0].Direction -eq 'down' -and $r[0].Before)
    Assert-Check 'tab plan: the plan line says where the pane goes' ((Format-HcPanePlacement -Entry $r[0]) -eq "above $folderB")

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $sessionPane $folderA $idA)) }) (& $openTab @(@{ T = 'ts' })) @{ 'ts' = (& $liveAt $folderA) }
    Assert-Check 'tab plan: a missing session with a transcript is restored even with a shell in its folder' ($result.Restore.Count -eq 1 -and $result.Restore[0].Action.Kind -eq 'resume' -and $result.Matched.Count -eq 0)

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA), (& $sessionPane $folderA $idA)) }) (& $openTab @(@{ T = 'tsess' }, @{ T = 'tsh' })) @{ 'tsess' = (& $liveAt $folderA $idA); 'tsh' = (& $liveAt $folderA) }
    $pairs = @($result.Matched | ForEach-Object { "$([string]$_.Backup.session)=$($_.Open.Terminal)" }) -join ','
    Assert-Check 'tab plan: a running session claims its own pane, wherever it is in the tab' ($result.Restore.Count -eq 0 -and $pairs -eq "=tsh,$idA=tsess") "(pairs $pairs)"

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @(@{ type = 'column'; children = @((& $shellPane $folderA), (& $shellPane $folderB)) }, (& $shellPane $folderC)) }) (& $openTab @(@{ T = 'tc' })) @{ 'tc' = (& $liveAt $folderC) }
    $r = $result.Restore
    Assert-Check 'tab plan: with no neighbor in its column, a pane goes right of the tab''s last pane' ($r.Count -eq 2 -and $r[0].Anchor.Pane -eq 'p-tc' -and $r[0].Direction -eq 'right' -and (Format-HcPanePlacement -Entry $r[0]) -eq "right of $folderC")
    Assert-Check 'tab plan: the next pane in that column goes below the restored one' ($r[1].Anchor.Restore -eq 0 -and $r[1].Direction -eq 'down' -and -not $r[1].Before)

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA), (& $sessionPane $folderB $idGone)) }) (& $openTab @(@{ T = 'ta' })) @{ 'ta' = (& $liveAt $folderA) }
    Assert-Check 'tab plan: a lost blank Claude pane comes back as a new session' ($result.Restore.Count -eq 1 -and $result.Restore[0].Action.Kind -eq 'new' -and $result.Restore[0].Action.Folder -eq $folderB)

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA 'logs'), (& $shellPane $folderB)) }) (& $openTab @(@{ T = 't1st'; Title = '' }, @{ T = 't2nd'; Title = 'logs' })) @{ 't1st' = (& $liveAt $folderA); 't2nd' = (& $liveAt $folderB) }
    $pairs = @($result.Matched | ForEach-Object { "$([string]$_.Backup.folder)=$($_.Open.Terminal)" }) -join ','
    Assert-Check 'tab plan: a shape pane is matched by name ahead of folder' ($result.Restore.Count -eq 0 -and $pairs -eq "$folderA=t2nd,$folderB=t1st") "(pairs $pairs)"

    # Three shells that all started in one folder, the middle one closed: only the
    # terminal says which one is gone.
    $sameFolder = & $backupTab @{ type = 'row'; children = @((& $shellPane $folderA '' 'tl'), (& $shellPane $folderA '' 'tm'), (& $shellPane $folderA '' 'tr')) }
    $result = & $tabPlan $sameFolder (& $openTab @(@{ T = 'tl' }, @{ T = 'tr' })) @{ 'tl' = (& $liveAt $folderA); 'tr' = (& $liveAt $folderA) }
    $r = $result.Restore
    Assert-Check 'tab plan: same folder, middle closed: the middle comes back between the other two' ($r.Count -eq 1 -and $r[0].Backup.terminal -eq 'tm' -and $r[0].Anchor.Pane -eq 'p-tl' -and $r[0].Direction -eq 'right' -and -not $r[0].Before)

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA 'x' 'tq'), (& $shellPane $folderA)) }) (& $openTab @(@{ T = 'tz'; Title = 'x' }, @{ T = 'tq' })) @{ 'tz' = (& $liveAt $folderA); 'tq' = (& $liveAt $folderA) }
    $pairs = @($result.Matched | ForEach-Object { "$([string]$_.Backup.terminal)=$($_.Open.Terminal)" }) -join ','
    Assert-Check 'tab plan: a pane still on its terminal is matched to it ahead of name and folder' ($result.Restore.Count -eq 0 -and $pairs -eq 'tq=tq,=tz') "(pairs $pairs)"

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA '' 'tr'), (& $shellPane $folderB)) }) (& $openTab @(@{ T = 'tr' })) @{ 'tr' = (& $liveAt $folderB) }
    Assert-Check 'tab plan: a terminal address now on a terminal from another folder is not a match' ($result.Restore.Count -eq 1 -and $result.Restore[0].Action.Folder -eq $folderA -and $result.Matched[0].Backup.folder -eq $folderB)

    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA 'logs'), (& $shellPane $folderB 'build'), (& $shellPane $folderC 'gone')) }) (& $openTab @(@{ T = 'tna'; Title = '' }, @{ T = 'tnb'; Title = 'mine' })) @{ 'tna' = (& $liveAt $folderA); 'tnb' = (& $liveAt $folderB) }
    $renames = @($result.Renames | ForEach-Object { "$($_.Pane)=$($_.Name)" }) -join ','
    Assert-Check 'names: a matched pane with no name gets the backed-up one, a renamed one keeps its own' ($renames -eq 'p-tna=logs') "(renames $renames)"
    Assert-Check 'names: a restored pane carries its name, and its plan line shows it' ($result.Restore.Count -eq 1 -and $result.Restore[0].Action.Name -eq 'gone' -and (Format-HcPaneAction -Action $result.Restore[0].Action) -eq "shell 'gone' in $folderC")

    # Current folders: a live shell that moved reports its new folder as foreground.cwd.
    $liveMoved = { param([string]$Cwd, [string]$Now) ConvertFrom-TestJson (@{ state = 'live'; cwd = $Cwd; foreground = @{ cwd = $Now }; labels = @{} } | ConvertTo-Json) }
    $movedPane = & $shellPane $folderB '' 'tmv'
    $movedPane.startFolder = $folderA
    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderC '' 'tst'), $movedPane) }) (& $openTab @(@{ T = 'tst' }, @{ T = 'tmv' })) @{ 'tst' = (& $liveAt $folderC); 'tmv' = (& $liveMoved $folderA $folderC) }
    $pairs = @($result.Matched | ForEach-Object { "$([string]$_.Backup.terminal)=$($_.Open.Terminal)" }) -join ','
    Assert-Check 'folders: the terminal rule compares startFolder, and a pane that moved since still matches its terminal' ($result.Restore.Count -eq 0 -and $pairs -eq 'tst=tst,tmv=tmv') "(pairs $pairs)"
    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA), (& $shellPane $folderB)) }) (& $openTab @(@{ T = 'tfa' }, @{ T = 'tfb' })) @{ 'tfa' = (& $liveMoved $folderA $folderB); 'tfb' = (& $liveMoved $folderB $folderA) }
    $pairs = @($result.Matched | ForEach-Object { "$([string]$_.Backup.folder)=$($_.Open.Terminal)" }) -join ','
    Assert-Check 'folders: the folder rule compares where an open shell is now' ($pairs -eq "$folderA=tfb,$folderB=tfa") "(pairs $pairs)"
    $result = & $tabPlan (& $backupTab @{ type = 'row'; children = @((& $shellPane $folderA), (& $shellPane $folderB)) }) (& $openTab @(@{ T = 'tfx' })) @{ 'tfx' = (& $liveMoved $folderC $folderA) }
    Assert-Check 'folders: a restored pane''s plan line names its neighbor''s current folder' ($result.Restore.Count -eq 1 -and (Format-HcPanePlacement -Entry $result.Restore[0]) -eq "right of $folderA")

    Write-Host '# Get-HcOpenTabMatches'
    # A Space of unnamed tabs: the first holds one shell, the second three shells that
    # all started in folder A, the middle one named.
    $tabBackup = {
        param([object[]]$Tabs)
        ConvertFrom-TestJson (@{ format = 'hc-claude-backup'; version = 1; spaces = @(@{ name = 'delta'; folder = $folderA; machine = $null; tabs = @($Tabs) }) } | ConvertTo-Json -Depth 30)
    }
    $unnamedTab = { param([object[]]$Panes, [string]$Name = '') @{ name = $Name; root = @{ type = 'row'; children = @($Panes) } } }
    $openDelta = {
        param([object[]]$Tabs)
        & $openLayout @(@{ id = 'sp-d'; name = 'delta'; folder = $folderA; tabs = @(
            for ($i = 0; $i -lt $Tabs.Count; $i++) {
                @{ id = "tb-d$i"; name = [string]$Tabs[$i].Name; root = @{ id = "tb-d$i"; type = 'row'; children = @(
                    foreach ($t in $Tabs[$i].T) { @{ id = "p-$t"; type = 'block'; content = @{ terminal = $t } } }
                ) } }
            }
        ) })
    }
    $twoTabs = & $tabBackup @(
        (& $unnamedTab @((& $shellPane $folderA '' 'u1'))),
        (& $unnamedTab @((& $shellPane $folderA '' 'u2'), (& $shellPane $folderA 'middle' 'u3'), (& $shellPane $folderA '' 'u4')))
    )
    $liveA = @{ 'u2' = (& $liveAt $folderA); 'u4' = (& $liveAt $folderA) }
    # The first tab and the second tab's middle pane are closed.
    $result = @(Get-HcClaudeImportPlan -Backup $twoTabs -Open (& $openDelta @(@{ T = @('u2', 'u4') })) -Live $liveA -ProjectsRoot $projectsRoot)[0]
    $restored = @($result.Fills | ForEach-Object { $_.Restore })
    Assert-Check 'tabs: a lost first tab is created, not matched to the tab that moved into its place' (
        $result.Tabs.Count -eq 1 -and @($result.Tabs[0].Panes).Count -eq 1 -and $result.Order[0].Create -and $result.Order[1].OpenTab.id -eq 'tb-d0')
    Assert-Check 'tabs: the open tab, matched by terminal, gets back only its middle pane' ($restored.Count -eq 1 -and $restored[0].Backup.terminal -eq 'u3' -and $restored[0].Action.Name -eq 'middle' -and $restored[0].Anchor.Pane -eq 'p-u2') "(restored $($restored.Count))"
    $tabMatches = Get-HcOpenTabMatches -BackupTabs @($twoTabs.spaces[0].tabs) -OpenTabs @((& $openDelta @(@{ T = @('u2', 'u4') })).spaces[0].tabs) -Live $liveA -Present @{}
    Assert-Check 'tabs: position never takes an open tab a later tab matches by terminal' ($tabMatches.Count -eq 1 -and $tabMatches[1] -eq 0)
    $movedLive = @{ 'u2' = (& $liveAt $folderB); 'u4' = (& $liveAt $folderB) }
    $tabMatches = Get-HcOpenTabMatches -BackupTabs @($twoTabs.spaces[0].tabs) -OpenTabs @((& $openDelta @(@{ T = @('u2', 'u4') })).spaces[0].tabs) -Live $movedLive -Present @{}
    Assert-Check 'tabs: a terminal from another folder is no match, so position decides' ($tabMatches.Count -eq 1 -and $tabMatches[0] -eq 0)
    $sameName = & $tabBackup @((& $unnamedTab @((& $shellPane $folderA)) 'dup'), (& $unnamedTab @((& $shellPane $folderA)) 'dup'))
    $tabMatches = Get-HcOpenTabMatches -BackupTabs @($sameName.spaces[0].tabs) -OpenTabs @((& $openDelta @(@{ T = @('v1'); Name = 'dup' })).spaces[0].tabs) -Live @{} -Present @{}
    Assert-Check 'tabs: two backed-up tabs with one name match one open tab once' ($tabMatches.Count -eq 1 -and $tabMatches[0] -eq 0)
    # A backup from before terminals were kept: name, running session and position, as before.
    $oldTabs = & $tabBackup @(
        (& $unnamedTab @((& $shellPane $folderA))),
        (& $unnamedTab @((& $shellPane $folderA)) 'named'),
        (& $unnamedTab @((& $sessionPane $folderA $idA)))
    )
    $tabMatches = Get-HcOpenTabMatches -BackupTabs @($oldTabs.spaces[0].tabs) -OpenTabs @((& $openDelta @(@{ T = @('w1') }, @{ T = @('w2'); Name = 'named' }, @{ T = @('w3') })).spaces[0].tabs) -Live @{ 'w3' = (& $liveAt $folderA $idA) } -Present @{ $idA = 'w3' }
    Assert-Check 'tabs: a backup without terminals matches by position, name and session' ($tabMatches.Count -eq 3 -and $tabMatches[0] -eq 0 -and $tabMatches[1] -eq 1 -and $tabMatches[2] -eq 2)

    # Two named tabs, both renamed since, and now in the other order: only their ids tell.
    $tabWithId = { param($Tab, [string]$Id) $Tab['id'] = $Id; $Tab }
    $withIds = @(
        (& $tabWithId (& $unnamedTab @((& $shellPane $folderA)) 'first') 'tb-d1'),
        (& $tabWithId (& $unnamedTab @((& $shellPane $folderA)) 'second') 'tb-d0')
    )
    $swapped = @((& $openDelta @(@{ T = @('x1'); Name = 'renamed-a' }, @{ T = @('x2'); Name = 'renamed-b' })).spaces[0].tabs)
    $tabMatches = Get-HcOpenTabMatches -BackupTabs $withIds -OpenTabs $swapped -Live @{} -Present @{} -ById
    Assert-Check 'tabs: with -ById, renamed tabs are matched by id' ($tabMatches.Count -eq 2 -and $tabMatches[0] -eq 1 -and $tabMatches[1] -eq 0)
    $tabMatches = Get-HcOpenTabMatches -BackupTabs $withIds -OpenTabs $swapped -Live @{} -Present @{}
    Assert-Check 'tabs: without -ById, ids are ignored and renamed tabs go unmatched, as before' ($tabMatches.Count -eq 0)

    $idSpace = ConvertFrom-TestJson (@{ format = 'hc-claude-backup'; version = 1; spaces = @(@{ id = 'sp-d'; name = 'delta'; folder = $folderA; machine = $null; tabs = @(
        (& $tabWithId (& $unnamedTab @((& $shellPane $folderA '' 'y1'), (& $shellPane $folderA 'logs' 'y2')) 'build') 'tb-d0')
    ) }) } | ConvertTo-Json -Depth 30)
    $renamedTabOpen = & $openDelta @(@{ T = @('y1'); Name = 'renamed' })
    $result = @(Get-HcClaudeImportPlan -Backup $idSpace -Open $renamedTabOpen -Live @{} -ProjectsRoot $projectsRoot -MatchRenamed)[0]
    $restored = @($result.Fills | ForEach-Object { $_.Restore })
    Assert-Check 'tabs: with -MatchRenamed, a renamed tab is filled with only its missing pane' (
        $result.Tabs.Count -eq 0 -and $result.Fills.Count -eq 1 -and $result.Fills[0].OpenTab.name -eq 'renamed' -and $restored.Count -eq 1 -and $restored[0].Backup.terminal -eq 'y2') "(tabs $($result.Tabs.Count); restored $($restored.Count))"
    $result = @(Get-HcClaudeImportPlan -Backup $idSpace -Open $renamedTabOpen -Live @{} -ProjectsRoot $projectsRoot)[0]
    Assert-Check 'tabs: without -MatchRenamed, the renamed tab is created again, as before' ($result.Tabs.Count -eq 1)

    Write-Host '# Read-HcClaudeBackup'
    $badFile = Join-Path $work 'bad.json'
    foreach ($bad in @(@{ Name = 'another format'; Json = '{ "format": "other", "version": 1 }' }, @{ Name = 'a newer version'; Json = '{ "format": "hc-claude-backup", "version": 2 }' }, @{ Name = 'not JSON'; Json = '{ nope' })) {
        Set-Content -LiteralPath $badFile -Value $bad.Json
        $refused = $false
        try { $null = Read-HcClaudeBackup -Path $badFile } catch { $refused = $true }
        Assert-Check "read: a file with $($bad.Name) is refused" $refused
    }

    # --- 5. Split sequence ---------------------------------------------------------
    Write-Host '# New-HcTabPanes'
    $calls = [System.Collections.Generic.List[string]]::new()
    $savedRunner = $script:InvokeHerdrApp
    $script:InvokeHerdrApp = {
        param([string[]]$Arguments)
        $calls.Add("$($Arguments[3])>$($Arguments[5])")
        $global:LASTEXITCODE = 0
        '{{ "pane": "p{0}", "terminal": "t{0}" }}' -f $calls.Count
    }
    try {
        # A row of three panes whose second is a column of two.
        $tree = ConvertFrom-TestJson (@{ type = 'row'; children = @(
            @{ type = 'pane'; folder = 'a' }
            @{ type = 'column'; children = @(@{ type = 'pane'; folder = 'b' }, @{ type = 'pane'; folder = 'c' }) }
            @{ type = 'pane'; folder = 'd' }
        ) } | ConvertTo-Json -Depth 20)
        $built = @(New-HcTabPanes -Node $tree -Pane 'p0' -Terminal 't0')
    } finally {
        $script:InvokeHerdrApp = $savedRunner
    }
    Assert-Check 'splits: siblings are made before any is subdivided' (($calls -join ',') -eq 'right>p0,right>p1,down>p1') "(calls $($calls -join ','))"
    Assert-Check 'splits: each backed-up pane gets its own terminal, in order' ((($built | ForEach-Object { "$($_.Backup.folder)=$($_.Terminal)" }) -join ',') -eq 'a=t0,b=t1,c=t3,d=t2')

    Write-Host '# New-HcRestoredPanes'
    # The restore list a plan would give: one pane right of an open pane, one below that
    # new pane, and one placed before an open pane, whose swap fails.
    $calls.Clear()
    $script:InvokeHerdrApp = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        if ($Arguments[1] -eq 'pane.swap') {
            $calls.Add("swap $($Arguments[3])<>$($Arguments[5])")
            if ($Arguments[5] -eq 'p-stuck') { return '{ "error": "swap refused" }' }
            return '{ "ok": true }'
        }
        $calls.Add("split $($Arguments[3])>$($Arguments[5])")
        '{{ "pane": "n{0}", "terminal": "tn{0}" }}' -f $calls.Count
    }
    try {
        $placed = New-HcRestoredPanes -Restore @(
            @{ Action = @{ Kind = 'shell'; Folder = 'a' }; Anchor = @{ Pane = 'p-open' }; Direction = 'right'; Before = $false }
            @{ Action = @{ Kind = 'shell'; Folder = 'b' }; Anchor = @{ Restore = 0 }; Direction = 'down'; Before = $false }
            @{ Action = @{ Kind = 'shell'; Folder = 'c' }; Anchor = @{ Pane = 'p-first' }; Direction = 'right'; Before = $true }
            @{ Action = @{ Kind = 'shell'; Folder = 'd' }; Anchor = @{ Pane = 'p-stuck' }; Direction = 'down'; Before = $true }
        )
    } finally {
        $script:InvokeHerdrApp = $savedRunner
    }
    Assert-Check 'placement: each pane is split from its anchor, a created one included' (($calls -join ',') -eq 'split right>p-open,split down>n1,split right>p-first,swap n3<>p-first,split down>p-stuck,swap n5<>p-stuck') "(calls $($calls -join ','))"
    Assert-Check 'placement: a failed swap is reported, and the pane is kept' ($placed.Panes.Count -eq 4 -and $placed.Problems.Count -eq 1 -and $placed.Problems[0] -like '*swap refused*')

    Write-Host '# Set-HcPaneName'
    $renameCalls = [System.Collections.Generic.List[string]]::new()
    $script:InvokeHerdrApp = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        $renameCalls.Add(($Arguments -join ' '))
        if ($Arguments[3] -eq 'p-bad') { return '{ "error": "no such pane" }' }
        '{ "ok": true }'
    }
    try {
        $problem = Set-HcPaneName -Pane 'p-1' -Name 'logs'
        $none = Set-HcPaneName -Pane 'p-2' -Name ''
        $bad = Set-HcPaneName -Pane 'p-bad' -Name 'x'
    } finally {
        $script:InvokeHerdrApp = $savedRunner
    }
    Assert-Check 'names: a pane is named with pane.rename, and an empty name sends nothing' (-not $problem -and -not $none -and $renameCalls[0] -eq 'do pane.rename --pane p-1 --name logs' -and $renameCalls.Count -eq 2) "(calls $($renameCalls -join ' | '))"
    Assert-Check 'names: a failed rename is reported, not thrown' ($bad -like "*couldn't name pane p-bad*no such pane*")

    Write-Host '# Move-HcRestoredTabs'
    # A stand-in herdr-app: ls shows the Space's tabs in the given order, tab.move is recorded.
    $moves = [System.Collections.Generic.List[string]]::new()
    $lsTabs = @()
    $script:InvokeHerdrApp = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        if ($Arguments[0] -eq 'ls') {
            return (@{ spaces = @(@{ id = 'sp-o'; tabs = @($lsTabs | ForEach-Object { @{ id = "id-$_"; terminals = @(@{ terminal = "t-$_" }) } }) }) } | ConvertTo-Json -Depth 10)
        }
        $moves.Add("$($Arguments[3])@$($Arguments[5])")
        '{ "ok": true }'
    }
    $openItem = { param([string]$Name) @{ OpenTab = @{ id = "id-$Name" }; Create = $null } }
    $createItem = { param([string]$Name) @{ OpenTab = $null; Create = @{ Tab = @{ name = $Name }; Terminal = "t-$Name" } } }
    try {
        $lsTabs = @('a', 'c', 'b')
        $problems = @(Move-HcRestoredTabs -SpaceId 'sp-o' -Order @((& $openItem 'a'), (& $createItem 'b'), (& $openItem 'c')))
        Assert-Check 'tab order: a restored middle tab is moved to position 2' (($moves -join ',') -eq 'id-b@2' -and $problems.Count -eq 0) "(moves $($moves -join ','))"
        $moves.Clear()
        $lsTabs = @('b', 'a')
        $null = Move-HcRestoredTabs -SpaceId 'sp-o' -Order @((& $createItem 'a'), (& $openItem 'b'))
        Assert-Check 'tab order: a restored first tab is moved to position 1' (($moves -join ',') -eq 'id-a@1') "(moves $($moves -join ','))"
        $moves.Clear()
        $lsTabs = @('x', 'a', 'b')
        $null = Move-HcRestoredTabs -SpaceId 'sp-o' -Order @((& $openItem 'a'), (& $createItem 'b'))
        Assert-Check 'tab order: a tab already in place after an unrelated open tab is not moved' ($moves.Count -eq 0) "(moves $($moves -join ','))"
    } finally {
        $script:InvokeHerdrApp = $savedRunner
    }

    Write-Host '# Initialize-HcPane on a remote shell'
    # A stand-in hc: `get` reports the shell, `read` a settled screen, `send` is recorded.
    $sent = [System.Collections.Generic.List[string]]::new()
    $remoteShell = ''
    $savedHc = $script:InvokeHc
    $script:InvokeHc = {
        param([string[]]$Arguments)
        $global:LASTEXITCODE = 0
        switch ($Arguments[0]) {
            'get' { (@{ argv = @($remoteShell, '-l') } | ConvertTo-Json -Compress) }
            'read' { '$ ' }
            'send' { $sent.Add($Arguments[2]) }
        }
    }
    try {
        $remoteAction = @{ Kind = 'remote-resume'; Session = $idRemote; Folder = "/srv/it's"; Note = '' }
        $remoteShell = '/usr/bin/bash'
        $outcome = Initialize-HcPane -Terminal 'box/t9' -Action $remoteAction -ClaudeCommand 'claude'
        Assert-Check 'remote: on bash, the session is resumed with POSIX quoting' ($sent.Count -eq 1 -and $sent[0] -eq "cd '/srv/it'\''s' && claude --resume $idRemote" -and $outcome -like 'resumed *') "(sent $($sent -join ' | '))"
        $sent.Clear()
        $remoteShell = 'fish'
        $outcome = Initialize-HcPane -Terminal 'box/t9' -Action $remoteAction -ClaudeCommand 'claude'
        Assert-Check 'remote: on an unknown shell, nothing is sent and the pane stays a shell' ($sent.Count -eq 0 -and $outcome -like "layout only*fish*")
        $blankAction = @{ Kind = 'remote-new'; Session = $idGone; Folder = "/srv/it's"; Note = '' }
        $outcome = Initialize-HcPane -Terminal 'box/t9' -Action $blankAction -ClaudeCommand 'claude'
        Assert-Check 'remote: on fish, a new session isn''t started either' ($sent.Count -eq 0 -and $outcome -like 'layout only*')
        $remoteShell = '/bin/bash'
        $outcome = Initialize-HcPane -Terminal 'box/t9' -Action $blankAction -ClaudeCommand 'claude'
        Assert-Check 'remote: on bash, a session with no conversation gets claude in its folder' ($sent.Count -eq 1 -and $sent[0] -eq "cd '/srv/it'\''s' && claude" -and $outcome -like 'new Claude session in *') "(sent $($sent -join ' | '))"
        $sent.Clear()
        $outcome = Initialize-HcPane -Terminal 't9' -Action @{ Kind = 'new'; Session = $idGone; Folder = "C:\it's"; Note = '' } -ClaudeCommand 'claude'
        Assert-Check 'new: a pane with no conversation gets claude, with no --resume, in its folder' ($sent.Count -eq 1 -and $sent[0] -eq "Set-Location -LiteralPath 'C:\it''s'; claude" -and $outcome -like 'new Claude session in *') "(sent $($sent -join ' | '))"
    } finally {
        $script:InvokeHc = $savedHc
    }

    # --- 6. Live import ------------------------------------------------------------
    Write-Host '# Import-HcClaudeBackup into the window'
    $liveName = 'hcb-test-' + [guid]::NewGuid().ToString().Substring(0, 8)
    $liveFolder = Join-Path $work 'live'
    $liveSub = Join-Path $liveFolder 'sub'
    New-Item -ItemType Directory -Path $liveSub | Out-Null
    $idLive = '00000000-0000-4000-8000-0000000000b1'
    $liveProjectDir = Join-Path $projectsRoot (ConvertTo-HcClaudeProjectName -Path $liveFolder)
    New-Item -ItemType Directory -Force -Path $liveProjectDir | Out-Null
    [IO.File]::WriteAllLines((Join-Path $liveProjectDir "$idLive.jsonl"), [string[]]@((@{ type = 'user'; cwd = $liveFolder } | ConvertTo-Json -Compress)))
    $fake = Join-Path $work 'fake-claude.ps1'
    Set-Content -LiteralPath $fake -Value "'FAKE-CLAUDE ' + (`$args -join ' ') + ' AT ' + (Get-Location).Path"
    $liveFile = Join-Path $work 'live-backup.json'
    @{ format = 'hc-claude-backup'; version = 1; created = '2026-01-02T03:04:05'; spaces = @(
        @{ name = $liveName; folder = $liveFolder; machine = $null; tabs = @(
            @{ name = 'one'; root = @{ type = 'row'; children = @(
                @{ type = 'pane'; folder = $liveFolder; session = $idLive; sessionFolder = $liveFolder }
                @{ type = 'pane'; folder = $liveSub; session = $null; sessionFolder = $null }
            ) } }
            @{ name = 'two'; root = @{ type = 'row'; children = @(@{ type = 'pane'; folder = $liveFolder; session = $null; sessionFolder = $null }) } }
        ) }
    ) } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $liveFile
    $findLiveSpace = { @((Invoke-HcHerdrAppCommand -Arguments @('ls')).spaces | Where-Object { $_.name -eq $liveName }) }
    $readScreen = {
        param([string]$Terminal, [string]$Text)
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
            $screen = (hc read $Terminal --lines 30) -join "`n"
            if ($screen.Contains($Text)) { return $true }
            Start-Sleep -Milliseconds 300
        }
        return $false
    }
    try {
        $imported = Import-HcClaudeBackup -Path $liveFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot
        $liveSpace = & $findLiveSpace
        $tabNames = @($liveSpace[0].tabs | ForEach-Object { $_.name }) -join ','
        Assert-Check 'live: the Space comes back with its tabs and panes' ($liveSpace.Count -eq 1 -and $tabNames -eq 'one,two' -and @($liveSpace[0].tabs[0].terminals).Count -eq 2) "(tabs $tabNames)"
        $sessionTerminal = [string]$liveSpace[0].tabs[0].terminals[0].terminal
        $shellTerminal = [string]$liveSpace[0].tabs[0].terminals[1].terminal
        Assert-Check 'live: the session is resumed in its folder' (& $readScreen $sessionTerminal "FAKE-CLAUDE --resume $idLive AT $liveFolder")
        Assert-Check "live: a plain pane's shell is in its folder" (& $readScreen $shellTerminal $liveSub)

        # The hook would label the resumed session's terminal; do it by hand for the stand-in.
        hc label $sessionTerminal "claude.session=$idLive" | Out-Null
        $again = Import-HcClaudeBackup -Path $liveFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot
        Assert-Check 'live: a second import finds everything present and changes nothing' (
            @($again.Plan | Where-Object { $_.Space.name -eq $liveName })[0].Action -eq 'skip' -and @((& $findLiveSpace)[0].tabs).Count -eq 2)
    } finally {
        $liveSpace = & $findLiveSpace
        $liveTerminals = @($liveSpace | ForEach-Object { $_.tabs } | ForEach-Object { $_.terminals } | ForEach-Object { [string]$_.terminal })
        foreach ($space in $liveSpace) { $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.close', '--id', [string]$space.id, '--confirmed', 'true') }
    }
    Start-Sleep -Seconds 1
    $stillLive = @($liveTerminals | Where-Object { (hc get $_ --json 2>$null | Out-String) -match '"state":\s*"live"' })
    Assert-Check 'live: the test Space is closed again, and its terminals are gone' ((& $findLiveSpace).Count -eq 0 -and $liveTerminals.Count -eq 3 -and $stillLive.Count -eq 0) "(terminals $($liveTerminals -join ','); still live $($stillLive -join ','))"

    # --- 6b. Live import into an open Space ---------------------------------------
    Write-Host '# Import-HcClaudeBackup into an open Space'
    # A Space with a one-pane tab and a three-pane tab whose middle pane is named. All
    # four panes start in the same folder, so only their terminals tell them apart.
    $openName = 'hcb-test-' + [guid]::NewGuid().ToString().Substring(0, 8)
    $openFile = Join-Path $work 'open-backup.json'
    @{ format = 'hc-claude-backup'; version = 1; created = '2026-01-02T03:04:05'; spaces = @(
        @{ name = $openName; folder = $liveFolder; machine = $null; tabs = @(
            @{ name = ''; root = @{ type = 'row'; children = @(@{ type = 'pane'; folder = $liveFolder; session = $null; sessionFolder = $null }) } }
            @{ name = ''; root = @{ type = 'row'; children = @(
                @{ type = 'pane'; folder = $liveFolder; session = $null; sessionFolder = $null }
                @{ type = 'pane'; name = 'middle'; folder = $liveFolder; session = $null; sessionFolder = $null }
                @{ type = 'pane'; folder = $liveFolder; session = $null; sessionFolder = $null }
            ) } }
        ) }
    ) } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $openFile
    $openSpaceDoc = { @((Get-HcLayoutDocument).spaces | Where-Object { $_.name -eq $openName }) }
    $titlesOf = { param($Tab) @(Get-HcOpenTabBlocks -Node $Tab.root | ForEach-Object { if ($_.PSObject.Properties['title']) { [string]$_.title } else { '' } }) -join '|' }
    $openTerminals = @()
    try {
        $null = Import-HcClaudeBackup -Path $openFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot
        $doc = & $openSpaceDoc
        Assert-Check 'open: a created pane gets its name' ($doc.Count -eq 1 -and (& $titlesOf $doc[0].tabs[1]) -eq '|middle|') "(titles $(& $titlesOf $doc[0].tabs[1]))"

        # Back up the test Space as it is now, terminals included, the way -Export does.
        $layoutNow = [pscustomobject]@{ spaces = @($doc) }
        $snapshot = ConvertTo-HcClaudeBackup -Layout $layoutNow -Terminals (Get-HcTerminalRecords -Layout $layoutNow) -ProjectsRoot $projectsRoot
        $snapshot | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $openFile
        $openTerminals = @($doc[0].tabs | ForEach-Object { Get-HcLayoutTerminals -Node $_.root })

        # Lose the middle pane and the whole first tab.
        $middle = @(Get-HcOpenTabBlocks -Node $doc[0].tabs[1].root)[1]
        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'pane.close', '--pane', [string]$middle.id)
        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'tab.close', '--id', [string]$doc[0].tabs[0].id, '--confirmed', 'true')
        Start-Sleep -Seconds 1

        $imported = Import-HcClaudeBackup -Path $openFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot
        Start-Sleep -Seconds 1
        $doc = & $openSpaceDoc
        # The tabs have no names, so they are told apart by their terminals.
        $tabTerminals = @($doc[0].tabs | ForEach-Object { @(Get-HcLayoutTerminals -Node $_.root) -join '+' }) -join ','
        $firstTerminals = if ($doc[0].tabs.Count -eq 2) { @(Get-HcLayoutTerminals -Node $doc[0].tabs[0].root) } else { @() }
        Assert-Check 'open: the lost unnamed tab comes back in its place, with one new pane' ($doc[0].tabs.Count -eq 2 -and $firstTerminals.Count -eq 1 -and $firstTerminals[0] -notin $openTerminals) "(tabs $tabTerminals; $($imported.Lines -join ' | '))"
        $two = @($doc[0].tabs)[-1]
        $twoTerminals = @(Get-HcLayoutTerminals -Node $two.root)
        Assert-Check 'open: the lost pane comes back between the other two, with its name' (
            (& $titlesOf $two) -eq '|middle|' -and $twoTerminals[0] -eq $openTerminals[1] -and $twoTerminals[2] -eq $openTerminals[3] -and $twoTerminals[1] -notin $openTerminals) "(titles $(& $titlesOf $two); terminals $($twoTerminals -join ','); lines $($imported.Lines -join ' | '))"

        $again = Import-HcClaudeBackup -Path $openFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot -WhatIf
        Assert-Check 'open: a second import adds nothing' (@($again.Plan)[0].Action -eq 'skip') "(lines $($again.Lines -join ' | '))"

        # A shell that moves with Set-Location is backed up where it is now.
        $movedFolder = Join-Path $liveFolder 'moved-here'
        New-Item -ItemType Directory -Force -Path $movedFolder | Out-Null
        $mover = $twoTerminals[0]
        $startedIn = [string]((hc get $mover --json 2>$null | Out-String) | ConvertFrom-Json).cwd
        & $script:InvokeHc @('send', $mover, "Set-Location -LiteralPath '$movedFolder'") 2>$null | Out-Null
        $deadline = (Get-Date).AddSeconds(10)
        do {
            Start-Sleep -Milliseconds 300
            $nowFolder = Get-HcTerminalFolder -Record ((hc get $mover --json 2>$null | Out-String) | ConvertFrom-Json)
        } while (-not (Test-HcSameFolder $nowFolder $movedFolder) -and (Get-Date) -lt $deadline)
        $layoutNow = [pscustomobject]@{ spaces = @(& $openSpaceDoc) }
        $exported = ConvertTo-HcClaudeBackup -Layout $layoutNow -Terminals (Get-HcTerminalRecords -Layout $layoutNow) -ProjectsRoot $projectsRoot
        $moverPane = @($exported.spaces[0].tabs | ForEach-Object { Get-HcBackupPanes -Node $_.root } | Where-Object { $_.terminal -eq $mover })[0]
        Assert-Check 'live folders: a shell that ran Set-Location is saved there, with its starting folder as startFolder' (
            $moverPane -and (Test-HcSameFolder $moverPane.folder $movedFolder) -and $moverPane.Contains('startFolder') -and (Test-HcSameFolder $moverPane.startFolder $startedIn)) "(folder $($moverPane.folder); startFolder $($moverPane.startFolder); started in $startedIn)"
    } finally {
        $openSpace = @((Invoke-HcHerdrAppCommand -Arguments @('ls')).spaces | Where-Object { $_.name -eq $openName })
        $openTerminals = @($openTerminals) + @($openSpace | ForEach-Object { $_.tabs } | ForEach-Object { $_.terminals } | ForEach-Object { [string]$_.terminal })
        foreach ($space in $openSpace) { $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.close', '--id', [string]$space.id, '--confirmed', 'true') }
    }
    Start-Sleep -Seconds 1
    $stillLive = @($openTerminals | Select-Object -Unique | Where-Object { (hc get $_ --json 2>$null | Out-String) -match '"state":\s*"live"' })
    Assert-Check 'open: the test Space is closed again, and its terminals are gone' ((& $openSpaceDoc).Count -eq 0 -and $stillLive.Count -eq 0) "(still live $($stillLive -join ','))"

    # --- 6c. Space ids across a rename ----------------------------------------------
    Write-Host '# Space ids across a rename'
    # Matching a renamed Space by id (-MatchRenamed) relies on Herdr keeping the id.
    $renameFrom = 'hcb-test-' + [guid]::NewGuid().ToString().Substring(0, 8)
    $renameTo = "$renameFrom-renamed"
    $renamedId = $null
    try {
        $created = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.new', '--folder', $liveFolder, '--name', $renameFrom, '--focus', 'false')
        $renamedId = [string]$created.space
        $before = @((Get-HcLayoutDocument).spaces | Where-Object { [string]$_.id -eq $renamedId })
        $tabBefore = if ($before.Count -eq 1) { [string]@($before[0].tabs)[0].id } else { '' }
        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.rename', '--id', $renamedId, '--name', $renameTo)
        Start-Sleep -Milliseconds 500
        $after = @((Get-HcLayoutDocument).spaces | Where-Object { [string]$_.name -eq $renameTo })
        $tabAfter = if ($after.Count -eq 1) { [string]@($after[0].tabs)[0].id } else { '' }
        Assert-Check 'rename: a renamed Space keeps its id, and its tab keeps its id' (
            $before.Count -eq 1 -and [string]$before[0].name -eq $renameFrom -and $after.Count -eq 1 -and [string]$after[0].id -eq $renamedId -and
            $tabBefore -and $tabAfter -eq $tabBefore) "(id $renamedId; after $(@($after | ForEach-Object { [string]$_.id }) -join ','); tab $tabBefore -> $tabAfter)"
    } finally {
        $renameSpaces = @((Invoke-HcHerdrAppCommand -Arguments @('ls')).spaces | Where-Object { $_.name -in $renameFrom, $renameTo -or ($renamedId -and [string]$_.id -eq $renamedId) })
        foreach ($space in $renameSpaces) { $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.close', '--id', [string]$space.id, '--confirmed', 'true') }
    }
    Assert-Check 'rename: the test Space is closed again' (@((Get-HcLayoutDocument).spaces | Where-Object { $_.name -in $renameFrom, $renameTo }).Count -eq 0)

    # --- 6d. Live import into a renamed Space ---------------------------------------
    Write-Host '# Import-HcClaudeBackup into a renamed Space'
    # A two-pane Space, backed up with its ids, then renamed and missing a pane.
    $matchFrom = 'hcb-test-' + [guid]::NewGuid().ToString().Substring(0, 8)
    $matchTo = "$matchFrom-renamed"
    $matchFile = Join-Path $work 'rename-backup.json'
    @{ format = 'hc-claude-backup'; version = 1; created = '2026-01-02T03:04:05'; spaces = @(
        @{ name = $matchFrom; folder = $liveFolder; machine = $null; tabs = @(
            @{ name = ''; root = @{ type = 'row'; children = @(
                @{ type = 'pane'; folder = $liveFolder; session = $null; sessionFolder = $null }
                @{ type = 'pane'; name = 'second'; folder = $liveFolder; session = $null; sessionFolder = $null }
            ) } }
        ) }
    ) } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $matchFile
    $matchSpaceDoc = { @((Get-HcLayoutDocument).spaces | Where-Object { $_.name -in $matchFrom, $matchTo }) }
    $matchTerminals = @()
    try {
        $null = Import-HcClaudeBackup -Path $matchFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot
        $doc = & $matchSpaceDoc
        $layoutNow = [pscustomobject]@{ spaces = @($doc) }
        $snapshot = ConvertTo-HcClaudeBackup -Layout $layoutNow -Terminals (Get-HcTerminalRecords -Layout $layoutNow) -ProjectsRoot $projectsRoot
        $snapshot | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $matchFile
        $matchTerminals = @($doc[0].tabs | ForEach-Object { Get-HcLayoutTerminals -Node $_.root })
        Assert-Check 'renamed live: the backup records the Space''s id' ($doc.Count -eq 1 -and [string]$snapshot.spaces[0].id -eq [string]$doc[0].id -and $matchTerminals.Count -eq 2)

        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.rename', '--id', [string]$doc[0].id, '--name', $matchTo)
        $second = @(Get-HcOpenTabBlocks -Node $doc[0].tabs[0].root)[1]
        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'pane.close', '--pane', [string]$second.id)
        Start-Sleep -Seconds 1

        $preview = Import-HcClaudeBackup -Path $matchFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot -WhatIf
        Assert-Check 'renamed live: without -MatchRenamed, the preview creates it and hints at the switch' (
            @($preview.Plan)[0].Action -eq 'create' -and $preview.Lines[0] -like "*: create (open as '$matchTo'? add -MatchRenamed to fill it instead)") "(lines $($preview.Lines -join ' | '))"
        $preview = Import-HcClaudeBackup -Path $matchFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot -WhatIf -MatchRenamed
        $toAdd = @(@($preview.Plan)[0].Fills | ForEach-Object { $_.Restore })
        Assert-Check 'renamed live: with -MatchRenamed, the preview fills it, with one pane to add' (
            @($preview.Plan)[0].Action -eq 'fill' -and $preview.Lines[0] -like "*: open as '$matchTo', *" -and $toAdd.Count -eq 1) "(lines $($preview.Lines -join ' | '))"

        $imported = Import-HcClaudeBackup -Path $matchFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot -MatchRenamed
        Start-Sleep -Seconds 1
        $doc = & $matchSpaceDoc
        $tabTerminals = if ($doc.Count -eq 1) { @(Get-HcLayoutTerminals -Node $doc[0].tabs[0].root) } else { @() }
        Assert-Check 'renamed live: the import adds the pane back, and the Space keeps its new name' (
            $doc.Count -eq 1 -and $doc[0].name -eq $matchTo -and $tabTerminals.Count -eq 2 -and $tabTerminals[0] -eq $matchTerminals[0] -and $tabTerminals[1] -notin $matchTerminals) "(spaces $(@($doc | ForEach-Object { $_.name }) -join ','); lines $($imported.Lines -join ' | '))"
        $again = Import-HcClaudeBackup -Path $matchFile -ClaudeCommand "& '$fake'" -ProjectsRoot $projectsRoot -WhatIf -MatchRenamed
        Assert-Check 'renamed live: a second preview with -MatchRenamed finds nothing to do' (@($again.Plan)[0].Action -eq 'skip') "(lines $($again.Lines -join ' | '))"
    } finally {
        $matchSpaces = @((Invoke-HcHerdrAppCommand -Arguments @('ls')).spaces | Where-Object { $_.name -in $matchFrom, $matchTo })
        $matchTerminals = @($matchTerminals) + @($matchSpaces | ForEach-Object { $_.tabs } | ForEach-Object { $_.terminals } | ForEach-Object { [string]$_.terminal })
        foreach ($space in $matchSpaces) { $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'space.close', '--id', [string]$space.id, '--confirmed', 'true') }
    }
    Start-Sleep -Seconds 1
    $stillLive = @($matchTerminals | Select-Object -Unique | Where-Object { (hc get $_ --json 2>$null | Out-String) -match '"state":\s*"live"' })
    Assert-Check 'renamed live: the test Space is closed again, and its terminals are gone' ((& $matchSpaceDoc).Count -eq 0 -and $stillLive.Count -eq 0) "(still live $($stillLive -join ','))"

    # --- 7. Hook starts snapshots --------------------------------------------------
    Write-Host '# hc-claude-session.ps1 starts snapshots'
    # A copy of the hook beside a stand-in backup script that records how it was started.
    $hookDir = Join-Path $work 'hook'
    $hookBackups = Join-Path $work 'hook-backups'
    New-Item -ItemType Directory -Path $hookDir, $hookBackups | Out-Null
    Copy-Item (Join-Path $repo 'hc-claude-session.ps1'), (Join-Path $repo 'hc-claude-snapshot.ps1') $hookDir
    $marker = Join-Path $hookDir 'started.txt'
    # Like the real export, the stand-in removes the lock when it ends.
    Set-Content -LiteralPath (Join-Path $hookDir 'hc-claude-backup.ps1') -Value "Remove-Item -LiteralPath '$(Join-Path $hookBackups '.snapshot.lock')' -ErrorAction SilentlyContinue; Set-Content -LiteralPath '$marker' -Value (`$args -join ' ')"
    $hookConfig = Join-Path $hookDir 'config.json'
    $hookTerminal = 'hcb-hook-test'
    hc kill $hookTerminal 2>$null | Out-Null
    hc rm $hookTerminal 2>$null | Out-Null
    hc run --bg --keep --no-notify --name $hookTerminal -- pwsh -NoProfile -NoExit | Out-Null
    $runHook = {
        param([string]$EndReason)
        Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
        $payload = if ($EndReason) {
            @{ hook_event_name = 'SessionEnd'; session_id = $idA; cwd = $folderA; reason = $EndReason } | ConvertTo-Json -Compress
        } else {
            @{ hook_event_name = 'SessionStart'; session_id = $idA; cwd = $folderA; source = 'startup' } | ConvertTo-Json -Compress
        }
        $previous = $env:HC_TERMINAL_ID
        $env:HC_TERMINAL_ID = $hookTerminal
        try {
            $stdout = $payload | pwsh -NoProfile -File (Join-Path $hookDir 'hc-claude-session.ps1') -SkipAncestryCheck -BackupDir $hookBackups
            $exit = $LASTEXITCODE
        } finally {
            $env:HC_TERMINAL_ID = $previous
        }
        $deadline = (Get-Date).AddSeconds(8)
        while (-not (Test-Path -LiteralPath $marker) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        @{ Started = (Test-Path -LiteralPath $marker); Args = if (Test-Path -LiteralPath $marker) { (Get-Content -LiteralPath $marker -Raw).Trim() } else { '' }; Stdout = ($stdout -join ''); Exit = $exit }
    }
    try {
        $run = & $runHook
        Assert-Check 'hook: with no snapshot yet, SessionStart starts one' ($run.Started -and $run.Args.StartsWith("-Export -Auto -BackupDir $hookBackups -SearchPath ")) "(args '$($run.Args)')"
        Assert-Check 'hook: it still exits 0 with no stdout' ($run.Exit -eq 0 -and -not $run.Stdout)

        $recent = Join-Path $hookBackups 'auto-20260101-000000.json'
        Set-Content -LiteralPath $recent -Value '{}'
        Assert-Check 'hook: a recent snapshot means none is started' (-not (& $runHook).Started)

        (Get-Item -LiteralPath $recent).LastWriteTime = (Get-Date).AddMinutes(-2)
        Set-Content -LiteralPath $hookConfig -Value '{ "snapshotMinutes": 1 }'
        Assert-Check 'hook: snapshotMinutes 1 starts one when the newest is 2 minutes old' ((& $runHook).Started)

        Remove-Item -LiteralPath $recent
        Set-Content -LiteralPath $hookConfig -Value '{ "snapshotMinutes": 0 }'
        Assert-Check 'hook: snapshotMinutes 0 never starts one' (-not (& $runHook).Started)

        # SessionStart labels the terminal with the session, which SessionEnd checks for.
        Remove-Item -LiteralPath $hookConfig
        $null = & $runHook
        $run = & $runHook -EndReason 'other'
        Assert-Check 'hook: SessionEnd from a herdr-core stop (other) starts no snapshot' (-not $run.Started -and $run.Exit -eq 0 -and -not $run.Stdout)
        $run = & $runHook -EndReason 'prompt_input_exit'
        Assert-Check 'hook: SessionEnd from /exit starts a snapshot' ($run.Started -and $run.Exit -eq 0 -and -not $run.Stdout)

        Remove-Item -LiteralPath (Join-Path $hookDir 'hc-claude-snapshot.ps1')
        $run = & $runHook
        $logTail = (Get-Content -LiteralPath (Join-Path $hookDir 'hook.log') -Tail 1)
        Assert-Check 'hook: with the helper missing, it logs that and still exits 0 with no stdout' (-not $run.Started -and $run.Exit -eq 0 -and -not $run.Stdout -and $logTail -like '*hc-claude-snapshot.ps1 is missing*') "(log '$logTail')"
    } finally {
        hc kill $hookTerminal 2>$null | Out-Null
        for ($i = 0; $i -lt 20; $i++) {
            hc rm $hookTerminal 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Milliseconds 250
        }
    }

    # --- 8. Installer --------------------------------------------------------------
    Write-Host '# install.ps1 settings'
    # Temp settings, profile, install folder and home, so nothing real is touched.
    $fakeHome = Join-Path $work 'home'
    $installDir = Join-Path $fakeHome 'installed'
    $userBackups = Join-Path $fakeHome '.hc-claude-resume/backups'
    New-Item -ItemType Directory -Force -Path $userBackups | Out-Null
    Set-Content -LiteralPath (Join-Path $userBackups 'manual-20260101-000000.json') -Value '{}'
    $installArgs = @('-NoProfile', '-File', (Join-Path $repo 'install.ps1'), '-SettingsPath', (Join-Path $fakeHome 'settings.json'),
        '-ProfilePath', (Join-Path $fakeHome 'profile.ps1'), '-InstallDir', $installDir)
    $configFile = Join-Path $installDir 'config.json'
    $install = {
        param([string[]]$Extra)
        $previous = $env:USERPROFILE
        $env:USERPROFILE = $fakeHome
        try { $text = (pwsh @installArgs @Extra 2>&1 | Out-String) } finally { $env:USERPROFILE = $previous }
        $text
    }
    $readConfig = { Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -AsHashtable }
    $configText = { (& $readConfig).GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" } | Join-String -Separator ',' }

    $output = & $install @()
    Assert-Check 'installer: the backup and snapshot scripts are copied' ((Test-Path -LiteralPath (Join-Path $installDir 'hc-claude-backup.ps1')) -and (Test-Path -LiteralPath (Join-Path $installDir 'hc-claude-snapshot.ps1')))
    Assert-Check 'installer: a fresh install writes ask and the other defaults' ((& $configText) -eq 'keepDailySnapshots=7,keepSnapshots=10,mode=ask,skipVariables=BORG_AGENT,snapshotMinutes=5') "(got $(& $configText))"
    Assert-Check 'installer: it reports the snapshot settings and where backups go' ($output -match 'every 5 minute' -and $output -match 'newest 10' -and $output -match 'for 7 day' -and $output.Contains($userBackups))

    $null = & $install @('-SnapshotMinutes', '15')
    Assert-Check 'installer: -SnapshotMinutes 15 changes only that key' ((& $configText) -eq 'keepDailySnapshots=7,keepSnapshots=10,mode=ask,skipVariables=BORG_AGENT,snapshotMinutes=15') "(got $(& $configText))"
    $null = & $install @('-Mode', 'all')
    Assert-Check 'installer: -Mode all keeps the snapshot settings' ((& $configText) -eq 'keepDailySnapshots=7,keepSnapshots=10,mode=all,skipVariables=BORG_AGENT,snapshotMinutes=15') "(got $(& $configText))"

    # A rerun without flags writes nothing: an extra key and the file's time survive.
    $config = & $readConfig
    $config.note = 'mine'
    Set-Content -LiteralPath $configFile -Value ($config | ConvertTo-Json)
    (Get-Item -LiteralPath $configFile).LastWriteTime = (Get-Date).AddHours(-1)
    $before = (Get-Item -LiteralPath $configFile).LastWriteTime
    $null = & $install @()
    Assert-Check 'installer: a rerun without flags changes nothing' ((Get-Item -LiteralPath $configFile).LastWriteTime -eq $before -and (& $readConfig).note -eq 'mine')

    $output = & $install @('-KeepSnapshots', '0')
    Assert-Check 'installer: an out-of-range flag is refused' ($output -match 'KeepSnapshots' -and (& $readConfig).keepSnapshots -eq 10)

    Set-Content -LiteralPath $configFile -Value '{ not json'
    $output = & $install @('-KeepSnapshots', '3')
    $saved = @(Get-ChildItem -LiteralPath $installDir -Filter 'config.json.bak-*')
    Assert-Check 'installer: an unparsable file is backed up and replaced with the defaults plus the flags' (
        $saved.Count -eq 1 -and (Get-Content -LiteralPath $saved[0].FullName -Raw).Trim() -eq '{ not json' -and
        (& $configText) -eq 'keepDailySnapshots=7,keepSnapshots=3,mode=ask,skipVariables=BORG_AGENT,snapshotMinutes=5' -and $output -match "couldn't be read") "(got $(& $configText))"

    $output = & $install @('-Uninstall')
    Assert-Check 'installer: uninstall removes the install folder and leaves the backups' (
        -not (Test-Path -LiteralPath $installDir) -and (Test-Path -LiteralPath (Join-Path $userBackups 'manual-20260101-000000.json')) -and $output.Contains($userBackups))
} catch {
    $script:Failures++
    Write-Host "FAIL  unexpected error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    # A last sweep for test Spaces, in case a failure skipped the live test's own cleanup.
    # herdr-app is piped so PowerShell waits for it (it's a GUI program).
    try {
        $listing = (herdr-app ls 2>$null | Out-String) | ConvertFrom-Json
        foreach ($space in @($listing.spaces | Where-Object { $_.name -like 'hcb-test-*' })) {
            herdr-app do space.close --id $space.id --confirmed true 2>&1 | Out-String | Out-Null
        }
    } catch {
    }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "$script:Failures check(s) failed"
    exit 1
}
Write-Host 'All checks passed'
exit 0
