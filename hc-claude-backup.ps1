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
