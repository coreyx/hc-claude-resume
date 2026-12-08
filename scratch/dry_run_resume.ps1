<#
.SYNOPSIS
    Shows what the installed resume step would do for every recorded Herdr pane, without resuming anything.

.DESCRIPTION
    Manual check for hc-claude-resume. It prints the installed resume mode, then, for
    each live herdr-core terminal that has a claude.session label, the decision a
    recovery would make under that mode (ask, resume, skip or clear, with "new
    session" when the session has no conversation and a new one would start) and
    the folder the session would come back in. It only reads: no labels are changed, no prompt
    is shown and no Claude is started.

    Run with `pwsh -NoProfile -File scratch/dry_run_resume.ps1`. Running it as its own
    process keeps the HC_TERMINAL_ID change below out of the calling shell.
#>
$installDir = Join-Path $HOME '.claude\hooks\hc-claude-resume'
# Blank so that loading the script defines its functions without running the resume step.
$env:HC_TERMINAL_ID = ''
. (Join-Path $installDir 'hc-claude-resume.ps1')
$projectsRoot = Join-Path $HOME '.claude\projects'

$modeSetting = Get-HcClaudeResumeMode -ConfigPath (Join-Path $installDir 'config.json')
"Resume mode: $($modeSetting.Mode)"
if ($modeSetting.Warning) { "Warning: $($modeSetting.Warning)" }

$terminals = (hc ls --json | ConvertFrom-Json).terminals
foreach ($address in ($terminals | ForEach-Object { $_.'address' })) {
    $terminal = hc get $address --json | ConvertFrom-Json
    if (-not $terminal.labels.'claude.session') { continue }
    $decision = Get-HcClaudeResumeDecision -Terminal $terminal -ProcessId $terminal.pid -Environment @{} -ProjectsRoot $projectsRoot -Mode $modeSetting.Mode
    # A Fresh decision starts a new session rather than resuming the recorded one.
    $action = if ($decision.Fresh) { "$($decision.Action) (new session)" } else { $decision.Action }
    '{0,-5} {1,-7} {2,-24} {3}' -f $address, $action, $decision.Reason, $decision.Cwd
}
