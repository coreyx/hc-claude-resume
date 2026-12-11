<#
.SYNOPSIS
    Sets up the hc-claude-resume test inside Windows Sandbox: Herdr, hc, PowerShell 7, Git, Claude Code and this tool.

.DESCRIPTION
    Runs at logon from hcr-test.wsb, under Windows PowerShell 5.1, since PowerShell 7
    isn't there yet. It installs the kit's programs where they live on a normal
    install, puts them on the user PATH, so terminals herdr-core starts find them,
    runs install.ps1 in ask mode, starts the bridge's job runner and opens the Herdr
    app. Everything it does is lost when the Sandbox closes. Its log is setup.log in
    the bridge's out folder, readable from the host.
#>
$ErrorActionPreference = 'Stop'
$kit = 'C:\hcr-kit'
$bridge = 'C:\hcr-bridge'
New-Item -ItemType Directory -Force -Path "$bridge\in", "$bridge\out" | Out-Null
Start-Transcript -Path "$bridge\out\setup.log" -Force | Out-Null
try {
    $programs = Join-Path $env:LOCALAPPDATA 'Programs'
    $bin = Join-Path $HOME '.local\bin'
    $git = Join-Path $programs 'git'
    New-Item -ItemType Directory -Force -Path $programs, $bin | Out-Null

    Write-Host 'Copying Herdr, hc and Claude Code'
    Copy-Item "$kit\herdr-app" "$programs\herdr-app" -Recurse -Force
    Copy-Item "$kit\herdr-core" "$programs\herdr-core" -Recurse -Force
    Copy-Item "$kit\claude.exe" "$bin\claude.exe" -Force
    Write-Host 'Installing the Visual C++ runtime'
    $redist = Start-Process -FilePath "$kit\vc_redist.x64.exe" -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
    # 3010 means installed, restart suggested; the Sandbox doesn't need one for this.
    if ($redist.ExitCode -notin 0, 1638, 3010) { throw "The Visual C++ runtime failed to install (exit code $($redist.ExitCode))" }
    Write-Host 'Unpacking PowerShell 7'
    Expand-Archive -LiteralPath "$kit\pwsh.zip" -DestinationPath "$programs\pwsh" -Force
    Write-Host 'Unpacking Git for Windows'
    Start-Process -FilePath "$kit\PortableGit.7z.exe" -ArgumentList "-o`"$git`"", '-y' -Wait

    # herdr-core gives new terminals the user's PATH, so the programs go there, not
    # only into this process.
    $add = @("$programs\herdr-app", "$programs\herdr-core", "$programs\pwsh", $bin, "$git\cmd")
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    [Environment]::SetEnvironmentVariable('Path', (($add + @($userPath -split ';' | Where-Object { $_ })) -join ';'), 'User')
    $env:Path = ($add -join ';') + ';' + $env:Path
    [Environment]::SetEnvironmentVariable('CLAUDE_CODE_GIT_BASH_PATH', "$git\bin\bash.exe", 'User')
    $env:CLAUDE_CODE_GIT_BASH_PATH = "$git\bin\bash.exe"

    Write-Host 'Installing hc-claude-resume (ask mode)'
    $repo = Join-Path $HOME 'hc-claude-resume'
    Copy-Item "$kit\repo" $repo -Recurse -Force
    & "$programs\pwsh\pwsh.exe" -NoProfile -File "$repo\install.ps1" -Mode ask
    if ($LASTEXITCODE -ne 0) { throw "install.ps1 failed with exit code $LASTEXITCODE" }

    Write-Host 'Starting the job runner and the Herdr app'
    Start-Process -FilePath "$programs\pwsh\pwsh.exe" -ArgumentList '-NoProfile', '-File', "$kit\bridge-in-sandbox.ps1", '-Bridge', $bridge -WindowStyle Minimized
    Start-Process -FilePath "$programs\herdr-app\herdr-app.exe"

    Set-Content -Path "$bridge\out\setup.done" -Value 'ok'
    Write-Host ''
    Write-Host 'Ready. In the Herdr app, open a pane and run: claude   (sign in when it asks)'
} catch {
    Set-Content -Path "$bridge\out\setup.done" -Value "failed: $_"
    Write-Host "Setup failed: $_" -ForegroundColor Red
} finally {
    Stop-Transcript | Out-Null
}
