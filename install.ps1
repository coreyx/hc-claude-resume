<#
.SYNOPSIS
    Installs hc-claude-resume: the Claude Code hook, the PowerShell profile step and the backup script.

.DESCRIPTION
    - Copies hc-claude-session.ps1, hc-claude-resume.ps1, hc-claude-backup.ps1 and
      hc-claude-snapshot.ps1 to the install folder.
    - Backs up Claude Code's settings.json, then adds a SessionStart and a SessionEnd
      hook that run the installed hc-claude-session.ps1.
    - Adds a marked block to the PowerShell profile that dot-sources the installed
      hc-claude-resume.ps1 when it exists.
    - Writes the settings to config.json in the install folder: the resume mode, the
      backup snapshot settings and the skip variables.

    Safe to run again: it replaces its own hook entries and profile block instead
    of adding second copies, so re-running also updates an older install. config.json
    is updated, not overwritten: only the settings whose flags are given change, so a
    rerun without flags keeps every setting as it is.

.PARAMETER SettingsPath
    Claude Code's user settings file. Defaults to ~/.claude/settings.json.
.PARAMETER ProfilePath
    The PowerShell profile to edit. Defaults to $PROFILE.CurrentUserAllHosts, which
    every pwsh host loads.
.PARAMETER InstallDir
    Where the scripts are copied. Defaults to ~/.claude/hooks/hc-claude-resume.
.PARAMETER Mode
    What a recovered pane does with its recorded Claude session:
      off - nothing; the pane is a plain shell, as Herdr leaves it.
      ask - asks [Y/n] in the pane before resuming. The default.
      all - resumes straight away.
    When omitted, a fresh install gets 'ask' and a rerun keeps the current mode.
.PARAMETER SnapshotMinutes
    How often the hook takes an automatic backup snapshot, at most: 0 to 1440 minutes,
    0 turns automatic snapshots off. Default 5.
.PARAMETER KeepSnapshots
    How many of the newest automatic snapshots are kept: 1 to 1000. Default 10.
.PARAMETER KeepDailySnapshots
    For how many days the last snapshot of each day is also kept: 0 to 365. Default 7.
.PARAMETER SkipVariables
    Environment variables that mark a Claude the hook leaves alone, such as an agent
    orchestrator's agents: when any of them is set and not empty, the hook does
    nothing. Default BORG_AGENT. Names may be given as a list or comma-separated, and
    must be plain variable names (letters, digits and _, not starting with a digit).
    The list given replaces the current one; '' turns the skip off.
.PARAMETER Uninstall
    Removes the hooks, the profile block and the installed scripts, with config.json,
    instead. Backups in ~/.hc-claude-resume/ are left where they are.

.EXAMPLE
    pwsh -NoProfile -File install.ps1
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -Mode all
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -SnapshotMinutes 15 -KeepDailySnapshots 30
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -SkipVariables BORG_AGENT,MY_AGENT_ID
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$SettingsPath = (Join-Path $HOME '.claude/settings.json'),
    [string]$ProfilePath = $PROFILE.CurrentUserAllHosts,
    [string]$InstallDir = (Join-Path $HOME '.claude/hooks/hc-claude-resume'),
    [ValidateSet('off', 'ask', 'all')][string]$Mode,
    [ValidateRange(0, 1440)][int]$SnapshotMinutes,
    [ValidateRange(1, 1000)][int]$KeepSnapshots,
    [ValidateRange(0, 365)][int]$KeepDailySnapshots,
    [AllowEmptyString()][AllowEmptyCollection()][string[]]$SkipVariables,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$script:SettingFlags = @('Mode', 'SnapshotMinutes', 'KeepSnapshots', 'KeepDailySnapshots', 'SkipVariables')
# Kept here because $PSBoundParameters inside a function holds only that function's parameters.
$script:GivenFlags = @($script:SettingFlags | Where-Object { $PSBoundParameters.ContainsKey($_) })
if ($Uninstall -and $script:GivenFlags.Count -gt 0) {
    throw 'Settings flags and -Uninstall cannot be used together.'
}
# The hook command may hold these names (see Add-HcHookEntries), so only plain ones are allowed.
$script:VariableNamePattern = '^[A-Za-z_][A-Za-z0-9_]*$'
# pwsh -File passes "A,B" as one string, so commas split names as well as list items do.
$script:SkipVariableList = @(@($SkipVariables) -split '[,\s]+' | Where-Object { $_ })
$badNames = @($script:SkipVariableList | Where-Object { $_ -notmatch $script:VariableNamePattern })
if ($badNames.Count -gt 0) {
    throw "-SkipVariables takes plain variable names (letters, digits and _, not starting with a digit), not: $($badNames -join ', ')"
}

# Identifies this tool's hook commands in settings.json. The hook script's file name
# is used rather than the folder, so entries are found whatever -InstallDir was.
$script:Marker = 'hc-claude-session.ps1'
$script:ProfileBegin = '# >>> hc-claude-resume >>>'
$script:ProfileEnd = '# <<< hc-claude-resume <<<'
$script:HookEvents = @('SessionStart', 'SessionEnd')
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Scripts = @('hc-claude-session.ps1', 'hc-claude-resume.ps1', 'hc-claude-backup.ps1', 'hc-claude-snapshot.ps1')
# config.json's keys, with their defaults and allowed ranges. The resume and backup
# scripts apply the same defaults and ranges when they read the file.
$script:ConfigDefaults = [ordered]@{ mode = 'ask'; snapshotMinutes = 5; keepSnapshots = 10; keepDailySnapshots = 7; skipVariables = @('BORG_AGENT') }
$script:ConfigRanges = @{ snapshotMinutes = @(0, 1440); keepSnapshots = @(1, 1000); keepDailySnapshots = @(0, 365) }

<#
.SYNOPSIS
    Reads settings.json as an ordered hashtable, or returns an empty one when the file does not exist.
.DESCRIPTION
    -DateKind String keeps date-looking strings as written; without it a round trip
    would rewrite them in another format.
#>
function Read-Settings {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [ordered]@{} }
    $text = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return [ordered]@{} }
    return $text | ConvertFrom-Json -AsHashtable -DateKind String
}

<#
.SYNOPSIS
    Writes the settings hashtable back as UTF-8 JSON without a byte-order mark.
#>
function Write-Settings {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Settings
    )
    $json = $Settings | ConvertTo-Json -Depth 100
    [IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, $script:Utf8NoBom)
}

<#
.SYNOPSIS
    Copies settings.json to settings.json.bak-<yyyyMMddHHmmss> beside it, when it exists.
.OUTPUTS
    The backup's path, or $null when there was nothing to back up.
#>
function Backup-Settings {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $backup = '{0}.bak-{1}' -f $Path, (Get-Date -Format 'yyyyMMddHHmmss')
    Copy-Item -LiteralPath $Path -Destination $backup
    return $backup
}

<#
.SYNOPSIS
    Removes every hook command that runs hc-claude-session.ps1 from the given events, leaving all other hooks as they were.
.DESCRIPTION
    A matcher group left with no hooks is dropped, then an event left with no groups,
    then a hooks object left empty, so installing and uninstalling returns the
    hook arrays to what they were.
#>
function Remove-HcHookEntries {
    param([Parameter(Mandatory)]$Settings)
    if (-not $Settings.Contains('hooks') -or $Settings['hooks'] -isnot [System.Collections.IDictionary]) { return }
    $hooks = $Settings['hooks']
    foreach ($event in $script:HookEvents) {
        if (-not $hooks.Contains($event)) { continue }
        $groups = [System.Collections.Generic.List[object]]::new()
        foreach ($group in @($hooks[$event])) {
            if ($group -isnot [System.Collections.IDictionary] -or -not $group.Contains('hooks')) {
                $groups.Add($group)
                continue
            }
            $kept = @(@($group['hooks']) | Where-Object { -not ([string]$_['command']).Contains($script:Marker) })
            if ($kept.Count -eq 0) { continue }
            $group['hooks'] = $kept
            $groups.Add($group)
        }
        if ($groups.Count -eq 0) { $hooks.Remove($event) } else { $hooks[$event] = $groups.ToArray() }
    }
    if ($hooks.Count -eq 0) { $Settings.Remove('hooks') }
}

<#
.SYNOPSIS
    Tells whether Claude Code will find Git Bash to run hook commands with.
.DESCRIPTION
    Claude Code runs a hook command with Git Bash on Windows, or with PowerShell when
    it can't find Git Bash. It looks at CLAUDE_CODE_GIT_BASH_PATH first, then at the
    Git install that git.exe comes from. This looks the same way, so the bash check in
    the hook command is written only where bash will run it.
#>
function Test-HcGitBash {
    if ($env:CLAUDE_CODE_GIT_BASH_PATH) { return (Test-Path -LiteralPath $env:CLAUDE_CODE_GIT_BASH_PATH -PathType Leaf) }
    $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { return $false }
    # git.exe is in <Git>\cmd or <Git>\bin, and bash.exe in <Git>\bin.
    $gitRoot = Split-Path -Parent (Split-Path -Parent $git.Source)
    return (Test-Path -LiteralPath (Join-Path $gitRoot 'bin\bash.exe') -PathType Leaf)
}

<#
.SYNOPSIS
    Adds one hc-claude-resume hook group to each of SessionStart and SessionEnd.
.DESCRIPTION
    The command uses forward slashes and double quotes so it survives both PowerShell
    and bash, whichever Claude Code runs hooks with. -NoProfile stops the hook's own
    pwsh from loading the profile step and trying to resume Claude.

    With skip variables and Git Bash, the command first checks the variables in bash,
    [ -n "${A:-}${B:-}" ] || pwsh ..., so a skipped agent doesn't wait for pwsh to
    start (about half a second against a few milliseconds). The entry then sets
    shell: bash, because that check would break the hook under PowerShell. The script
    checks the same variables again, so a skip still works without this.
.PARAMETER SkipVariables
    The skip variables in effect, already checked to be plain variable names, which is
    what makes it safe to put them in a shell command.
.PARAMETER GitBash
    Whether Claude Code will run hooks with Git Bash (Test-HcGitBash).
#>
function Add-HcHookEntries {
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string]$HookScript,
        [AllowEmptyCollection()][string[]]$SkipVariables = @(),
        [bool]$GitBash = $false
    )
    $command = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f ($HookScript -replace '\\', '/')
    $hook = [ordered]@{ type = 'command'; command = $command; timeout = 10 }
    if ($SkipVariables.Count -gt 0 -and $GitBash) {
        $anySet = ($SkipVariables | ForEach-Object { '${' + $_ + ':-}' }) -join ''
        $hook.command = '[ -n "{0}" ] || {1}' -f $anySet, $command
        $hook.shell = 'bash'
    }
    if (-not $Settings.Contains('hooks') -or $Settings['hooks'] -isnot [System.Collections.IDictionary]) {
        $Settings['hooks'] = [ordered]@{}
    }
    $hooks = $Settings['hooks']
    foreach ($event in $script:HookEvents) {
        $entry = [ordered]@{ hooks = @($hook) }
        $hooks[$event] = @(@($hooks[$event] | Where-Object { $null -ne $_ }) + $entry)
    }
}

<#
.SYNOPSIS
    Returns the profile text with the hc-claude-resume marker block removed, including the newline that ended it.
#>
function Remove-ProfileBlock {
    param([AllowEmptyString()][string]$Text)
    $pattern = '(?ms)^' + [regex]::Escape($script:ProfileBegin) + '.*?^' + [regex]::Escape($script:ProfileEnd) + '[ \t]*(\r?\n)?'
    return [regex]::Replace($Text, $pattern, '')
}

<#
.SYNOPSIS
    Builds the profile block. It locates the script from $HOME at load time, so no machine-specific path is written into the profile.
#>
function Get-ProfileBlock {
    param([Parameter(Mandatory)][string]$ResumeScript)
    $homeFull = [IO.Path]::GetFullPath($HOME).TrimEnd('\', '/')
    $resumeFull = [IO.Path]::GetFullPath($ResumeScript)
    $location = if ($resumeFull.StartsWith($homeFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        '"$HOME' + $resumeFull.Substring($homeFull.Length) + '"'
    } else {
        "'" + ($resumeFull -replace "'", "''") + "'"
    }
    $nl = [Environment]::NewLine
    return $script:ProfileBegin + $nl +
        "if (Test-Path -LiteralPath $location) { . $location }" + $nl +
        $script:ProfileEnd + $nl
}

<#
.SYNOPSIS
    Writes the marker block into the profile, replacing an earlier one, and creates the profile and its folder when needed.
#>
function Install-ProfileBlock {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ResumeScript
    )
    $text = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '' }
    $text = Remove-ProfileBlock -Text $text
    if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { $text += [Environment]::NewLine }
    $text += Get-ProfileBlock -ResumeScript $ResumeScript
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    [IO.File]::WriteAllText($Path, $text, $script:Utf8NoBom)
}

<#
.SYNOPSIS
    Updates config.json in the install folder with the settings whose flags were given, keeping every other key.
.DESCRIPTION
    The resume step and the backup script read this file every time they run, so a
    change reaches every pane at once. A rerun of the installer must never undo a
    setting the user chose, so the file is written only when a flag is given or the
    file doesn't exist yet; a fresh file gets every default. A file that isn't a JSON
    object is copied to config.json.bak-<time> and replaced with the defaults plus
    the flags given.
.PARAMETER Changes
    The settings to set, by config key.
.OUTPUTS
    A hashtable: Config (the settings as written in the file), How ('set' when the
    file was written, 'kept' when not) and Replaced (the backup's path, if one was made).
#>
function Update-HcConfig {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Changes
    )
    $result = @{ Config = $null; How = 'kept'; Replaced = $null }
    $config = $null
    if (Test-Path -LiteralPath $ConfigPath) {
        try {
            $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        } catch {
            $config = $null
        }
        if ($config -isnot [System.Collections.IDictionary]) {
            $result.Replaced = '{0}.bak-{1}' -f $ConfigPath, (Get-Date -Format 'yyyyMMddHHmmss')
            Copy-Item -LiteralPath $ConfigPath -Destination $result.Replaced
            $config = $null
        }
    }
    if ($null -eq $config) {
        $config = [ordered]@{}
        foreach ($key in $script:ConfigDefaults.Keys) { $config[$key] = $script:ConfigDefaults[$key] }
        $result.How = 'set'
    }
    foreach ($key in $Changes.Keys) {
        $config[$key] = $Changes[$key]
        $result.How = 'set'
    }
    if ($result.How -eq 'set') {
        [IO.File]::WriteAllText($ConfigPath, ($config | ConvertTo-Json -Depth 20) + [Environment]::NewLine, $script:Utf8NoBom)
    }
    $result.Config = $config
    return $result
}

<#
.SYNOPSIS
    Returns the skip variables the hook will use: config.json's skipVariables, or the default when the key is missing.
.DESCRIPTION
    Follows the hook's own reading (Get-HcSkipVariables in hc-claude-session.ps1), so
    what the install reports is what the hook does: names that aren't plain variable
    names are dropped.
#>
function Get-HcSkipSetting {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
    if (-not $Config.Contains('skipVariables')) { return , @($script:ConfigDefaults['skipVariables']) }
    return , @(@($Config['skipVariables']) | Where-Object { $_ -is [string] -and $_ -match $script:VariableNamePattern })
}

<#
.SYNOPSIS
    Describes one snapshot setting as the backup script will use it: the value in the file, or the default and why.
#>
function Format-HcSnapshotSetting {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config, [Parameter(Mandatory)][string]$Key)
    $default = $script:ConfigDefaults[$Key]
    if (-not $Config.Contains($Key)) { return "$default" }
    $value = $Config[$Key]
    $range = $script:ConfigRanges[$Key]
    if (($value -is [int] -or $value -is [long]) -and $value -ge $range[0] -and $value -le $range[1]) { return "$value" }
    return "$default (the file's '$value' isn't a whole number from $($range[0]) to $($range[1]))"
}

<#
.SYNOPSIS
    Performs the install: copies the scripts, registers the hooks, adds the profile block and updates the settings.
#>
function Install-HcClaudeResume {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    foreach ($name in $script:Scripts) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $InstallDir $name) -Force
    }
    Write-Host "Copied scripts to $InstallDir"

    # config.json first: the hook command holds the skip variables in effect.
    $configPath = Join-Path $InstallDir 'config.json'
    $changes = [ordered]@{}
    if ($Mode) { $changes.mode = $Mode.ToLowerInvariant() }
    if ($script:GivenFlags -contains 'SnapshotMinutes') { $changes.snapshotMinutes = $SnapshotMinutes }
    if ($script:GivenFlags -contains 'KeepSnapshots') { $changes.keepSnapshots = $KeepSnapshots }
    if ($script:GivenFlags -contains 'KeepDailySnapshots') { $changes.keepDailySnapshots = $KeepDailySnapshots }
    if ($script:GivenFlags -contains 'SkipVariables') { $changes.skipVariables = $script:SkipVariableList }
    $update = Update-HcConfig -ConfigPath $configPath -Changes $changes
    if ($update.Replaced) {
        Write-Host "$configPath couldn't be read, so it was saved as $($update.Replaced) and replaced with the defaults"
    }

    $backup = Backup-Settings -Path $SettingsPath
    if ($backup) { Write-Host "Backed up settings to $backup" }
    $settings = Read-Settings -Path $SettingsPath
    Remove-HcHookEntries -Settings $settings
    $gitBash = Test-HcGitBash
    Add-HcHookEntries -Settings $settings -HookScript (Join-Path $InstallDir 'hc-claude-session.ps1') -SkipVariables (Get-HcSkipSetting -Config $update.Config) -GitBash $gitBash
    Write-Settings -Path $SettingsPath -Settings $settings
    Write-Host "Added SessionStart and SessionEnd hooks to $SettingsPath"

    Install-ProfileBlock -Path $ProfilePath -ResumeScript (Join-Path $InstallDir 'hc-claude-resume.ps1')
    Write-Host "Added the resume step to $ProfilePath"

    $config = $update.Config
    $mode = if ($config.Contains('mode')) { [string]$config['mode'] } else { '' }
    if ($mode -in 'off', 'ask', 'all') {
        Write-Host "Resume mode: $mode ($($update.How) in $configPath; change it with -Mode off|ask|all)"
    } else {
        Write-Host "Resume mode: $configPath doesn't name off, ask or all, so recovered panes will ask. Fix it with -Mode off|ask|all"
    }
    $minutes = Format-HcSnapshotSetting -Config $config -Key 'snapshotMinutes'
    $every = if ($minutes -eq '0') { 'off' } else { "at most every $minutes minute(s)" }
    Write-Host "Automatic snapshots: $every; keep the newest $(Format-HcSnapshotSetting -Config $config -Key 'keepSnapshots') and the last of each day for $(Format-HcSnapshotSetting -Config $config -Key 'keepDailySnapshots') day(s). Change them with -SnapshotMinutes, -KeepSnapshots and -KeepDailySnapshots"
    Write-Host "Backups are kept in $(Join-Path $HOME '.hc-claude-resume/backups')"
    $skip = Get-HcSkipSetting -Config $config
    $skipText = if ($skip.Count -eq 0) { 'off' } else { "the hook leaves alone a Claude with $($skip -join ' or ') set" }
    Write-Host "Skipped agents: $skipText. Change them with -SkipVariables"
    if ($skip.Count -gt 0 -and $gitBash) {
        Write-Host '  Checked in the hook command, before PowerShell starts. After editing skipVariables in config.json by hand, rerun install.ps1 to update the command.'
    } elseif ($skip.Count -gt 0) {
        Write-Host "  Checked in the hook script only: Claude Code won't find Git Bash to run the hook command with."
    }
}

<#
.SYNOPSIS
    Reverses the install: removes the hooks, the profile block and the installed scripts, and leaves the backups.
.DESCRIPTION
    Everything else in settings.json and the profile is left as it is. A profile
    left empty is deleted, since the installer created it. The install folder is
    only deleted when it holds hc-claude-session.ps1, so a mistyped -InstallDir
    can never remove an unrelated folder.
#>
function Uninstall-HcClaudeResume {
    if (Test-Path -LiteralPath $SettingsPath) {
        $backup = Backup-Settings -Path $SettingsPath
        Write-Host "Backed up settings to $backup"
        $settings = Read-Settings -Path $SettingsPath
        Remove-HcHookEntries -Settings $settings
        Write-Settings -Path $SettingsPath -Settings $settings
        Write-Host "Removed the hooks from $SettingsPath"
    }

    if (Test-Path -LiteralPath $ProfilePath) {
        $text = Remove-ProfileBlock -Text ([IO.File]::ReadAllText($ProfilePath))
        if ([string]::IsNullOrWhiteSpace($text)) {
            Remove-Item -LiteralPath $ProfilePath
            Write-Host "Removed $ProfilePath, which held only the resume step"
        } else {
            [IO.File]::WriteAllText($ProfilePath, $text, $script:Utf8NoBom)
            Write-Host "Removed the resume step from $ProfilePath"
        }
    }

    if (Test-Path -LiteralPath (Join-Path $InstallDir 'hc-claude-session.ps1')) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Host "Removed $InstallDir"
    }

    # Backups are the user's data, not part of the install, so they stay.
    $backups = Join-Path $HOME '.hc-claude-resume/backups'
    if (Test-Path -LiteralPath $backups) {
        Write-Host "Left your backups in $backups; delete that folder if you don't need them"
    }
}

if ($Uninstall) { Uninstall-HcClaudeResume } else { Install-HcClaudeResume }
