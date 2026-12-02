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
    Returns the folder one transcript line records, or $null when it records none.

.DESCRIPTION
    Most transcript entries carry the session's folder at that moment in a top-level
    `cwd`. A /cd writes a `relocated` entry whose `relocatedCwd` is the new folder.
    Only top-level fields count: tool results nested inside an entry can contain
    their own `cwd`, which says nothing about the session.

    The cheap substring test keeps a large transcript from being parsed line by line.
    A line that doesn't parse, such as one cut off at the start of a tail read, is
    skipped.
#>
function Get-HcTranscriptLineFolder {
    param([string]$Line)

    if ([string]::IsNullOrEmpty($Line)) { return $null }
    if ($Line.IndexOf('"cwd"') -lt 0 -and $Line.IndexOf('"relocatedCwd"') -lt 0) { return $null }
    try {
        $entry = $Line | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $null
    }
    if ($entry -isnot [pscustomobject]) { return $null }
    if ($entry.type -eq 'relocated' -and -not [string]::IsNullOrEmpty([string]$entry.relocatedCwd)) {
        return [string]$entry.relocatedCwd
    }
    if (-not [string]::IsNullOrEmpty([string]$entry.cwd)) { return [string]$entry.cwd }
    return $null
}

<#
.SYNOPSIS
    Returns the folder a Claude Code session was last in, read from its transcript.

.DESCRIPTION
    The session's latest folder is where it should resume, including after a /cd,
    which no hook reports. Transcripts can reach tens of MB, and the answer is almost
    always near the end, so only the last TailBytes are read first. When the tail holds
    no folder, for example because one very long tool result fills it, the whole file
    is streamed instead.

.PARAMETER Path
    The transcript file.
.PARAMETER TailBytes
    How much of the end of the file to read first.

.OUTPUTS
    The folder as recorded, or $null when the transcript records none.
#>
function Get-HcClaudeTranscriptCwd {
    param(
        [Parameter(Mandatory)][string]$Path,
        [long]$TailBytes = 1MB
    )

    # ReadWrite sharing, in case a Claude still holds the file open.
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        if ($stream.Length -gt $TailBytes) {
            [void]$stream.Seek(-$TailBytes, [IO.SeekOrigin]::End)
            $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $false, 65536, $true)
            $lines = $reader.ReadToEnd() -split "`r?`n"
            $reader.Dispose()
            for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                $folder = Get-HcTranscriptLineFolder -Line $lines[$i]
                if ($folder) { return $folder }
            }
            [void]$stream.Seek(0, [IO.SeekOrigin]::Begin)
        }

        # Streaming the whole file: remember the last few candidate lines and parse only
        # those at the end, rather than every line that mentions a folder.
        $candidates = [Collections.Generic.Queue[string]]::new()
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $false, 65536, $true)
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.IndexOf('"cwd"') -ge 0 -or $line.IndexOf('"relocatedCwd"') -ge 0) {
                $candidates.Enqueue($line)
                if ($candidates.Count -gt 20) { [void]$candidates.Dequeue() }
            }
        }
        $reader.Dispose()
        $recent = $candidates.ToArray()
        for ($i = $recent.Count - 1; $i -ge 0; $i--) {
            $folder = Get-HcTranscriptLineFolder -Line $recent[$i]
            if ($folder) { return $folder }
        }
        return $null
    } finally {
        $stream.Dispose()
    }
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
