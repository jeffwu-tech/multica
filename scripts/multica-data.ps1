<#
.SYNOPSIS
    Back up or restore all data of a self-hosted Multica server (Docker Compose).

.DESCRIPTION
    Backup (-Backup) writes a folder containing:
      multica.dump     pg_dump (custom format) of the whole database: workspaces, issues,
                       comments, agents, skills, autopilots, run history, chat, members.
      uploads.tar.gz   the backend_uploads volume (attachments and avatars).
      backup.json      metadata, including the applied schema migrations.
    The folder is staged under %TEMP% and copied to -Path only once complete, so a
    synced folder such as OneDrive never holds a half-written backup. The server keeps
    running; pg_dump reads a consistent snapshot.

    Restore (-Restore) replaces ALL data of the server on this machine with a backup:
    it first saves the current data to %LOCALAPPDATA%\multica-backups\pre-restore-<time>,
    stops the backend and frontend, recreates the database from the dump, replaces the
    uploads volume, and starts the stack again. The backend applies any newer migrations
    on startup. A backup made by newer code than this checkout is refused unless -Force.

    Not included: machine-local daemon state (~/.multica, ~/multica_workspaces, agent CLI
    sessions), the .env file, and files stored in S3 when S3_BUCKET is set.

.PARAMETER Backup
    Back up the server on this machine.

.PARAMETER Restore
    Replace the server's data on this machine with a backup.

.PARAMETER Path
    Backup: parent folder; a multica-backup-<time> subfolder is created in it.
    Restore: the backup folder (the one containing backup.json).

.PARAMETER InstallDir
    The checkout that holds docker-compose.selfhost.yml and .env.

.PARAMETER Force
    Restore: allow a backup that contains migrations this checkout does not know.

.EXAMPLE
    # Old machine:
    pwsh .\scripts\multica-data.ps1 -Backup -Path "$env:OneDrive\multica-backups"

.EXAMPLE
    # New machine, once OneDrive has finished syncing the folder:
    pwsh .\scripts\multica-data.ps1 -Restore -Path "$env:OneDrive\multica-backups\multica-backup-20261105-181500"
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Backup')]
    [switch] $Backup,

    [Parameter(Mandatory, ParameterSetName = 'Restore')]
    [switch] $Restore,

    [Parameter(Mandatory)]
    [string] $Path,

    [string] $InstallDir = 'C:\git\GitHub\multica',

    [Parameter(ParameterSetName = 'Restore')]
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ComposeArgs = @('compose', '-f', 'docker-compose.selfhost.yml', '-f', 'docker-compose.selfhost.build.yml')
$DumpName = 'multica.dump'
$UploadsName = 'uploads.tar.gz'
$ManifestName = 'backup.json'
$ContainerDump = '/tmp/multica-restore.dump'
$UploadsDir = '/app/data/uploads'

function Write-Step { param([string] $Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string] $Message) Write-Host "[OK] $Message" -ForegroundColor Green }

# Runs docker; throws on a non-zero exit. Returns trimmed stdout.
# ErrorActionPreference is relaxed so docker's stderr progress is not a terminating error.
function Invoke-Docker {
    param([string[]] $Arguments, [switch] $AllowFailure)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & docker @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $saved
    }
    $text = (@($out | ForEach-Object { "$_" }) -join "`n").Trim()
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "'docker $($Arguments -join ' ')' failed with exit code ${code}:`n$text"
    }
    return $text
}

function Invoke-Compose { param([string[]] $Arguments) Invoke-Docker ($ComposeArgs + $Arguments) }

# Runs a shell command in the postgres container, using the container's own credentials.
function Invoke-Postgres {
    param([string] $Script)
    Invoke-Compose @('exec', '-T', 'postgres', 'sh', '-c', $Script)
}

function Get-ContainerId {
    param([string] $Service)
    $id = Invoke-Compose @('ps', '-a', '-q', $Service)
    if (-not $id) { throw "No '$Service' container. Start the server first: docker $($ComposeArgs -join ' ') up -d" }
    return ($id -split "`n")[0]
}

# Runs a throwaway container (postgres image, which has tar) with the backend's
# uploads volume mounted and -HostDir mounted at /backup.
function Invoke-UploadsContainer {
    param([string] $HostDir, [string] $Script)
    $image = Invoke-Docker @('inspect', '-f', '{{.Config.Image}}', (Get-ContainerId 'postgres'))
    Invoke-Docker @('run', '--rm', '--volumes-from', (Get-ContainerId 'backend'),
        '-v', "${HostDir}:/backup", '--entrypoint', 'sh', $image, '-c', $Script)
}

function Wait-PostgresReady {
    for ($i = 0; $i -lt 60; $i++) {
        $state = Invoke-Docker @('inspect', '-f', '{{.State.Health.Status}}', (Get-ContainerId 'postgres')) -AllowFailure
        if ($state -eq 'healthy') { return }
        Start-Sleep -Seconds 2
    }
    throw 'PostgreSQL did not become healthy.'
}

function Wait-BackendHealthy {
    $port = (Invoke-Compose @('port', 'backend', '8080')) -replace '^.*:', ''
    for ($i = 0; $i -lt 90; $i++) {
        try {
            $r = Invoke-WebRequest "http://127.0.0.1:$port/health" -UseBasicParsing -TimeoutSec 3
            if ($r.StatusCode -eq 200) { return $port }
        } catch { }
        Start-Sleep -Seconds 2
    }
    throw "Backend did not become healthy. Check: docker $($ComposeArgs -join ' ') logs backend"
}

function Get-AppliedMigrations {
    $out = Invoke-Postgres 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "select version from schema_migrations order by version"'
    return @($out -split "`n" | Where-Object { $_ })
}

function Test-S3Storage {
    $envPath = Join-Path $InstallDir '.env'
    if (-not (Test-Path $envPath)) { return $false }
    return [bool] (Select-String -Path $envPath -Pattern '^\s*S3_BUCKET\s*=\s*\S' -Quiet)
}

# Writes a complete backup into $Destination (which must exist and be empty).
function Save-Backup {
    param([string] $Destination)

    Write-Step 'Dumping the database'
    Invoke-Postgres "pg_dump -U `"`$POSTGRES_USER`" -d `"`$POSTGRES_DB`" -Fc -f $ContainerDump" | Out-Null
    try {
        Invoke-Compose @('cp', "postgres:$ContainerDump", (Join-Path $Destination $DumpName)) | Out-Null
    } finally {
        Invoke-Postgres "rm -f $ContainerDump" | Out-Null
    }

    Write-Step 'Archiving uploads'
    Invoke-UploadsContainer $Destination "tar czf /backup/$UploadsName -C $UploadsDir ." | Out-Null

    $manifest = [ordered]@{
        created_at = (Get-Date).ToString('o')
        machine    = $env:COMPUTERNAME
        commit     = (git -C $InstallDir rev-parse --short HEAD 2>$null)
        migrations = @(Get-AppliedMigrations)
        s3_storage = (Test-S3Storage)
    }
    $manifest | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $Destination $ManifestName) -Encoding utf8
}

function Format-Size { param([string] $File) '{0:N1} MB' -f ((Get-Item $File).Length / 1MB) }

# --------------------------------------------------------------------- Main ----

if (-not (Test-Path (Join-Path $InstallDir 'docker-compose.selfhost.yml'))) {
    throw "$InstallDir does not contain docker-compose.selfhost.yml. Pass -InstallDir."
}
Push-Location $InstallDir
try {
    if ($Backup) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $target = Join-Path $Path "multica-backup-$stamp"
        $stage = Join-Path ([IO.Path]::GetTempPath()) "multica-backup-$stamp"
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        try {
            Save-Backup $stage
            Write-Step "Copying the backup to $target"
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            # Copy the manifest last: its presence marks a complete backup.
            New-Item -ItemType Directory -Path $target | Out-Null
            Copy-Item (Join-Path $stage $DumpName), (Join-Path $stage $UploadsName) -Destination $target
            Copy-Item (Join-Path $stage $ManifestName) -Destination $target
        } finally {
            Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-Ok "Backup written to $target"
        Write-Host "  Database: $(Format-Size (Join-Path $target $DumpName))"
        Write-Host "  Uploads:  $(Format-Size (Join-Path $target $UploadsName))"
        if (Test-S3Storage) { Write-Warning 'S3_BUCKET is set: attachments in S3 are not part of this backup.' }
        return
    }

    # ----------------------------------------------------------- Restore ----
    $source = (Resolve-Path -LiteralPath $Path).ProviderPath
    foreach ($name in $DumpName, $UploadsName, $ManifestName) {
        if (-not (Test-Path (Join-Path $source $name))) {
            throw "$source has no $name. If the folder is in OneDrive, wait for it to finish syncing."
        }
    }
    $manifest = Get-Content (Join-Path $source $ManifestName) -Raw | ConvertFrom-Json
    Write-Host "Backup from $($manifest.machine) at $($manifest.created_at) (commit $($manifest.commit))"

    $known = @(Get-ChildItem (Join-Path $InstallDir 'server\migrations') -Filter '*.up.sql' |
        ForEach-Object { $_.Name -replace '\.up\.sql$', '' })
    $unknown = @($manifest.migrations | Where-Object { $_ -notin $known })
    if ($unknown.Count -gt 0) {
        $msg = "The backup was made by newer code; this checkout lacks $($unknown.Count) migration(s), e.g. $($unknown[0]). Update this checkout (re-run the installer) first"
        if (-not $Force) { throw "$msg, or pass -Force." }
        Write-Warning "$msg. Continuing because of -Force."
    }

    if (-not $PSCmdlet.ShouldProcess("Multica server in $InstallDir", 'Replace ALL data with the backup')) { return }

    $safety = Join-Path $env:LOCALAPPDATA "multica-backups\pre-restore-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Write-Step "Saving the current data to $safety"
    New-Item -ItemType Directory -Path $safety -Force | Out-Null
    Save-Backup $safety

    Write-Step 'Stopping backend and frontend'
    Invoke-Compose @('stop', 'backend', 'frontend') | Out-Null
    Invoke-Compose @('up', '-d', 'postgres') | Out-Null
    Wait-PostgresReady

    Write-Step 'Restoring the database'
    Invoke-Compose @('cp', (Join-Path $source $DumpName), "postgres:$ContainerDump") | Out-Null
    try {
        Invoke-Postgres (@(
            'set -e'
            'dropdb -U "$POSTGRES_USER" --if-exists --force "$POSTGRES_DB"'
            'createdb -U "$POSTGRES_USER" -O "$POSTGRES_USER" "$POSTGRES_DB"'
            "pg_restore -U `"`$POSTGRES_USER`" -d `"`$POSTGRES_DB`" --no-owner --no-privileges --exit-on-error $ContainerDump"
        ) -join "`n") | Out-Null
    } finally {
        Invoke-Postgres "rm -f $ContainerDump" | Out-Null
    }

    Write-Step 'Restoring uploads'
    Invoke-UploadsContainer $source "set -e; find $UploadsDir -mindepth 1 -delete; tar xzf /backup/$UploadsName -C $UploadsDir" | Out-Null

    Write-Step 'Starting backend and frontend'
    Invoke-Compose @('up', '-d', 'backend', 'frontend') | Out-Null
    $port = Wait-BackendHealthy
    Write-Ok "Restored. Backend is healthy on port $port. Previous data: $safety"

    Write-Host ''
    Write-Host 'Next steps on this machine:' -ForegroundColor Cyan
    Write-Host '  1. The CLI token belonged to the replaced database. Sign in again and restart the daemon:'
    Write-Host '       multica setup self-host'
    Write-Host '  2. Agents still point at the old machine''s runtimes. Re-bind each one:'
    Write-Host '       multica runtime list'
    Write-Host '       multica agent update <agent-id> --runtime-id <runtime-id-on-this-machine>'
    Write-Host '  3. Keep only one machine running autopilots: pause them on the other server.'
    if ($manifest.s3_storage) { Write-Warning 'The backup server stored attachments in S3; point this server at the same bucket.' }
} finally {
    Pop-Location
}
