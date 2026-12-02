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
    Finds a Claude Code session's transcript by its id, in whichever project folder holds it.

.DESCRIPTION
    Claude Code keeps each transcript at <projects>/<encoded folder>/<id>.jsonl, and
    its /cd command moves the file to the new folder's project folder without any
    hook event. A path recorded when the session started can therefore go stale, so
    the transcript is looked up by id instead.

    Only the direct children of ProjectsRoot are checked: subagent transcripts live
    deeper, under a session's own folder, and must never match. When more than one
    project folder holds the id, the most recently written copy wins, because after a
    resume from a different folder Claude keeps appending to the file it already had.

.PARAMETER SessionId
    The session id. The caller has already checked that it is a well-formed id.
.PARAMETER ProjectsRoot
    Claude Code's projects folder, normally ~/.claude/projects.

.OUTPUTS
    The transcript's full path, or $null when no project folder holds it.
#>
function Find-HcClaudeTranscript {
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [Parameter(Mandatory)][string]$ProjectsRoot
    )

    if (-not (Test-Path -LiteralPath $ProjectsRoot -PathType Container)) { return $null }
    $fileName = "$SessionId.jsonl"
    $copies = foreach ($project in Get-ChildItem -LiteralPath $ProjectsRoot -Directory -ErrorAction SilentlyContinue) {
        $candidate = Join-Path $project.FullName $fileName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { Get-Item -LiteralPath $candidate }
    }
    $newest = $copies | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($newest) { return $newest.FullName }
    return $null
}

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

<#
.SYNOPSIS
    Reads this terminal's record and acts on Get-HcClaudeResumeDecision: resumes the session, clears stale labels, or does nothing.

.DESCRIPTION
    Runs once per shell, from the profile. Every failure is caught and reported on
    one line, because a broken profile step must never leave the user without a
    working shell.
#>
function Invoke-HcClaudeResume {
    if ([string]::IsNullOrWhiteSpace($env:HC_TERMINAL_ID)) { return }
    # Re-running the profile (`. $PROFILE`) in a shell that already resumed must not start Claude again.
    if ($global:HcClaudeResumeDone) { return }
    $global:HcClaudeResumeDone = $true

    try {
        $json = & hc get $env:HC_TERMINAL_ID --json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { return }
        $terminal = ($json -join "`n") | ConvertFrom-Json

        $decision = Get-HcClaudeResumeDecision -Terminal $terminal -ProcessId $PID -Environment @{
            HC_CLAUDE_RESUME = $env:HC_CLAUDE_RESUME
            CLAUDECODE       = $env:CLAUDECODE
        }
        $dim = if ($PSStyle) { $PSStyle.Dim } else { '' }
        $reset = if ($PSStyle) { $PSStyle.Reset } else { '' }

        switch ($decision.Action) {
            'resume' {
                $short = $decision.SessionId.Substring(0, 8)
                Write-Host "${dim}Resuming Claude session $short (herdr-core recovery). Set HC_CLAUDE_RESUME=0 to disable.${reset}"
                Set-Location -LiteralPath $decision.Cwd
                & claude --resume $decision.SessionId
            }
            'clear' {
                & hc label $env:HC_TERMINAL_ID claude.session= claude.cwd= claude.transcript= 2>$null | Out-Null
                Write-Host "${dim}hc-claude-resume: not resuming, $($decision.Reason); cleared the recorded session.${reset}"
            }
        }
    } catch {
        Write-Host "hc-claude-resume: $($_.Exception.Message)"
    }
}

Invoke-HcClaudeResume
