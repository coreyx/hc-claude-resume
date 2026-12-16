<#
.SYNOPSIS
    Claude Code hook that records the running Claude session on its herdr-core terminal,
    and forgets it when the user ends the session.

.DESCRIPTION
    herdr-core gives a recovered terminal a fresh shell and never reruns the program
    that was in it, so nothing remembers which Claude session a pane held. This hook
    runs on Claude Code's SessionStart event and writes the session id and working
    folder onto the terminal as labels (claude.session, claude.cwd), and blanks the
    claude.transcript label older versions wrote. herdr-core keeps labels across recovery, which
    lets hc-claude-resume.ps1 resume the session in the recovered shell. On
    SessionEnd it clears those labels when the user quit Claude deliberately.

    After labeling, and after clearing the labels on a deliberate end, it starts an
    automatic backup snapshot through hc-claude-snapshot.ps1: hc-claude-backup.ps1
    -Export -Auto in a hidden background process, at most once every snapshotMinutes
    from config.json. It never waits for the snapshot.

    Only a Claude started directly in the terminal's root shell is recorded. A Claude
    whose environment has any of config.json's skipVariables set (BORG_AGENT by
    default), as an agent orchestrator's agents do, is left alone at once: checking
    its process tree would take seconds of each agent's start, only to skip it. The
    hook never writes to stdout, because Claude Code adds SessionStart stdout to the
    model's context, and it always exits 0 so it can never block a session.
    Each decision is appended to hook.log beside this script.

.PARAMETER SkipAncestryCheck
    Test-only. Skips the process-tree check, so the regression script can feed
    payloads to a throwaway terminal without starting a real Claude.
.PARAMETER BackupDir
    Test-only. The backups folder to check and pass to the snapshot, instead of
    ~/.hc-claude-resume/backups.
#>
[CmdletBinding()]
param(
    [switch]$SkipAncestryCheck,
    [string]$BackupDir = (Join-Path $HOME '.hc-claude-resume/backups')
)

$ErrorActionPreference = 'Stop'

# Label keys this hook owns. herdr.* labels belong to herdr-app and are never touched.
$script:LabelSession = 'claude.session'
$script:LabelCwd = 'claude.cwd'
# No longer written, only blanked; see Invoke-SessionStart.
$script:LabelTranscript = 'claude.transcript'

$script:LogPath = Join-Path $PSScriptRoot 'hook.log'
$script:ConfigPath = Join-Path $PSScriptRoot 'config.json'
# Used when config.json doesn't say, so installs from before the setting skip Borg's agents too.
$script:DefaultSkipVariables = @('BORG_AGENT')
# Names are also written into the bash hook command by install.ps1, so only plain ones count.
$script:VariableNamePattern = '^[A-Za-z_][A-Za-z0-9_]*$'
$script:LogMaxLines = 200
$script:SessionIdPattern = '^[0-9a-fA-F-]{36}$'

<#
.SYNOPSIS
    Appends one timestamped line to hook.log and keeps only its last 200 lines.
.DESCRIPTION
    Logging must never break the hook, so every failure here is swallowed.
#>
function Write-HookLog {
    param([Parameter(Mandatory)][string]$Message)
    try {
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:HC_TERMINAL_ID, $Message
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding utf8
        $lines = @(Get-Content -LiteralPath $script:LogPath -Encoding utf8)
        if ($lines.Count -gt $script:LogMaxLines) {
            Set-Content -LiteralPath $script:LogPath -Value ($lines | Select-Object -Last $script:LogMaxLines) -Encoding utf8
        }
    } catch {
    }
}

<#
.SYNOPSIS
    Returns the names of the environment variables that mark a Claude this hook leaves alone.
.DESCRIPTION
    Reads skipVariables from config.json. A missing file or key, or a file that can't
    be read, gives the default (BORG_AGENT), so the skip holds without a reinstall. An
    empty list turns the skip off. Names that aren't plain variable names are dropped.
.PARAMETER ConfigPath
    The config.json to read.
#>
function Get-HcSkipVariables {
    param([Parameter(Mandatory)][string]$ConfigPath)
    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $script:DefaultSkipVariables
    }
    if (-not ($config -is [pscustomobject] -and $config.PSObject.Properties['skipVariables'])) { return $script:DefaultSkipVariables }
    # The comma keeps an empty list a list, rather than $null, when it's returned.
    return , @(@($config.skipVariables) | Where-Object { $_ -is [string] -and $_ -match $script:VariableNamePattern })
}

<#
.SYNOPSIS
    Tells whether any of the named environment variables is set and not empty in this process.
.PARAMETER Names
    The variable names, from Get-HcSkipVariables.
#>
function Test-HcSkippedAgent {
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowNull()][string[]]$Names)
    foreach ($name in $Names) {
        if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($name))) { return $true }
    }
    return $false
}

<#
.SYNOPSIS
    Reads the hook payload from stdin and returns it as an object, or $null when it is empty or not JSON.
.DESCRIPTION
    Reads raw bytes as UTF-8 so non-ASCII paths decode correctly even when the
    console input code page is not UTF-8.
#>
function Read-HookPayload {
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), [System.Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        return $text | ConvertFrom-Json
    } catch {
        return $null
    }
}

<#
.SYNOPSIS
    Returns the herdr-core terminal record for the given terminal id, or $null if hc cannot provide it.
#>
function Get-HcTerminal {
    param([Parameter(Mandatory)][string]$TerminalId)
    $json = & hc get $TerminalId --json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    return ($json -join "`n") | ConvertFrom-Json
}

<#
.SYNOPSIS
    Sets or removes labels on a herdr-core terminal. A $null or empty value removes that label.
.OUTPUTS
    $true when hc succeeded.
#>
function Set-HcLabels {
    param(
        [Parameter(Mandatory)][string]$TerminalId,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Labels
    )
    $pairs = foreach ($key in $Labels.Keys) { '{0}={1}' -f $key, $Labels[$key] }
    & hc label $TerminalId @pairs 2>$null | Out-Null
    return $LASTEXITCODE -eq 0
}

<#
.SYNOPSIS
    Decides whether the Claude that ran this hook was started directly in the terminal's root shell.
.DESCRIPTION
    Walks up from this hook process through Win32_Process parents, at most 8 levels.
    The first claude.exe found is the session that fired the hook (Claude may run the
    hook through cmd.exe or another shell, so it is not always the direct parent).
    That claude.exe counts only if its own parent is the terminal's root shell: a
    Claude in a nested shell, or one started by another Claude, has something else
    between it and the root pid, and resuming it later would be wrong. Print mode
    (-p/--print) is skipped because it has no interactive session to come back to.
.OUTPUTS
    A hashtable with Ok (bool) and Reason (string).
#>
function Test-RootShellClaude {
    param([Parameter(Mandatory)][int]$TerminalPid)
    $currentPid = $PID
    for ($level = 0; $level -lt 8; $level++) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$currentPid" -ErrorAction SilentlyContinue
        if (-not $proc) { return @{ Ok = $false; Reason = "process $currentPid not found before claude.exe" } }
        if ($proc.Name -ieq 'claude.exe') {
            if ($proc.ParentProcessId -ne $TerminalPid) {
                return @{ Ok = $false; Reason = "claude.exe $($proc.ProcessId) is not a child of root shell $TerminalPid" }
            }
            if ($proc.CommandLine -match '(^|\s)(-p|--print)(\s|=|$)') {
                return @{ Ok = $false; Reason = 'print mode' }
            }
            return @{ Ok = $true; Reason = "claude.exe $($proc.ProcessId) under root shell $TerminalPid" }
        }
        if ($proc.ProcessId -eq $TerminalPid) {
            return @{ Ok = $false; Reason = 'reached root shell without passing claude.exe' }
        }
        $currentPid = [int]$proc.ParentProcessId
    }
    return @{ Ok = $false; Reason = 'no claude.exe within 8 levels' }
}

<#
.SYNOPSIS
    Handles SessionStart: labels the terminal with the session that is now running in its root shell.
.DESCRIPTION
    Fires for a new session, a resume and a /clear alike, so the labels always name
    the latest session in the pane.
#>
function Invoke-SessionStart {
    param([Parameter(Mandatory)]$Payload)
    $terminalId = $env:HC_TERMINAL_ID
    $sessionId = [string]$Payload.session_id

    if (-not $SkipAncestryCheck) {
        $terminal = Get-HcTerminal -TerminalId $terminalId
        if (-not $terminal -or -not $terminal.pid) {
            Write-HookLog "SessionStart $sessionId skipped: hc get returned no terminal pid"
            return
        }
        $check = Test-RootShellClaude -TerminalPid ([int]$terminal.pid)
        if (-not $check.Ok) {
            Write-HookLog "SessionStart $sessionId skipped: $($check.Reason)"
            return
        }
    }

    $labels = [ordered]@{
        $script:LabelSession    = $sessionId
        $script:LabelCwd        = [string]$Payload.cwd
        # Blanked, not written: earlier versions recorded the transcript path here, and
        # it can't be trusted. A `resume` payload's transcript_path can name a file that
        # doesn't exist, and /cd moves the file without any hook event. The resume step
        # finds the transcript by session id instead.
        $script:LabelTranscript = ''
    }
    if (Set-HcLabels -TerminalId $terminalId -Labels $labels) {
        Write-HookLog "SessionStart $sessionId labeled (source=$($Payload.source))"
        Start-HookSnapshot
    } else {
        Write-HookLog "SessionStart $sessionId failed: hc label exited $LASTEXITCODE"
    }
}

<#
.SYNOPSIS
    Starts an automatic backup snapshot through hc-claude-snapshot.ps1, logging to hook.log.
.DESCRIPTION
    The helper decides whether one is due and never waits for it, so Claude is never
    held up. If the helper is missing (an older install, half updated), that is logged
    and the hook carries on.
#>
function Start-HookSnapshot {
    $helper = Join-Path $PSScriptRoot 'hc-claude-snapshot.ps1'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) {
        Write-HookLog 'snapshot not started: hc-claude-snapshot.ps1 is missing'
        return
    }
    try {
        . $helper
        $null = Start-HcAutoSnapshot -ScriptRoot $PSScriptRoot -BackupDir $BackupDir -Log { param($Message) Write-HookLog $Message }
    } catch {
        Write-HookLog "snapshot not started: $($_.Exception.Message)"
    }
}

<#
.SYNOPSIS
    Handles SessionEnd: forgets the session when the user ended it on purpose.
.DESCRIPTION
    Only prompt_input_exit (/exit, Ctrl+D) and logout count as a deliberate end.
    'clear' is followed by a SessionStart that overwrites the labels anyway, and
    'other' (or any reason added later) is what Claude reports when herdr-core
    kills it on stop, which is exactly the case resume exists for.
    The labels are cleared only when they still name this session, so a nested or
    earlier Claude ending can never erase the pane's current session.
#>
function Invoke-SessionEnd {
    param([Parameter(Mandatory)]$Payload)
    $terminalId = $env:HC_TERMINAL_ID
    $sessionId = [string]$Payload.session_id
    $reason = [string]$Payload.reason

    if ($reason -notin @('prompt_input_exit', 'logout')) {
        Write-HookLog "SessionEnd $sessionId kept labels (reason=$reason)"
        return
    }

    $terminal = Get-HcTerminal -TerminalId $terminalId
    $labeled = if ($terminal -and $terminal.labels) { [string]$terminal.labels.($script:LabelSession) } else { '' }
    if ($labeled -ne $sessionId) {
        Write-HookLog "SessionEnd $sessionId kept labels (terminal names '$labeled')"
        return
    }

    $labels = [ordered]@{
        $script:LabelSession    = ''
        $script:LabelCwd        = ''
        $script:LabelTranscript = ''
    }
    if (Set-HcLabels -TerminalId $terminalId -Labels $labels) {
        Write-HookLog "SessionEnd $sessionId cleared labels (reason=$reason)"
        # The pane is now a plain shell, so the backup should say so. Only a deliberate
        # end gets here: during a herdr-core stop, terminals are ending and a snapshot
        # could record panes as shells that still had sessions.
        Start-HookSnapshot
    } else {
        Write-HookLog "SessionEnd $sessionId failed: hc label exited $LASTEXITCODE"
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($env:HC_TERMINAL_ID)) { exit 0 }
    # Before the payload, hc or the log: an agent's start shouldn't wait on any of them.
    if (Test-HcSkippedAgent -Names (Get-HcSkipVariables -ConfigPath $script:ConfigPath)) { exit 0 }

    $payload = Read-HookPayload
    if ($null -eq $payload) { exit 0 }

    # Subagents share the parent's terminal but are not resumable sessions of their own.
    if (-not [string]::IsNullOrWhiteSpace([string]$payload.agent_id)) { exit 0 }

    $sessionId = [string]$payload.session_id
    if ($sessionId -notmatch $script:SessionIdPattern) {
        Write-HookLog "ignored payload with malformed session_id"
        exit 0
    }

    switch ([string]$payload.hook_event_name) {
        'SessionStart' { Invoke-SessionStart -Payload $payload }
        'SessionEnd' { Invoke-SessionEnd -Payload $payload }
    }
} catch {
    Write-HookLog "error: $($_.Exception.Message)"
}
exit 0
