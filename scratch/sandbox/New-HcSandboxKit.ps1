<#
.SYNOPSIS
    Builds a Windows Sandbox kit for testing hc-claude-resume against a herdr-core that can be stopped and started freely.

.DESCRIPTION
    Some checks need herdr-core stopped and started, which ends every program in every
    terminal it holds. Windows Sandbox gives a throwaway copy of Windows with its own
    herdr-core and Herdr app, so those checks never touch the real ones.

    The kit folder holds copies of this computer's Herdr app, hc and herdr-core, and
    Claude Code (each is a portable program), this repo's scripts, PowerShell 7 and
    Git for Windows (portable; Claude Code on Windows needs Git Bash), Microsoft's
    Visual C++ runtime (herdr-app needs it, and a fresh Sandbox lacks it), plus the
    setup and job-runner scripts that run inside the Sandbox. PowerShell and Git are
    downloaded from their GitHub releases the first time, and reused after that.

    It also writes hcr-test.wsb, the Sandbox configuration: the kit is mapped
    read-only at C:\hcr-kit, a bridge folder read-write at C:\hcr-bridge, and setup
    runs at logon. Open hcr-test.wsb to start the Sandbox. Through the bridge,
    Invoke-HcSandbox.ps1 runs scripts inside the Sandbox and returns their output.

    No sign-in is copied: Claude Code is signed in inside the Sandbox, and everything
    in it is gone when the Sandbox closes.

.PARAMETER KitDir
    Where to build the kit. Default: hcr-sandbox-kit in the temp folder.
.PARAMETER BridgeDir
    The folder shared read-write with the Sandbox. Default: hcr-sandbox-bridge in the temp folder.

.EXAMPLE
    pwsh -NoProfile -File scratch/sandbox/New-HcSandboxKit.ps1
#>
param(
    [string]$KitDir = (Join-Path ([IO.Path]::GetTempPath()) 'hcr-sandbox-kit'),
    [string]$BridgeDir = (Join-Path ([IO.Path]::GetTempPath()) 'hcr-sandbox-bridge')
)
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$marker = '.hcr-sandbox-kit'

<#
.SYNOPSIS
    Empties a folder this script made, and refuses any other.
#>
function Reset-HcKitFolder {
    param([Parameter(Mandatory)][string]$Path, [string[]]$Keep = @())
    if (Test-Path -LiteralPath $Path) {
        # The marker guards against deleting a folder the user pointed at by mistake.
        if (-not (Test-Path -LiteralPath (Join-Path $Path $marker))) { throw "$Path exists and wasn't made by this script; choose another folder." }
        Get-ChildItem -LiteralPath $Path -Force | Where-Object { $_.Name -ne $marker -and $_.Name -notin $Keep } | Remove-Item -Recurse -Force
    } else {
        New-Item -ItemType Directory -Path $Path | Out-Null
        New-Item -ItemType File -Path (Join-Path $Path $marker) | Out-Null
    }
}

<#
.SYNOPSIS
    Downloads the newest release asset of a GitHub repository whose name matches a pattern, unless the file is already there.
#>
function Save-HcReleaseAsset {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][string]$Destination)
    if (Test-Path -LiteralPath $Destination) { Write-Host "Reusing $(Split-Path -Leaf $Destination)"; return }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/latest"
    $asset = @($release.assets | Where-Object { $_.name -like $Pattern })[0]
    if (-not $asset) { throw "No asset like $Pattern in $Repository's latest release." }
    Write-Host "Downloading $($asset.name)"
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile "$Destination.part"
    Move-Item -LiteralPath "$Destination.part" -Destination $Destination
}

# Downloads are kept across rebuilds; everything else is copied fresh.
Reset-HcKitFolder -Path $KitDir -Keep @('pwsh.zip', 'PortableGit.7z.exe', 'vc_redist.x64.exe')
Reset-HcKitFolder -Path $BridgeDir
New-Item -ItemType Directory -Path (Join-Path $BridgeDir 'in'), (Join-Path $BridgeDir 'out') | Out-Null

$appDir = Split-Path -Parent (Get-Command herdr-app).Source
$coreDir = Split-Path -Parent (Get-Command hc).Source
Copy-Item -LiteralPath $appDir -Destination (Join-Path $KitDir 'herdr-app') -Recurse
New-Item -ItemType Directory -Path (Join-Path $KitDir 'herdr-core') | Out-Null
# Leftovers from hc's self-update (*.old-*, .update.lock) aren't needed.
Get-ChildItem -LiteralPath $coreDir -Force | Where-Object { $_.Name -notlike '*.old-*' -and $_.Name -ne '.update.lock' } |
    Copy-Item -Destination (Join-Path $KitDir 'herdr-core') -Recurse
Copy-Item -LiteralPath (Get-Command claude).Source -Destination (Join-Path $KitDir 'claude.exe')

$repoCopy = Join-Path $KitDir 'repo'
New-Item -ItemType Directory -Path $repoCopy, (Join-Path $repoCopy 'scratch') | Out-Null
Get-ChildItem -LiteralPath $repo -File | Where-Object { $_.Extension -in '.ps1', '.md' } | Copy-Item -Destination $repoCopy
Get-ChildItem -LiteralPath (Join-Path $repo 'scratch') -File -Filter '*.ps1' | Copy-Item -Destination (Join-Path $repoCopy 'scratch')

Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'setup-in-sandbox.ps1'), (Join-Path $PSScriptRoot 'bridge-in-sandbox.ps1') -Destination $KitDir

Save-HcReleaseAsset -Repository 'PowerShell/PowerShell' -Pattern 'PowerShell-*-win-x64.zip' -Destination (Join-Path $KitDir 'pwsh.zip')
Save-HcReleaseAsset -Repository 'git-for-windows/git' -Pattern 'PortableGit-*-64-bit.7z.exe' -Destination (Join-Path $KitDir 'PortableGit.7z.exe')
# A fresh Sandbox has no Visual C++ runtime, and herdr-app needs it (VCRUNTIME140.dll).
$redist = Join-Path $KitDir 'vc_redist.x64.exe'
if (-not (Test-Path -LiteralPath $redist)) {
    Write-Host 'Downloading the Visual C++ runtime'
    Invoke-WebRequest -Uri 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $redist
}
$signature = Get-AuthenticodeSignature -LiteralPath $redist
if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notlike 'CN=Microsoft Corporation,*') {
    Remove-Item -LiteralPath $redist
    throw 'The Visual C++ runtime download is not signed by Microsoft; removed it.'
}

$escape = { param([string]$Text) [Security.SecurityElement]::Escape($Text) }
$wsb = @"
<Configuration>
  <vGPU>Enable</vGPU>
  <Networking>Enable</Networking>
  <MemoryInMB>8192</MemoryInMB>
  <MappedFolders>
    <MappedFolder>
      <HostFolder>$(& $escape $KitDir)</HostFolder>
      <SandboxFolder>C:\hcr-kit</SandboxFolder>
      <ReadOnly>true</ReadOnly>
    </MappedFolder>
    <MappedFolder>
      <HostFolder>$(& $escape $BridgeDir)</HostFolder>
      <SandboxFolder>C:\hcr-bridge</SandboxFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
  </MappedFolders>
  <LogonCommand>
    <Command>cmd.exe /c start "hc-claude-resume setup" powershell.exe -NoProfile -ExecutionPolicy Bypass -NoExit -File C:\hcr-kit\setup-in-sandbox.ps1</Command>
  </LogonCommand>
</Configuration>
"@
$wsbPath = Join-Path $KitDir 'hcr-test.wsb'
Set-Content -LiteralPath $wsbPath -Value $wsb -Encoding utf8

Write-Host ''
Write-Host "Kit ready. Start the Sandbox by opening:"
Write-Host "  $wsbPath"
Write-Host "Setup runs by itself in the Sandbox and opens the Herdr app when it's done."
