<#
.SYNOPSIS
    Resumes the Claude Code session a herdr-core terminal held, when that terminal comes back with a fresh shell.

.DESCRIPTION
    Dot-sourced from the PowerShell profile. herdr-core recovers a kept terminal
    after a core stop/start or a reboot by starting a new shell in it; it never
    reruns the program that was there. hc-claude-session.ps1 records the pane's
    Claude session as terminal labels, and herdr-core keeps those labels, so this
    script reads them back and runs `claude --resume <id>` in the recovered root
    shell.

    Outside a herdr-core terminal it returns at once. Set HC_CLAUDE_RESUME=0 to
    turn it off.
#>

<#
.SYNOPSIS
    Decides what the profile should do in this shell: resume, skip, or clear stale labels.

.DESCRIPTION
    Pure: it makes no hc calls and has no side effects apart from checking that
    paths exist, so every case can be tested with synthetic records.

    skip   - resume is switched off; this shell was started by Claude (CLAUDECODE);
             this is not the terminal's root shell (a nested pwsh); or no session
             is recorded.
    clear  - the recorded session can never be resumed: a malformed id, or the
             working folder or transcript is gone.
    resume - everything checks out.

.PARAMETER Terminal
    The terminal record from `hc get <t> --json`, as parsed by ConvertFrom-Json.
.PARAMETER ProcessId
    This shell's pid. Only the root shell, whose pid herdr-core records, may resume.
.PARAMETER Environment
    The environment values that affect the decision: HC_CLAUDE_RESUME and CLAUDECODE.

.OUTPUTS
    A hashtable with Action ('resume' | 'skip' | 'clear'), Reason, SessionId and Cwd.
#>
function Get-HcClaudeResumeDecision {
    param(
        [Parameter(Mandatory)]$Terminal,
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][hashtable]$Environment
    )

    $decide = {
        param($Action, $Reason, $SessionId = $null, $Cwd = $null)
        @{ Action = $Action; Reason = $Reason; SessionId = $SessionId; Cwd = $Cwd }
    }

    if ([string]$Environment['HC_CLAUDE_RESUME'] -eq '0') {
        return & $decide 'skip' 'HC_CLAUDE_RESUME=0'
    }
    if (-not [string]::IsNullOrEmpty([string]$Environment['CLAUDECODE'])) {
        return & $decide 'skip' 'shell started by Claude'
    }
    if ($null -eq $Terminal.pid -or [int]$Terminal.pid -ne $ProcessId) {
        return & $decide 'skip' "not the root shell (terminal pid $($Terminal.pid), this pid $ProcessId)"
    }

    $labels = $Terminal.labels
    $sessionId = if ($labels) { [string]$labels.'claude.session' } else { '' }
    if ([string]::IsNullOrEmpty($sessionId)) {
        return & $decide 'skip' 'no Claude session recorded'
    }

    $cwd = [string]$labels.'claude.cwd'
    $transcript = [string]$labels.'claude.transcript'
    if ($sessionId -notmatch '^[0-9a-fA-F-]{36}$') {
        return & $decide 'clear' "malformed session id '$sessionId'" $sessionId $cwd
    }
    if ([string]::IsNullOrEmpty($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) {
        return & $decide 'clear' "working folder '$cwd' no longer exists" $sessionId $cwd
    }
    if ([string]::IsNullOrEmpty($transcript) -or -not (Test-Path -LiteralPath $transcript -PathType Leaf)) {
        return & $decide 'clear' "transcript '$transcript' no longer exists" $sessionId $cwd
    }

    return & $decide 'resume' 'session recorded on this terminal' $sessionId $cwd
}
