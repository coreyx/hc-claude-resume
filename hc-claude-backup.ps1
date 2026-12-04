<#
.SYNOPSIS
    Backs up the Herdr layout and the Claude session in each pane, and restores what's missing from a backup.

.DESCRIPTION
    A fallback for when the automatic resume can't help, for example when herdr-core's
    own state is partly or wholly lost.

    -Export writes a backup file: every Herdr Space, its tabs and panes, each pane's
    folder, and the Claude session it holds. -Export -Auto is what the hook runs in
    the background as sessions start; it is throttled and pruned by the settings in
    config.json beside this script.

    -Import rebuilds what is missing from the Herdr window: Spaces that are gone,
    tabs that are gone, and sessions no longer running in any live terminal. -WhatIf
    shows the plan without changing anything; -All recreates every Space in full.

    Run it as its own process: pwsh -NoProfile -File hc-claude-backup.ps1 ...
    Loaded with no arguments (dot-sourced), it only defines its functions, which is
    how the tests use it.

.PARAMETER Export
    Write a backup.
.PARAMETER Path
    With -Export: where to write it. Default: ~/.hc-claude-resume/backups/manual-<time>.json.
.PARAMETER Auto
    With -Export: an automatic snapshot, subject to snapshotMinutes, keepSnapshots and keepDailySnapshots.
.PARAMETER Import
    The backup file to restore from.
.PARAMETER All
    With -Import: recreate every Space in full, even ones that are open.
.PARAMETER WhatIf
    With -Import: print the plan and change nothing.
.PARAMETER ClaudeCommand
    With -Import: the command that resumes a session. Tests pass a stand-in.

.EXAMPLE
    pwsh -NoProfile -File hc-claude-backup.ps1 -Export
.EXAMPLE
    pwsh -NoProfile -File hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/auto-20261203-101500.json -WhatIf
#>
param(
    [switch]$Export,
    [string]$Path,
    [switch]$Auto,
    [string]$Import,
    [switch]$All,
    [switch]$WhatIf,
    [string]$ClaudeCommand = 'claude'
)

$script:BackupFormat = 'hc-claude-backup'
$script:BackupVersion = 1
$script:DataDir = Join-Path $HOME '.hc-claude-resume'
$script:BackupDir = Join-Path $script:DataDir 'backups'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Every call to hc and herdr-app goes through these, so tests can record or fake them.
$script:InvokeHc = { param([string[]]$Arguments) & hc @Arguments }
$script:InvokeHcConnect = { param([string]$Request) $Request | & hc connect }
$script:InvokeHerdrApp = { param([string[]]$Arguments) & herdr-app @Arguments }

# The resume step's transcript helpers are reused. It runs the resume step when it is
# loaded inside a herdr-core terminal, so HC_TERMINAL_ID is blanked while it loads.
$savedTerminalId = $env:HC_TERMINAL_ID
$env:HC_TERMINAL_ID = ''
try {
    . (Join-Path $PSScriptRoot 'hc-claude-resume.ps1')
} finally {
    $env:HC_TERMINAL_ID = $savedTerminalId
}

<#
.SYNOPSIS
    Reads herdr-app's layout document (Spaces, tabs and the pane tree) from herdr-core.

.DESCRIPTION
    The layout is a herdr-core document named "herdr-app", read with one doc.get call
    over `hc connect`. That works whether or not the Herdr window is open, and doesn't
    depend on where herdr-core keeps its state files.

.OUTPUTS
    The document's value: an object with a `spaces` array.
#>
function Get-HcLayoutDocument {
    $request = '{"jsonrpc":"2.0","id":1,"method":"doc.get","params":{"name":"herdr-app"}}'
    $lines = & $script:InvokeHcConnect $request
    foreach ($line in @($lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $message = $line | ConvertFrom-Json
        if ($message.id -ne 1) { continue }
        if ($message.error) { throw "hc connect doc.get failed: $($message.error.message)" }
        if (-not $message.result.value) { return [pscustomobject]@{ spaces = @() } }
        return $message.result.value
    }
    throw 'hc connect returned no answer to doc.get'
}

<#
.SYNOPSIS
    Returns the terminal addresses a layout tree's panes show, in order.
#>
function Get-HcLayoutTerminals {
    param($Node)
    if (-not $Node) { return }
    if ($Node.type -eq 'block') {
        if ($Node.content -and $Node.content.terminal) { [string]$Node.content.terminal }
        return
    }
    foreach ($child in @($Node.children)) { Get-HcLayoutTerminals -Node $child }
}

<#
.SYNOPSIS
    Reads `hc get` for every terminal the layout shows.

.OUTPUTS
    A hashtable of address to terminal record. Terminals that no longer exist are left out.
#>
function Get-HcTerminalRecords {
    param([Parameter(Mandatory)]$Layout)
    $records = @{}
    foreach ($space in @($Layout.spaces)) {
        foreach ($tab in @($space.tabs)) {
            foreach ($address in Get-HcLayoutTerminals -Node $tab.root) {
                if ($records.ContainsKey($address)) { continue }
                $json = & $script:InvokeHc @('get', $address, '--json') 2>$null
                if ($LASTEXITCODE -ne 0 -or -not $json) { continue }
                $records[$address] = ($json -join "`n") | ConvertFrom-Json
            }
        }
    }
    return $records
}

<#
.SYNOPSIS
    Returns a Space's machine, or $null for a Space on this computer.
#>
function Get-HcSpaceMachine {
    param($Space)
    if ($Space.PSObject.Properties['machine'] -and -not [string]::IsNullOrEmpty([string]$Space.machine)) {
        return [string]$Space.machine
    }
    return $null
}

<#
.SYNOPSIS
    Converts one node of a tab's layout tree into the backup's form.

.DESCRIPTION
    Containers keep their type and children. A block that shows a terminal becomes a
    pane: its folder and, when its terminal records one, its Claude session. Blocks
    that show something else, such as a mod, are dropped, and so is a container left
    empty. Layout ids and terminal addresses are not kept: they mean nothing after a
    restore.

.OUTPUTS
    An ordered hashtable, or $null when nothing in the node is kept.
#>
function ConvertTo-HcBackupNode {
    param(
        $Node,
        [Parameter(Mandatory)][hashtable]$Terminals,
        [string]$SpaceFolder,
        [string]$Machine,
        [Parameter(Mandatory)][string]$ProjectsRoot
    )

    if ($Node.type -eq 'block') {
        if (-not ($Node.content -and $Node.content.terminal)) { return $null }
        $record = $Terminals[[string]$Node.content.terminal]
        $pane = [ordered]@{ type = 'pane'; folder = $SpaceFolder; session = $null; sessionFolder = $null }
        if (-not $record) { return $pane }
        if (-not [string]::IsNullOrEmpty([string]$record.cwd)) { $pane.folder = [string]$record.cwd }

        $labels = $record.labels
        $sessionId = if ($labels) { [string]$labels.'claude.session' } else { '' }
        if ($sessionId -notmatch '^[0-9a-fA-F-]{36}$') { return $pane }
        $labelCwd = [string]$labels.'claude.cwd'
        $pane.session = $sessionId
        $pane.sessionFolder = if ($labelCwd) { $labelCwd } else { $pane.folder }
        # A local session's own folder comes from its transcript, as the resume step finds
        # it, so a session moved with /cd is restored where it was. A remote session's
        # transcript is on the other machine, so its label is used.
        if (-not $Machine) {
            $transcript = Find-HcClaudeTranscript -SessionId $sessionId -ProjectsRoot $ProjectsRoot
            if ($transcript) {
                $folder = Get-HcClaudeSessionFolder -Path $transcript
                if ($folder) { $pane.sessionFolder = $folder }
            }
        }
        return $pane
    }

    $children = @(foreach ($child in @($Node.children)) {
        $converted = ConvertTo-HcBackupNode -Node $child -Terminals $Terminals -SpaceFolder $SpaceFolder -Machine $Machine -ProjectsRoot $ProjectsRoot
        if ($converted) { $converted }
    })
    if ($children.Count -eq 0) { return $null }
    return [ordered]@{ type = [string]$Node.type; children = $children }
}

<#
.SYNOPSIS
    Builds a backup from the layout document and the terminals' records.

.PARAMETER Layout
    The layout document, from Get-HcLayoutDocument.
.PARAMETER Terminals
    Address to `hc get` record, from Get-HcTerminalRecords.
.PARAMETER ProjectsRoot
    Claude Code's projects folder, where local transcripts are looked up.
.PARAMETER Created
    The backup's time. Tests pass a fixed value.

.OUTPUTS
    An ordered hashtable: format, version, created and spaces.
#>
function ConvertTo-HcClaudeBackup {
    param(
        [Parameter(Mandatory)]$Layout,
        [Parameter(Mandatory)][hashtable]$Terminals,
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [datetime]$Created = (Get-Date)
    )

    $spaces = @(foreach ($space in @($Layout.spaces)) {
        $machine = Get-HcSpaceMachine -Space $space
        $tabs = @(foreach ($tab in @($space.tabs)) {
            $root = ConvertTo-HcBackupNode -Node $tab.root -Terminals $Terminals -SpaceFolder ([string]$space.folder) -Machine $machine -ProjectsRoot $ProjectsRoot
            if ($root) { [ordered]@{ name = [string]$tab.name; root = $root } }
        })
        [ordered]@{ name = [string]$space.name; folder = [string]$space.folder; machine = $machine; tabs = $tabs }
    })
    return [ordered]@{
        format  = $script:BackupFormat
        version = $script:BackupVersion
        created = $Created.ToString('o')
        spaces  = $spaces
    }
}

<#
.SYNOPSIS
    Returns every pane in a backup tab's tree, in order.
#>
function Get-HcBackupPanes {
    param($Node)
    if (-not $Node) { return }
    if ($Node.type -eq 'pane') { return $Node }
    foreach ($child in @($Node.children)) { Get-HcBackupPanes -Node $child }
}

<#
.SYNOPSIS
    Reads the automatic-snapshot settings from config.json, falling back to defaults.

.DESCRIPTION
    The settings share config.json with the resume mode, so every process reads the
    current values; an environment variable set with setx wouldn't reach terminals
    started by an older herdr-core. A missing file or key gives the default quietly.
    Bad JSON, a value that isn't a whole number, or one out of range gives the default
    and a warning, which the caller prints or logs.

.PARAMETER ConfigPath
    The config file, normally config.json beside this script.

.OUTPUTS
    A hashtable with SnapshotMinutes, KeepSnapshots, KeepDailySnapshots and Warnings (a list of strings).
#>
function Get-HcClaudeBackupSettings {
    param([Parameter(Mandatory)][string]$ConfigPath)

    $rules = [ordered]@{
        snapshotMinutes    = @{ Name = 'SnapshotMinutes'; Default = 5; Min = 0; Max = 1440 }
        keepSnapshots      = @{ Name = 'KeepSnapshots'; Default = 10; Min = 1; Max = 1000 }
        keepDailySnapshots = @{ Name = 'KeepDailySnapshots'; Default = 7; Min = 0; Max = 365 }
    }
    $settings = @{ Warnings = [System.Collections.Generic.List[string]]::new() }
    foreach ($rule in $rules.Values) { $settings[$rule.Name] = $rule.Default }
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $settings }

    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $settings.Warnings.Add("can't read '$ConfigPath' ($($_.Exception.Message)); using the default snapshot settings.")
        return $settings
    }
    foreach ($key in $rules.Keys) {
        $rule = $rules[$key]
        if (-not ($config -and $config.PSObject.Properties[$key])) { continue }
        $value = $config.$key
        # ConvertFrom-Json gives Int64 for whole numbers and Double for anything with a fraction.
        if (($value -is [int] -or $value -is [long]) -and $value -ge $rule.Min -and $value -le $rule.Max) {
            $settings[$rule.Name] = [int]$value
        } else {
            $settings.Warnings.Add("$key '$value' in '$ConfigPath' isn't a whole number from $($rule.Min) to $($rule.Max); using $($rule.Default).")
        }
    }
    return $settings
}

<#
.SYNOPSIS
    Lists the automatic snapshots in a folder, newest first, with the time in each name.

.DESCRIPTION
    The time is read from the name (auto-yyyyMMdd-HHmmss.json) rather than the file's
    write time, which Export-HcClaudeBackup moves forward when a snapshot is unchanged.
    Files whose names don't parse are left out, so they're never pruned.
#>
function Get-HcAutoSnapshots {
    param([Parameter(Mandatory)][string]$BackupDir)
    if (-not (Test-Path -LiteralPath $BackupDir -PathType Container)) { return @() }
    $snapshots = foreach ($file in Get-ChildItem -LiteralPath $BackupDir -Filter 'auto-*.json' -File) {
        $time = [datetime]::MinValue
        $stamp = $file.BaseName.Substring(5)
        if ([datetime]::TryParseExact($stamp, 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$time)) {
            [pscustomobject]@{ File = $file; Time = $time }
        }
    }
    return @($snapshots | Sort-Object Time -Descending)
}

<#
.SYNOPSIS
    Deletes automatic snapshots beyond the retention settings.

.DESCRIPTION
    Keeps the newest KeepSnapshots, plus the newest snapshot of each of the last
    KeepDailySnapshots days (today included). The daily ones mean that a run of
    snapshots taken after a loss can't push out the last snapshot from before it.
#>
function Remove-HcOldSnapshots {
    param(
        [Parameter(Mandatory)][string]$BackupDir,
        [Parameter(Mandatory)][int]$KeepSnapshots,
        [Parameter(Mandatory)][int]$KeepDailySnapshots,
        [datetime]$Now = (Get-Date)
    )
    $snapshots = Get-HcAutoSnapshots -BackupDir $BackupDir
    $keep = @{}
    foreach ($snapshot in @($snapshots | Select-Object -First $KeepSnapshots)) { $keep[$snapshot.File.FullName] = $true }
    if ($KeepDailySnapshots -gt 0) {
        $firstDay = $Now.Date.AddDays( - ($KeepDailySnapshots - 1))
        $seenDays = @{}
        # Newest first, so the first snapshot seen for a day is that day's newest.
        foreach ($snapshot in $snapshots) {
            $day = $snapshot.Time.Date
            if ($day -lt $firstDay -or $seenDays.ContainsKey($day)) { continue }
            $seenDays[$day] = $true
            $keep[$snapshot.File.FullName] = $true
        }
    }
    foreach ($snapshot in $snapshots) {
        if (-not $keep.ContainsKey($snapshot.File.FullName)) { Remove-Item -LiteralPath $snapshot.File.FullName -Force }
    }
}

<#
.SYNOPSIS
    Returns a backup's content as JSON without its creation time, for comparing two backups.
#>
function Get-HcBackupFingerprint {
    param([Parameter(Mandatory)]$Backup)
    # A round trip through JSON gives an in-memory backup and one read from a file the same shape.
    $copy = ($Backup | ConvertTo-Json -Depth 50) | ConvertFrom-Json
    $copy.created = ''
    return $copy | ConvertTo-Json -Depth 50 -Compress
}

<#
.SYNOPSIS
    Counts the Spaces, panes and sessions in a backup, for the export's report.
#>
function Get-HcBackupCounts {
    param([Parameter(Mandatory)]$Backup)
    $panes = @(foreach ($space in @($Backup.spaces)) { foreach ($tab in @($space.tabs)) { Get-HcBackupPanes -Node $tab.root } })
    return @{ Spaces = @($Backup.spaces).Count; Panes = $panes.Count; Sessions = @($panes | Where-Object { $_.session }).Count }
}

<#
.SYNOPSIS
    Writes a backup of the current layout and sessions, manually or as an automatic snapshot.

.DESCRIPTION
    A manual export is written to -Path, or to manual-<time>.json in the backups
    folder, and is never pruned. An automatic one (-Auto) is written as
    auto-<time>.json, and only when all of these hold:
      - snapshotMinutes isn't 0;
      - the newest automatic snapshot is at least snapshotMinutes old;
      - the layout or sessions changed since it. When nothing changed, its write time
        is moved forward instead, so the hook doesn't start another export at once.
    Older automatic snapshots are then pruned. Files are written to a temp name and
    renamed, so a backup is never left half-written.

.PARAMETER Path
    Where to write a manual export.
.PARAMETER Auto
    Write an automatic snapshot.
.PARAMETER BackupDir
    The backups folder. Tests pass a temp folder.
.PARAMETER ConfigPath
    The settings file. Tests pass a temp file.
.PARAMETER Backup
    A backup to write instead of reading the live layout. Tests pass a synthetic one.
.PARAMETER Now
    The current time. Tests pass a fixed value.

.OUTPUTS
    A hashtable with Status ('written' | 'off' | 'recent' | 'unchanged'), Path, Counts and Warnings.
#>
function Export-HcClaudeBackup {
    param(
        [string]$Path,
        [switch]$Auto,
        [string]$BackupDir = $script:BackupDir,
        [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
        $Backup,
        [datetime]$Now = (Get-Date)
    )

    $settings = Get-HcClaudeBackupSettings -ConfigPath $ConfigPath
    $result = @{ Status = 'written'; Path = $null; Counts = $null; Warnings = $settings.Warnings }
    $newest = $null
    if ($Auto) {
        if ($settings.SnapshotMinutes -eq 0) { $result.Status = 'off'; return $result }
        $newest = Get-HcAutoSnapshots -BackupDir $BackupDir | Select-Object -First 1
        if ($newest -and ($Now - $newest.File.LastWriteTime).TotalMinutes -lt $settings.SnapshotMinutes) {
            $result.Status = 'recent'
            return $result
        }
    }

    if (-not $Backup) {
        $layout = Get-HcLayoutDocument
        $configDir = if ([string]::IsNullOrEmpty($env:CLAUDE_CONFIG_DIR)) { Join-Path $HOME '.claude' } else { $env:CLAUDE_CONFIG_DIR }
        $Backup = ConvertTo-HcClaudeBackup -Layout $layout -Terminals (Get-HcTerminalRecords -Layout $layout) -ProjectsRoot (Join-Path $configDir 'projects') -Created $Now
    }
    $result.Counts = Get-HcBackupCounts -Backup $Backup

    if ($Auto -and $newest) {
        $previous = Get-Content -LiteralPath $newest.File.FullName -Raw | ConvertFrom-Json
        if ((Get-HcBackupFingerprint -Backup $previous) -eq (Get-HcBackupFingerprint -Backup $Backup)) {
            $newest.File.LastWriteTime = $Now
            $result.Status = 'unchanged'
            $result.Path = $newest.File.FullName
            return $result
        }
    }

    $stamp = $Now.ToString('yyyyMMdd-HHmmss')
    if ($Auto) {
        $Path = Join-Path $BackupDir "auto-$stamp.json"
    } elseif (-not $Path) {
        $Path = Join-Path $BackupDir "manual-$stamp.json"
    }
    $folder = Split-Path -Parent ([IO.Path]::GetFullPath($Path))
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $temp = Join-Path $folder ('.tmp-' + [guid]::NewGuid() + '.json')
    [IO.File]::WriteAllText($temp, ($Backup | ConvertTo-Json -Depth 50) + [Environment]::NewLine, $script:Utf8NoBom)
    Move-Item -LiteralPath $temp -Destination $Path -Force
    $result.Path = (Resolve-Path -LiteralPath $Path).Path

    if ($Auto) {
        Remove-HcOldSnapshots -BackupDir $BackupDir -KeepSnapshots $settings.KeepSnapshots -KeepDailySnapshots $settings.KeepDailySnapshots -Now $Now
    }
    return $result
}

<#
.SYNOPSIS
    Appends a line to hook.log beside this script, for automatic snapshots, which run with no one watching.
#>
function Write-HcBackupLog {
    param([Parameter(Mandatory)][string]$Message)
    try {
        $line = '{0} [backup] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath (Join-Path $PSScriptRoot 'hook.log') -Value $line
    } catch {
    }
}

<#
.SYNOPSIS
    Runs -Export from the command line, printing the result, or logging it for -Auto.
#>
function Invoke-HcClaudeBackupExport {
    param([string]$Path, [switch]$Auto)
    try {
        $result = Export-HcClaudeBackup -Path $Path -Auto:$Auto
    } catch {
        if ($Auto) { Write-HcBackupLog "snapshot failed: $($_.Exception.Message)"; return }
        Write-Host "hc-claude-backup: export failed: $($_.Exception.Message)"
        exit 1
    }
    if ($Auto) {
        foreach ($warning in $result.Warnings) { Write-HcBackupLog $warning }
        if ($result.Status -eq 'written') { Write-HcBackupLog "snapshot written: $(Split-Path -Leaf $result.Path)" }
        return
    }
    foreach ($warning in $result.Warnings) { Write-Host "hc-claude-backup: $warning" }
    $counts = $result.Counts
    Write-Host "Backed up $($counts.Spaces) Spaces, $($counts.Panes) panes and $($counts.Sessions) Claude sessions to $($result.Path)"
}

if ($Export) {
    Invoke-HcClaudeBackupExport -Path $Path -Auto:$Auto
}
