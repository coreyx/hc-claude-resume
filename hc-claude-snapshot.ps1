<#
.SYNOPSIS
    Starts automatic backup snapshots for hc-claude-resume. Loaded by the session hook
    and by the resume step in every pane shell; it does nothing when loaded.

.DESCRIPTION
    A snapshot is hc-claude-backup.ps1 -Export -Auto, run in a hidden background
    process that nobody waits for. Several things can ask for one at almost the same
    moment: after a herdr-core restart every recovered pane's shell starts at once.
    So Start-HcAutoSnapshot checks, in order:

    1. snapshotMinutes from config.json is not 0;
    2. the backup script exists beside this one;
    3. the newest auto-*.json is at least snapshotMinutes old;
    4. it can claim <backups>/.snapshot.lock, which the snapshot removes when it ends.

    The hook can't load hc-claude-backup.ps1 for this, because loading it runs the
    resume step, so the checks live here.
#>

$script:HcSnapshotDefaultMinutes = 5
# A lock this old belongs to a snapshot that died without removing it. A snapshot
# normally takes a few seconds.
$script:HcSnapshotLockStaleMinutes = 2

<#
.SYNOPSIS
    Reads snapshotMinutes from a config.json, or returns the default of 5.
.DESCRIPTION
    A missing file or key gives the default quietly. An unreadable file, or a value
    that isn't a whole number from 0 to 1440, is reported through -Log and the default
    used, the same range install.ps1 accepts.
.PARAMETER ConfigPath
    The config.json to read.
.PARAMETER Log
    Called with one message string for anything worth logging.
#>
function Get-HcSnapshotMinutes {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [scriptblock]$Log = {}
    )
    $default = $script:HcSnapshotDefaultMinutes
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $default }
    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    } catch {
        & $Log "can't read config.json; using snapshotMinutes $default"
        return $default
    }
    if (-not ($config -and $config.PSObject.Properties['snapshotMinutes'])) { return $default }
    $value = $config.snapshotMinutes
    if (($value -is [int] -or $value -is [long]) -and $value -ge 0 -and $value -le 1440) { return [int]$value }
    & $Log "snapshotMinutes '$value' isn't a whole number from 0 to 1440; using $default"
    return $default
}

<#
.SYNOPSIS
    Claims the snapshot lock file, so only one caller starts a snapshot at a time.
.DESCRIPTION
    CreateNew fails if the file exists, which makes the claim atomic between
    processes. A lock older than HcSnapshotLockStaleMinutes is removed and claimed
    once more; a fresh one means another snapshot is starting or running.
.OUTPUTS
    $true when this caller now holds the lock.
#>
function Lock-HcSnapshot {
    param([Parameter(Mandatory)][string]$LockPath)
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        try {
            $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes((Get-Date).ToString('o'))
                $stream.Write($bytes, 0, $bytes.Length)
            } finally {
                $stream.Dispose()
            }
            return $true
        } catch [System.IO.IOException] {
            $existing = Get-Item -LiteralPath $LockPath -ErrorAction SilentlyContinue
            if (-not $existing) { continue }
            if (((Get-Date) - $existing.LastWriteTime).TotalMinutes -lt $script:HcSnapshotLockStaleMinutes) { return $false }
            Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue
        }
    }
    return $false
}

<#
.SYNOPSIS
    Starts an automatic backup snapshot in a hidden background process, unless it isn't due.
.DESCRIPTION
    Runs the checks in this script's description, then starts
    hc-claude-backup.ps1 -Export -Auto without waiting for it. Start-Process doesn't
    pass the caller's stdout on, so nothing the snapshot prints reaches a hook's
    output or a pane. Any failure is reported through -Log and never thrown.
.PARAMETER ScriptRoot
    The folder holding hc-claude-backup.ps1 and config.json.
.PARAMETER BackupDir
    The backups folder to check and to pass to the snapshot.
.PARAMETER Log
    Called with one message string for anything worth logging. The hook passes its
    hook.log writer; the resume step passes nothing, so it stays silent.
.OUTPUTS
    $true when a snapshot was started.
#>
function Start-HcAutoSnapshot {
    param(
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$BackupDir,
        [scriptblock]$Log = {}
    )
    $lockPath = Join-Path $BackupDir '.snapshot.lock'
    $locked = $false
    try {
        $minutes = Get-HcSnapshotMinutes -ConfigPath (Join-Path $ScriptRoot 'config.json') -Log $Log
        if ($minutes -eq 0) { return $false }
        $backupScript = Join-Path $ScriptRoot 'hc-claude-backup.ps1'
        if (-not (Test-Path -LiteralPath $backupScript -PathType Leaf)) { return $false }
        if (Test-Path -LiteralPath $BackupDir -PathType Container) {
            $newest = Get-ChildItem -LiteralPath $BackupDir -Filter 'auto-*.json' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($newest -and ((Get-Date) - $newest.LastWriteTime).TotalMinutes -lt $minutes) { return $false }
        } else {
            New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
        }
        if (-not (Lock-HcSnapshot -LockPath $lockPath)) { return $false }
        $locked = $true
        $arguments = '-NoProfile -File "{0}" -Export -Auto -BackupDir "{1}"' -f $backupScript, $BackupDir
        # Started from a Herdr pane's shell, the snapshot can be given a PATH without hc
        # or herdr-app on it, so it is told this one. A trailing backslash would escape
        # the closing quote, and a quote can't be part of a Windows path.
        $searchPath = ([string]$env:PATH -replace '"', '').TrimEnd('\')
        if ($searchPath) { $arguments += ' -SearchPath "{0}"' -f $searchPath }
        Start-Process -FilePath ([Environment]::ProcessPath) -ArgumentList $arguments -WindowStyle Hidden
        # From here the snapshot owns the lock and removes it when it ends.
        $locked = $false
        & $Log 'snapshot started'
        return $true
    } catch {
        & $Log "snapshot not started: $($_.Exception.Message)"
        return $false
    } finally {
        if ($locked) { Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue }
    }
}
