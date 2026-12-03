<#
.SYNOPSIS
    Installs hc-claude-resume: the Claude Code hook and the PowerShell profile step.

.DESCRIPTION
    - Copies hc-claude-session.ps1 and hc-claude-resume.ps1 to the install folder.
    - Backs up Claude Code's settings.json, then adds a SessionStart and a SessionEnd
      hook that run the installed hc-claude-session.ps1.
    - Adds a marked block to the PowerShell profile that dot-sources the installed
      hc-claude-resume.ps1 when it exists.
    - Writes the resume mode to config.json in the install folder.

    Safe to run again: it replaces its own hook entries and profile block instead
    of adding second copies, so re-running also updates an older install. A rerun
    without -Mode keeps the mode already set.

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
.PARAMETER Uninstall
    Removes the hooks, the profile block and the installed scripts, with the mode file, instead.

.EXAMPLE
    pwsh -NoProfile -File install.ps1
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -Mode all
.EXAMPLE
    pwsh -NoProfile -File install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$SettingsPath = (Join-Path $HOME '.claude/settings.json'),
    [string]$ProfilePath = $PROFILE.CurrentUserAllHosts,
    [string]$InstallDir = (Join-Path $HOME '.claude/hooks/hc-claude-resume'),
    [ValidateSet('off', 'ask', 'all')][string]$Mode,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
if ($Uninstall -and $Mode) { throw '-Mode and -Uninstall cannot be used together.' }

# Identifies this tool's hook commands in settings.json. The hook script's file name
# is used rather than the folder, so entries are found whatever -InstallDir was.
$script:Marker = 'hc-claude-session.ps1'
$script:ProfileBegin = '# >>> hc-claude-resume >>>'
$script:ProfileEnd = '# <<< hc-claude-resume <<<'
$script:HookEvents = @('SessionStart', 'SessionEnd')
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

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
    Adds one hc-claude-resume hook group to each of SessionStart and SessionEnd.
.DESCRIPTION
    The command uses forward slashes and double quotes so it survives both cmd.exe
    and a POSIX shell, whichever Claude Code runs hooks with. -NoProfile stops the
    hook's own pwsh from loading the profile step and trying to resume Claude.
#>
function Add-HcHookEntries {
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string]$HookScript
    )
    $command = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f ($HookScript -replace '\\', '/')
    if (-not $Settings.Contains('hooks') -or $Settings['hooks'] -isnot [System.Collections.IDictionary]) {
        $Settings['hooks'] = [ordered]@{}
    }
    $hooks = $Settings['hooks']
    foreach ($event in $script:HookEvents) {
        $entry = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = $command; timeout = 10 }) }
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
    Writes the resume mode to config.json in the install folder, or keeps the one already there.
.DESCRIPTION
    The resume step reads this file in every recovered shell. A rerun of the
    installer must never change a mode the user chose, so the file is only written
    when -Mode is given or when it doesn't exist yet.
.OUTPUTS
    The mode in effect, as written in the file.
#>
function Set-HcResumeMode {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$Mode
    )
    if ($Mode) {
        $json = [ordered]@{ mode = $Mode.ToLowerInvariant() } | ConvertTo-Json
        [IO.File]::WriteAllText($ConfigPath, $json + [Environment]::NewLine, $script:Utf8NoBom)
        return $Mode.ToLowerInvariant()
    }
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        return Set-HcResumeMode -ConfigPath $ConfigPath -Mode 'ask'
    }
    try {
        return [string](Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json).mode
    } catch {
        return ''
    }
}

<#
.SYNOPSIS
    Performs the install: copies the scripts, registers the hooks, adds the profile block and sets the mode.
#>
function Install-HcClaudeResume {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    foreach ($name in @('hc-claude-session.ps1', 'hc-claude-resume.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $InstallDir $name) -Force
    }
    Write-Host "Copied scripts to $InstallDir"

    $backup = Backup-Settings -Path $SettingsPath
    if ($backup) { Write-Host "Backed up settings to $backup" }
    $settings = Read-Settings -Path $SettingsPath
    Remove-HcHookEntries -Settings $settings
    Add-HcHookEntries -Settings $settings -HookScript (Join-Path $InstallDir 'hc-claude-session.ps1')
    Write-Settings -Path $SettingsPath -Settings $settings
    Write-Host "Added SessionStart and SessionEnd hooks to $SettingsPath"

    Install-ProfileBlock -Path $ProfilePath -ResumeScript (Join-Path $InstallDir 'hc-claude-resume.ps1')
    Write-Host "Added the resume step to $ProfilePath"

    $configPath = Join-Path $InstallDir 'config.json'
    $how = if ($Mode -or -not (Test-Path -LiteralPath $configPath)) { 'set' } else { 'kept' }
    $inEffect = Set-HcResumeMode -ConfigPath $configPath -Mode $Mode
    if ($inEffect -in 'off', 'ask', 'all') {
        Write-Host "Resume mode: $inEffect ($how in $configPath; change it with -Mode off|ask|all)"
    } else {
        Write-Host "Resume mode: $configPath doesn't name off, ask or all, so recovered panes will ask. Fix it with -Mode off|ask|all"
    }
}

<#
.SYNOPSIS
    Reverses the install: removes the hooks, the profile block and the installed scripts.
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
}

if ($Uninstall) { Uninstall-HcClaudeResume } else { Install-HcClaudeResume }
