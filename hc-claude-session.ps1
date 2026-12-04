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

    After labeling, it starts an automatic backup snapshot (hc-claude-backup.ps1
    -Export -Auto) in a hidden background process, at most once every
    snapshotMinutes from config.json. It never waits for the snapshot.

    Only a Claude started directly in the terminal's root shell is recorded. The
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
        Start-AutoSnapshot
    } else {
        Write-HookLog "SessionStart $sessionId failed: hc label exited $LASTEXITCODE"
    }
}

<#
.SYNOPSIS
    Reads snapshotMinutes from config.json beside this hook, or returns the default of 5.
.DESCRIPTION
    The hook can't load hc-claude-backup.ps1's settings reader: that loads the resume
    script, which would run the resume step in this terminal. So it reads the one key
    it needs. A bad value is logged and the default used.
#>
function Get-SnapshotMinutes {
    $configPath = Join-Path $PSScriptRoot 'config.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { return 5 }
    try {
        $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    } catch {
        Write-HookLog "can't read config.json; using snapshotMinutes 5"
        return 5
    }
    if (-not ($config -and $config.PSObject.Properties['snapshotMinutes'])) { return 5 }
    $value = $config.snapshotMinutes
    if (($value -is [int] -or $value -is [long]) -and $value -ge 0 -and $value -le 1440) { return [int]$value }
    Write-HookLog "snapshotMinutes '$value' isn't a whole number from 0 to 1440; using 5"
    return 5
}

<#
.SYNOPSIS
    Starts an automatic backup snapshot in a hidden background process, unless one is recent.
.DESCRIPTION
    The newest auto-*.json file's write time is checked here first, so most session
    starts don't start a process at all. The snapshot itself applies the same check
    again, skips an unchanged layout and prunes old snapshots. Start-Process doesn't
    pass this hook's stdout on to the new process, and the hook doesn't wait for it,
    so Claude is never held up. Any failure is only logged.
#>
function Start-AutoSnapshot {
    try {
        $backupScript = Join-Path $PSScriptRoot 'hc-claude-backup.ps1'
        if (-not (Test-Path -LiteralPath $backupScript -PathType Leaf)) { return }
        $minutes = Get-SnapshotMinutes
        if ($minutes -eq 0) { return }
        if (Test-Path -LiteralPath $BackupDir -PathType Container) {
            $newest = Get-ChildItem -LiteralPath $BackupDir -Filter 'auto-*.json' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($newest -and ((Get-Date) - $newest.LastWriteTime).TotalMinutes -lt $minutes) { return }
        }
        $arguments = '-NoProfile -File "{0}" -Export -Auto -BackupDir "{1}"' -f $backupScript, $BackupDir
        Start-Process -FilePath ([Environment]::ProcessPath) -ArgumentList $arguments -WindowStyle Hidden
        Write-HookLog 'snapshot started'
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
    } else {
        Write-HookLog "SessionEnd $sessionId failed: hc label exited $LASTEXITCODE"
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($env:HC_TERMINAL_ID)) { exit 0 }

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
