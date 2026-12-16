<#
.SYNOPSIS
    Regression checks for skipping agents marked by environment variables (spec/skip-agent-variables).

.DESCRIPTION
    Runs the session hook, copied to a temp folder with a config.json of each check's
    own, against a throwaway herdr-core terminal, with and without a skip variable set.
    A skipped run must leave the terminal unlabeled, write no hook.log, and never call
    hc: a stand-in hc first on PATH records any call. Needs hc and a running herdr-core.

    Run from anywhere with `pwsh -NoProfile -File scratch/test_skip_agent_variables.ps1`.
    Prints PASS/FAIL per check and exits 1 when any check fails.
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) ('hcs-test-' + [guid]::NewGuid())
$terminalName = 'hcs-test-' + [guid]::NewGuid().ToString().Substring(0, 8)
$sessionId = '00000000-0000-4000-8000-0000000000c1'
$script:Failures = 0

<#
.SYNOPSIS
    Records one check: prints PASS or FAIL with its name and, on failure, the detail given.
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
    Returns the throwaway terminal's claude.session label, or '' when it has none.
#>
function Get-TestSession {
    $labels = (hc get $terminalName --json | ConvertFrom-Json).labels
    if ($labels -and $labels.PSObject.Properties['claude.session']) { return [string]$labels.'claude.session' }
    return ''
}

<#
.SYNOPSIS
    Writes the hook folder's config.json: the given object as JSON, raw text, or no file at all for $null.
#>
function Set-TestConfig {
    param($Config)
    $path = Join-Path $hookDir 'config.json'
    Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if ($null -eq $Config) { return }
    $text = if ($Config -is [string]) { $Config } else { $Config | ConvertTo-Json -Depth 5 }
    Set-Content -LiteralPath $path -Value $text -Encoding utf8
}

<#
.SYNOPSIS
    Runs the copied hook with a SessionStart payload and the given environment, and reports what it did.
.DESCRIPTION
    Clears the terminal's labels, hook.log and the stand-in hc's record first. With
    -FakeHc, the stand-in hc comes first on PATH, so any hc call is recorded and fails.
.PARAMETER Environment
    Variable name to value; $null removes the variable for the run.
.OUTPUTS
    A hashtable: Session (the label afterwards), Logged (hook.log exists), HcCalled,
    ExitCode, Stdout and Seconds.
#>
function Invoke-TestHook {
    param([hashtable]$Environment = @{}, [switch]$FakeHc, [switch]$SkipAncestryCheck)
    hc label $terminalName 'claude.session=' 'claude.cwd=' 'claude.transcript=' | Out-Null
    Remove-Item -LiteralPath (Join-Path $hookDir 'hook.log'), $hcMarker -ErrorAction SilentlyContinue
    $payload = @{ hook_event_name = 'SessionStart'; session_id = $sessionId; cwd = $work; source = 'startup' } | ConvertTo-Json -Compress
    $names = @($Environment.Keys) + @('HC_TERMINAL_ID', 'PATH')
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
        foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
        $env:HC_TERMINAL_ID = $terminalName
        if ($FakeHc) { $env:PATH = $fakeHcDir + [IO.Path]::PathSeparator + $env:PATH }
        $hookArgs = @('-NoProfile', '-File', (Join-Path $hookDir 'hc-claude-session.ps1'))
        if ($SkipAncestryCheck) { $hookArgs += '-SkipAncestryCheck' }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $stdout = $payload | & pwsh @hookArgs
        $clock.Stop()
        $exit = $LASTEXITCODE
    } finally {
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    return @{
        Session = Get-TestSession; Logged = (Test-Path -LiteralPath (Join-Path $hookDir 'hook.log')); HcCalled = (Test-Path -LiteralPath $hcMarker)
        ExitCode = $exit; Stdout = ($stdout -join "`n"); Seconds = $clock.Elapsed.TotalSeconds
    }
}

$hookDir = Join-Path $work 'hook'
$fakeHcDir = Join-Path $work 'fake-hc'
$hcMarker = Join-Path $work 'hc-called.txt'
try {
    New-Item -ItemType Directory -Path $hookDir, $fakeHcDir | Out-Null
    # Only the hook: without hc-claude-snapshot.ps1 beside it, a labeled run starts no snapshot.
    Copy-Item -LiteralPath (Join-Path $repo 'hc-claude-session.ps1') -Destination $hookDir
    Set-Content -LiteralPath (Join-Path $fakeHcDir 'hc.cmd') -Value "@echo called %* > `"$hcMarker`"`r`n@exit /b 1" -Encoding ascii
    hc run --bg --keep --name $terminalName -- pwsh -NoProfile -NoExit | Out-Null
    Assert-Check 'setup: throwaway terminal started' ($LASTEXITCODE -eq 0)

    # --- 1. The hook skips marked agents --------------------------------------------
    Write-Host '# hc-claude-session.ps1 skip variables'
    Set-TestConfig $null
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = $null } -FakeHc -SkipAncestryCheck
    Assert-Check 'setup: the stand-in hc records a call when the hook makes one' ($run.HcCalled -and -not $run.Session)
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = 'worker-1' } -FakeHc -SkipAncestryCheck
    Assert-Check 'skip: with no config.json, BORG_AGENT set skips: no label, no log, no hc call' (
        $run.ExitCode -eq 0 -and -not $run.Stdout -and -not $run.Session -and -not $run.Logged -and -not $run.HcCalled) "(exit $($run.ExitCode); session '$($run.Session)'; logged $($run.Logged); hc $($run.HcCalled))"
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = $null } -SkipAncestryCheck
    Assert-Check 'skip: with BORG_AGENT unset, the terminal is labeled as before' ($run.Session -eq $sessionId -and $run.ExitCode -eq 0 -and -not $run.Stdout)
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = '' } -SkipAncestryCheck
    Assert-Check 'skip: BORG_AGENT set but empty doesn''t skip' ($run.Session -eq $sessionId)

    Set-TestConfig @{ mode = 'ask' }
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = 'worker-1' } -FakeHc -SkipAncestryCheck
    Assert-Check 'skip: a config.json without skipVariables uses the default' (-not $run.Session -and -not $run.HcCalled -and -not $run.Logged)
    Set-TestConfig 'not json {'
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = 'worker-1' } -FakeHc -SkipAncestryCheck
    Assert-Check 'skip: an unreadable config.json uses the default' (-not $run.Session -and -not $run.HcCalled -and -not $run.Logged)

    Set-TestConfig @{ skipVariables = @() }
    $run = Invoke-TestHook -Environment @{ BORG_AGENT = 'worker-1' } -SkipAncestryCheck
    Assert-Check 'skip: an empty skipVariables turns the skip off' ($run.Session -eq $sessionId) "(session '$($run.Session)')"
    Set-TestConfig @{ skipVariables = @('HCS_TEST_ONE', 'HCS_TEST_TWO') }
    $run = Invoke-TestHook -Environment @{ HCS_TEST_TWO = 'x'; BORG_AGENT = $null } -FakeHc -SkipAncestryCheck
    Assert-Check 'skip: a custom variable in the list skips' (-not $run.Session -and -not $run.HcCalled -and -not $run.Logged)
    $run = Invoke-TestHook -Environment @{ HCS_TEST_TWO = $null; BORG_AGENT = 'worker-1' } -SkipAncestryCheck
    Assert-Check 'skip: a variable not in a custom list doesn''t skip, BORG_AGENT included' ($run.Session -eq $sessionId)
    Set-TestConfig @{ skipVariables = @('BAD NAME', 'X;rm', 'HCS_TEST_ONE') }
    $run = Invoke-TestHook -Environment @{ HCS_TEST_ONE = 'x' } -FakeHc -SkipAncestryCheck
    Assert-Check 'skip: invalid names are dropped, and the valid ones still count' (-not $run.Session -and -not $run.HcCalled)
    $run = Invoke-TestHook -Environment @{ HCS_TEST_ONE = $null; 'BAD NAME' = 'x' } -SkipAncestryCheck
    Assert-Check 'skip: an invalid name in the list is never checked' ($run.Session -eq $sessionId)

    # --- 2. A skipped agent doesn't wait for the process-tree check -----------------
    Write-Host '# hc-claude-session.ps1 skip timing'
    Set-TestConfig $null
    $full = Invoke-TestHook -Environment @{ BORG_AGENT = $null }
    $skipped = Invoke-TestHook -Environment @{ BORG_AGENT = 'worker-1' }
    Assert-Check 'timing: a skipped run is much faster than the full check' (
        $skipped.Seconds -lt ($full.Seconds / 2) -and -not $skipped.Logged -and $full.Logged) ('(skipped {0:N2}s, full {1:N2}s)' -f $skipped.Seconds, $full.Seconds)
    Write-Host ('      skipped {0:N2}s, full check {1:N2}s' -f $skipped.Seconds, $full.Seconds)

    # --- 3. install.ps1 -SkipVariables, on temp files --------------------------------
    Write-Host '# install.ps1 -SkipVariables'
    $installRoot = Join-Path $work 'install'
    $settingsPath = Join-Path $installRoot 'settings.json'
    $installDir = Join-Path $installRoot 'hooks'
    $configPath = Join-Path $installDir 'config.json'
    $install = {
        param([string[]]$Extra = @())
        $out = pwsh -NoProfile -File (Join-Path $repo 'install.ps1') -SettingsPath $settingsPath -ProfilePath (Join-Path $installRoot 'profile.ps1') -InstallDir $installDir @Extra 2>&1 | Out-String
        @{ Out = $out; ExitCode = $LASTEXITCODE }
    }
    $listOf = { @((Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).skipVariables) -join ',' }
    New-Item -ItemType Directory -Path $installRoot | Out-Null
    $run = & $install
    Assert-Check 'install: a fresh install writes skipVariables ["BORG_AGENT"]' ($run.ExitCode -eq 0 -and (& $listOf) -eq 'BORG_AGENT') "(got '$(& $listOf)'; exit $($run.ExitCode))"
    Assert-Check 'install: the output names the list' ($run.Out -match 'Skipped agents: the hook leaves alone a Claude with BORG_AGENT set') "(out: $($run.Out))"
    $run = & $install @('-SkipVariables', 'X_ONE,X_TWO')
    Assert-Check 'install: -SkipVariables replaces the list, comma-separated' ($run.ExitCode -eq 0 -and (& $listOf) -eq 'X_ONE,X_TWO' -and $run.Out -match 'with X_ONE or X_TWO set') "(got '$(& $listOf)')"
    $run = & $install
    Assert-Check 'install: a rerun without the flag keeps the list' ((& $listOf) -eq 'X_ONE,X_TWO')
    $configBefore = Get-Content -LiteralPath $configPath -Raw
    $settingsBefore = Get-Content -LiteralPath $settingsPath -Raw
    $run = & $install @('-SkipVariables', 'X_ONE,BAD-NAME')
    Assert-Check 'install: an invalid name fails, naming it, and changes no file' (
        $run.ExitCode -ne 0 -and $run.Out -match 'BAD-NAME' -and (Get-Content -LiteralPath $configPath -Raw) -eq $configBefore -and (Get-Content -LiteralPath $settingsPath -Raw) -eq $settingsBefore) "(exit $($run.ExitCode); out: $($run.Out))"
    $run = & $install @('-SkipVariables', '')
    $raw = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    Assert-Check "install: -SkipVariables '' empties the list, and says the skip is off" (
        $run.ExitCode -eq 0 -and $raw.PSObject.Properties['skipVariables'] -and @($raw.skipVariables).Count -eq 0 -and $run.Out -match 'Skipped agents: off') "(config: $(Get-Content -LiteralPath $configPath -Raw); out: $($run.Out))"
    $noKey = [ordered]@{ mode = 'ask' }
    Set-Content -LiteralPath $configPath -Value ($noKey | ConvertTo-Json) -Encoding utf8
    $run = & $install
    Assert-Check 'install: a config.json from before the setting reports the default, and is left as it is' (
        $run.Out -match 'with BORG_AGENT set' -and -not (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).PSObject.Properties['skipVariables'])

    # --- 4. The check in the hook command --------------------------------------------
    Write-Host '# install.ps1 hook command'
    $gitExe = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source
    $bash = Join-Path (Split-Path -Parent (Split-Path -Parent $gitExe)) 'bin\bash.exe'
    $ourHooks = {
        $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
        @(foreach ($event in 'SessionStart', 'SessionEnd') { @($settings.hooks.$event) | ForEach-Object { $_.hooks } | Where-Object { $_.command -like '*hc-claude-session.ps1*' } })
    }
    # A stand-in pwsh: records that the command started it, and exits 0.
    $fakePwshDir = Join-Path $work 'fake-pwsh'
    $pwshMarker = Join-Path $work 'pwsh-started.txt'
    New-Item -ItemType Directory -Path $fakePwshDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $fakePwshDir 'pwsh'), "#!/bin/sh`necho started > '$($pwshMarker -replace '\\', '/')'`n")
    $runCommand = {
        param([string]$Command, [hashtable]$Environment = @{})
        Remove-Item -LiteralPath $pwshMarker -ErrorAction SilentlyContinue
        $names = @($Environment.Keys)
        $saved = @{}
        foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
        try {
            # Only the stand-in pwsh and the shell's own tools on PATH. The POSIX path is
            # worked out here, since cygpath would add its own start to the timing.
            $posixDir = '/' + $fakePwshDir.Substring(0, 1).ToLowerInvariant() + ($fakePwshDir.Substring(2) -replace '\\', '/')
            $clock = [Diagnostics.Stopwatch]::StartNew()
            & $bash -c ('export PATH="{0}:/usr/bin:/bin"; {1}' -f $posixDir, $Command)
            $clock.Stop()
            @{ ExitCode = $LASTEXITCODE; Started = (Test-Path -LiteralPath $pwshMarker); Seconds = $clock.Elapsed.TotalSeconds }
        } finally {
            foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
    }

    Remove-Item -LiteralPath $configPath
    $run = & $install
    $hooksNow = & $ourHooks
    $expected = '[ -n "${BORG_AGENT:-}" ] || pwsh -NoProfile -ExecutionPolicy Bypass -File "' + ((Join-Path $installDir 'hc-claude-session.ps1') -replace '\\', '/') + '"'
    Assert-Check 'command: with Git Bash, both hooks check BORG_AGENT before pwsh, with shell bash' (
        $hooksNow.Count -eq 2 -and @($hooksNow | Where-Object { $_.command -eq $expected -and $_.shell -eq 'bash' }).Count -eq 2 -and $run.Out -match 'before PowerShell starts') "(got $(@($hooksNow | ForEach-Object { $_.command }) -join ' | '))"
    $null = & $runCommand 'true'  # Git Bash's first start in a while is slow; time a warm one.
    $result = & $runCommand $expected @{ BORG_AGENT = 'worker-1' }
    Assert-Check 'command: with BORG_AGENT set, it exits 0 without starting pwsh' ($result.ExitCode -eq 0 -and -not $result.Started) "(exit $($result.ExitCode); started $($result.Started))"
    # Compared with starting pwsh at the same moment, not a fixed time, since both slow
    # down together on a busy machine.
    $pwshStart = (Measure-Command { pwsh -NoProfile -Command 'exit 0' }).TotalSeconds
    Assert-Check 'command: and takes less time than starting pwsh alone' ($result.Seconds -lt $pwshStart) ('({0:N3}s, pwsh {1:N3}s)' -f $result.Seconds, $pwshStart)
    Write-Host ('      skipped by the command in {0:N3}s; starting pwsh alone took {1:N3}s' -f $result.Seconds, $pwshStart)
    $result = & $runCommand $expected @{ BORG_AGENT = $null }
    Assert-Check 'command: with BORG_AGENT unset, it starts the hook' ($result.ExitCode -eq 0 -and $result.Started)
    $result = & $runCommand $expected @{ BORG_AGENT = '' }
    Assert-Check 'command: with BORG_AGENT empty, it starts the hook' ($result.Started)

    $null = & $install @('-SkipVariables', 'HCS_TEST_ONE,HCS_TEST_TWO')
    $command = @(& $ourHooks)[0].command
    Assert-Check 'command: a custom list is checked as one test' ($command.StartsWith('[ -n "${HCS_TEST_ONE:-}${HCS_TEST_TWO:-}" ] || pwsh ')) "(got $command)"
    $result = & $runCommand $command @{ HCS_TEST_TWO = 'x' }
    Assert-Check 'command: the second name in the list skips' ($result.ExitCode -eq 0 -and -not $result.Started)

    $plain = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "' + ((Join-Path $installDir 'hc-claude-session.ps1') -replace '\\', '/') + '"'
    $null = & $install @('-SkipVariables', '')
    $hooksNow = & $ourHooks
    Assert-Check 'command: with the skip off, the command is as before, with no shell' (
        $hooksNow.Count -eq 2 -and @($hooksNow | Where-Object { $_.command -eq $plain -and -not $_.PSObject.Properties['shell'] }).Count -eq 2) "(got $(@($hooksNow | ForEach-Object { $_.command }) -join ' | '))"

    $savedGitBash = $env:CLAUDE_CODE_GIT_BASH_PATH
    try {
        $env:CLAUDE_CODE_GIT_BASH_PATH = Join-Path $work 'no-such-bash.exe'
        $run = & $install @('-SkipVariables', 'BORG_AGENT')
    } finally { $env:CLAUDE_CODE_GIT_BASH_PATH = $savedGitBash }
    $hooksNow = & $ourHooks
    Assert-Check 'command: where Claude Code won''t find Git Bash, the command is as before, and the install says so' (
        @($hooksNow | Where-Object { $_.command -eq $plain -and -not $_.PSObject.Properties['shell'] }).Count -eq 2 -and $run.Out -match 'hook script only') "(out: $($run.Out))"

    $null = & $install
    $run = & $install @('-Uninstall')
    Assert-Check 'command: -Uninstall removes the hooks with the check' ($run.ExitCode -eq 0 -and @(& $ourHooks).Count -eq 0)
} finally {
    hc kill $terminalName 2>$null | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        hc rm $terminalName 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures -gt 0) {
    Write-Host "$($script:Failures) check(s) failed"
    exit 1
}
Write-Host 'All checks passed'
