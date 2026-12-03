<#
.SYNOPSIS
    Shows what the installed resume step would do for every recorded Herdr pane, without resuming anything.

.DESCRIPTION
    Manual check for hc-claude-resume. For each live herdr-core terminal that has a
    claude.session label, it prints the resume decision and the folder the session
    would come back in. It only reads: no labels are changed and no Claude is started.

    Run with `pwsh -NoProfile -File scratch/dry_run_resume.ps1`. Running it as its own
    process keeps the HC_TERMINAL_ID change below out of the calling shell.
#>
# Blank so that loading the script defines its functions without running the resume step.
$env:HC_TERMINAL_ID = ''
. (Join-Path $HOME '.claude\hooks\hc-claude-resume\hc-claude-resume.ps1')
$projectsRoot = Join-Path $HOME '.claude\projects'

$terminals = (hc ls --json | ConvertFrom-Json).terminals
foreach ($address in ($terminals | ForEach-Object { $_.'address' })) {
    $terminal = hc get $address --json | ConvertFrom-Json
    if (-not $terminal.labels.'claude.session') { continue }
    $decision = Get-HcClaudeResumeDecision -Terminal $terminal -ProcessId $terminal.pid -Environment @{} -ProjectsRoot $projectsRoot
    '{0,-5} {1,-7} {2,-24} {3}' -f $address, $decision.Action, $decision.Reason, $decision.Cwd
}
