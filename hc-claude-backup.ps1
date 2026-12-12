<#
.SYNOPSIS
    Backs up the Herdr layout and the Claude session in each pane, and restores what's missing from a backup.

.DESCRIPTION
    A fallback for when the automatic resume can't help, for example when herdr-core's
    own state is partly or wholly lost.

    -Export writes a backup file: every Herdr Space, its tabs and panes, each pane's
    folder (where its shell is, plus startFolder, where its terminal started, when the
    two differ), terminal and name, and the Claude session it holds. -Export -Auto is the
    automatic snapshot that hc-claude-snapshot.ps1 starts in the background as
    sessions start and end and as pane shells start; it is throttled and pruned by
    the settings in config.json beside this script.

    -Import rebuilds what is missing from the Herdr window: Spaces that are gone,
    tabs that are gone (put back in their place; open tabs are matched by their
    terminals first, since most have no name), and, in open tabs, the panes that
    are gone, matched pane by pane and placed beside their old neighbors, with their
    names. A pane whose session has no transcript gets a new Claude session. -WhatIf
    shows the plan without changing anything; -All recreates every Space in full.
    An open Space is matched by its name, folder and machine; with -MatchRenamed it
    is also matched by its id or its terminals, so a Space renamed or moved since the
    backup is filled rather than created again under its old name.
    A session that any live terminal carries is running, and is never resumed again,
    even with -All. The Herdr window must be open, since Spaces, tabs and panes are
    made with herdr-app; -Export and -WhatIf work without it.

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
.PARAMETER MatchRenamed
    With -Import: also match open Spaces and tabs by their ids (recorded in backups
    from this version on), and Spaces by their terminals and running sessions, so one
    renamed or moved to another folder since the backup is filled. The Space keeps its
    new name and folder. Without it, a renamed Space counts as missing and is created
    again, and the preview points out an open Space it looks like.
.PARAMETER WhatIf
    With -Import: print the plan and change nothing.
.PARAMETER ClaudeCommand
    With -Import: the command that resumes a session. Tests pass a stand-in.
.PARAMETER BackupDir
    The backups folder. Default: ~/.hc-claude-resume/backups. The hook passes its own,
    so tests can point both at a temp folder.
.PARAMETER SearchPath
    The PATH to find hc and herdr-app on, in place of this process's own.
    hc-claude-snapshot.ps1 passes its caller's PATH, because a background pwsh started
    with Start-Process from a Herdr pane's shell can be given a PATH that holds only
    pwsh's own folders (seen with the Microsoft Store pwsh), with neither program on it.

.EXAMPLE
    pwsh -NoProfile -File hc-claude-backup.ps1 -Export
.EXAMPLE
    pwsh -NoProfile -File hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/auto-20261203-101500.json -WhatIf
.EXAMPLE
    pwsh -NoProfile -File hc-claude-backup.ps1 -Import ~/.hc-claude-resume/backups/auto-20261203-101500.json -MatchRenamed -WhatIf
#>
param(
    [switch]$Export,
    [string]$Path,
    [switch]$Auto,
    [string]$Import,
    [switch]$All,
    [switch]$MatchRenamed,
    [switch]$WhatIf,
    [string]$ClaudeCommand = 'claude',
    [string]$BackupDir,
    [string]$SearchPath
)

if ($SearchPath) { $env:PATH = $SearchPath }

$script:BackupFormat = 'hc-claude-backup'
$script:BackupVersion = 1
if (-not $BackupDir) { $BackupDir = Join-Path $HOME '.hc-claude-resume/backups' }
$script:BackupDir = $BackupDir
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Every call to hc and herdr-app goes through these, so tests can record or fake them.
$script:InvokeHc = { param([string[]]$Arguments) & hc @Arguments }
$script:InvokeHcConnect = { param([string]$Request) $Request | & hc connect }
# Another machine's herdr-core is read through that machine's own `hc connect`, run
# there with `hc exec` over the SSH connection hc already keeps. The timeout bounds how
# long an export waits for a machine that has stopped answering.
$script:InvokeHcExec = { param([string]$Machine, [string]$Request) $Request | & hc exec --on $Machine --timeout 20 -i hc connect }
# Any other program on another machine, such as the Linux resume step's --check.
$script:InvokeHcRemote = { param([string]$Machine, [string[]]$Argv) & hc exec --on $Machine --timeout 20 @Argv }
# herdr-app.exe is a Windows GUI program. PowerShell waits for one, and keeps its
# output, only when the output is piped; otherwise herdr-app fails writing to a closed pipe.
$script:InvokeHerdrApp = { param([string[]]$Arguments) & herdr-app @Arguments 2>&1 | Out-String }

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

    Each herdr-core keeps the layout of its own Spaces, so a Space on another machine is
    in that machine's document, not this computer's. With -Machine, the document is
    read there, as that machine sees it: its ids and addresses are its own, without the
    `<machine>/` prefix the window adds (Get-HcAllLayouts adds it).

.PARAMETER Machine
    A machine's name from `hc machine ls`. Default: this computer.

.OUTPUTS
    The document's value: an object with a `spaces` array.
#>
function Get-HcLayoutDocument {
    param([string]$Machine)
    $request = '{"jsonrpc":"2.0","id":1,"method":"doc.get","params":{"name":"herdr-app"}}'
    $source = if ($Machine) { "hc exec --on $Machine hc connect" } else { 'hc connect' }
    $lines = if ($Machine) { & $script:InvokeHcExec $Machine $request 2>$null } else { & $script:InvokeHcConnect $request }
    foreach ($line in @($lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $message = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($message.id -ne 1) { continue }
        if ($message.error) { throw "$source doc.get failed: $($message.error.message)" }
        if (-not $message.result.value) { return [pscustomobject]@{ spaces = @() } }
        return $message.result.value
    }
    throw "$source returned no answer to doc.get"
}

<#
.SYNOPSIS
    Lists the machines added to hc, with their connection state.

.OUTPUTS
    One object per machine, in `hc machine ls` order: Name and State ('connected' when
    it can be reached now). Nothing when hc can't list them.
#>
function Get-HcMachines {
    $json = & $script:InvokeHc @('machine', 'ls', '--json') 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return }
    try { $listing = ($json -join "`n") | ConvertFrom-Json -ErrorAction Stop } catch { return }
    foreach ($machine in @($listing.machines)) {
        if (-not $machine.name) { continue }
        [pscustomobject]@{ Name = [string]$machine.name; State = [string]$machine.state }
    }
}

<#
.SYNOPSIS
    Prefixes one id or address with its machine, as the window names it: `<machine>/<id>`.
.DESCRIPTION
    An id that already has the prefix is left as it is, so the conversion is safe
    whichever form a machine's document turns out to use.
#>
function Add-HcMachinePrefix {
    param([string]$Id, [Parameter(Mandatory)][string]$Machine)
    if (-not $Id -or $Id.StartsWith("$Machine/")) { return $Id }
    return "$Machine/$Id"
}

<#
.SYNOPSIS
    Prefixes every id in a layout tree node, and the terminal each block shows, with the machine.
#>
function ConvertTo-HcMachineNode {
    param($Node, [Parameter(Mandatory)][string]$Machine)
    if (-not $Node) { return }
    if ($Node.PSObject.Properties['id']) { $Node.id = Add-HcMachinePrefix -Id ([string]$Node.id) -Machine $Machine }
    if ($Node.type -eq 'block') {
        if ($Node.content -and $Node.content.PSObject.Properties['terminal'] -and $Node.content.terminal) {
            $Node.content.terminal = Add-HcMachinePrefix -Id ([string]$Node.content.terminal) -Machine $Machine
        }
        return
    }
    foreach ($child in @($Node.children)) { ConvertTo-HcMachineNode -Node $child -Machine $Machine }
}

<#
.SYNOPSIS
    Converts a layout document read on another machine into the form the window uses.

.DESCRIPTION
    Space, tab and node ids and terminal addresses get the `<machine>/` prefix, and each
    Space gets `machine`, so the rest of this script treats a remote Space exactly as it
    would one listed in this computer's document: `hc get` and herdr-app take the
    prefixed names. The document is copied first, so the one passed in is unchanged.
#>
function ConvertTo-HcMachineLayout {
    param([Parameter(Mandatory)]$Layout, [Parameter(Mandatory)][string]$Machine)
    $copy = ($Layout | ConvertTo-Json -Depth 64) | ConvertFrom-Json
    foreach ($space in @($copy.spaces)) {
        if (-not $space) { continue }
        if ($space.PSObject.Properties['id']) { $space.id = Add-HcMachinePrefix -Id ([string]$space.id) -Machine $Machine }
        $space | Add-Member -NotePropertyName machine -NotePropertyValue $Machine -Force
        foreach ($tab in @($space.tabs)) {
            if (-not $tab) { continue }
            if ($tab.PSObject.Properties['id']) { $tab.id = Add-HcMachinePrefix -Id ([string]$tab.id) -Machine $Machine }
            ConvertTo-HcMachineNode -Node $tab.root -Machine $Machine
        }
    }
    if (-not $copy.PSObject.Properties['spaces'] -or $null -eq $copy.spaces) {
        $copy | Add-Member -NotePropertyName spaces -NotePropertyValue @() -Force
    }
    return $copy
}

<#
.SYNOPSIS
    Reads the layout of this computer and of every machine added to hc.

.DESCRIPTION
    This computer's document is read first; failing to read it is an error, as before.
    Then each machine in `hc machine ls` order: a connected one is read with
    Get-HcLayoutDocument -Machine and converted with ConvertTo-HcMachineLayout. One that
    isn't connected, doesn't answer within the timeout or answers with an error is
    reported as unreachable rather than failing the whole read, so a server that is
    down never stops a backup of everything else.

.OUTPUTS
    One hashtable per source: Machine ($null for this computer), Layout (with a `spaces`
    array; $null when unreachable), Reachable and Error (the reason it wasn't read).
#>
function Get-HcAllLayouts {
    @{ Machine = $null; Layout = (Get-HcLayoutDocument); Reachable = $true; Error = $null }
    foreach ($machine in @(Get-HcMachines)) {
        if ($machine.State -ne 'connected') {
            @{ Machine = $machine.Name; Layout = $null; Reachable = $false; Error = "it is $(if ($machine.State) { $machine.State } else { 'not connected' })" }
            continue
        }
        try {
            $layout = ConvertTo-HcMachineLayout -Layout (Get-HcLayoutDocument -Machine $machine.Name) -Machine $machine.Name
            @{ Machine = $machine.Name; Layout = $layout; Reachable = $true; Error = $null }
        } catch {
            @{ Machine = $machine.Name; Layout = $null; Reachable = $false; Error = $_.Exception.Message }
        }
    }
}

<#
.SYNOPSIS
    Puts the layouts from Get-HcAllLayouts together into one document, as the window shows them.

.OUTPUTS
    A hashtable: Layout (an object with the `spaces` of every source that was read, in
    order) and Machines (machine name to $null when it was read, or the reason it
    couldn't be; a machine that isn't added has no entry).
#>
function Join-HcLayouts {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Sources)
    $spaces = [System.Collections.Generic.List[object]]::new()
    $machines = @{}
    foreach ($source in $Sources) {
        if ($source.Machine) { $machines[$source.Machine] = if ($source.Reachable) { $null } else { [string]$source.Error } }
        if ($source.Reachable) { foreach ($space in @($source.Layout.spaces)) { if ($space) { $spaces.Add($space) } } }
    }
    return @{ Layout = [pscustomobject]@{ spaces = $spaces.ToArray() }; Machines = $machines }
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
    Returns the folder a terminal's shell is in now, from its `hc get` record.

.DESCRIPTION
    `hc get` reports two folders: cwd, where the terminal started, and foreground.cwd,
    the folder of the program in front, which follows a shell's Set-Location. The
    current one is foreground.cwd when Herdr reports it, otherwise cwd.

.OUTPUTS
    The folder, or '' when the record has neither.
#>
function Get-HcTerminalFolder {
    param($Record)
    if (-not $Record) { return '' }
    $foreground = if ($Record.PSObject.Properties['foreground'] -and $Record.foreground -and $Record.foreground.PSObject.Properties['cwd']) { [string]$Record.foreground.cwd } else { '' }
    if ($foreground) { return $foreground }
    return [string]$Record.cwd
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
    pane: its folder (where its shell is now, Get-HcTerminalFolder; when that isn't
    where the terminal started, the starting folder is kept too, as startFolder), its
    name (the block's title, set with Rename in the pane's
    right-click menu; left out when the pane has none) and, when its terminal records
    one, its Claude session. Names are part of the backup's content, so renaming a pane
    makes the next automatic snapshot count as a change. Blocks
    that show something else, such as a mod, are dropped, and so is a container left
    empty. Layout ids are not kept: they mean nothing after a restore. Each pane's
    terminal address is kept, because it is what tells apart panes that started in
    the same folder when an import matches the panes of an open tab
    (Get-HcTabRestorePlan). It counts as content, so new addresses are saved too.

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
        $pane = [ordered]@{ type = 'pane'; folder = $SpaceFolder; terminal = [string]$Node.content.terminal; session = $null; sessionFolder = $null }
        $title = if ($Node.PSObject.Properties['title']) { [string]$Node.title } else { '' }
        if ($title) { $pane.Insert(1, 'name', $title) }
        if (-not $record) { return $pane }
        $startFolder = [string]$record.cwd
        if ($startFolder) { $pane.folder = $startFolder }
        $current = Get-HcTerminalFolder -Record $record
        if ($current) {
            $pane.folder = $current
            if ($startFolder -and -not (Test-HcSameFolder $current $startFolder)) {
                $pane.Insert([array]::IndexOf(@($pane.Keys), 'folder') + 1, 'startFolder', $startFolder)
            }
        }

        $labels = $record.labels
        $sessionId = if ($labels) { [string]$labels.'claude.session' } else { '' }
        if ($sessionId -notmatch '^[0-9a-fA-F-]{36}$') { return $pane }
        $labelCwd = [string]$labels.'claude.cwd'
        $pane.session = $sessionId
        $pane.sessionFolder = if ($labelCwd) { $labelCwd } elseif ($startFolder) { $startFolder } else { $pane.folder }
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
            if ($root) {
                $entry = [ordered]@{ name = [string]$tab.name; root = $root }
                # Ids let an import find a tab or Space again after it is renamed (-MatchRenamed).
                if ($tab.PSObject.Properties['id'] -and $tab.id) { $entry.Insert(0, 'id', [string]$tab.id) }
                $entry
            }
        })
        $entry = [ordered]@{ name = [string]$space.name; folder = [string]$space.folder; machine = $machine; tabs = $tabs }
        if ($space.PSObject.Properties['id'] -and $space.id) { $entry.Insert(0, 'id', [string]$space.id) }
        $entry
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
    Finds a machine's Spaces in the newest earlier backup that has any, to carry them over.

.DESCRIPTION
    An export can't read a machine that is down. Without its Spaces, that snapshot would
    hold none of them, and each later one would keep them dropped, until the backups
    that still have them were pruned. So they are copied from the newest backup in the
    folder, automatic or manual, that has Spaces on that machine. Newest means the
    latest write time: an unchanged automatic snapshot has its write time moved forward,
    so it counts as recent. Files that can't be read are passed over.

.OUTPUTS
    A hashtable with Spaces (the machine's Spaces as saved, in order; empty when no
    backup has any) and File (the backup's file name, or $null).
#>
function Get-HcCarriedSpaces {
    param([Parameter(Mandatory)][string]$Machine, [Parameter(Mandatory)][string]$BackupDir)
    $found = @{ Spaces = @(); File = $null }
    if (-not (Test-Path -LiteralPath $BackupDir -PathType Container)) { return $found }
    $files = Get-ChildItem -LiteralPath $BackupDir -Filter '*.json' -File | Where-Object { $_.Name -notlike '.tmp-*' } | Sort-Object LastWriteTime -Descending
    foreach ($file in $files) {
        try { $backup = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if (-not $backup -or $backup.format -ne $script:BackupFormat) { continue }
        $spaces = @(@($backup.spaces) | Where-Object { $_ -and [string]$_.machine -eq $Machine })
        if ($spaces.Count -gt 0) { return @{ Spaces = $spaces; File = $file.Name } }
    }
    return $found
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

    The backup holds this computer's Spaces, then those of each machine added to hc
    (Get-HcAllLayouts). A machine that can't be reached keeps the Spaces it had in the
    newest earlier backup (Get-HcCarriedSpaces), with a warning, so a snapshot taken
    while it is down neither loses them nor counts as a change.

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
        $configDir = if ([string]::IsNullOrEmpty($env:CLAUDE_CONFIG_DIR)) { Join-Path $HOME '.claude' } else { $env:CLAUDE_CONFIG_DIR }
        $Backup = ConvertTo-HcClaudeBackup -Layout ([pscustomobject]@{ spaces = @() }) -Terminals @{} -ProjectsRoot (Join-Path $configDir 'projects') -Created $Now
        # Each source's Spaces keep their place (this computer, then each machine in turn),
        # carried-over ones included, so a machine going down and coming back doesn't
        # reorder the backup.
        $spaces = [System.Collections.Generic.List[object]]::new()
        foreach ($source in @(Get-HcAllLayouts)) {
            if ($source.Reachable) {
                $part = ConvertTo-HcClaudeBackup -Layout $source.Layout -Terminals (Get-HcTerminalRecords -Layout $source.Layout) -ProjectsRoot (Join-Path $configDir 'projects') -Created $Now
                foreach ($space in @($part.spaces)) { $spaces.Add($space) }
                continue
            }
            $carried = Get-HcCarriedSpaces -Machine $source.Machine -BackupDir $BackupDir
            foreach ($space in $carried.Spaces) { $spaces.Add($space) }
            $result.Warnings.Add($(if ($carried.File) {
                "$($source.Machine) couldn't be reached ($($source.Error)); kept its $($carried.Spaces.Count) Spaces from $($carried.File)"
            } else {
                "$($source.Machine) couldn't be reached ($($source.Error)); no earlier backup has Spaces on it"
            }))
        }
        $Backup.spaces = $spaces.ToArray()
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
    Maps each Claude session carried by a live terminal to that terminal's address.

.DESCRIPTION
    This is how the import tells a running session from a missing one. herdr-core
    keeps a terminal's labels when it brings the terminal back, so a session counts as
    present from that moment: before its shell starts, while the resume step waits at
    its prompt, and after Claude is running. The import therefore never starts a second
    copy of a session the automatic resume is handling.

.PARAMETER Live
    Address to `hc get` record for the live terminals.
#>
function Get-HcPresentSessions {
    param([Parameter(Mandatory)][hashtable]$Live)
    $present = @{}
    foreach ($address in $Live.Keys) {
        $record = $Live[$address]
        if ($record.state -and $record.state -ne 'live') { continue }
        $session = if ($record.labels) { [string]$record.labels.'claude.session' } else { '' }
        if ($session) { $present[$session] = $address }
    }
    return $present
}

<#
.SYNOPSIS
    Compares two folder paths the way the file system does: ignoring case and a trailing separator.
#>
function Test-HcSameFolder {
    param([string]$A, [string]$B)
    return [string]::Equals($A.TrimEnd('\', '/'), $B.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
}

<#
.SYNOPSIS
    Returns the block nodes (panes) of an open tab's layout tree, in order.
#>
function Get-HcOpenTabBlocks {
    param($Node)
    if (-not $Node) { return }
    if ($Node.type -eq 'block') { return $Node }
    foreach ($child in @($Node.children)) { Get-HcOpenTabBlocks -Node $child }
}

<#
.SYNOPSIS
    Asks a machine which of its Claude sessions have a transcript, and in which folder each was last.

.DESCRIPTION
    Runs the Linux resume step's check on that machine, once for all the ids:
    `hc exec --on <machine> bash .claude/hooks/hc-claude-resume/hc-claude-resume.sh --check <ids…>`.
    The path is relative to the machine's home, where `hc exec --on` starts. Each line
    of its answer is `<id> TAB <transcript path or none> TAB <session folder or empty>`.

.OUTPUTS
    A hashtable from session id to @{ Transcript = <path, or '' for none>; Folder }, or
    $null when the check couldn't run (the scripts aren't installed, the machine
    stopped answering). An id the answer leaves out has no entry.
#>
function Get-HcRemoteSessionInfo {
    param([Parameter(Mandatory)][string]$Machine, [Parameter(Mandatory)][string[]]$SessionIds)
    # Only well-formed ids are sent: they become arguments of a program on another machine.
    $ids = @($SessionIds | Where-Object { $_ -match '^[0-9a-fA-F-]{36}$' } | Select-Object -Unique)
    if ($ids.Count -eq 0) { return @{} }
    $argv = @('bash', '.claude/hooks/hc-claude-resume/hc-claude-resume.sh', '--check') + $ids
    $output = & $script:InvokeHcRemote $Machine $argv 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $answers = @{}
    foreach ($line in @($output)) {
        $fields = ([string]$line).TrimEnd("`r") -split "`t", 3
        if ($fields.Count -lt 2 -or $ids -notcontains $fields[0]) { continue }
        $answers[$fields[0]] = @{
            Transcript = if ($fields[1] -eq 'none') { '' } else { $fields[1] }
            Folder = if ($fields.Count -gt 2) { $fields[2] } else { '' }
        }
    }
    return $answers
}

<#
.SYNOPSIS
    Looks up one session in the answers Get-HcRemoteSessionInfo gave for its machine.
.OUTPUTS
    The session's @{ Transcript; Folder }, or $null when its machine wasn't asked, couldn't be, or left it out.
#>
function Get-HcRemoteSessionAnswer {
    param([string]$Session, [string]$Machine, [hashtable]$RemoteSessions)
    if ($null -eq $RemoteSessions -or -not $Machine -or -not $RemoteSessions.ContainsKey($Machine)) { return $null }
    $answers = $RemoteSessions[$Machine]
    if ($null -eq $answers -or -not $answers.ContainsKey($Session)) { return $null }
    return $answers[$Session]
}

<#
.SYNOPSIS
    Decides what the import does with one backed-up pane.

.DESCRIPTION
    A session is resumed only when nothing is running it already and, for a local
    session, its transcript still exists. A local session with no transcript ran Claude
    without anything typed yet (Claude writes a transcript only then), or is old enough
    that Claude deleted it: its pane gets a new Claude session in the same folder
    ('new'), since that is the closest thing to what was there. A running session's
    pane comes back as a shell, with the reason noted.

    A remote session's transcript is on its machine, so the import asks that machine
    (Get-HcRemoteSessionInfo): one with a transcript is resumed ('remote-resume') in
    the folder the machine reports, and one without gets a new Claude session
    ('remote-new'). When the machine couldn't be asked, the session is resumed and the
    note says it wasn't checked. Either way it is started later only if the new
    terminal's shell turns out to be bash, zsh or sh, since the commands sent are POSIX.

.PARAMETER RemoteSessions
    Machine name to that machine's answer from Get-HcRemoteSessionInfo ($null when it
    couldn't be asked). Without it, a remote session is resumed with no note.

.OUTPUTS
    A hashtable with Kind ('resume' | 'new' | 'shell' | 'remote-resume' | 'remote-new' |
    'remote-shell'), Session, Folder (where the shell should be), Name (the pane's
    name, or '') and Note.
#>
function Get-HcPaneAction {
    param(
        [Parameter(Mandatory)]$Pane,
        [string]$Machine,
        [Parameter(Mandatory)][hashtable]$Present,
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [hashtable]$RemoteSessions
    )
    $name = if ($Pane.PSObject.Properties['name']) { [string]$Pane.name } elseif ($Pane -is [System.Collections.IDictionary] -and $Pane.Contains('name')) { [string]$Pane['name'] } else { '' }
    $action = @{ Kind = if ($Machine) { 'remote-shell' } else { 'shell' }; Session = $null; Folder = [string]$Pane.folder; Name = $name; Note = '' }
    $session = [string]$Pane.session
    if (-not $session) { return $action }
    if ($Present.ContainsKey($session)) {
        $action.Note = "session $($session.Substring(0, 8)) already running in $($Present[$session])"
        return $action
    }
    $sessionFolder = if ($Pane.sessionFolder) { [string]$Pane.sessionFolder } else { [string]$Pane.folder }
    if ($Machine) {
        $action.Kind = 'remote-resume'
        $action.Session = $session
        $action.Folder = $sessionFolder
        $info = Get-HcRemoteSessionAnswer -Session $session -Machine $Machine -RemoteSessions $RemoteSessions
        if ($null -eq $RemoteSessions) { return $action }
        if (-not $info) {
            $action.Note = "not checked on $Machine"
            return $action
        }
        if ($info.Folder) { $action.Folder = $info.Folder }
        if (-not $info.Transcript) { $action.Kind = 'remote-new' }
        return $action
    }
    $action.Session = $session
    if (-not (Find-HcClaudeTranscript -SessionId $session -ProjectsRoot $ProjectsRoot)) {
        $action.Kind = 'new'
        $action.Folder = if (Test-Path -LiteralPath $sessionFolder -PathType Container) { $sessionFolder } else { [string]$Pane.folder }
        return $action
    }
    $action.Kind = 'resume'
    # The session's folder may have been deleted since the backup; Claude still finds the
    # session from any folder, so the pane's own folder will do.
    $action.Folder = if (Test-Path -LiteralPath $sessionFolder -PathType Container) { $sessionFolder } else { [string]$Pane.folder }
    return $action
}

<#
.SYNOPSIS
    Lists a backup tab's panes in tree order, each with its place among its siblings.

.DESCRIPTION
    The place is what Get-HcTabRestorePlan needs to put a restored pane back beside a
    neighbor: the container holding the pane (row or column), and its index there.

.OUTPUTS
    One hashtable per pane, in order: Pane (the backed-up pane), Parent (the container
    node, or $null for a tab with one pane) and Slot (its index among Parent's children).
#>
function Get-HcBackupPaneSlots {
    param($Node, $Parent = $null, [int]$Slot = 0)
    if (-not $Node) { return }
    if ($Node.type -eq 'pane') { return @{ Pane = $Node; Parent = $Parent; Slot = $Slot } }
    $children = @($Node.children)
    for ($i = 0; $i -lt $children.Count; $i++) { Get-HcBackupPaneSlots -Node $children[$i] -Parent $Node -Slot $i }
}

<#
.SYNOPSIS
    Works out which panes of a backed-up tab are missing from its open tab, and where each goes back.

.DESCRIPTION
    Each pane of the open tab is matched to at most one backed-up pane, so a restore
    never duplicates a pane that is still there:

    1. A backed-up pane whose session is running claims the open pane that carries it.
       If it runs in another tab, the pane is neither matched here nor restored.
    2. A content pane is one with something to resume: a session that has a
       transcript (for a remote one, unless its machine said it has none). A content
       pane whose session isn't running is restored, with the action from
       Get-HcPaneAction.
    3. A shape pane is one with nothing to resume: a shell, or a session with no
       transcript. Shape panes keep the tab's shape, so they are matched to the open
       panes nobody claimed: first by terminal (the open pane still shows the
       backed-up terminal), then by name (a backed-up name equal to the pane's title),
       then by folder, then the rest in tree order. Only shape panes left without a
       match are restored.

    Panes split in one tab usually start in the same folder, so the terminal is the
    clue that tells them apart. A terminal match also needs the open terminal's
    starting folder to equal the backed-up one (Get-HcPaneStartFolder): the same
    terminal always passes, since its starting folder never changes, even after its
    shell moves, so this only rules out an address given to another terminal. The
    folder rule compares where the shells are now (Get-HcTerminalFolder).

    A restored pane goes beside its nearest backed-up sibling in the same row or
    column that is a single pane and is already matched or restored, preceding
    siblings first: right of it in a row, below it in a column. When that neighbor
    came after it in the backup, Before is set, so the import swaps the two. With no
    such neighbor, it goes right of the tab's last pane, after any restored there
    before it. Herdr records no pane sizes, so those can't be restored.

.PARAMETER BackupTab
    The backed-up tab: name and root.
.PARAMETER OpenTab
    The matching tab from the open layout document: id, name and root, whose blocks
    have an id, an optional title and a terminal.
.PARAMETER Live
    Address to `hc get` record for the live terminals: their folder and session.
.PARAMETER Present
    Session to the address of the live terminal carrying it, from Get-HcPresentSessions.
.PARAMETER Machine
    The Space's machine, or $null for this computer.
.PARAMETER ProjectsRoot
    Claude Code's projects folder, to check that local transcripts still exist.
.PARAMETER RemoteSessions
    Machine name to its answer from Get-HcRemoteSessionInfo; see Get-HcPaneAction.

.OUTPUTS
    A hashtable with:
      Restore - the panes to restore, in backed-up tree order. Each has Action (from
                Get-HcPaneAction), Backup (the backed-up pane), Anchor (@{ Pane = <open
                pane id> } or @{ Restore = <index of an earlier entry> }), Direction
                ('right' | 'down'), Before (bool) and AnchorFolder (the neighbor's
                folder, for the plan's lines).
      Matched - one entry per matched pane: Backup and Open (Id, Title, Terminal, Cwd (the
                folder its terminal started in), Folder (where its shell is now), Session).
      Renames - matched open panes with no name whose backed-up pane has one: Pane (the
                open pane id), Name and Folder. A pane named differently since keeps
                its name.
#>
function Get-HcTabRestorePlan {
    param(
        [Parameter(Mandatory)]$BackupTab,
        [Parameter(Mandatory)]$OpenTab,
        [Parameter(Mandatory)][hashtable]$Live,
        [Parameter(Mandatory)][hashtable]$Present,
        [string]$Machine,
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [hashtable]$RemoteSessions
    )

    $blocks = @(Get-HcOpenTabBlocks -Node $OpenTab.root)
    $open = @(foreach ($block in $blocks) {
        if (-not ($block.content -and $block.content.terminal)) { continue }
        $terminal = [string]$block.content.terminal
        $record = $Live[$terminal]
        $title = if ($block.PSObject.Properties['title']) { [string]$block.title } else { '' }
        @{
            Id = [string]$block.id; Title = $title; Terminal = $terminal
            Cwd = if ($record) { [string]$record.cwd } else { '' }
            Folder = Get-HcTerminalFolder -Record $record
            Session = if ($record -and $record.labels) { [string]$record.labels.'claude.session' } else { '' }
        }
    })
    $slots = @(Get-HcBackupPaneSlots -Node $BackupTab.root)
    # Per backed-up pane (by slot index): the open pane it matched, and whether it is restored.
    $matchedTo = @{}
    $claimed = @{}
    $restoreSlot = @{}
    $shapes = [System.Collections.Generic.List[int]]::new()

    for ($i = 0; $i -lt $slots.Count; $i++) {
        $pane = $slots[$i].Pane
        $session = [string]$pane.session
        if ($session -and $Present.ContainsKey($session)) {
            $carrier = $open | Where-Object { $_.Terminal -eq $Present[$session] -and -not $claimed.ContainsKey($_.Id) } | Select-Object -First 1
            if ($carrier) { $matchedTo[$i] = $carrier; $claimed[$carrier.Id] = $true }
            continue
        }
        # A remote session counts as content unless its machine said it has no transcript.
        $content = if (-not $session) { $false } elseif ($Machine) {
            $answer = Get-HcRemoteSessionAnswer -Session $session -Machine $Machine -RemoteSessions $RemoteSessions
            -not $answer -or [bool]$answer.Transcript
        } else { [bool](Find-HcClaudeTranscript -SessionId $session -ProjectsRoot $ProjectsRoot) }
        if ($content) { $restoreSlot[$i] = $true } else { $shapes.Add($i) }
    }

    # Shape panes: by terminal, then by name, then by folder, then the rest in order.
    $rules = @(
        { param($Pane, $Candidate) $terminal = if ($Pane.PSObject.Properties['terminal']) { [string]$Pane.terminal } else { '' }; $terminal -and $terminal -eq $Candidate.Terminal -and $Candidate.Cwd -and (Test-HcSameFolder (Get-HcPaneStartFolder -Pane $Pane) $Candidate.Cwd) }
        { param($Pane, $Candidate) $name = if ($Pane.PSObject.Properties['name']) { [string]$Pane.name } else { '' }; $name -and $name -ceq $Candidate.Title }
        { param($Pane, $Candidate) $Candidate.Folder -and (Test-HcSameFolder ([string]$Pane.folder) $Candidate.Folder) }
        { param($Pane, $Candidate) $true }
    )
    foreach ($rule in $rules) {
        foreach ($i in $shapes) {
            if ($matchedTo.ContainsKey($i)) { continue }
            $candidate = $open | Where-Object { -not $claimed.ContainsKey($_.Id) -and (& $rule $slots[$i].Pane $_) } | Select-Object -First 1
            if ($candidate) { $matchedTo[$i] = $candidate; $claimed[$candidate.Id] = $true }
        }
    }
    foreach ($i in $shapes) { if (-not $matchedTo.ContainsKey($i)) { $restoreSlot[$i] = $true } }

    $restore = [System.Collections.Generic.List[hashtable]]::new()
    $restoreIndex = @{}
    $lastBlock = if ($blocks.Count -gt 0) { $blocks[-1] } else { $null }
    $lastBlockFolder = if ($lastBlock -and $lastBlock.content -and $lastBlock.content.terminal -and $Live[[string]$lastBlock.content.terminal]) { Get-HcTerminalFolder -Record $Live[[string]$lastBlock.content.terminal] } else { '' }
    $tail = if ($lastBlock) { @{ Anchor = @{ Pane = [string]$lastBlock.id }; Folder = $lastBlockFolder } } else { $null }
    $folderOf = { param([int]$Index) if ($matchedTo.ContainsKey($Index)) { $matchedTo[$Index].Folder } else { $restore[$restoreIndex[$Index]].Action.Folder } }

    for ($i = 0; $i -lt $slots.Count; $i++) {
        if (-not $restoreSlot.ContainsKey($i)) { continue }
        $slot = $slots[$i]
        $entry = @{
            Action = (Get-HcPaneAction -Pane $slot.Pane -Machine $Machine -Present $Present -ProjectsRoot $ProjectsRoot -RemoteSessions $RemoteSessions)
            Backup = $slot.Pane; Anchor = $null; Direction = 'right'; Before = $false; AnchorFolder = ''
        }
        if ($slot.Parent) {
            # Slot indexes of this pane's siblings that are single panes, nearest first.
            $siblingIndex = @{}
            for ($j = 0; $j -lt $slots.Count; $j++) { if ($slots[$j].Parent -eq $slot.Parent) { $siblingIndex[$slots[$j].Slot] = $j } }
            $preceding = @(for ($k = $slot.Slot - 1; $k -ge 0; $k--) { if ($siblingIndex.ContainsKey($k)) { @{ Index = $siblingIndex[$k]; Before = $false } } })
            $following = @(for ($k = $slot.Slot + 1; $k -lt @($slot.Parent.children).Count; $k++) { if ($siblingIndex.ContainsKey($k)) { @{ Index = $siblingIndex[$k]; Before = $true } } })
            foreach ($neighbor in @($preceding + $following)) {
                $n = $neighbor.Index
                if ($matchedTo.ContainsKey($n)) {
                    $entry.Anchor = @{ Pane = $matchedTo[$n].Id }
                } elseif ($restoreIndex.ContainsKey($n)) {
                    $entry.Anchor = @{ Restore = $restoreIndex[$n] }
                } else {
                    continue
                }
                $entry.Direction = if ($slot.Parent.type -eq 'column') { 'down' } else { 'right' }
                $entry.Before = $neighbor.Before
                $entry.AnchorFolder = & $folderOf $n
                break
            }
        }
        $atTail = -not $entry.Anchor -and $tail
        if ($atTail) {
            $entry.Anchor = $tail.Anchor
            $entry.AnchorFolder = $tail.Folder
        }
        $restoreIndex[$i] = $restore.Count
        $restore.Add($entry)
        # A pane placed at the end of the tab is the tab's last pane from now on.
        if ($atTail) { $tail = @{ Anchor = @{ Restore = $restore.Count - 1 }; Folder = $entry.Action.Folder } }
    }

    $matched = @(foreach ($i in ($matchedTo.Keys | Sort-Object)) { @{ Backup = $slots[$i].Pane; Open = $matchedTo[$i] } })
    $renames = @(foreach ($pair in $matched) {
        $name = if ($pair.Backup.PSObject.Properties['name']) { [string]$pair.Backup.name } else { '' }
        if ($name -and -not $pair.Open.Title) { @{ Pane = $pair.Open.Id; Name = $name; Folder = $pair.Open.Folder } }
    })
    return @{ Restore = $restore; Matched = $matched; Renames = $renames }
}

<#
.SYNOPSIS
    Returns the folder a backed-up pane's terminal started in: startFolder, else folder.

.DESCRIPTION
    A backup records where a pane's shell was (folder) and, when that differs, where its
    terminal started (startFolder). A terminal's starting folder never changes, so that
    is what a live terminal is compared with to tell it is the same one. Backups made
    before startFolder existed recorded the starting folder as folder.
#>
function Get-HcPaneStartFolder {
    param([Parameter(Mandatory)]$Pane)
    $start = if ($Pane -is [System.Collections.IDictionary]) { $Pane['startFolder'] } elseif ($Pane.PSObject.Properties['startFolder']) { $Pane.startFolder } else { $null }
    if ($start) { return [string]$start }
    return [string]$Pane.folder
}

<#
.SYNOPSIS
    Matches a backed-up Space's tabs to the tabs of its open Space, each open tab at most once.

.DESCRIPTION
    Most tabs have no name, so position alone can't be trusted: once a tab is closed,
    every tab after it moves up one, and a backed-up tab would be matched to the tab
    that used to follow it. So matching runs in two passes.

    Pass 1 goes through the backed-up tabs in order. Each takes the first open tab, not
    already taken, found by the first rule that finds one:
      1. Terminal - the open tab holds the terminal of one of the tab's panes, and that
         live terminal started in the pane's starting folder (Get-HcPaneStartFolder),
         which rules out an address given to another terminal.
      2. Name - the tab's non-empty name equals the open tab's name.
      3. Running session - the open tab holds a terminal carrying one of the tab's
         sessions.
    With -ById, a rule comes before these: the open tab has the backed-up tab's id,
    which Herdr keeps through a rename. Tabs backed up without ids skip it.
    Pass 2 then gives each unnamed tab still unmatched the open tab at its position,
    if that one has no name and wasn't taken. Position comes last so it can't take a
    tab that a later backed-up tab matches by terminal.

.PARAMETER BackupTabs
    The backed-up Space's tabs, in order.
.PARAMETER OpenTabs
    The open Space's tabs from the layout document, in order.
.PARAMETER Live
    Address to `hc get` record for the live terminals.
.PARAMETER Present
    Session to the address of the live terminal carrying it, from Get-HcPresentSessions.
.PARAMETER ById
    Match by tab id first. Set by an import with -MatchRenamed.

.OUTPUTS
    A hashtable from backed-up tab index to open tab index. A tab with no entry has no
    open tab and is created whole.
#>
function Get-HcOpenTabMatches {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$BackupTabs,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$OpenTabs,
        [Parameter(Mandatory)][hashtable]$Live,
        [Parameter(Mandatory)][hashtable]$Present,
        [switch]$ById
    )

    $openTerminals = @(foreach ($openTab in $OpenTabs) {
        , @(Get-HcOpenTabBlocks -Node $openTab.root | Where-Object { $_.content -and $_.content.terminal } | ForEach-Object { [string]$_.content.terminal })
    })
    $idRule = {
        param($Tab, [int]$Open)
        $tabId = if ($Tab -is [System.Collections.IDictionary]) { [string]$Tab['id'] } elseif ($Tab.PSObject.Properties['id']) { [string]$Tab.id } else { '' }
        return [bool]$tabId -and [string]$OpenTabs[$Open].id -eq $tabId
    }
    $rules = @(if ($ById) { $idRule }) + @(
        {
            param($Tab, [int]$Open)
            foreach ($pane in @(Get-HcBackupPanes -Node $Tab.root)) {
                $terminal = if ($pane -is [System.Collections.IDictionary]) { [string]$pane['terminal'] } elseif ($pane.PSObject.Properties['terminal']) { [string]$pane.terminal } else { '' }
                if (-not $terminal -or $openTerminals[$Open] -notcontains $terminal) { continue }
                $record = $Live[$terminal]
                if ($record -and $record.cwd -and (Test-HcSameFolder (Get-HcPaneStartFolder -Pane $pane) ([string]$record.cwd))) { return $true }
            }
            return $false
        }
        { param($Tab, [int]$Open) [bool]$Tab.name -and [string]$OpenTabs[$Open].name -ceq [string]$Tab.name }
        {
            param($Tab, [int]$Open)
            $running = @(Get-HcBackupPanes -Node $Tab.root | Where-Object { $_.session -and $Present.ContainsKey([string]$_.session) } | ForEach-Object { $Present[[string]$_.session] })
            return @($running | Where-Object { $openTerminals[$Open] -contains $_ }).Count -gt 0
        }
    )

    $targets = @{}
    $taken = @{}
    for ($i = 0; $i -lt $BackupTabs.Count; $i++) {
        foreach ($rule in $rules) {
            for ($j = 0; $j -lt $OpenTabs.Count; $j++) {
                if ($taken.ContainsKey($j) -or -not (& $rule $BackupTabs[$i] $j)) { continue }
                $targets[$i] = $j
                $taken[$j] = $true
                break
            }
            if ($targets.ContainsKey($i)) { break }
        }
    }
    for ($i = 0; $i -lt $BackupTabs.Count; $i++) {
        if ($targets.ContainsKey($i) -or $BackupTabs[$i].name) { continue }
        if ($i -lt $OpenTabs.Count -and -not $taken.ContainsKey($i) -and -not $OpenTabs[$i].name) {
            $targets[$i] = $i
            $taken[$i] = $true
        }
    }
    return $targets
}

<#
.SYNOPSIS
    Finds the open Space that a backed-up Space has become, even after a rename or a change of folder.

.DESCRIPTION
    Matching by name, folder and machine alone takes a renamed Space for a missing
    one, so an import would build a second copy under the old name. This looks only
    at open Spaces on the backed-up Space's machine that aren't claimed yet, and
    tries, in order:
      id        - the open Space has the backed-up Space's id. Herdr keeps a Space's
                  id when it's renamed.
      terminals - for backups without ids: the open Space holds a terminal that a
                  backed-up pane recorded, and that terminal started in the pane's
                  starting folder (the same test Get-HcOpenTabMatches uses for
                  tabs); or it holds the terminal a backed-up session is running in.
      name      - same name, folder and machine, as an import without -MatchRenamed
                  matches.
    Each rule is tried against every open Space before the next, so an id match
    anywhere beats a terminal match elsewhere.

.PARAMETER Space
    The backed-up Space.
.PARAMETER Open
    The current layout document.
.PARAMETER Live
    Address to `hc get` record for the live terminals.
.PARAMETER Present
    Session id to the address of the terminal carrying it, from Get-HcPresentSessions.
.PARAMETER Claimed
    Ids of open Spaces already matched to another backed-up Space; those are passed over.

.OUTPUTS
    @{ OpenSpace; MatchedBy = 'id' | 'terminals' | 'name' }, or $null when nothing matches.
#>
function Find-HcOpenSpace {
    param(
        [Parameter(Mandatory)]$Space,
        [Parameter(Mandatory)]$Open,
        [Parameter(Mandatory)][hashtable]$Live,
        [Parameter(Mandatory)][hashtable]$Present,
        [hashtable]$Claimed = @{}
    )

    $machine = if ($Space.machine) { [string]$Space.machine } else { $null }
    $candidates = @(@($Open.spaces) | Where-Object { $_ -and (Get-HcSpaceMachine -Space $_) -eq $machine -and -not $Claimed.ContainsKey([string]$_.id) })
    if ($candidates.Count -eq 0) { return $null }

    $spaceId = if ($Space -is [System.Collections.IDictionary]) { [string]$Space['id'] } elseif ($Space.PSObject.Properties['id']) { [string]$Space.id } else { '' }
    if ($spaceId) {
        $byId = $candidates | Where-Object { [string]$_.id -eq $spaceId } | Select-Object -First 1
        if ($byId) { return @{ OpenSpace = $byId; MatchedBy = 'id' } }
    }

    $panes = @(foreach ($tab in @($Space.tabs)) { Get-HcBackupPanes -Node $tab.root })
    foreach ($candidate in $candidates) {
        $openTerminals = @(foreach ($tab in @($candidate.tabs)) { Get-HcLayoutTerminals -Node $tab.root })
        foreach ($pane in $panes) {
            $terminal = if ($pane -is [System.Collections.IDictionary]) { [string]$pane['terminal'] } elseif ($pane.PSObject.Properties['terminal']) { [string]$pane.terminal } else { '' }
            if ($terminal -and $openTerminals -contains $terminal) {
                # A terminal address alone could have been given to a new terminal; one
                # that also started where the pane did is the same terminal.
                $record = $Live[$terminal]
                if ($record -and $record.cwd -and (Test-HcSameFolder (Get-HcPaneStartFolder -Pane $pane) ([string]$record.cwd))) {
                    return @{ OpenSpace = $candidate; MatchedBy = 'terminals' }
                }
            }
            $session = [string]$pane.session
            if ($session -and $Present.ContainsKey($session) -and $openTerminals -contains $Present[$session]) {
                return @{ OpenSpace = $candidate; MatchedBy = 'terminals' }
            }
        }
    }

    $byName = $candidates | Where-Object { [string]$_.name -ceq [string]$Space.name -and (Test-HcSameFolder ([string]$_.folder) ([string]$Space.folder)) } | Select-Object -First 1
    if ($byName) { return @{ OpenSpace = $byName; MatchedBy = 'name' } }
    return $null
}

<#
.SYNOPSIS
    Works out what an import would do: which Spaces to create, which open ones to fill in, and which to skip.

.DESCRIPTION
    A session is present when a live terminal carries it (Get-HcPresentSessions), and
    missing otherwise. For each backed-up Space:
      create - no open Space matches, or -All is set: every tab and pane is rebuilt.
               An open Space matches when it has the same name, folder and machine.
               With -MatchRenamed, it matches by id or terminals first
               (Find-HcOpenSpace), so a renamed or moved Space is filled, and each
               open Space is matched only once. Without it, a create whose Space
               Find-HcOpenSpace would have found carries it as Hint, for the preview.
      fill   - an open Space matches and something is missing. A backed-up tab is
               matched to an open tab by its terminals first, then by name, then by
               a running session, and an unnamed one last by position
               (Get-HcOpenTabMatches). A matched tab gets back only
               the panes it lost, matched pane by pane (Get-HcTabRestorePlan), each
               placed beside its old neighbor. A tab with no match is rebuilt whole.
      skip   - an open Space matches and nothing is missing.
      unavailable - the Space is on a machine that can't be reached now, or that
               isn't added to hc any more, so nothing can be made there. Reason says
               which. This holds even with -All.
    A session that's running anywhere is never resumed, even with -All.

.PARAMETER Backup
    The backup, as read from its file.
.PARAMETER Open
    The current layout document.
.PARAMETER Live
    Address to `hc get` record for the live terminals.
.PARAMETER ProjectsRoot
    Claude Code's projects folder, to check that local transcripts still exist.
.PARAMETER All
    Create every Space, open or not.
.PARAMETER Machines
    Machine name to $null when it was read, or the reason it couldn't be, from
    Join-HcLayouts. Without it, every machine is taken as reachable.
.PARAMETER RemoteSessions
    Machine name to its answer from Get-HcRemoteSessionInfo; see Get-HcPaneAction.
.PARAMETER MatchRenamed
    Match open Spaces by id and terminals as well as by name, folder and machine,
    and tabs by id first. Without it, matching is by name, folder and machine only.

.OUTPUTS
    One hashtable per Space: Action, Reason (for unavailable), Space, OpenSpace, MatchedBy
    (id, terminals or name, for an open Space), Hint (an open Space that looks like
    this one renamed, for a create without -MatchRenamed), Present, Missing, Tabs (tabs to
    create, each with Tab and Panes), Fills (each with OpenTab, and Restore, Matched
    and Renames from Get-HcTabRestorePlan) and, for an open Space, Order (every backed-up
    tab in order, each with OpenTab or Create, the Tabs entry that creates it).
#>
function Get-HcClaudeImportPlan {
    param(
        [Parameter(Mandatory)]$Backup,
        [Parameter(Mandatory)]$Open,
        [Parameter(Mandatory)][hashtable]$Live,
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [switch]$All,
        [hashtable]$Machines,
        [hashtable]$RemoteSessions,
        [switch]$MatchRenamed
    )

    $present = Get-HcPresentSessions -Live $Live
    $claimed = @{}
    foreach ($space in @($Backup.spaces)) {
        $machine = if ($space.machine) { [string]$space.machine } else { $null }
        $paneAction = { param($Pane) Get-HcPaneAction -Pane $Pane -Machine $machine -Present $present -ProjectsRoot $ProjectsRoot -RemoteSessions $RemoteSessions }
        $sessions = @(foreach ($tab in @($space.tabs)) { Get-HcBackupPanes -Node $tab.root | Where-Object { $_.session } | ForEach-Object { [string]$_.session } })
        $entry = @{
            Action = 'create'; Reason = $null; Space = $space; OpenSpace = $null; MatchedBy = $null; Hint = $null
            Present = @($sessions | Where-Object { $present.ContainsKey($_) }).Count
            Missing = @($sessions | Where-Object { -not $present.ContainsKey($_) }).Count
            Tabs = [System.Collections.Generic.List[object]]::new()
            Fills = [System.Collections.Generic.List[object]]::new()
        }

        if ($machine -and $null -ne $Machines) {
            if (-not $Machines.ContainsKey($machine)) {
                $entry.Action = 'unavailable'
                $entry.Reason = "$machine isn't added (hc machine ls)"
            } elseif ($null -ne $Machines[$machine]) {
                $entry.Action = 'unavailable'
                $entry.Reason = "$machine can't be reached ($($Machines[$machine]))"
            }
            if ($entry.Action -eq 'unavailable') {
                $entry
                continue
            }
        }

        if (-not $All -and $MatchRenamed) {
            $found = Find-HcOpenSpace -Space $space -Open $Open -Live $Live -Present $present -Claimed $claimed
            if ($found) {
                $entry.OpenSpace = $found.OpenSpace
                $entry.MatchedBy = $found.MatchedBy
                $claimed[[string]$found.OpenSpace.id] = $true
            }
        } elseif (-not $All) {
            $entry.OpenSpace = @($Open.spaces) | Where-Object {
                [string]$_.name -ceq [string]$space.name -and (Test-HcSameFolder ([string]$_.folder) ([string]$space.folder)) -and
                (Get-HcSpaceMachine -Space $_) -eq $machine
            } | Select-Object -First 1
            if ($entry.OpenSpace) {
                $entry.MatchedBy = 'name'
            } else {
                # Only a hint for the preview: without -MatchRenamed the Space is still created.
                $found = Find-HcOpenSpace -Space $space -Open $Open -Live $Live -Present $present
                if ($found -and $found.MatchedBy -ne 'name') { $entry.Hint = $found.OpenSpace }
            }
        }
        if (-not $entry.OpenSpace) {
            foreach ($tab in @($space.tabs)) {
                $entry.Tabs.Add(@{ Tab = $tab; Panes = @(Get-HcBackupPanes -Node $tab.root | ForEach-Object { & $paneAction $_ }) })
            }
            $entry
            continue
        }

        $openTabs = @($entry.OpenSpace.tabs)
        $backupTabs = @($space.tabs)
        $targets = Get-HcOpenTabMatches -BackupTabs $backupTabs -OpenTabs $openTabs -Live $Live -Present $present -ById:$MatchRenamed
        # Every backed-up tab in order, open or about to be created, so created tabs can
        # be moved back to their place among them (Move-HcRestoredTabs).
        $entry.Order = [System.Collections.Generic.List[hashtable]]::new()
        for ($tabIndex = 0; $tabIndex -lt $backupTabs.Count; $tabIndex++) {
            $tab = $backupTabs[$tabIndex]
            $panes = @(Get-HcBackupPanes -Node $tab.root)
            $target = if ($targets.ContainsKey($tabIndex)) { $openTabs[$targets[$tabIndex]] } else { $null }

            if ($target) {
                $tabPlan = Get-HcTabRestorePlan -BackupTab $tab -OpenTab $target -Live $Live -Present $present -Machine $machine -ProjectsRoot $ProjectsRoot -RemoteSessions $RemoteSessions
                if ($tabPlan.Restore.Count -gt 0 -or $tabPlan.Renames.Count -gt 0) {
                    $entry.Fills.Add(@{ OpenTab = $target; Restore = $tabPlan.Restore; Matched = $tabPlan.Matched; Renames = $tabPlan.Renames })
                }
                $entry.Order.Add(@{ OpenTab = $target; Create = $null })
            } else {
                $created = @{ Tab = $tab; Panes = @($panes | ForEach-Object { & $paneAction $_ }) }
                $entry.Tabs.Add($created)
                $entry.Order.Add(@{ OpenTab = $null; Create = $created })
            }
        }
        $entry.Action = if ($entry.Tabs.Count -gt 0 -or $entry.Fills.Count -gt 0) { 'fill' } else { 'skip' }
        $entry
    }
}

<#
.SYNOPSIS
    Describes one pane action in a line of the import plan.
#>
function Format-HcPaneAction {
    param([Parameter(Mandatory)][hashtable]$Action)
    $named = if ($Action.Name) { " '$($Action.Name)'" } else { '' }
    $line = switch ($Action.Kind) {
        'resume' { "resume $($Action.Session.Substring(0, 8))$named in $($Action.Folder)" }
        'new' { "new Claude session$named in $($Action.Folder) (session $($Action.Session.Substring(0, 8)) had no conversation to resume)" }
        'remote-resume' { "resume $($Action.Session.Substring(0, 8))$named in $($Action.Folder) (remote, if its shell is bash, zsh or sh)" }
        'remote-new' { "new Claude session$named in $($Action.Folder) (remote; session $($Action.Session.Substring(0, 8)) had no conversation to resume)" }
        'remote-shell' { "remote shell$named in $($Action.Folder)" }
        default { "shell$named in $($Action.Folder)" }
    }
    if ($Action.Note) { $line += " ($($Action.Note))" }
    return $line
}

<#
.SYNOPSIS
    Describes where a restored pane goes, for its line in the import plan: "right of <folder>".
#>
function Format-HcPanePlacement {
    param([Parameter(Mandatory)][hashtable]$Entry)
    $side = switch ($Entry.Direction) {
        'down' { if ($Entry.Before) { 'above' } else { 'below' } }
        default { if ($Entry.Before) { 'left of' } else { 'right of' } }
    }
    $neighbor = if ($Entry.AnchorFolder) { $Entry.AnchorFolder } else { 'the last pane' }
    return "$side $neighbor"
}

<#
.SYNOPSIS
    Turns an import plan into the lines -WhatIf prints, and the import prints before it acts.
#>
function Format-HcClaudeImportPlan {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan)
    $label = { param($Name) if ($Name) { "'$Name'" } else { '(unnamed)' } }
    # "open", or "open as '<name>' in <folder>" for whichever of the two the open Space
    # no longer shares with the backed-up one, so a renamed or moved match is visible.
    $openAs = {
        param($Space, $OpenSpace)
        $text = 'open'
        if (-not $OpenSpace) { return $text }
        if ([string]$OpenSpace.name -cne [string]$Space.name) { $text += " as $(& $label $OpenSpace.name)" }
        if (-not (Test-HcSameFolder ([string]$OpenSpace.folder) ([string]$Space.folder))) { $text += " in $($OpenSpace.folder)" }
        return $text
    }
    foreach ($entry in $Plan) {
        $space = $entry.Space
        $where = if ($space.machine) { "$($space.folder) on $($space.machine)" } else { $space.folder }
        $total = $entry.Present + $entry.Missing
        $open = & $openAs $space $entry.OpenSpace
        switch ($entry.Action) {
            'create' {
                $state = if ($entry.Present -gt 0) { ", $($entry.Present) of $total sessions running elsewhere" } else { '' }
                $hint = if ($entry.Hint) { " ($(& $openAs $space $entry.Hint)? add -MatchRenamed to fill it instead)" } else { '' }
                "Space $(& $label $space.name) in ${where}: create$state$hint"
            }
            'skip' { "Space $(& $label $space.name) in ${where}: $open, $($entry.Present) of $total sessions running; nothing to do" }
            'unavailable' { "Space $(& $label $space.name) in ${where}: skip: $($entry.Reason)" }
            'fill' {
                $fillPanes = @($entry.Fills | ForEach-Object { $_.Restore } | ForEach-Object { $_.Action })
                $resumes = @($fillPanes | Where-Object { $_.Kind -like '*resume' }).Count
                $news = @($fillPanes | Where-Object { $_.Kind -in 'new', 'remote-new' }).Count
                $newText = if ($news -gt 0) { ", start $news new session(s)" } else { '' }
                $renames = @($entry.Fills | ForEach-Object { $_.Renames }).Count
                $renameText = if ($renames -gt 0) { ", name $renames pane(s)" } else { '' }
                "Space $(& $label $space.name) in ${where}: $open, $($entry.Present) of $total sessions running; add $($entry.Tabs.Count) tab(s), resume $resumes session(s)$newText$renameText in open tabs"
            }
        }
        foreach ($tab in $entry.Tabs) {
            "  tab $(& $label $tab.Tab.name): create"
            foreach ($pane in $tab.Panes) { "    $(Format-HcPaneAction -Action $pane)" }
        }
        foreach ($fill in $entry.Fills) {
            "  open tab $(& $label $fill.OpenTab.name):"
            foreach ($pane in $fill.Restore) { "    add $(Format-HcPaneAction -Action $pane.Action), $(Format-HcPanePlacement -Entry $pane)" }
            foreach ($rename in $fill.Renames) { "    name the pane in $($rename.Folder) '$($rename.Name)'" }
        }
    }
}

<#
.SYNOPSIS
    Reads a backup file and checks that this script understands it.
#>
function Read-HcClaudeBackup {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "no backup file at '$Path'" }
    try {
        $backup = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    } catch {
        throw "'$Path' isn't valid JSON: $($_.Exception.Message)"
    }
    if (-not $backup -or $backup.format -ne $script:BackupFormat) { throw "'$Path' isn't an hc-claude-backup file" }
    if ($backup.version -ne $script:BackupVersion) { throw "'$Path' is backup version $($backup.version); this script reads version $script:BackupVersion" }
    return $backup
}

<#
.SYNOPSIS
    Reads `hc get` for every live terminal, and every terminal the open layout shows.

.DESCRIPTION
    `hc ls` lists this computer's live terminals, including ones without a pane; the
    layout adds remote terminals shown in the window. Their labels say which sessions
    are running (Get-HcPresentSessions).
#>
function Get-HcLiveTerminals {
    param([Parameter(Mandatory)]$Open)
    $addresses = [System.Collections.Generic.List[string]]::new()
    $listed = & $script:InvokeHc @('ls', '--json') 2>$null
    if ($LASTEXITCODE -eq 0 -and $listed) {
        foreach ($terminal in @((($listed -join "`n") | ConvertFrom-Json).terminals)) {
            if ($terminal.state -eq 'live') { $addresses.Add([string]$terminal.address) }
        }
    }
    foreach ($space in @($Open.spaces)) {
        foreach ($tab in @($space.tabs)) {
            foreach ($address in Get-HcLayoutTerminals -Node $tab.root) { if (-not $addresses.Contains($address)) { $addresses.Add($address) } }
        }
    }
    $live = @{}
    foreach ($address in $addresses) {
        $json = & $script:InvokeHc @('get', $address, '--json') 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { continue }
        $record = ($json -join "`n") | ConvertFrom-Json
        if ($record.state -eq 'live') { $live[$address] = $record }
    }
    return $live
}

<#
.SYNOPSIS
    Runs a herdr-app command and returns its JSON answer, or throws with its error.
#>
function Invoke-HcHerdrAppCommand {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & $script:InvokeHerdrApp $Arguments 2>&1
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    $answer = $null
    try { $answer = $text | ConvertFrom-Json -ErrorAction Stop } catch { }
    if ($LASTEXITCODE -ne 0 -or -not $answer -or $answer.error) {
        $message = if ($answer -and $answer.error) { $answer.error } else { $text.Trim() }
        throw "herdr-app $($Arguments[0..1] -join ' ') failed: $message"
    }
    return $answer
}

<#
.SYNOPSIS
    Finds the pane that shows a terminal, from `herdr-app ls`.
.DESCRIPTION
    space.new and tab.new return the new terminal but not its pane, which pane.split needs.
#>
function Get-HcPaneForTerminal {
    param([Parameter(Mandatory)][string]$Terminal)
    $listing = Invoke-HcHerdrAppCommand -Arguments @('ls')
    foreach ($space in @($listing.spaces)) {
        foreach ($tab in @($space.tabs)) {
            foreach ($entry in @($tab.terminals)) { if ($entry.terminal -eq $Terminal) { return [string]$entry.pane } }
        }
    }
    throw "herdr-app ls shows no pane for terminal $Terminal"
}

<#
.SYNOPSIS
    Splits a pane and returns the new pane and terminal.
#>
function New-HcSplitPane {
    param([Parameter(Mandatory)][string]$Pane, [Parameter(Mandatory)][string]$Direction)
    $answer = Invoke-HcHerdrAppCommand -Arguments @('do', 'pane.split', '--direction', $Direction, '--pane', $Pane)
    return @{ Pane = [string]$answer.pane; Terminal = [string]$answer.terminal }
}

<#
.SYNOPSIS
    Rebuilds a backed-up tab tree inside an existing pane, splitting it as the tree says.

.DESCRIPTION
    The node takes the given pane. For a container, each later child gets its pane by
    splitting the previous child's pane before any child is subdivided, so siblings
    stay siblings: a row splits right and a column splits down. An unknown container
    type splits right, with a warning. Herdr decides the sizes.

.OUTPUTS
    One hashtable per backed-up pane, in order: Pane, Terminal and Backup (the backed-up pane).
#>
function New-HcTabPanes {
    param(
        [Parameter(Mandatory)]$Node,
        [Parameter(Mandatory)][string]$Pane,
        [Parameter(Mandatory)][string]$Terminal
    )
    if ($Node.type -eq 'pane') { return @{ Pane = $Pane; Terminal = $Terminal; Backup = $Node } }

    $direction = switch ($Node.type) { 'row' { 'right' } 'column' { 'down' } default { 'right' } }
    if ($Node.type -notin 'row', 'column') { Write-Host "hc-claude-backup: unknown layout type '$($Node.type)'; splitting right" }
    $children = @($Node.children)
    $slots = [System.Collections.Generic.List[hashtable]]::new()
    $slots.Add(@{ Pane = $Pane; Terminal = $Terminal })
    for ($i = 1; $i -lt $children.Count; $i++) {
        $slots.Add((New-HcSplitPane -Pane $slots[$i - 1].Pane -Direction $direction))
    }
    for ($i = 0; $i -lt $children.Count; $i++) {
        New-HcTabPanes -Node $children[$i] -Pane $slots[$i].Pane -Terminal $slots[$i].Terminal
    }
}

<#
.SYNOPSIS
    Gives a pane its backed-up name with pane.rename.
.OUTPUTS
    $null when it worked, otherwise a line for the summary. A failed rename never stops the import.
#>
function Set-HcPaneName {
    param([Parameter(Mandatory)][string]$Pane, [string]$Name)
    # pane.rename with no name asks the person for one, so it's never sent without one.
    if (-not $Name) { return $null }
    try {
        $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'pane.rename', '--pane', $Pane, '--name', $Name)
        return $null
    } catch {
        return "couldn't name pane $Pane '$Name': $($_.Exception.Message)"
    }
}

<#
.SYNOPSIS
    Creates the panes an open tab lost, each beside the neighbor Get-HcTabRestorePlan chose.

.DESCRIPTION
    Each pane is split from its anchor: an open pane, or a pane created earlier in this
    list. Splitting always puts the new pane right of or below its anchor, so when the
    plan says the pane belongs before its neighbor, the two are swapped. A failed swap
    is reported and the import carries on, since the pane exists either way.

.PARAMETER Restore
    The Restore list from Get-HcTabRestorePlan.

.OUTPUTS
    A hashtable with Panes (one per created pane, in order: Pane, Terminal, Entry) and
    Problems (lines for the summary).
#>
function New-HcRestoredPanes {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Restore)
    $created = [System.Collections.Generic.List[hashtable]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Restore) {
        $anchor = if ($entry.Anchor -and $entry.Anchor.ContainsKey('Restore')) { $created[$entry.Anchor.Restore].Pane } elseif ($entry.Anchor) { [string]$entry.Anchor.Pane } else { $null }
        if (-not $anchor) {
            $problems.Add("couldn't place $(Format-HcPaneAction -Action $entry.Action): the tab has no pane to split")
            continue
        }
        $split = New-HcSplitPane -Pane $anchor -Direction $entry.Direction
        if ($entry.Before) {
            try {
                $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'pane.swap', '--pane', $split.Pane, '--target', $anchor)
            } catch {
                $problems.Add("couldn't move the new pane $($split.Pane) before its neighbor: $($_.Exception.Message)")
            }
        }
        $created.Add(@{ Pane = $split.Pane; Terminal = $split.Terminal; Entry = $entry })
    }
    return @{ Panes = $created; Problems = $problems }
}

<#
.SYNOPSIS
    Moves the tabs an import created in an open Space back to their place among its tabs.

.DESCRIPTION
    tab.new always adds a tab last. Each created tab goes right after the nearest
    backed-up tab before it that is in the Space (open, or created just before), or
    first when there is none. Positions are counted in the Space as it is, so open tabs
    that aren't in the backup keep their place. A created tab's id is found with
    `herdr-app ls`, by the tab holding its first terminal, unless tab.new gave it.

.PARAMETER SpaceId
    The open Space's id.
.PARAMETER Order
    The plan entry's Order: every backed-up tab in order, each with OpenTab or Create
    (the Tabs entry, which the import gave a Terminal and maybe a TabId).

.OUTPUTS
    One line per problem, for the summary. A tab that can't be moved stays last.
#>
function Move-HcRestoredTabs {
    param(
        [Parameter(Mandatory)][string]$SpaceId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Order
    )
    $listing = Invoke-HcHerdrAppCommand -Arguments @('ls')
    $space = @($listing.spaces) | Where-Object { [string]$_.id -eq $SpaceId } | Select-Object -First 1
    if (-not $space) { return "couldn't find the Space to put its tabs in order" }
    $current = [System.Collections.Generic.List[string]]::new()
    foreach ($tab in @($space.tabs)) { $current.Add([string]$tab.id) }

    $idOf = {
        param($Item)
        if ($Item.OpenTab) { return [string]$Item.OpenTab.id }
        if ($Item.Create.TabId) { return [string]$Item.Create.TabId }
        $holder = @($space.tabs) | Where-Object { @($_.terminals | ForEach-Object { [string]$_.terminal }) -contains [string]$Item.Create.Terminal } | Select-Object -First 1
        if ($holder) { return [string]$holder.id }
        return $null
    }
    $ids = @(foreach ($item in $Order) { & $idOf $item })

    for ($i = 0; $i -lt $Order.Count; $i++) {
        if (-not $Order[$i].Create) { continue }
        $id = $ids[$i]
        if (-not $id -or -not $current.Contains($id)) {
            "couldn't find restored tab $(if ($Order[$i].Create.Tab.name) { "'$($Order[$i].Create.Tab.name)'" } else { $i + 1 }) to move it; it stays last"
            continue
        }
        $previous = $null
        for ($j = $i - 1; $j -ge 0; $j--) { if ($ids[$j] -and $current.Contains($ids[$j])) { $previous = $ids[$j]; break } }
        $from = $current.IndexOf($id)
        [void]$current.Remove($id)
        $index = if ($previous) { $current.IndexOf($previous) + 1 } else { 0 }
        $current.Insert($index, $id)
        if ($index -eq $from) { continue }
        try {
            $null = Invoke-HcHerdrAppCommand -Arguments @('do', 'tab.move', '--id', $id, '--index', [string]($index + 1))
        } catch {
            # Keep the local order true to the window: the tab stayed where it was.
            [void]$current.Remove($id)
            $current.Insert($from, $id)
            "couldn't move restored tab $id to position $($index + 1): $($_.Exception.Message)"
        }
    }
}

<#
.SYNOPSIS
    Waits until a new terminal's shell has drawn its prompt, so the text sent next isn't lost.

.DESCRIPTION
    `hc wait --output` only sees output printed after it starts, which can miss a
    prompt that's already there, so the screen is polled instead: ready means it shows
    something and hasn't changed for half a second. After the timeout it carries on;
    a shell still starting keeps typed text in its input buffer anyway.
#>
function Wait-HcShellReady {
    param([Parameter(Mandatory)][string]$Terminal, [int]$Seconds = 15)
    $deadline = (Get-Date).AddSeconds($Seconds)
    $last = $null
    while ((Get-Date) -lt $deadline) {
        $screen = ((& $script:InvokeHc @('read', $Terminal, '--lines', '20') 2>$null) -join "`n").Trim()
        if ($screen -and $screen -eq $last) { return }
        $last = $screen
        Start-Sleep -Milliseconds 500
    }
}

<#
.SYNOPSIS
    Quotes text for a single-quoted string in PowerShell or a POSIX shell.
#>
function ConvertTo-HcQuoted {
    param([string]$Text, [switch]$Posix)
    if ($Posix) { return "'" + ($Text -replace "'", "'\''") + "'" }
    return "'" + ($Text -replace "'", "''") + "'"
}

<#
.SYNOPSIS
    Puts a new pane's shell in its folder and, for a session, resumes it there, or starts a new one ('new', 'remote-new').

.DESCRIPTION
    The command is typed into the pane's own shell with `hc send` rather than given to
    herdr-app as the pane's program. herdr-app runs a program inside the pane's shell,
    so a shell given there would be nested, and the hook ignores a Claude started in a
    nested shell; typed into the pane's shell, Claude is recorded as usual.
    A remote pane gets POSIX commands, and only when its shell is bash, zsh or sh.

.OUTPUTS
    A short description of what happened, for the summary.
#>
function Initialize-HcPane {
    param(
        [Parameter(Mandatory)][string]$Terminal,
        [Parameter(Mandatory)][hashtable]$Action,
        [Parameter(Mandatory)][string]$ClaudeCommand
    )
    Wait-HcShellReady -Terminal $Terminal
    $remote = $Action.Kind -like 'remote-*'
    if ($remote) {
        $json = & $script:InvokeHc @('get', $Terminal, '--json') 2>$null
        $argv0 = if ($json) { [string]@((($json -join "`n") | ConvertFrom-Json).argv)[0] } else { '' }
        $shell = [IO.Path]::GetFileNameWithoutExtension($argv0)
        if ($shell -notin 'bash', 'zsh', 'sh') { return "layout only: remote shell '$shell' isn't bash, zsh or sh" }
        $command = 'cd ' + (ConvertTo-HcQuoted $Action.Folder -Posix)
        if ($Action.Kind -eq 'remote-resume') { $command += " && $ClaudeCommand --resume $($Action.Session)" }
        if ($Action.Kind -eq 'remote-new') { $command += " && $ClaudeCommand" }
    } else {
        $command = 'Set-Location -LiteralPath ' + (ConvertTo-HcQuoted $Action.Folder)
        if ($Action.Kind -eq 'resume') { $command += "; $ClaudeCommand --resume $($Action.Session)" }
        if ($Action.Kind -eq 'new') { $command += "; $ClaudeCommand" }
    }
    & $script:InvokeHc @('send', $Terminal, $command) 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { return "couldn't send to ${Terminal}" }
    if ($Action.Kind -in 'new', 'remote-new') { return "new Claude session in $($Action.Folder) (session $($Action.Session.Substring(0, 8)) had no conversation to resume)" }
    if ($Action.Session) { return "resumed $($Action.Session.Substring(0, 8)) in $($Action.Folder)" }
    return "shell in $($Action.Folder)"
}

<#
.SYNOPSIS
    Asks each reachable machine about the backed-up sessions on it that aren't running.

.DESCRIPTION
    One Get-HcRemoteSessionInfo call per machine, with every such session at once.
    Unreachable machines are left out, since their Spaces are skipped anyway.

.OUTPUTS
    Machine name to its answer ($null when it couldn't be asked), for Get-HcClaudeImportPlan.
#>
function Get-HcBackupRemoteSessions {
    param(
        [Parameter(Mandatory)]$Backup,
        [Parameter(Mandatory)][hashtable]$Machines,
        [Parameter(Mandatory)][hashtable]$Present
    )
    $byMachine = [ordered]@{}
    foreach ($space in @($Backup.spaces)) {
        $machine = if ($space.machine) { [string]$space.machine } else { $null }
        if (-not $machine -or -not $Machines.ContainsKey($machine) -or $null -ne $Machines[$machine]) { continue }
        if (-not $byMachine.Contains($machine)) { $byMachine[$machine] = [System.Collections.Generic.List[string]]::new() }
        foreach ($tab in @($space.tabs)) {
            foreach ($pane in @(Get-HcBackupPanes -Node $tab.root)) {
                $session = [string]$pane.session
                if ($session -and -not $Present.ContainsKey($session) -and -not $byMachine[$machine].Contains($session)) { $byMachine[$machine].Add($session) }
            }
        }
    }
    $answers = @{}
    foreach ($machine in $byMachine.Keys) {
        if ($byMachine[$machine].Count -eq 0) { continue }
        $answers[$machine] = Get-HcRemoteSessionInfo -Machine $machine -SessionIds $byMachine[$machine].ToArray()
    }
    return $answers
}

<#
.SYNOPSIS
    Restores what's missing from a backup into the Herdr window.

.DESCRIPTION
    Prints the plan from Get-HcClaudeImportPlan, then, unless -WhatIf is set, carries it
    out: creates Spaces and tabs with herdr-app (without moving the view), splits panes
    (in an open tab, beside each lost pane's old neighbor; see New-HcRestoredPanes),
    and types each pane's folder change and resume command into its shell. Just before
    a Space's panes are started, the running sessions are read again, so a session the
    automatic resume started meanwhile is left alone.

.PARAMETER Path
    The backup file.
.PARAMETER All
    Create every Space, open or not.
.PARAMETER MatchRenamed
    Match renamed and moved Spaces and tabs too; see Get-HcClaudeImportPlan.
.PARAMETER WhatIf
    Print the plan and change nothing.
.PARAMETER ClaudeCommand
    The command that resumes a session. Tests pass a stand-in.
.PARAMETER ProjectsRoot
    Claude Code's projects folder. Default: under CLAUDE_CONFIG_DIR, else ~/.claude.

.OUTPUTS
    A hashtable with the Plan and Lines: the plan lines, then a summary line per change.
#>
function Import-HcClaudeBackup {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$All,
        [switch]$MatchRenamed,
        [switch]$WhatIf,
        [string]$ClaudeCommand = 'claude',
        [string]$ProjectsRoot
    )
    if (-not $ProjectsRoot) {
        $configDir = if ([string]::IsNullOrEmpty($env:CLAUDE_CONFIG_DIR)) { Join-Path $HOME '.claude' } else { $env:CLAUDE_CONFIG_DIR }
        $ProjectsRoot = Join-Path $configDir 'projects'
    }
    $backup = Read-HcClaudeBackup -Path $Path
    if (-not $WhatIf) {
        & $script:InvokeHerdrApp @('status') *> $null
        if ($LASTEXITCODE -ne 0) { throw 'Open Herdr, then run the import again.' }
    }

    # The open layout includes every reachable machine's Spaces, so an open remote Space
    # is filled rather than created a second time.
    $joined = Join-HcLayouts -Sources @(Get-HcAllLayouts)
    $open = $joined.Layout
    $live = Get-HcLiveTerminals -Open $open
    $remoteSessions = Get-HcBackupRemoteSessions -Backup $backup -Machines $joined.Machines -Present (Get-HcPresentSessions -Live $live)
    $plan = @(Get-HcClaudeImportPlan -Backup $backup -Open $open -Live $live -ProjectsRoot $ProjectsRoot -All:$All -MatchRenamed:$MatchRenamed -Machines $joined.Machines -RemoteSessions $remoteSessions)
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in Format-HcClaudeImportPlan -Plan $plan) { $lines.Add($line) }
    if ($WhatIf) { return @{ Plan = $plan; Lines = $lines } }

    foreach ($entry in $plan) {
        if ($entry.Action -in 'skip', 'unavailable') { continue }
        $space = $entry.Space
        $machine = if ($space.machine) { [string]$space.machine } else { $null }
        $panes = [System.Collections.Generic.List[hashtable]]::new()
        $tabs = @($entry.Tabs)

        if ($entry.Action -eq 'create') {
            $spaceArgs = @('do', 'space.new', '--folder', [string]$space.folder, '--focus', 'false')
            if ($space.name) { $spaceArgs += @('--name', [string]$space.name) }
            if ($tabs.Count -gt 0 -and $tabs[0].Tab.name) { $spaceArgs += @('--tab', [string]$tabs[0].Tab.name) }
            if ($machine) { $spaceArgs += @('--machine', $machine) }
            $created = Invoke-HcHerdrAppCommand -Arguments $spaceArgs
            $spaceId = [string]$created.space
            $first = @{ Terminal = [string]$created.terminal }
            $lines.Add("created Space $(if ($space.name) { "'$($space.name)'" } else { '(unnamed)' })")
        } else {
            $spaceId = [string]$entry.OpenSpace.id
            $first = $null
        }

        foreach ($tab in $tabs) {
            if ($first) {
                $terminal = $first.Terminal
                $first = $null
            } else {
                $tabArgs = @('do', 'tab.new', '--space', $spaceId, '--folder', [string]$space.folder, '--focus', 'false')
                if ($tab.Tab.name) { $tabArgs += @('--name', [string]$tab.Tab.name) }
                $answer = Invoke-HcHerdrAppCommand -Arguments $tabArgs
                $terminal = [string]$answer.terminal
                if ($answer.PSObject.Properties['tab']) { $tab.TabId = [string]$answer.tab }
            }
            $tab.Terminal = $terminal
            $built = @(New-HcTabPanes -Node $tab.Tab.root -Pane (Get-HcPaneForTerminal -Terminal $terminal) -Terminal $terminal)
            for ($i = 0; $i -lt $built.Count; $i++) {
                $problem = Set-HcPaneName -Pane $built[$i].Pane -Name $tab.Panes[$i].Name
                if ($problem) { $lines.Add("  $problem") }
                $panes.Add(@{ Terminal = $built[$i].Terminal; Action = $tab.Panes[$i] })
            }
        }
        # tab.new adds a tab last; in an open Space, move each back to its place.
        if ($entry.Action -eq 'fill' -and $tabs.Count -gt 0) {
            try {
                foreach ($problem in Move-HcRestoredTabs -SpaceId $spaceId -Order @($entry.Order)) { $lines.Add("  $problem") }
            } catch {
                $lines.Add("  couldn't put the restored tabs back in their place: $($_.Exception.Message)")
            }
        }
        foreach ($fill in $entry.Fills) {
            $placed = New-HcRestoredPanes -Restore @($fill.Restore)
            foreach ($problem in $placed.Problems) { $lines.Add("  $problem") }
            foreach ($pane in $placed.Panes) {
                $problem = Set-HcPaneName -Pane $pane.Pane -Name $pane.Entry.Action.Name
                if ($problem) { $lines.Add("  $problem") }
                $panes.Add(@{ Terminal = $pane.Terminal; Action = $pane.Entry.Action })
            }
            foreach ($rename in $fill.Renames) {
                $problem = Set-HcPaneName -Pane $rename.Pane -Name $rename.Name
                $lines.Add($(if ($problem) { "  $problem" } else { "  named the pane in $($rename.Folder) '$($rename.Name)'" }))
            }
        }

        # Read the running sessions again just before starting any, so one the automatic
        # resume started while this Space was being built isn't started twice.
        $present = Get-HcPresentSessions -Live (Get-HcLiveTerminals -Open (Join-HcLayouts -Sources @(Get-HcAllLayouts)).Layout)
        foreach ($pane in $panes) {
            $action = $pane.Action
            if ($action.Session -and $present.ContainsKey($action.Session)) {
                $action = $action.Clone()
                $action.Note = "session $($action.Session.Substring(0, 8)) started meanwhile in $($present[$action.Session])"
                $action.Kind = if ($machine) { 'remote-shell' } else { 'shell' }
                $action.Session = $null
            }
            $outcome = Initialize-HcPane -Terminal $pane.Terminal -Action $action -ClaudeCommand $ClaudeCommand
            if ($action.Note) { $outcome += " ($($action.Note))" }
            $lines.Add("  $($pane.Terminal): $outcome")
        }
    }
    return @{ Plan = $plan; Lines = $lines }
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
.DESCRIPTION
    An automatic snapshot was started by Start-HcAutoSnapshot (hc-claude-snapshot.ps1),
    which claimed .snapshot.lock in the backups folder so nothing else starts one at
    the same time. The lock is removed here however the snapshot ends.
#>
function Invoke-HcClaudeBackupExport {
    param([string]$Path, [switch]$Auto)
    if ($Auto) {
        try {
            $result = Export-HcClaudeBackup -Auto
            foreach ($warning in $result.Warnings) { Write-HcBackupLog $warning }
            if ($result.Status -eq 'written') { Write-HcBackupLog "snapshot written: $(Split-Path -Leaf $result.Path)" }
        } catch {
            Write-HcBackupLog "snapshot failed: $($_.Exception.Message)"
        } finally {
            Remove-Item -LiteralPath (Join-Path $script:BackupDir '.snapshot.lock') -Force -ErrorAction SilentlyContinue
        }
        return
    }
    try {
        $result = Export-HcClaudeBackup -Path $Path
    } catch {
        Write-Host "hc-claude-backup: export failed: $($_.Exception.Message)"
        exit 1
    }
    foreach ($warning in $result.Warnings) { Write-Host "hc-claude-backup: $warning" }
    $counts = $result.Counts
    Write-Host "Backed up $($counts.Spaces) Spaces, $($counts.Panes) panes and $($counts.Sessions) Claude sessions to $($result.Path)"
}

<#
.SYNOPSIS
    Runs -Import from the command line: prints the plan, then what was done.
#>
function Invoke-HcClaudeBackupImport {
    param([Parameter(Mandatory)][string]$Path, [switch]$All, [switch]$MatchRenamed, [switch]$WhatIf, [string]$ClaudeCommand = 'claude')
    try {
        $result = Import-HcClaudeBackup -Path $Path -All:$All -MatchRenamed:$MatchRenamed -WhatIf:$WhatIf -ClaudeCommand $ClaudeCommand
    } catch {
        Write-Host "hc-claude-backup: import failed: $($_.Exception.Message)"
        exit 1
    }
    $result.Lines | ForEach-Object { Write-Host $_ }
    if ($WhatIf) { Write-Host 'Nothing was changed (-WhatIf).' }
}

if ($Export -and $Import) {
    Write-Host 'hc-claude-backup: use -Export or -Import, not both.'
    exit 1
}
if ($MatchRenamed -and -not $Import) {
    Write-Host 'hc-claude-backup: -MatchRenamed works only with -Import.'
    exit 1
}
if ($Export) {
    Invoke-HcClaudeBackupExport -Path $Path -Auto:$Auto
} elseif ($Import) {
    Invoke-HcClaudeBackupImport -Path $Import -All:$All -MatchRenamed:$MatchRenamed -WhatIf:$WhatIf -ClaudeCommand $ClaudeCommand
}
