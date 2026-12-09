<#
.SYNOPSIS
    Regression checks for hc-claude-resume: the resume decision and modes (a new session for
    a pane with nothing to resume included), the snapshot each pane shell starts, the hook
    against a throwaway herdr-core terminal, the resume step itself, and the installer.

.DESCRIPTION
    Run from anywhere with `pwsh -NoProfile -File scratch/test_hc_claude_resume.ps1`.
    Needs hc on PATH and a running herdr-core. Prints PASS/FAIL per check and exits
    1 when any check fails. It never touches the real settings.json or profile: the
    scripts run from a temp copy and the installer only edits temp files. The
    throwaway terminal `hcr-test` is always removed, even when a check throws.
    All session ids and paths are synthetic, and transcripts live in a fake Claude
    config folder, so real transcripts are never read.
#>
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) ('hcr-test-' + [guid]::NewGuid())
$script:Failures = 0
$terminalName = 'hcr-test'
$sessionId = '00000000-0000-4000-8000-000000000001'
$otherSessionId = '00000000-0000-4000-8000-000000000002'

<#
.SYNOPSIS
    Records one check: prints PASS or FAIL with its name and, on failure, what was seen.
#>
function Assert-Check {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        Write-Host "PASS  $Name"
    } else {
        $script:Failures++
        Write-Host "FAIL  $Name $Detail"
    }
}

<#
.SYNOPSIS
    Pipes a JSON payload into the copied hook with HC_TERMINAL_ID set as given, and returns its stdout and exit code.
#>
function Invoke-Hook {
    param($Payload, [string]$TerminalId = $terminalName, [switch]$SkipAncestryCheck)
    $text = if ($Payload -is [string]) { $Payload } else { $Payload | ConvertTo-Json -Compress }
    $previous = $env:HC_TERMINAL_ID
    $env:HC_TERMINAL_ID = $TerminalId
    try {
        $hookArgs = @('-NoProfile', '-File', (Join-Path $work 'hc-claude-session.ps1'))
        if ($SkipAncestryCheck) { $hookArgs += '-SkipAncestryCheck' }
        $stdout = $text | & pwsh @hookArgs
        return @{ Stdout = ($stdout -join "`n"); ExitCode = $LASTEXITCODE }
    } finally {
        $env:HC_TERMINAL_ID = $previous
    }
}

<#
.SYNOPSIS
    Returns the throwaway terminal's labels.
#>
function Get-TestLabels {
    return (hc get $terminalName --json | ConvertFrom-Json).labels
}

<#
.SYNOPSIS
    Polls the throwaway terminal's screen until it contains the text, for up to the given seconds.
.OUTPUTS
    The screen text when found, otherwise $null.
#>
function Wait-ForScreen {
    param([string]$Text, [int]$Seconds = 15)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $screen = (hc read $terminalName --lines 50) -join "`n"
        if ($screen.Contains($Text)) { return $screen }
        Start-Sleep -Milliseconds 250
    }
    return $null
}

<#
.SYNOPSIS
    Ends and removes the throwaway terminal if it exists; errors are ignored so cleanup always finishes.
#>
function Remove-TestTerminal {
    hc kill $terminalName 2>$null | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        hc rm $terminalName 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
}

try {
    New-Item -ItemType Directory -Path $work | Out-Null
    Copy-Item (Join-Path $repo 'hc-claude-session.ps1'), (Join-Path $repo 'hc-claude-resume.ps1'), (Join-Path $repo 'hc-claude-snapshot.ps1') $work
    # A fake home, so the resume step's snapshots go to a temp backups folder, and a
    # stand-in backup script that records each start and, like the real one, removes the lock.
    $fakeHome = Join-Path $work 'home'
    $fakeBackups = Join-Path $fakeHome '.hc-claude-resume/backups'
    $snapMarker = Join-Path $work 'snapshot-started.txt'
    New-Item -ItemType Directory -Path $fakeBackups | Out-Null
    Set-Content -LiteralPath (Join-Path $work 'hc-claude-backup.ps1') -Value "Remove-Item -LiteralPath '$(Join-Path $fakeBackups '.snapshot.lock')' -ErrorAction SilentlyContinue; Set-Content -LiteralPath '$snapMarker' -Value (`$args -join ' ')"
    $waitForSnapshot = {
        param([int]$Seconds = 8)
        $deadline = (Get-Date).AddSeconds($Seconds)
        while (-not (Test-Path -LiteralPath $snapMarker) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        Test-Path -LiteralPath $snapMarker
    }

    # --- 1. Resume decision -------------------------------------------------------
    Write-Host '# Get-HcClaudeResumeDecision'
    # Cleared so dot-sourcing defines the functions without running the resume step here.
    $savedTerminal = $env:HC_TERMINAL_ID
    $env:HC_TERMINAL_ID = ''
    . (Join-Path $work 'hc-claude-resume.ps1')
    $env:HC_TERMINAL_ID = $savedTerminal

    # A fake Claude config folder. Project folders are named the way Claude Code names
    # them, so the session-folder match works exactly as it does on real transcripts.
    $configDir = Join-Path $work 'config'
    $projectsRoot = Join-Path $configDir 'projects'
    $sessionFolder = Join-Path $work 'project'
    $movedFolder = Join-Path $work 'moved'
    $deletedFolder = Join-Path $work 'deleted'
    New-Item -ItemType Directory -Path $sessionFolder, (Join-Path $movedFolder 'sub'), $projectsRoot | Out-Null

    <#
    .SYNOPSIS
        Writes a synthetic transcript for a session under the project folder of $ProjectOf and returns its path.
    .DESCRIPTION
        Each entry is a folder path, written as a `cwd` entry, or '>' plus a path for a
        /cd `relocated` entry. Raw lines can be passed with -Extra, appended at the end.
    #>
    function New-TestTranscript {
        param([string]$Id, [string]$ProjectOf, [string[]]$Folders, [string[]]$Extra = @())
        $dir = Join-Path $projectsRoot (ConvertTo-HcClaudeProjectName -Path $ProjectOf)
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $entries = foreach ($folder in $Folders) {
            if ($folder.StartsWith('>')) {
                @{ type = 'relocated'; relocatedCwd = $folder.Substring(1); sessionId = $Id } | ConvertTo-Json -Compress
            } else {
                @{ type = 'user'; cwd = $folder; sessionId = $Id } | ConvertTo-Json -Compress
            }
        }
        $path = Join-Path $dir "$Id.jsonl"
        [IO.File]::WriteAllLines($path, [string[]](@($entries) + $Extra))
        return $path
    }

    $idFor = { param([int]$n) '00000000-0000-4000-8000-{0:D12}' -f $n }
    $transcript = New-TestTranscript -Id $sessionId -ProjectOf $sessionFolder -Folders $sessionFolder
    $idMoved = & $idFor 11
    $movedTranscript = New-TestTranscript -Id $idMoved -ProjectOf $movedFolder -Folders $movedFolder
    $idShellCd = & $idFor 12
    $shellCdTranscript = New-TestTranscript -Id $idShellCd -ProjectOf $movedFolder -Folders $movedFolder, (Join-Path $movedFolder 'sub'), (Join-Path $movedFolder 'sub')
    $idRelocated = & $idFor 13
    $null = New-TestTranscript -Id $idRelocated -ProjectOf $movedFolder -Folders $sessionFolder, ">$movedFolder"
    $idNoMatch = & $idFor 14
    $null = New-TestTranscript -Id $idNoMatch -ProjectOf $movedFolder -Folders (Join-Path $movedFolder 'sub')
    $idDeleted = & $idFor 15
    $null = New-TestTranscript -Id $idDeleted -ProjectOf $deletedFolder -Folders $deletedFolder
    $idMissing = & $idFor 16
    $idCopies = & $idFor 17
    $olderCopy = New-TestTranscript -Id $idCopies -ProjectOf $sessionFolder -Folders $sessionFolder
    (Get-Item -LiteralPath $olderCopy).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddHours(-1)
    $newerCopy = New-TestTranscript -Id $idCopies -ProjectOf $movedFolder -Folders $movedFolder
    $idLarge = & $idFor 18
    $longLine = @{ type = 'tool'; content = ('x' * 2MB) } | ConvertTo-Json -Compress
    $largeTranscript = New-TestTranscript -Id $idLarge -ProjectOf $movedFolder -Folders $movedFolder, (Join-Path $movedFolder 'sub') -Extra $longLine

    $record = {
        param([hashtable]$Labels, [int]$TerminalPid = 100)
        [pscustomobject]@{ pid = $TerminalPid; labels = [pscustomobject]$Labels }
    }
    $labelsFor = {
        param([string]$Id, [string]$Cwd = $sessionFolder)
        # claude.transcript names a file that doesn't exist, as stale labels from older versions can.
        @{ 'claude.session' = $Id; 'claude.cwd' = $Cwd; 'claude.transcript' = (Join-Path $work 'stale.jsonl') }
    }
    # Mode 'all' by default, so the cases below test the path that resumes straight away.
    $decide = {
        param($Terminal, [hashtable]$Environment = @{}, [string]$Mode = 'all')
        Get-HcClaudeResumeDecision -Terminal $Terminal -ProcessId 100 -Environment $Environment -ProjectsRoot $projectsRoot -Mode $Mode
    }
    $good = & $labelsFor $sessionId
    $cases = @(
        @{ Name = 'no label skips'; Terminal = (& $record @{}); Env = @{}; Expect = 'skip' }
        @{ Name = 'HC_CLAUDE_RESUME=0 skips'; Terminal = (& $record $good); Env = @{ HC_CLAUDE_RESUME = '0' }; Expect = 'skip' }
        @{ Name = 'CLAUDECODE skips'; Terminal = (& $record $good); Env = @{ CLAUDECODE = '1' }; Expect = 'skip' }
        @{ Name = 'pid mismatch skips'; Terminal = (& $record $good 999); Env = @{}; Expect = 'skip' }
        @{ Name = 'malformed id clears'; Terminal = (& $record (& $labelsFor 'not-a-session')); Env = @{}; Expect = 'clear' }
        @{ Name = 'no transcript and claude.cwd gone clears'; Terminal = (& $record (& $labelsFor $idMissing (Join-Path $work 'gone'))); Env = @{}; Expect = 'clear' }
        @{ Name = 'no transcript and no claude.cwd clears'; Terminal = (& $record @{ 'claude.session' = $idMissing }); Env = @{}; Expect = 'clear' }
        @{ Name = 'no session folder and claude.cwd gone clears'; Terminal = (& $record (& $labelsFor $idNoMatch (Join-Path $work 'gone'))); Env = @{}; Expect = 'clear' }
        @{ Name = 'valid record resumes'; Terminal = (& $record $good); Env = @{}; Expect = 'resume' }
    )
    foreach ($case in $cases) {
        $decision = & $decide $case.Terminal $case.Env
        Assert-Check "decision: $($case.Name)" ($decision.Action -eq $case.Expect) "(got $($decision.Action): $($decision.Reason))"
    }
    $decision = & $decide (& $record $good)
    Assert-Check 'decision: resume carries session id, folder and transcript' ($decision.SessionId -eq $sessionId -and $decision.Cwd -eq $sessionFolder -and $decision.Transcript -eq $transcript -and -not $decision.Fresh)
    $decision = & $decide (& $record (& $labelsFor $idMissing))
    Assert-Check 'decision: no transcript, with claude.cwd there, starts a new session in it (all)' ($decision.Action -eq 'resume' -and $decision.Fresh -and $decision.Cwd -eq $sessionFolder -and $decision.SessionId -eq $idMissing) "(got $($decision.Action), fresh $($decision.Fresh): $($decision.Reason))"

    $folderCases = @(
        @{ Name = 'moved transcript resumes in the new folder'; Id = $idMoved; Cwd = $movedFolder; Reason = 'folder from transcript'; Transcript = $movedTranscript }
        @{ Name = 'shell cd into a subfolder is ignored'; Id = $idShellCd; Cwd = $movedFolder; Reason = 'folder from transcript' }
        @{ Name = '/cd as the last entry gives the relocated folder'; Id = $idRelocated; Cwd = $movedFolder; Reason = 'folder from transcript' }
        @{ Name = 'no matching folder falls back to claude.cwd'; Id = $idNoMatch; Cwd = $sessionFolder; Reason = 'folder from claude.cwd' }
        @{ Name = 'deleted session folder falls back to claude.cwd'; Id = $idDeleted; Cwd = $sessionFolder; Reason = 'folder from claude.cwd' }
        @{ Name = 'two copies: the newer transcript wins'; Id = $idCopies; Cwd = $movedFolder; Reason = 'folder from transcript'; Transcript = $newerCopy }
        @{ Name = 'large transcript: folder behind a 2 MB line'; Id = $idLarge; Cwd = $movedFolder; Reason = 'folder from transcript' }
    )
    foreach ($case in $folderCases) {
        $decision = & $decide (& $record (& $labelsFor $case.Id))
        $ok = $decision.Action -eq 'resume' -and $decision.Cwd -eq $case.Cwd -and $decision.Reason -eq $case.Reason
        if ($case.Transcript) { $ok = $ok -and $decision.Transcript -eq $case.Transcript }
        Assert-Check "decision: $($case.Name)" $ok "(got $($decision.Action) in '$($decision.Cwd)': $($decision.Reason))"
    }
    Assert-Check 'decision: a stale claude.transcript label is ignored' ((& $decide (& $record (& $labelsFor $idMoved))).Action -eq 'resume')

    Write-Host '# Resume modes'
    $modeCases = @(
        @{ Name = 'off'; Mode = 'off' }
        @{ Name = 'ask'; Mode = 'ask' }
        @{ Name = 'all'; Mode = 'all' }
        @{ Name = 'ALL'; Mode = 'all' }
    )
    $modePath = Join-Path $work 'mode-test.json'
    Assert-Check 'mode: a missing file gives ask with no warning' ((Get-HcClaudeResumeMode -ConfigPath $modePath).Mode -eq 'ask' -and -not (Get-HcClaudeResumeMode -ConfigPath $modePath).Warning)
    foreach ($case in $modeCases) {
        Set-Content -LiteralPath $modePath -Value "{ `"mode`": `"$($case.Name)`" }"
        $setting = Get-HcClaudeResumeMode -ConfigPath $modePath
        Assert-Check "mode: '$($case.Name)' reads as $($case.Mode)" ($setting.Mode -eq $case.Mode -and -not $setting.Warning) "(got $($setting.Mode), warning '$($setting.Warning)')"
    }
    foreach ($bad in '{ not json', '{ "mode": "sometimes" }') {
        Set-Content -LiteralPath $modePath -Value $bad
        $setting = Get-HcClaudeResumeMode -ConfigPath $modePath
        Assert-Check "mode: '$bad' gives ask with a warning" ($setting.Mode -eq 'ask' -and $setting.Warning) "(got $($setting.Mode), warning '$($setting.Warning)')"
    }

    $resumable = & $record $good
    $modeDecisions = @(
        @{ Name = 'off skips a resumable record'; Mode = 'off'; Env = @{}; Expect = 'skip' }
        @{ Name = 'ask offers a resumable record'; Mode = 'ask'; Env = @{}; Expect = 'ask' }
        @{ Name = 'all resumes a resumable record'; Mode = 'all'; Env = @{}; Expect = 'resume' }
        @{ Name = 'HC_CLAUDE_RESUME=0 skips under ask'; Mode = 'ask'; Env = @{ HC_CLAUDE_RESUME = '0' }; Expect = 'skip' }
        @{ Name = 'HC_CLAUDE_RESUME=0 skips under all'; Mode = 'all'; Env = @{ HC_CLAUDE_RESUME = '0' }; Expect = 'skip' }
    )
    foreach ($case in $modeDecisions) {
        $decision = & $decide $resumable $case.Env $case.Mode
        Assert-Check "decision: $($case.Name)" ($decision.Action -eq $case.Expect) "(got $($decision.Action): $($decision.Reason))"
    }
    $decision = & $decide $resumable @{} 'ask'
    Assert-Check 'decision: ask carries the session, folder and transcript' ($decision.SessionId -eq $sessionId -and $decision.Cwd -eq $sessionFolder -and $decision.Transcript -eq $transcript)
    Assert-Check 'decision: ask still clears a malformed id' ((& $decide (& $record (& $labelsFor 'not-a-session')) @{} 'ask').Action -eq 'clear')
    $decision = & $decide (& $record (& $labelsFor $idMissing)) @{} 'ask'
    Assert-Check 'decision: ask offers a new session for a session with no transcript' ($decision.Action -eq 'ask' -and $decision.Fresh -and $decision.Cwd -eq $sessionFolder)
    Assert-Check 'decision: ask still clears a session with no transcript and no folder' ((& $decide (& $record (& $labelsFor $idMissing (Join-Path $work 'gone'))) @{} 'ask').Action -eq 'clear')
    Assert-Check 'decision: ask with a transcript is not fresh' (-not (& $decide $resumable @{} 'ask').Fresh)

    Write-Host '# Start-HcPaneSnapshot'
    $started = Start-HcPaneSnapshot -ScriptRoot $work -BackupDir $fakeBackups -Environment @{ CLAUDECODE = '1' }
    Assert-Check 'pane snapshot: a shell started by Claude starts none' (-not $started -and -not (& $waitForSnapshot 2))
    $started = Start-HcPaneSnapshot -ScriptRoot $work -BackupDir $fakeBackups
    Assert-Check 'pane snapshot: a pane shell starts one' ($started -and (& $waitForSnapshot) -and (Get-Content -LiteralPath $snapMarker -Raw).Trim().StartsWith("-Export -Auto -BackupDir $fakeBackups -SearchPath "))
    Remove-Item -LiteralPath $snapMarker
    $noHelper = Join-Path $work 'no-helper'
    New-Item -ItemType Directory -Path $noHelper | Out-Null
    Assert-Check 'pane snapshot: with no helper beside the script, nothing happens' (-not (Start-HcPaneSnapshot -ScriptRoot $noHelper -BackupDir $fakeBackups))

    Write-Host '# Get-HcClaudeSessionFolder and ConvertTo-HcClaudeProjectName'
    Assert-Check 'project name replaces every non-alphanumeric character' ((ConvertTo-HcClaudeProjectName -Path 'C:\Users\x\my.repo') -eq 'C--Users-x-my-repo')
    $threw = $false
    try { $tailFolder = Get-HcClaudeSessionFolder -Path $shellCdTranscript -TailBytes 30 } catch { $threw = $true }
    Assert-Check 'a tail that starts mid-line does not throw' (-not $threw -and $tailFolder -eq $movedFolder)
    # Tails of 100 bytes, 1.6 KB and 12.8 KB all fall inside the 2 MB line, so this takes the whole-file stream.
    Assert-Check 'whole-file stream finds the folder when no tail does' ((Get-HcClaudeSessionFolder -Path $largeTranscript -TailBytes 100) -eq $movedFolder)

    # --- 2. Hook against a throwaway terminal -------------------------------------
    Write-Host '# hc-claude-session.ps1 against a throwaway terminal'
    Remove-TestTerminal
    hc run --bg --keep --name $terminalName -- pwsh -NoProfile -NoExit | Out-Null
    Assert-Check 'throwaway terminal started' ($LASTEXITCODE -eq 0)
    $null = Wait-ForScreen -Text 'PS ' -Seconds 15

    $start = @{ hook_event_name = 'SessionStart'; session_id = $sessionId; cwd = $sessionFolder; transcript_path = $transcript; source = 'startup' }
    $result = Invoke-Hook $start
    Assert-Check 'SessionStart from outside the root shell is not labeled' (-not (Get-TestLabels).'claude.session')
    Assert-Check 'SessionStart exits 0 with no stdout' ($result.ExitCode -eq 0 -and -not $result.Stdout)

    # A transcript label left by an older version must be blanked, not kept.
    hc label $terminalName "claude.transcript=$(Join-Path $work 'stale.jsonl')" | Out-Null
    $null = Invoke-Hook $start -SkipAncestryCheck
    $labels = Get-TestLabels
    Assert-Check 'SessionStart labels the session and folder' ($labels.'claude.session' -eq $sessionId -and $labels.'claude.cwd' -eq $sessionFolder)
    Assert-Check 'SessionStart blanks claude.transcript' (-not $labels.'claude.transcript')

    $null = Invoke-Hook @{ hook_event_name = 'SessionEnd'; session_id = $sessionId; reason = 'other' }
    Assert-Check 'SessionEnd reason=other keeps the labels' ((Get-TestLabels).'claude.session' -eq $sessionId)

    $null = Invoke-Hook @{ hook_event_name = 'SessionEnd'; session_id = $sessionId; reason = 'clear' }
    Assert-Check 'SessionEnd reason=clear keeps the labels' ((Get-TestLabels).'claude.session' -eq $sessionId)

    $null = Invoke-Hook @{ hook_event_name = 'SessionEnd'; session_id = $otherSessionId; reason = 'prompt_input_exit' }
    Assert-Check 'SessionEnd for a different session keeps the labels' ((Get-TestLabels).'claude.session' -eq $sessionId)

    $result = Invoke-Hook @{ hook_event_name = 'SessionEnd'; session_id = $sessionId; reason = 'prompt_input_exit' }
    $labels = Get-TestLabels
    Assert-Check 'SessionEnd prompt_input_exit clears the labels' (-not $labels.'claude.session' -and -not $labels.'claude.cwd' -and -not $labels.'claude.transcript')
    Assert-Check 'SessionEnd exits 0 with no stdout' ($result.ExitCode -eq 0 -and -not $result.Stdout)

    # --- 3. Hook ignores bad input ------------------------------------------------
    Write-Host '# hc-claude-session.ps1 with bad input'
    $badInputs = @(
        @{ Name = 'empty stdin'; Payload = ''; Terminal = $terminalName }
        @{ Name = 'invalid JSON'; Payload = 'not json'; Terminal = $terminalName }
        @{ Name = 'subagent payload'; Payload = @{ hook_event_name = 'SessionStart'; session_id = $otherSessionId; agent_id = 'agent-example'; cwd = $sessionFolder; transcript_path = $transcript }; Terminal = $terminalName }
        @{ Name = 'no HC_TERMINAL_ID'; Payload = $start; Terminal = '' }
    )
    foreach ($bad in $badInputs) {
        $result = Invoke-Hook $bad.Payload -TerminalId $bad.Terminal -SkipAncestryCheck
        Assert-Check "hook: $($bad.Name) exits 0 with no stdout" ($result.ExitCode -eq 0 -and -not $result.Stdout) "(exit $($result.ExitCode), stdout '$($result.Stdout)')"
    }
    Assert-Check 'hook: bad input leaves the terminal unlabeled' (-not (Get-TestLabels).'claude.session')

    # --- Resume step in the recovered-shell position ------------------------------
    Write-Host '# hc-claude-resume.ps1 in the throwaway terminal'
    $resumeScript = Join-Path $work 'hc-claude-resume.ps1'
    # The step reads its mode from config.json beside the script; 'all' resumes without asking.
    $modeFile = Join-Path $work 'config.json'
    Set-Content -LiteralPath $modeFile -Value '{ "mode": "all" }'
    # The shell-cd session: its transcript gives the moved folder, while claude.cwd names
    # another one and Claude's shell last sat in a subfolder. Only the moved folder is right.
    hc label $terminalName "claude.session=$idShellCd" "claude.cwd=$sessionFolder" "claude.transcript=$(Join-Path $work 'stale.jsonl')" | Out-Null
    # A stand-in claude: the step must call it with --resume <id> from the session folder.
    # CLAUDE_CONFIG_DIR points the step at the fake projects folder, never the real one.
    # HOME is the fake home, so the step's snapshots never touch the real backups folder.
    hc send $terminalName "Set-Variable -Name HOME -Value '$fakeHome' -Force -Scope Global; `$env:CLAUDE_CONFIG_DIR = '$configDir'; function claude { 'FAKE-CLAUDE ' + (`$args -join ' ') + ' AT ' + (Get-Location).Path }; . '$resumeScript'" | Out-Null
    $screen = Wait-ForScreen -Text "FAKE-CLAUDE --resume $idShellCd AT $movedFolder"
    Assert-Check 'resume step runs claude --resume <id> in the folder from the transcript' ($null -ne $screen)
    Assert-Check 'resume step prints the resume notice with the folder' ($null -ne $screen -and $screen.Contains("Resuming Claude session 00000000 in $movedFolder"))
    $paneSnapArgs = if (& $waitForSnapshot) { (Get-Content -LiteralPath $snapMarker -Raw).Trim() } else { '' }
    Assert-Check 'resume step starts a snapshot from the pane shell' ($paneSnapArgs.StartsWith("-Export -Auto -BackupDir $fakeBackups -SearchPath "))
    # A pane shell's own background processes can be given a PATH without hc on it.
    Assert-Check 'resume step passes on a PATH that has hc on it' ($paneSnapArgs.Contains((Split-Path -Parent (Get-Command hc).Source)))

    # Mode 'ask': the step prompts, and the answer decides. Clear-Host keeps an earlier
    # step's output from satisfying the next wait.
    Set-Content -LiteralPath $modeFile -Value '{ "mode": "ask" }'
    $rerun = "Clear-Host; `$global:HcClaudeResumeDone = `$null; . '$resumeScript'"
    $prompt = "Resume Claude session 00000000 in ${movedFolder}?"
    foreach ($key in 'enter', 'y') {
        hc label $terminalName "claude.session=$idShellCd" "claude.cwd=$sessionFolder" | Out-Null
        hc send $terminalName $rerun | Out-Null
        $screen = Wait-ForScreen -Text '[Y/n]'
        Assert-Check "ask: the prompt names the session and folder ($key)" ($null -ne $screen -and $screen.Contains($prompt) -and $screen.Contains('(last active ')) "(screen: $screen)"
        hc keys $terminalName $key | Out-Null
        $screen = Wait-ForScreen -Text "FAKE-CLAUDE --resume $idShellCd AT $movedFolder"
        Assert-Check "ask: $key resumes in the session folder" ($null -ne $screen -and $screen.Contains('resume mode: ask'))
    }

    hc send $terminalName $rerun | Out-Null
    $null = Wait-ForScreen -Text '[Y/n]'
    hc keys $terminalName n | Out-Null
    $screen = Wait-ForScreen -Text 'forgot the session'
    Assert-Check 'ask: n does not resume' ($null -ne $screen -and -not $screen.Contains('FAKE-CLAUDE'))
    Assert-Check 'ask: n shows the command to resume by hand' ($null -ne $screen -and $screen.Contains("claude --resume $idShellCd"))
    Assert-Check 'ask: n clears the record' (-not (Get-TestLabels).'claude.session')

    # Mode 'off': no prompt, no resume, and the record stays for a later mode change.
    Set-Content -LiteralPath $modeFile -Value '{ "mode": "off" }'
    hc label $terminalName "claude.session=$idShellCd" "claude.cwd=$sessionFolder" | Out-Null
    hc send $terminalName "$rerun; 'OFF-DONE'" | Out-Null
    $screen = Wait-ForScreen -Text 'OFF-DONE'
    Assert-Check 'off: no prompt and no resume' ($null -ne $screen -and -not $screen.Contains('[Y/n]') -and -not $screen.Contains('FAKE-CLAUDE'))
    Assert-Check 'off: the record is kept' ((Get-TestLabels).'claude.session' -eq $idShellCd)

    # A shell Claude starts for its own commands carries CLAUDECODE, and starts no snapshot.
    # The 'off' run above started one; let it land first, so it can't be mistaken for this one.
    $null = & $waitForSnapshot
    Start-Sleep -Seconds 1
    Remove-Item -LiteralPath $snapMarker -ErrorAction SilentlyContinue
    hc send $terminalName "Clear-Host; `$env:CLAUDECODE = '1'; `$global:HcClaudeResumeDone = `$null; . '$resumeScript'; Remove-Item Env:CLAUDECODE; 'CLAUDECODE-DONE'" | Out-Null
    $screen = Wait-ForScreen -Text 'CLAUDECODE-DONE'
    Assert-Check 'resume step in a shell started by Claude starts no snapshot' ($null -ne $screen -and -not (& $waitForSnapshot 3))

    # Mode 'off' leaves every record alone, even a broken one, so clearing is checked under 'all'.
    Set-Content -LiteralPath $modeFile -Value '{ "mode": "all" }'
    hc label $terminalName 'claude.session=not-a-session' | Out-Null
    hc send $terminalName "`$global:HcClaudeResumeDone = `$null; . '$resumeScript'" | Out-Null
    $screen = Wait-ForScreen -Text 'cleared the recorded session'
    Assert-Check 'resume step clears a malformed record' ($null -ne $screen -and -not (Get-TestLabels).'claude.session')

    # A recorded session with no transcript: a new Claude starts in claude.cwd, with no --resume.
    hc label $terminalName "claude.session=$idMissing" "claude.cwd=$sessionFolder" | Out-Null
    hc send $terminalName $rerun | Out-Null
    $screen = Wait-ForScreen -Text "FAKE-CLAUDE  AT $sessionFolder"
    Assert-Check 'fresh (all): a new claude starts in the folder, with no --resume' ($null -ne $screen -and -not $screen.Contains('--resume') -and $screen.Contains("Starting a new Claude session in $sessionFolder")) "(screen: $screen)"

    Set-Content -LiteralPath $modeFile -Value '{ "mode": "ask" }'
    hc label $terminalName "claude.session=$idMissing" "claude.cwd=$sessionFolder" | Out-Null
    hc send $terminalName $rerun | Out-Null
    $screen = Wait-ForScreen -Text '[Y/n]'
    Assert-Check 'fresh (ask): the prompt offers a new session and says why' ($null -ne $screen -and $screen.Contains("Start a new Claude session in ${sessionFolder}? (session 00000000 had no conversation to resume)")) "(screen: $screen)"
    hc keys $terminalName enter | Out-Null
    $screen = Wait-ForScreen -Text "FAKE-CLAUDE  AT $sessionFolder"
    Assert-Check 'fresh (ask): Enter starts it' ($null -ne $screen -and $screen.Contains('resume mode: ask'))

    hc label $terminalName "claude.session=$idMissing" "claude.cwd=$sessionFolder" | Out-Null
    hc send $terminalName $rerun | Out-Null
    $null = Wait-ForScreen -Text '[Y/n]'
    hc keys $terminalName n | Out-Null
    $screen = Wait-ForScreen -Text 'left a shell'
    Assert-Check 'fresh (ask): n starts nothing and clears the record' ($null -ne $screen -and -not $screen.Contains('FAKE-CLAUDE') -and -not (Get-TestLabels).'claude.session')

    # --- 4. Installer on temp copies ----------------------------------------------
    Write-Host '# install.ps1 on temp files'
    $settingsPath = Join-Path $work 'settings.json'
    $profilePath = Join-Path $work 'profile.ps1'
    $installDir = Join-Path $work 'installed'
    Set-Content -LiteralPath $settingsPath -Value @'
{
  "model": "example",
  "updated": "2026-01-02T03:04:05Z",
  "hooks": {
    "SessionStart": [ { "matcher": "", "hooks": [ { "type": "command", "command": "other-tool start" } ] } ],
    "Stop": [ { "hooks": [ { "type": "command", "command": "other-tool stop" } ] } ]
  }
}
'@
    [IO.File]::WriteAllText($profilePath, "Write-Host 'existing profile line'`n")
    $originalHooks = (Get-Content -Raw $settingsPath | ConvertFrom-Json -AsHashtable).hooks | ConvertTo-Json -Depth 20 -Compress
    $originalProfile = [IO.File]::ReadAllText($profilePath)
    $installArgs = @('-NoProfile', '-File', (Join-Path $repo 'install.ps1'), '-SettingsPath', $settingsPath, '-ProfilePath', $profilePath, '-InstallDir', $installDir)

    pwsh @installArgs | Out-Null
    pwsh @installArgs | Out-Null
    $settings = Get-Content -Raw $settingsPath | ConvertFrom-Json -DateKind String
    $ours = { param($groups) @($groups | ForEach-Object { $_.hooks } | Where-Object { $_.command -like '*hc-claude-session.ps1*' }).Count }
    Assert-Check 'install twice: one SessionStart entry' ((& $ours $settings.hooks.SessionStart) -eq 1)
    Assert-Check 'install twice: one SessionEnd entry' ((& $ours $settings.hooks.SessionEnd) -eq 1)
    Assert-Check 'install keeps other hooks and settings' (
        @($settings.hooks.SessionStart | ForEach-Object { $_.hooks } | Where-Object { $_.command -eq 'other-tool start' }).Count -eq 1 -and
        $settings.hooks.Stop.Count -eq 1 -and $settings.model -eq 'example' -and $settings.updated -eq '2026-01-02T03:04:05Z')
    $profileText = [IO.File]::ReadAllText($profilePath)
    Assert-Check 'install twice: one profile block' ([regex]::Matches($profileText, '>>> hc-claude-resume >>>').Count -eq 1)
    Assert-Check 'install keeps the existing profile line' ($profileText.StartsWith("Write-Host 'existing profile line'"))
    Assert-Check 'install copies all four scripts' (@('hc-claude-session.ps1', 'hc-claude-resume.ps1', 'hc-claude-backup.ps1', 'hc-claude-snapshot.ps1' | Where-Object { Test-Path (Join-Path $installDir $_) }).Count -eq 4)
    Assert-Check 'install backs up settings' (@(Get-ChildItem -LiteralPath $work -Filter 'settings.json.bak-*').Count -ge 1)

    $installedMode = { (Get-Content -Raw -LiteralPath (Join-Path $installDir 'config.json') | ConvertFrom-Json).mode }
    Assert-Check 'install without -Mode writes ask' ((& $installedMode) -eq 'ask')
    pwsh @installArgs -Mode all | Out-Null
    Assert-Check 'install -Mode all writes all' ((& $installedMode) -eq 'all')
    pwsh @installArgs | Out-Null
    Assert-Check 'install rerun without -Mode keeps all' ((& $installedMode) -eq 'all')

    pwsh @installArgs -Uninstall | Out-Null
    $restoredHooks = (Get-Content -Raw $settingsPath | ConvertFrom-Json -AsHashtable).hooks | ConvertTo-Json -Depth 20 -Compress
    Assert-Check 'uninstall restores the hook arrays' ($restoredHooks -eq $originalHooks)
    Assert-Check 'uninstall restores the profile text' ([IO.File]::ReadAllText($profilePath) -eq $originalProfile)
    Assert-Check 'uninstall removes the installed scripts and the mode file' (-not (Test-Path $installDir))
} catch {
    $script:Failures++
    Write-Host "FAIL  unexpected error: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    # --- 5. Cleanup ---------------------------------------------------------------
    Remove-TestTerminal
    hc get $terminalName 2>$null | Out-Null
    Assert-Check 'cleanup removed the throwaway terminal' ($LASTEXITCODE -ne 0)
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "$script:Failures check(s) failed"
    exit 1
}
Write-Host 'All checks passed'
exit 0
