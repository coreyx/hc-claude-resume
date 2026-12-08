<#
.SYNOPSIS
    Resumes the Claude Code session a herdr-core terminal held, when that terminal comes back with a fresh shell.

.DESCRIPTION
    Dot-sourced from the PowerShell profile. herdr-core recovers a kept terminal
    after a core stop/start or a reboot by starting a new shell in it; it never
    reruns the program that was there. hc-claude-session.ps1 records the pane's
    Claude session as terminal labels, and herdr-core keeps those labels, so this
    script reads them back and runs `claude --resume <id>` in the recovered root
    shell. It finds the session's transcript by id and resumes in the session's
    own folder as the transcript records it, so a session moved with /cd comes
    back where it was.

    What it does with a recorded session depends on the mode in config.json beside
    this script (see Get-HcClaudeResumeMode):
      off - nothing; the pane is a plain shell, as Herdr leaves it.
      ask - asks [Y/n] in the pane first. This is the default.
      all - resumes straight away.
    HC_CLAUDE_RESUME=0 forces off. Outside a herdr-core terminal it returns at once.

    Every pane shell also starts an automatic backup snapshot when one is due (see
    Start-HcPaneSnapshot), whatever the mode.
#>

<#
.SYNOPSIS
    Reads the resume mode from the config file beside the installed scripts.

.DESCRIPTION
    The mode is kept in a file rather than an environment variable because a
    recovered shell inherits herdr-core's environment from when herdr-core started,
    so a later `setx` doesn't reach it. A file is read fresh by every shell.

    A missing file means the default, 'ask'. A file that can't be parsed, or names an
    unknown mode, also gives 'ask', along with a warning for the caller to print. The
    function prints nothing itself, so every case can be tested.

.PARAMETER ConfigPath
    The config file, normally config.json beside this script.

.OUTPUTS
    A hashtable with Mode ('off' | 'ask' | 'all') and Warning (a string, or $null).
#>
function Get-HcClaudeResumeMode {
    param([Parameter(Mandatory)][string]$ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return @{ Mode = 'ask'; Warning = $null }
    }
    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return @{ Mode = 'ask'; Warning = "can't read '$ConfigPath' ($($_.Exception.Message)); using mode 'ask'." }
    }
    $mode = if ($config -and $config.PSObject.Properties['mode']) { [string]$config.mode } else { '' }
    # -in compares case-insensitively, so "ALL" is accepted and written back lowercase.
    if ($mode -in 'off', 'ask', 'all') {
        return @{ Mode = $mode.ToLowerInvariant(); Warning = $null }
    }
    $problem = if ($mode) { "unknown mode '$mode'" } else { 'no mode set' }
    return @{ Mode = 'ask'; Warning = "$problem in '$ConfigPath'; using mode 'ask'. Use off, ask or all." }
}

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
    Returns the name Claude Code gives the project folder for a session folder.

.DESCRIPTION
    Claude Code files each session's transcript under ~/.claude/projects/<name>/,
    where <name> is the session folder's path with every character that isn't a
    letter or digit replaced by '-'. Comparing a folder's name with the transcript's
    project folder tells whether that folder is the session's own folder.
    Claude Code appears to shorten names past about 200 characters; such a folder
    simply never matches, and the caller falls back to the claude.cwd label.

.PARAMETER Path
    The folder path.
#>
function ConvertTo-HcClaudeProjectName {
    param([Parameter(Mandatory)][string]$Path)
    return $Path -replace '[^A-Za-z0-9]', '-'
}

<#
.SYNOPSIS
    Returns every folder a transcript line names in a cwd or relocatedCwd field, in order.

.DESCRIPTION
    A regex is used instead of parsing the JSON, because a large transcript can hold
    hundreds of thousands of lines. A false hit, such as a cwd inside a tool result,
    is harmless: a folder counts only if it exists and its project name matches the
    transcript's project folder.
#>
function Get-HcTranscriptLineFolders {
    param([string]$Line)

    if ([string]::IsNullOrEmpty($Line)) { return }
    if ($Line.IndexOf('"cwd"') -lt 0 -and $Line.IndexOf('"relocatedCwd"') -lt 0) { return }
    foreach ($match in [regex]::Matches($Line, '"(?:cwd|relocatedCwd)"\s*:\s*"((?:[^"\\]|\\.)*)"')) {
        try {
            [regex]::Unescape($match.Groups[1].Value)
        } catch {
        }
    }
}

<#
.SYNOPSIS
    Returns the folder a Claude Code session belongs to as of its latest transcript entry.

.DESCRIPTION
    This is the folder to resume in. It is not simply the last cwd in the transcript:
    each entry's cwd is Claude's shell folder at that moment, and that follows any
    command that cd's into a subfolder. The session's own folder is the one Claude
    files the transcript under. /cd moves the transcript and writes a `relocated`
    entry with relocatedCwd; a shell cd moves neither. So the answer is the most
    recent folder in the transcript whose project name equals the transcript's
    project folder and which still exists.

    Transcripts can reach hundreds of MB and the answer is almost always near the
    end, so only the last TailBytes are read first, then 16 and 128 times that. When
    no tail holds a match, for example because Claude's shell stayed in a subfolder
    throughout, the whole file is streamed instead.

.PARAMETER Path
    The transcript file, as found by Find-HcClaudeTranscript.
.PARAMETER TailBytes
    How much of the end of the file to read first. Tests pass a small value to
    exercise the wider tails and the full stream.

.OUTPUTS
    The session folder, or $null when no folder in the transcript qualifies.
#>
function Get-HcClaudeSessionFolder {
    param(
        [Parameter(Mandatory)][string]$Path,
        [long]$TailBytes = 1MB
    )

    $projectName = Split-Path -Leaf (Split-Path -Parent $Path)
    # The same few folders repeat on thousands of lines; test each one only once.
    $verdicts = @{}
    $qualifies = {
        param($Folder)
        if ([string]::IsNullOrEmpty($Folder)) { return $false }
        if (-not $verdicts.ContainsKey($Folder)) {
            $verdicts[$Folder] = ((ConvertTo-HcClaudeProjectName -Path $Folder) -eq $projectName) -and
                (Test-Path -LiteralPath $Folder -PathType Container)
        }
        return $verdicts[$Folder]
    }

    # ReadWrite sharing, in case a Claude still holds the file open.
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        # Widening tails: Claude's shell can sit in a subfolder for megabytes of
        # transcript, and reading a large tail is still far cheaper than the whole file.
        foreach ($window in @($TailBytes, ($TailBytes * 16), ($TailBytes * 128))) {
            if ($stream.Length -le $window) { break }
            [void]$stream.Seek(-$window, [IO.SeekOrigin]::End)
            $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $false, 65536, $true)
            $lines = $reader.ReadToEnd() -split "`r?`n"
            $reader.Dispose()
            # The first line is usually cut off mid-entry; the regex just finds nothing in it.
            for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                $folders = @(Get-HcTranscriptLineFolders -Line $lines[$i])
                for ($j = $folders.Count - 1; $j -ge 0; $j--) {
                    if (& $qualifies $folders[$j]) { return $folders[$j] }
                }
            }
        }
        [void]$stream.Seek(0, [IO.SeekOrigin]::Begin)

        $latest = $null
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $false, 65536, $true)
        while ($null -ne ($line = $reader.ReadLine())) {
            foreach ($folder in Get-HcTranscriptLineFolders -Line $line) {
                if (& $qualifies $folder) { $latest = $folder }
            }
        }
        $reader.Dispose()
        return $latest
    } finally {
        $stream.Dispose()
    }
}

<#
.SYNOPSIS
    Decides what the profile should do in this shell: resume, skip, or clear stale labels.

.DESCRIPTION
    It makes no hc calls and changes nothing; it only reads the file system, so
    every case can be tested with synthetic records and a fake projects folder.

    The transcript is found by session id, and the folder comes from it, because
    Claude Code's /cd moves a session and its transcript without any hook event. The
    claude.transcript label from earlier versions is ignored: it can name a file that
    has since moved, or one that never existed.

    skip   - resume is switched off (HC_CLAUDE_RESUME=0 or mode 'off'); this shell
             was started by Claude (CLAUDECODE); this is not the terminal's root
             shell (a nested pwsh); or no session is recorded.
    clear  - the recorded session can never be resumed and there is nowhere to
             start a new one: a malformed id; no transcript and no claude.cwd
             folder; or no session folder in the transcript and no claude.cwd
             folder either.
    resume - mode 'all': the session resumes in its own folder as of its latest
             entry (see Get-HcClaudeSessionFolder), or in claude.cwd when the
             transcript yields none.
             With Fresh set, the session has no transcript: Claude writes one only
             once something is typed, so a pane where Claude sat unused has none,
             and Claude deletes old ones. Its pane still ran Claude, so a new
             session starts in claude.cwd instead.
    ask    - mode 'ask': the same as 'resume', Fresh included, but the user is
             asked first. Because clear and skip are decided first, the prompt never
             offers a session that can't be resumed.

.PARAMETER Mode
    The resume mode from Get-HcClaudeResumeMode: 'off', 'ask' or 'all'.
.PARAMETER Terminal
    The terminal record from `hc get <t> --json`, as parsed by ConvertFrom-Json.
.PARAMETER ProcessId
    This shell's pid. Only the root shell, whose pid herdr-core records, may resume.
.PARAMETER Environment
    The environment values that affect the decision: HC_CLAUDE_RESUME and CLAUDECODE.
.PARAMETER ProjectsRoot
    Claude Code's projects folder, where transcripts are looked up.

.OUTPUTS
    A hashtable with Action ('resume' | 'ask' | 'skip' | 'clear'), Reason, SessionId, Cwd,
    Transcript and Fresh ($true when a new session is to start instead of a resume).
#>
function Get-HcClaudeResumeDecision {
    param(
        [Parameter(Mandatory)]$Terminal,
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][hashtable]$Environment,
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [Parameter(Mandatory)][ValidateSet('off', 'ask', 'all')][string]$Mode
    )

    # A session that can be resumed is offered in 'ask' mode, and resumed outright in 'all'.
    $resumeAction = if ($Mode -eq 'ask') { 'ask' } else { 'resume' }
    $decide = {
        param($Action, $Reason, $SessionId = $null, $Cwd = $null, $Transcript = $null, $Fresh = $false)
        @{ Action = $Action; Reason = $Reason; SessionId = $SessionId; Cwd = $Cwd; Transcript = $Transcript; Fresh = [bool]$Fresh }
    }

    if ([string]$Environment['HC_CLAUDE_RESUME'] -eq '0') {
        return & $decide 'skip' 'HC_CLAUDE_RESUME=0'
    }
    # The record is left alone, so switching the mode back later still resumes it.
    if ($Mode -eq 'off') {
        return & $decide 'skip' 'resume mode is off'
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

    $labelCwd = [string]$labels.'claude.cwd'
    if ($sessionId -notmatch '^[0-9a-fA-F-]{36}$') {
        return & $decide 'clear' "malformed session id '$sessionId'" $sessionId $labelCwd
    }

    $transcript = Find-HcClaudeTranscript -SessionId $sessionId -ProjectsRoot $ProjectsRoot
    if (-not $transcript) {
        if (-not [string]::IsNullOrEmpty($labelCwd) -and (Test-Path -LiteralPath $labelCwd -PathType Container)) {
            return & $decide $resumeAction 'no conversation to resume; starting a new session' $sessionId $labelCwd $null $true
        }
        return & $decide 'clear' "no transcript for this session under '$ProjectsRoot', and claude.cwd '$labelCwd' doesn't exist" $sessionId $labelCwd
    }

    $sessionFolder = Get-HcClaudeSessionFolder -Path $transcript
    if ($sessionFolder) {
        return & $decide $resumeAction 'folder from transcript' $sessionId $sessionFolder $transcript
    }
    if (-not [string]::IsNullOrEmpty($labelCwd) -and (Test-Path -LiteralPath $labelCwd -PathType Container)) {
        return & $decide $resumeAction 'folder from claude.cwd' $sessionId $labelCwd $transcript
    }
    return & $decide 'clear' "no folder for the session, and claude.cwd '$labelCwd' doesn't exist" $sessionId $labelCwd $transcript
}

<#
.SYNOPSIS
    Formats how long ago a time was, for the resume prompt: "5 min ago", "3 h ago" or "2 days ago".

.PARAMETER Time
    The time, such as a transcript's last write time.
.PARAMETER Now
    The current time. Tests pass a fixed value.
#>
function Format-HcClaudeAge {
    param(
        [Parameter(Mandatory)][datetime]$Time,
        [datetime]$Now = (Get-Date)
    )

    $age = $Now - $Time
    if ($age.TotalMinutes -lt 1) { return 'just now' }
    if ($age.TotalHours -lt 1) { return '{0} min ago' -f [int][math]::Floor($age.TotalMinutes) }
    if ($age.TotalHours -lt 48) { return '{0} h ago' -f [int][math]::Floor($age.TotalHours) }
    return '{0} days ago' -f [int][math]::Floor($age.TotalDays)
}

<#
.SYNOPSIS
    Asks whether to resume the session an 'ask' decision offers, and waits for the answer.

.DESCRIPTION
    Shows `Resume Claude session <id> in <folder>? (last active <age>) [Y/n]`, or
    for a Fresh decision `Start a new Claude session in <folder>? (session <id> had
    no conversation to resume) [Y/n]`, and reads single keys until one answers. Enter, y or Y mean yes; n, N, Esc and Ctrl+C
    mean no; anything else is ignored. There is no timeout: a pane nobody has looked
    at yet waits until someone does, which is the point of asking.

    Ctrl+C is read as a key for the length of the prompt, so it answers no instead
    of stopping the profile half way.

.PARAMETER Decision
    An 'ask' decision from Get-HcClaudeResumeDecision.

.OUTPUTS
    $true to resume, $false not to, or $null when nobody can answer: input is
    redirected or the shell isn't interactive. The caller then leaves the record alone.
#>
function Read-HcClaudeResumeAnswer {
    param([Parameter(Mandatory)][hashtable]$Decision)

    $nonInteractive = -not [Environment]::UserInteractive -or
        @([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-noni' }).Count -gt 0
    if ([Console]::IsInputRedirected -or $nonInteractive) { return $null }

    $short = $Decision.SessionId.Substring(0, 8)
    if ($Decision.Fresh) {
        Write-Host -NoNewline "Start a new Claude session in $($Decision.Cwd)? (session $short had no conversation to resume) [Y/n] "
    } else {
        $age = ''
        if ($Decision.Transcript -and (Test-Path -LiteralPath $Decision.Transcript -PathType Leaf)) {
            $age = " (last active $(Format-HcClaudeAge -Time (Get-Item -LiteralPath $Decision.Transcript).LastWriteTime))"
        }
        Write-Host -NoNewline "Resume Claude session $short in $($Decision.Cwd)?$age [Y/n] "
    }

    $savedCtrlC = [Console]::TreatControlCAsInput
    [Console]::TreatControlCAsInput = $true
    try {
        while ($true) {
            $key = [Console]::ReadKey($true)
            $isCtrlC = $key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)
            if ($key.Key -eq [ConsoleKey]::Enter -or $key.KeyChar -eq 'y') {
                Write-Host 'y'
                return $true
            }
            if ($key.KeyChar -eq 'n' -or $key.Key -eq [ConsoleKey]::Escape -or $isCtrlC) {
                Write-Host 'n'
                return $false
            }
        }
    } finally {
        [Console]::TreatControlCAsInput = $savedCtrlC
    }
}

<#
.SYNOPSIS
    Starts an automatic backup snapshot from a pane's shell, when one is due.

.DESCRIPTION
    Every new tab, split or recovered pane starts a shell that runs this, so the
    backups follow the layout as it changes, not only as Claude sessions start.
    hc-claude-snapshot.ps1 beside this script decides whether a snapshot is due and
    starts it in the background, so the shell isn't held up. Shells that Claude
    starts for its own commands (CLAUDECODE) are skipped. It prints nothing and
    swallows every error: a snapshot is never worth a broken shell.

.PARAMETER ScriptRoot
    The folder holding hc-claude-snapshot.ps1, hc-claude-backup.ps1 and config.json.
.PARAMETER BackupDir
    The backups folder.
.PARAMETER Environment
    The environment values that affect it: CLAUDECODE.

.OUTPUTS
    $true when a snapshot was started.
#>
function Start-HcPaneSnapshot {
    param(
        [string]$ScriptRoot = $PSScriptRoot,
        [string]$BackupDir = (Join-Path $HOME '.hc-claude-resume/backups'),
        [hashtable]$Environment = @{}
    )
    if (-not [string]::IsNullOrEmpty([string]$Environment['CLAUDECODE'])) { return $false }
    $helper = Join-Path $ScriptRoot 'hc-claude-snapshot.ps1'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { return $false }
    try {
        . $helper
        return [bool](Start-HcAutoSnapshot -ScriptRoot $ScriptRoot -BackupDir $BackupDir)
    } catch {
        return $false
    }
}

<#
.SYNOPSIS
    Reads this terminal's record and acts on Get-HcClaudeResumeDecision: resumes the session, clears stale labels, or does nothing.

.DESCRIPTION
    Runs once per shell, from the profile. Every failure is caught and reported on
    one line, because a broken profile step must never leave the user without a
    working shell.

    In 'ask' mode, answering no clears the record, so the next recovery doesn't ask
    about the same session again; the session can still be resumed by hand. When
    nobody can answer, the record is kept for a later recovery.

    A Fresh decision starts `claude` with no --resume in the session's folder. The
    new session's SessionStart hook then records it on the pane in place of the old one.
#>
function Invoke-HcClaudeResume {
    if ([string]::IsNullOrWhiteSpace($env:HC_TERMINAL_ID)) { return }
    # Re-running the profile (`. $PROFILE`) in a shell that already resumed must not start Claude again.
    if ($global:HcClaudeResumeDone) { return }
    $global:HcClaudeResumeDone = $true

    # Before the decision is acted on: a resume holds this shell until Claude exits.
    $null = Start-HcPaneSnapshot -Environment @{ CLAUDECODE = $env:CLAUDECODE }

    try {
        $dim = if ($PSStyle) { $PSStyle.Dim } else { '' }
        $reset = if ($PSStyle) { $PSStyle.Reset } else { '' }

        $json = & hc get $env:HC_TERMINAL_ID --json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { return }
        $terminal = ($json -join "`n") | ConvertFrom-Json

        $modeSetting = Get-HcClaudeResumeMode -ConfigPath (Join-Path $PSScriptRoot 'config.json')
        if ($modeSetting.Warning) { Write-Host "hc-claude-resume: $($modeSetting.Warning)" }
        $mode = $modeSetting.Mode

        # Claude Code keeps its data under CLAUDE_CONFIG_DIR when that is set, else ~/.claude.
        $configDir = if ([string]::IsNullOrEmpty($env:CLAUDE_CONFIG_DIR)) { Join-Path $HOME '.claude' } else { $env:CLAUDE_CONFIG_DIR }
        $decision = Get-HcClaudeResumeDecision -Mode $mode -Terminal $terminal -ProcessId $PID -ProjectsRoot (Join-Path $configDir 'projects') -Environment @{
            HC_CLAUDE_RESUME = $env:HC_CLAUDE_RESUME
            CLAUDECODE       = $env:CLAUDECODE
        }

        $resume = {
            $short = $decision.SessionId.Substring(0, 8)
            if ($decision.Fresh) {
                Write-Host "${dim}Starting a new Claude session in $($decision.Cwd) (herdr-core recovery, resume mode: $mode); session $short had no conversation to resume.${reset}"
                Set-Location -LiteralPath $decision.Cwd
                & claude
            } else {
                Write-Host "${dim}Resuming Claude session $short in $($decision.Cwd) (herdr-core recovery, resume mode: $mode).${reset}"
                Set-Location -LiteralPath $decision.Cwd
                & claude --resume $decision.SessionId
            }
        }
        $clearRecord = { & hc label $env:HC_TERMINAL_ID claude.session= claude.cwd= claude.transcript= 2>$null | Out-Null }

        switch ($decision.Action) {
            'resume' { & $resume }
            'ask' {
                $answer = Read-HcClaudeResumeAnswer -Decision $decision
                if ($answer -eq $true) {
                    & $resume
                } elseif ($answer -eq $false -and $decision.Fresh) {
                    & $clearRecord
                    Write-Host "${dim}hc-claude-resume: no new session started; forgot the session and left a shell.${reset}"
                } elseif ($answer -eq $false) {
                    & $clearRecord
                    Write-Host "${dim}hc-claude-resume: not resuming; forgot the session. To resume it later: claude --resume $($decision.SessionId)${reset}"
                } else {
                    Write-Host "${dim}hc-claude-resume: not resuming, nobody to ask in this shell; kept the recorded session.${reset}"
                }
            }
            'clear' {
                & $clearRecord
                Write-Host "${dim}hc-claude-resume: not resuming, $($decision.Reason); cleared the recorded session.${reset}"
            }
        }
    } catch {
        Write-Host "hc-claude-resume: $($_.Exception.Message)"
    }
}

Invoke-HcClaudeResume
