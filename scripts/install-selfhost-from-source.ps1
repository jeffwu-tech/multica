#Requires -Version 5.1
<#
.SYNOPSIS
    Install (or update) a self-hosted Multica stack on Windows, built entirely from a
    git branch: PostgreSQL + backend + web in Docker, and the multica CLI/daemon.

.DESCRIPTION
    Unlike scripts/install.ps1, which pulls the official release images and CLI, this
    script builds every component from source so changes on a branch are included:

        1. clones (or fast-forwards) -RepoUrl @ -Branch into -InstallDir,
        2. creates .env with random secrets and telemetry opted out (DO_NOT_TRACK,
           ANALYTICS_DISABLED) on first run; an existing .env is kept,
        3. builds the backend and web images and starts the stack
           (docker-compose.selfhost.yml + docker-compose.selfhost.build.yml),
        4. builds multica.exe inside the same golang image the backend Dockerfile uses
           (no local Go toolchain needed) and installs it to %USERPROFILE%\.multica\bin,
        5. sets the daemon's shared issue worktree settings as user environment
           variables (MULTICA_WORKTREE_SHARE_PER_ISSUE=true,
           MULTICA_WORKTREE_BRANCH_PREFIX=-WorktreeBranchPrefix and, when passed,
           MULTICA_WORKTREE_AGENTS=-WorktreeAgents), then runs
           `multica setup self-host` (login + daemon start), or restarts the daemon
           when the CLI is already signed in to this server,
           On a fresh server, setup opens the web page to create the first workspace
           and waits until it exists.
        6. with -AgentsSpec: picks the workspace, waits for this machine's
           runtimes to register in it, and runs scripts\multica-agents.ps1 from the
           checkout to create the exported projects, agents, skills and autopilots there.

    Re-run the script to update: it pulls the branch, rebuilds and restarts everything.
    Database data lives in the Docker volume and survives updates.

    Requirements: 64-bit Windows, Git, Docker Desktop (with `docker compose` v2) running.

    The official Multica Desktop app runs the multica.exe bundled inside it, so its
    daemon does NOT include branch changes. Use the standalone daemon this script
    installs (`multica daemon start|stop|status`) instead of Desktop's.

.PARAMETER RepoUrl
    Git repository to build from.

.PARAMETER Branch
    Branch to build.

.PARAMETER InstallDir
    Where the source checkout, .env and compose project live. An existing checkout
    (e.g. a dev clone whose origin is upstream) is reused: the script fetches from
    whichever remote points at -RepoUrl, adding a 'fork' remote if none does.

.PARAMETER SkipSetup
    Do not run `multica setup self-host` / restart the daemon at the end
    (also skips -AgentsSpec, which needs a signed-in CLI).

.PARAMETER WorktreeBranchPrefix
    Branch prefix for shared issue worktrees (e.g. JWU gives branches like
    JWU/WI01234567). Saved as the user environment variable
    MULTICA_WORKTREE_BRANCH_PREFIX; required on the first install, after that the
    saved value is reused when omitted.

.PARAMETER WorktreeAgents
    Comma-separated agent names (case-insensitive) that get a local_directory
    worktree, e.g. cw-coder. Every other agent then runs without a checkout and
    never waits on an issue's shared worktree (reviewers of a pushed PR, say).
    Saved as the user environment variable MULTICA_WORKTREE_AGENTS; when omitted
    the saved value is kept, and -WorktreeAgents '' clears it so every agent gets
    a worktree again.

.PARAMETER Force
    Discard local changes or unpushed commits on -Branch in an existing
    -InstallDir checkout, or replace a non-git -InstallDir.

.PARAMETER AgentsSpec
    Spec written by `multica-agents.ps1 -Export` (e.g. .\agents.json). Its
    <name>.secrets.json sibling is picked up automatically. Needs PowerShell 7.3+
    (`pwsh`) installed; the import is skipped with a warning otherwise.

.PARAMETER WorkspaceId
    Workspace (ID or slug) to import -AgentsSpec into. Defaults to the only
    workspace the account belongs to.

.PARAMETER PauseAutopilots
    Passed to multica-agents.ps1: create imported autopilots paused, so they do not
    run on both the old and the new machine.

.PARAMETER DevVerificationCode
    Fixed 6-digit login code (MULTICA_DEV_VERIFICATION_CODE) so sign-in does not need
    the code from the backend log. Also sets APP_ENV=development, which the backend
    requires for a fixed code; only use it on a server nobody else can reach.
    Written to .env (also on re-runs, recreating the containers).

.EXAMPLE
    # Fresh machine (Windows PowerShell or PowerShell 7):
    $url = 'https://raw.githubusercontent.com/jeffwu-tech/multica/feat/shared-issue-worktree/scripts/install-selfhost-from-source.ps1'
    Invoke-WebRequest $url -OutFile .\install-selfhost-from-source.ps1
    powershell -ExecutionPolicy Bypass -File .\install-selfhost-from-source.ps1 -WorktreeBranchPrefix JWU

.EXAMPLE
    # Update to the latest commit on the branch (reuses the saved branch prefix):
    .\install-selfhost-from-source.ps1

.EXAMPLE
    # Fresh server: install, create the workspace in the browser when setup asks,
    # then recreate exported projects/agents in it:
    .\install-selfhost-from-source.ps1 -WorktreeBranchPrefix JWU -AgentsSpec .\agents.json

.EXAMPLE
    # Stop the stack (data is kept):
    docker compose -f "C:\git\GitHub\multica\docker-compose.selfhost.yml" down
#>
[CmdletBinding()]
param(
    [string] $RepoUrl = 'https://github.com/jeffwu-tech/multica.git',
    [string] $Branch = 'feat/shared-issue-worktree',
    [string] $InstallDir = 'C:\git\GitHub\multica',
    [switch] $SkipSetup,
    [string] $WorktreeBranchPrefix,
    [string] $WorktreeAgents,
    [switch] $Force,
    [string] $AgentsSpec,
    [string] $WorkspaceId,
    [switch] $PauseAutopilots,
    [string] $DevVerificationCode
)

$ErrorActionPreference = 'Stop'
# Captured here: inside a function $PSBoundParameters is that function's own.
$WorktreeAgentsBound = $PSBoundParameters.ContainsKey('WorktreeAgents')
$ComposeFiles = @('-f', 'docker-compose.selfhost.yml', '-f', 'docker-compose.selfhost.build.yml')
$BinDir = Join-Path $env:USERPROFILE '.multica\bin'
$CliPath = Join-Path $BinDir 'multica.exe'
# Resolve before any Push-Location so a relative path means the caller's directory.
if ($AgentsSpec) { $AgentsSpec = (Resolve-Path -LiteralPath $AgentsSpec).ProviderPath }

# ------------------------------------------------------------------ Helpers ----

function Write-Step { param([string] $Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string] $Message) Write-Host "[OK] $Message" -ForegroundColor Green }

# Runs a native command with output streamed to the console; throws on a non-zero exit.
# ErrorActionPreference is relaxed so Windows PowerShell does not turn stderr
# progress output (git, docker) into terminating errors.
function Invoke-Step {
    param([string] $FilePath, [string[]] $Arguments, [switch] $AllowFailure)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $FilePath @Arguments | Out-Host
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $saved
    }
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "'$FilePath $($Arguments -join ' ')' failed with exit code $code."
    }
    return $code
}

# Runs a native command on this console instead of through the pipeline. Docker
# draws progress bars only when its output is a console; piped, it prints one
# text line per layer update. Returns the exit code.
function Invoke-OnConsole {
    param([string] $FilePath, [string[]] $Arguments)
    $exe = (Get-Command $FilePath -CommandType Application | Select-Object -First 1).Source
    $process = Start-Process -FilePath $exe -ArgumentList $Arguments -NoNewWindow -PassThru
    # Touching Handle keeps ExitCode readable after exit on Windows PowerShell.
    $null = $process.Handle
    $process.WaitForExit()
    return $process.ExitCode
}

# Runs a native command and returns its trimmed stdout (stderr discarded unless -ShowErrors).
function Get-Output {
    param([string] $FilePath, [string[]] $Arguments, [switch] $AllowFailure, [switch] $ShowErrors)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($ShowErrors) { $out = & $FilePath @Arguments } else { $out = & $FilePath @Arguments 2>$null }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $saved
    }
    if ($code -ne 0) {
        if ($AllowFailure) { return $null }
        throw "'$FilePath $($Arguments -join ' ')' failed with exit code $code."
    }
    return (@($out) -join "`n").Trim()
}

function Test-Command { param([string] $Name) [bool] (Get-Command $Name -ErrorAction SilentlyContinue) }

function New-RandomBytes {
    param([int] $Count)
    $bytes = New-Object byte[] $Count
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return , $bytes
}

function New-RandomHex {
    param([int] $ByteCount)
    return -join ((New-RandomBytes $ByteCount) | ForEach-Object { '{0:x2}' -f $_ })
}

function Write-Utf8Lines {
    param([string] $FilePath, [string[]] $Lines)
    [System.IO.File]::WriteAllLines($FilePath, $Lines, (New-Object System.Text.UTF8Encoding $false))
}

# Bypasses any system/corporate proxy: they commonly reject or intercept localhost.
function Test-Health {
    param([string] $Url)
    try {
        $request = [System.Net.WebRequest]::Create($Url)
        $request.Proxy = $null
        $request.Timeout = 3000
        $response = $request.GetResponse()
        $ok = [int] $response.StatusCode -eq 200
        $response.Close()
        return $ok
    } catch {
        return $false
    }
}

function Get-GoArch {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($arch.ToUpperInvariant()) {
        'AMD64' { return 'amd64' }
        'ARM64' { return 'arm64' }
        default { throw "Unsupported Windows architecture '$arch'. Only x64 and ARM64 are supported." }
    }
}

# Host port Docker Compose actually published (ambient env can move it; see install.ps1).
function Get-PublishedPort {
    param([string] $Service, [int] $ContainerPort)
    $out = Get-Output 'docker' (@('compose') + $ComposeFiles + @('port', $Service, "$ContainerPort")) -AllowFailure
    if (-not $out) { return $null }
    $last = @($out -split "`n")[-1].Trim()
    $port = $last.Substring($last.LastIndexOf(':') + 1)
    if ($port -match '^\d+$') { return [int] $port }
    return $null
}

# ---------------------------------------------------------------- Preflight ----

function Test-Prerequisites {
    Write-Step 'Checking prerequisites'
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Multica requires 64-bit Windows.' }
    if (-not (Test-Command 'git')) { throw 'Git is not installed. Install it from https://git-scm.com/download/win and re-run.' }
    if (-not (Test-Command 'docker')) {
        throw 'Docker is not installed. Install Docker Desktop: https://docs.docker.com/desktop/install/windows-install/'
    }
    if ($null -eq (Get-Output 'docker' @('info') -AllowFailure)) {
        throw 'Docker is installed but not running. Start Docker Desktop and re-run.'
    }
    $composeVersion = Get-Output 'docker' @('compose', 'version', '--short') -AllowFailure
    if (-not $composeVersion -or $composeVersion -match '^v?1\.') {
        throw "Docker Compose v2 ('docker compose') is required; found '$composeVersion'."
    }
    Write-Ok "Git, Docker and Docker Compose $composeVersion are available"

    # Checked up front so a missing pwsh does not surface only after a long build.
    if ($AgentsSpec -and -not $SkipSetup) { $script:AgentsShell = Get-AgentsShell }
    $script:BranchPrefix = Resolve-WorktreeBranchPrefix
    if ($DevVerificationCode -and $DevVerificationCode -notmatch '^\d{6}$') {
        throw '-DevVerificationCode must be exactly 6 digits.'
    }
}

# The parameter wins; on re-runs the value saved by an earlier install is reused.
# Validated here with the daemon's own rules, because a bad value stops the daemon
# from starting at all.
function Resolve-WorktreeBranchPrefix {
    $prefix = $WorktreeBranchPrefix
    if (-not $prefix) { $prefix = [Environment]::GetEnvironmentVariable('MULTICA_WORKTREE_BRANCH_PREFIX', 'User') }
    if (-not $prefix) {
        throw 'Pass -WorktreeBranchPrefix (e.g. -WorktreeBranchPrefix JWU) to name shared issue branches.'
    }
    foreach ($component in $prefix.Split('/')) {
        if ($component -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $component.Contains('..') -or
            $component.EndsWith('.') -or $component.EndsWith('.lock')) {
            throw "Worktree branch prefix '$prefix' is not a valid git branch prefix (use letters, digits, '.', '_', '-' and '/' between components)."
        }
    }
    return $prefix
}

# The daemon reads these when it starts. They are saved for the user so a later
# manual `multica daemon start` keeps them, and set on this process so the daemon
# this script starts or restarts picks them up immediately.
function Set-DaemonEnvironment {
    $settings = [ordered]@{
        MULTICA_WORKTREE_SHARE_PER_ISSUE = 'true'
        MULTICA_WORKTREE_BRANCH_PREFIX   = $script:BranchPrefix
    }
    foreach ($name in $settings.Keys) {
        if ([Environment]::GetEnvironmentVariable($name, 'User') -ne $settings[$name]) {
            [Environment]::SetEnvironmentVariable($name, $settings[$name], 'User')
        }
        Set-Item -Path "env:$name" -Value $settings[$name]
    }
    Write-Ok "Daemon environment: MULTICA_WORKTREE_SHARE_PER_ISSUE=true, MULTICA_WORKTREE_BRANCH_PREFIX=$script:BranchPrefix"

    # Bound-parameter check, so -WorktreeAgents '' clears the saved list while
    # omitting the parameter keeps it.
    if ($script:WorktreeAgentsBound) {
        $agents = (($WorktreeAgents -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ','
        if ($agents) {
            [Environment]::SetEnvironmentVariable('MULTICA_WORKTREE_AGENTS', $agents, 'User')
            Set-Item -Path 'env:MULTICA_WORKTREE_AGENTS' -Value $agents
        } else {
            [Environment]::SetEnvironmentVariable('MULTICA_WORKTREE_AGENTS', $null, 'User')
            Remove-Item -Path 'env:MULTICA_WORKTREE_AGENTS' -ErrorAction SilentlyContinue
        }
    } else {
        $agents = [Environment]::GetEnvironmentVariable('MULTICA_WORKTREE_AGENTS', 'User')
        if ($agents) { Set-Item -Path 'env:MULTICA_WORKTREE_AGENTS' -Value $agents }
    }
    if ($agents) {
        Write-Ok "Daemon environment: MULTICA_WORKTREE_AGENTS=$agents (other agents run without a worktree)"
    } else {
        Write-Ok 'Daemon environment: MULTICA_WORKTREE_AGENTS unset (every agent gets a worktree)'
    }
}

# multica-agents.ps1 needs PowerShell 7.3+. Returns $null when this process qualifies,
# otherwise the pwsh executable to run it with.
function Get-AgentsShell {
    $v = $PSVersionTable.PSVersion
    if ($v.Major -gt 7 -or ($v.Major -eq 7 -and $v.Minor -ge 3)) { return $null }
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwsh) {
        throw '-AgentsSpec needs PowerShell 7.3+ (pwsh). Install it with: winget install --id Microsoft.PowerShell'
    }
    return $pwsh.Source
}

# Pulls every base image up front so a blocked registry fails fast with guidance,
# instead of midway through a long build.
function Test-BaseImages {
    $images = New-Object System.Collections.Generic.List[string]
    foreach ($file in 'Dockerfile', 'Dockerfile.web') {
        foreach ($m in (Select-String -Path (Join-Path $InstallDir $file) -Pattern '^FROM\s+(\S+)')) {
            $image = $m.Matches[0].Groups[1].Value
            if ($image -match '[:/]' -and -not $images.Contains($image)) { $images.Add($image) }
        }
    }
    foreach ($m in (Select-String -Path (Join-Path $InstallDir 'docker-compose.selfhost.yml') -Pattern '^\s+image:\s+([^$\s]+)$')) {
        $image = $m.Matches[0].Groups[1].Value
        if (-not $images.Contains($image)) { $images.Add($image) }
    }

    Write-Step "Checking base images: $($images -join ', ')"
    foreach ($image in $images) {
        if ($null -ne (Get-Output 'docker' @('image', 'inspect', $image) -AllowFailure)) {
            Write-Host "    $image (cached)"
            continue
        }
        # Progress is shown on purpose: a first pull is several hundred MB, and a
        # silent pull is indistinguishable from one stalled on an unreachable registry.
        Write-Host "    Pulling $image ..."
        if ((Invoke-OnConsole 'docker' @('pull', $image)) -ne 0) {
            throw ("Docker could not pull '$image'. If this network needs a proxy, set it in Docker Desktop " +
                '(Settings > Resources > Proxies), or pre-load the image with `docker load`, then re-run.')
        }
    }
    Write-Ok 'Base images available'
}

# ------------------------------------------------------------------- Source ----

function Get-RepoKey {
    # Compares remotes regardless of https/ssh form, case or a trailing .git.
    param([string] $Url)
    if (-not $Url) { return '' }
    $key = $Url.Trim().ToLowerInvariant() -replace '^[a-z+]+://', '' -replace '^[^@/]+@', '' -replace '\.git/?$', ''
    return ($key -replace '^([^/:]+):', '$1/').TrimEnd('/')
}

# Remote in an existing checkout that points at -RepoUrl; adds one when none does.
# Existing remotes (e.g. origin -> upstream in a dev checkout) are never rewritten.
function Get-SourceRemote {
    $wanted = Get-RepoKey $RepoUrl
    $remotes = @((Get-Output 'git' @('-C', $InstallDir, 'remote')) -split "`n" | Where-Object { $_ })
    foreach ($remote in $remotes) {
        if ((Get-RepoKey (Get-Output 'git' @('-C', $InstallDir, 'remote', 'get-url', $remote))) -eq $wanted) { return $remote }
    }
    $name = @('fork', 'multica-install') | Where-Object { $remotes -notcontains $_ } | Select-Object -First 1
    if (-not $name) { throw "No remote in $InstallDir points at $RepoUrl. Add one with: git remote add <name> $RepoUrl" }
    Write-Step "Adding remote '$name' -> $RepoUrl"
    $null = Invoke-Step 'git' @('-C', $InstallDir, 'remote', 'add', $name, $RepoUrl)
    return $name
}

function Sync-Source {
    if (Test-Path (Join-Path $InstallDir '.git')) {
        Write-Step "Updating $InstallDir to $RepoUrl @ $Branch"
        $dirty = Get-Output 'git' @('-C', $InstallDir, 'status', '--porcelain', '--untracked-files=no')
        if ($dirty -and -not $Force) {
            throw "$InstallDir has local changes. Commit/stash them, or re-run with -Force to discard them."
        }
        $remote = Get-SourceRemote
        # Earlier installs (scripts/install.ps1) clone shallowly; version stamping needs history + tags.
        if ((Get-Output 'git' @('-C', $InstallDir, 'rev-parse', '--is-shallow-repository')) -eq 'true') {
            $null = Invoke-Step 'git' @('-C', $InstallDir, 'fetch', '--quiet', '--unshallow', '--filter=blob:none', $remote)
        }
        $null = Invoke-Step 'git' @('-C', $InstallDir, 'fetch', '--quiet', '--tags', '--force', $remote,
            "+refs/heads/${Branch}:refs/remotes/${remote}/${Branch}")

        $localBranch = Get-Output 'git' @('-C', $InstallDir, 'rev-parse', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure
        if ($localBranch -and -not $Force) {
            $ahead = [int] (Get-Output 'git' @('-C', $InstallDir, 'rev-list', '--count', "$remote/$Branch..$Branch"))
            if ($ahead -gt 0) {
                throw "Local branch '$Branch' has $ahead commit(s) that are not on $remote. Push them first, or re-run with -Force to reset it to $remote/$Branch."
            }
        }
        $null = Invoke-Step 'git' @('-C', $InstallDir, 'checkout', '--quiet', '--force', '-B', $Branch, "$remote/$Branch")
    } else {
        if ((Test-Path $InstallDir) -and @(Get-ChildItem -LiteralPath $InstallDir -Force).Count -gt 0) {
            if (-not $Force) { throw "$InstallDir exists and is not a git checkout. Re-run with -Force to replace it." }
            Remove-Item -LiteralPath $InstallDir -Recurse -Force
        }
        Write-Step "Cloning $RepoUrl @ $Branch into $InstallDir"
        $parent = Split-Path -Parent $InstallDir
        if (-not (Test-Path $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        $null = Invoke-Step 'git' @('clone', '--quiet', '--filter=blob:none', '--branch', $Branch, $RepoUrl, $InstallDir)
    }

    # Same stamps as the Makefile. A git-describe version (vX.Y.Z-N-gSHA) is what the
    # server's minimum-CLI-version gate recognises as a development build.
    $script:Version = Get-Output 'git' @('-C', $InstallDir, 'describe', '--tags', '--match', 'v[0-9]*', '--always', '--dirty')
    $script:Commit = Get-Output 'git' @('-C', $InstallDir, 'rev-parse', '--short', 'HEAD')
    $script:FullCommit = Get-Output 'git' @('-C', $InstallDir, 'rev-parse', 'HEAD')
    $script:BuildDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    if ($script:Version -notmatch '^v?\d+\.\d+\.\d+') {
        Write-Warning "Version '$script:Version' has no release tag; the server may treat this CLI as too old. Make sure $RepoUrl has the v* tags."
    }
    Write-Ok "Source ready: $Branch @ $script:Commit ($script:Version)"
}

# ---------------------------------------------------------------------- Env ----

# Settings from parameters; only the ones that apply. A fixed login code needs a
# non-production APP_ENV, because the backend ignores it in production.
function Get-EnvSettings {
    $settings = [ordered]@{}
    if ($DevVerificationCode) {
        $settings['APP_ENV'] = 'development'
        $settings['MULTICA_DEV_VERIFICATION_CODE'] = $DevVerificationCode
    }
    return $settings
}

# Replaces KEY=... lines in place and appends keys the file does not have yet.
function Set-EnvFileValues {
    param([string] $EnvPath, [System.Collections.IDictionary] $Values)
    $pending = [ordered]@{}
    foreach ($key in $Values.Keys) { $pending[$key] = $Values[$key] }
    $lines = foreach ($line in [System.IO.File]::ReadAllLines($EnvPath)) {
        if ($line -match '^([A-Z0-9_]+)=' -and $pending.Contains($Matches[1])) {
            "$($Matches[1])=$($pending[$Matches[1]])"
            $pending.Remove($Matches[1])
        } else {
            $line
        }
    }
    $lines = @($lines) + @($pending.Keys | ForEach-Object { "$_=$($pending[$_])" })
    Write-Utf8Lines $EnvPath $lines
}

function Initialize-EnvFile {
    $envPath = Join-Path $InstallDir '.env'
    $settings = Get-EnvSettings
    if (Test-Path $envPath) {
        # Compose refuses to start without JWT_SECRET (e.g. a .env copied from
        # .env.example). A set value is kept: replacing it signs everyone out.
        if ([System.IO.File]::ReadAllText($envPath) -notmatch '(?m)^JWT_SECRET=\S') {
            $settings['JWT_SECRET'] = New-RandomHex 32
        }
        if ($settings.Count -gt 0) {
            Set-EnvFileValues $envPath $settings
            Write-Ok "Updated existing .env: $($settings.Keys -join ', ')"
        } else {
            Write-Ok 'Using existing .env'
        }
        return
    }
    Write-Step 'Creating .env with random secrets'
    $jwt = New-RandomHex 32
    $pgPassword = New-RandomHex 24
    $vcsKey = [Convert]::ToBase64String((New-RandomBytes 32))
    $lines = foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $InstallDir '.env.example'))) {
        if ($line -match '^JWT_SECRET=') { "JWT_SECRET=$jwt" }
        elseif ($line -match '^POSTGRES_PASSWORD=') { "POSTGRES_PASSWORD=$pgPassword" }
        elseif ($line -match '^MULTICA_VCS_SECRET_KEY=') { "MULTICA_VCS_SECRET_KEY=$vcsKey" }
        elseif ($line -match '^(DATABASE_URL=postgres://[^:]+:)[^@]*(@.*)$') { $Matches[1] + $pgPassword + $Matches[2] }
        else { $line }
    }
    Write-Utf8Lines $envPath $lines

    # Opt out of telemetry by default on these private installs.
    $defaults = [ordered]@{ DO_NOT_TRACK = 'true'; ANALYTICS_DISABLED = 'true' }
    foreach ($key in $settings.Keys) { $defaults[$key] = $settings[$key] }
    Set-EnvFileValues $envPath $defaults
    Write-Ok "Generated JWT_SECRET, POSTGRES_PASSWORD and MULTICA_VCS_SECRET_KEY; set $($defaults.Keys -join ', ')"
}

# ------------------------------------------------------------------- Server ----

function Start-Server {
    Write-Step 'Building backend + web images from source and starting the stack (first build takes a while)'
    $env:VERSION = $script:Version
    $env:COMMIT = $script:Commit
    $env:DATE = $script:BuildDate
    $null = Invoke-Step 'docker' (@('compose') + $ComposeFiles + @('up', '-d', '--build'))

    $script:BackendPort = Get-PublishedPort 'backend' 8080
    $script:FrontendPort = Get-PublishedPort 'frontend' 3000
    if (-not $script:BackendPort -or -not $script:FrontendPort) {
        throw "Could not read the published ports. Check: docker compose $($ComposeFiles -join ' ') ps"
    }

    Write-Step "Waiting for the backend on port $script:BackendPort"
    for ($i = 0; $i -lt 60; $i++) {
        if (Test-Health "http://localhost:$script:BackendPort/health") {
            Write-Ok 'Multica server is running'
            return
        }
        Start-Sleep -Seconds 2
    }
    throw "Backend did not become healthy. Check: docker compose $($ComposeFiles -join ' ') logs backend"
}

# ---------------------------------------------------------------------- CLI ----

function Get-GoImage {
    $from = Select-String -Path (Join-Path $InstallDir 'Dockerfile') -Pattern '^FROM\s+(golang:\S+)' | Select-Object -First 1
    if (-not $from) { throw 'Could not find the golang builder image in Dockerfile.' }
    return $from.Matches[0].Groups[1].Value
}

function Build-Cli {
    $goImage = Get-GoImage
    $goArch = Get-GoArch
    Write-Step "Building multica.exe (windows/$goArch) in $goImage"
    $ldflags = "-s -w -X main.version=$script:Version -X main.commit=$script:Commit -X main.buildCommit=$script:FullCommit -X main.date=$script:BuildDate"
    $null = Invoke-Step 'docker' @(
        'run', '--rm',
        '-v', "${InstallDir}:/src",
        '-v', 'multica-go-mod-cache:/go/pkg/mod',
        '-v', 'multica-go-build-cache:/root/.cache/go-build',
        '-w', '/src/server',
        '-e', 'CGO_ENABLED=0', '-e', 'GOOS=windows', '-e', "GOARCH=$goArch",
        $goImage,
        'go', 'build', '-buildvcs=false', '-ldflags', $ldflags, '-o', 'bin/multica.exe', './cmd/multica'
    )
    $script:BuiltCli = Join-Path $InstallDir 'server\bin\multica.exe'
    if (-not (Test-Path $script:BuiltCli)) { throw "Build finished but $script:BuiltCli is missing." }
    Write-Ok 'multica.exe built'
}

function Add-ToUserPath {
    param([string] $Dir)
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (-not ($userPath -and ($userPath.Split(';') -contains $Dir))) {
        $newPath = if ($userPath) { "$userPath;$Dir" } else { $Dir }
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
        Write-Host "    Added $Dir to your user PATH (new terminals pick it up)."
    }
    if (($env:Path.Split(';')) -notcontains $Dir) { $env:Path = "$Dir;$env:Path" }
}

function Install-Cli {
    if (-not (Test-Path $BinDir)) { $null = New-Item -ItemType Directory -Path $BinDir -Force }

    # Windows locks a running exe, so stop the daemon before replacing the binary.
    $script:DaemonWasRunning = $false
    if (Test-Path $CliPath) {
        $status = Get-Output $CliPath @('daemon', 'status', '--output', 'json') -AllowFailure
        if ($status -and $status -match '"status"\s*:\s*"running"') {
            $script:DaemonWasRunning = $true
            Write-Step 'Stopping the running daemon to replace multica.exe'
            $null = Invoke-Step $CliPath @('daemon', 'stop') -AllowFailure
        }
    }

    $copied = $false
    for ($i = 0; $i -lt 30 -and -not $copied; $i++) {
        try {
            Copy-Item -LiteralPath $script:BuiltCli -Destination $CliPath -Force
            $copied = $true
        } catch {
            Start-Sleep -Seconds 1
        }
    }
    if (-not $copied) { throw "Could not replace $CliPath (still in use). Stop any multica process and re-run." }
    Add-ToUserPath $BinDir

    $resolved = (Get-Command multica -ErrorAction SilentlyContinue).Source
    if ($resolved -and $resolved -ne $CliPath) {
        Write-Warning "'multica' on PATH resolves to $resolved, not $CliPath. Remove the other copy so the branch build is used."
    }
    $installedVersion = @((Get-Output $CliPath @('version')) -split "`n")[0]
    Write-Ok "Installed $CliPath ($installedVersion)"
}

# ------------------------------------------------------------------ Connect ----

function Open-LoginCodeWindow {
    # Without RESEND_API_KEY the backend prints login codes to its log instead of emailing them.
    $compose = "docker compose -f '$InstallDir\docker-compose.selfhost.yml' logs -f --since 1m backend"
    $command = "Write-Host 'Waiting for Multica login codes...' -ForegroundColor Cyan; $compose | Select-String 'Verification code'"
    $shell = (Get-Process -Id $PID).Path
    Start-Process -FilePath $shell -ArgumentList @('-NoExit', '-Command', $command) | Out-Null
}

function Connect-Cli {
    if ($SkipSetup) { return }

    $serverUrl = "http://localhost:$script:BackendPort"
    $configured = Get-Output $CliPath @('config', 'show') -AllowFailure
    $signedIn = $configured -and $configured -match [regex]::Escape($serverUrl) -and
        ($null -ne (Get-Output $CliPath @('workspace', 'list') -AllowFailure))

    if ($signedIn) {
        Write-Step 'CLI already signed in to this server; restarting the daemon on the new build'
        $code = Invoke-Step $CliPath @('daemon', 'restart') -AllowFailure
        if ($code -ne 0) { $null = Invoke-Step $CliPath @('daemon', 'start') }
        return
    }

    Write-Step 'Connecting the CLI: a browser opens for sign-in'
    $envText = [System.IO.File]::ReadAllText((Join-Path $InstallDir '.env'))
    $fixedCode = $envText -match '(?m)^MULTICA_DEV_VERIFICATION_CODE=\d{6}\s*$' -and
        $envText -match '(?m)^APP_ENV=(?!production\s*$)\S'
    if ($fixedCode) {
        Write-Host '    Sign in with the fixed code from MULTICA_DEV_VERIFICATION_CODE in .env.'
    } elseif ($envText -notmatch '(?m)^RESEND_API_KEY=\S') {
        Write-Host '    No RESEND_API_KEY is set, so login codes are not emailed.'
        Write-Host '    A second window will show them as they are issued.'
        Open-LoginCodeWindow
    }
    $null = Invoke-Step $CliPath @('setup', 'self-host', '--port', "$script:BackendPort", '--frontend-port', "$script:FrontendPort")
}

# ------------------------------------------------------------------- Agents ----

# Windows PowerShell's ConvertFrom-Json emits a JSON array as one object; assigning
# it first and returning lets callers wrap the elements with @().
function ConvertFrom-JsonList {
    param([string] $Json)
    if (-not $Json) { return }
    $parsed = ConvertFrom-Json $Json
    return $parsed
}

function Resolve-Workspace {
    $workspaces = @(ConvertFrom-JsonList (Get-Output $CliPath @('workspace', 'list', '--output', 'json') -ShowErrors))

    if ($WorkspaceId) {
        $match = @($workspaces | Where-Object { $_.id -eq $WorkspaceId -or $_.slug -eq $WorkspaceId })
        if ($match.Count -eq 0) { throw "Workspace '$WorkspaceId' was not found for this account." }
        return $match[0].id
    }
    if ($workspaces.Count -eq 1) { return $workspaces[0].id }
    if ($workspaces.Count -gt 1) {
        $names = ($workspaces | ForEach-Object { "$($_.name) ($($_.slug))" }) -join ', '
        throw "This account has several workspaces; pass -WorkspaceId <id-or-slug>. Found: $names"
    }
    throw "This account has no workspace yet. Create one at http://localhost:$script:FrontendPort/workspaces/new and re-run."
}

# The daemon registers runtimes per workspace; a workspace created a moment ago may
# need a daemon restart before its runtimes show up.
function Wait-LocalRuntimes {
    param([string] $WsId)

    $status = ConvertFrom-Json (Get-Output $CliPath @('daemon', 'status', '--output', 'json'))
    if ($status.status -ne 'running') {
        $null = Invoke-Step $CliPath @('daemon', 'start')
        $status = ConvertFrom-Json (Get-Output $CliPath @('daemon', 'status', '--output', 'json'))
    }

    Write-Step "Waiting for this machine's runtimes to register in the workspace"
    for ($i = 1; $i -le 60; $i++) {
        if ($i -eq 30) { $null = Invoke-Step $CliPath @('daemon', 'restart') -AllowFailure }
        $runtimes = @(ConvertFrom-JsonList (Get-Output $CliPath @('runtime', 'list', '--output', 'json', '--workspace-id', $WsId) -AllowFailure))
        $mine = @($runtimes | Where-Object { $_.daemon_id -eq $status.daemon_id })
        if ($mine.Count -gt 0) {
            Write-Ok "Runtimes on this machine: $(($mine | ForEach-Object { $_.provider }) -join ', ')"
            return
        }
        Start-Sleep -Seconds 2
    }
    throw "No runtimes from this machine registered in the workspace. Install and sign in to the agent CLIs (claude, codex, copilot, ...), check 'multica daemon status', then re-run."
}

function Import-Agents {
    if (-not $AgentsSpec) { return }
    if ($SkipSetup) {
        Write-Warning '-AgentsSpec was ignored because -SkipSetup leaves the CLI signed out.'
        return
    }
    $agentsScript = Join-Path $InstallDir 'scripts\multica-agents.ps1'
    if (-not (Test-Path $agentsScript)) { throw "$agentsScript does not exist on $Branch." }

    $script:AgentsWorkspaceId = Resolve-Workspace
    Wait-LocalRuntimes $script:AgentsWorkspaceId

    Write-Step "Creating projects, agents, skills and autopilots from $AgentsSpec"
    $params = @{ Path = $AgentsSpec; WorkspaceId = $script:AgentsWorkspaceId }
    if ($PauseAutopilots) { $params.PauseAutopilots = $true }
    if ($script:AgentsShell) {
        & $script:AgentsShell -NoProfile -Command {
            param($ScriptPath, $Params)
            & $ScriptPath @Params
            exit $LASTEXITCODE
        } -args $agentsScript, $params
    } else {
        & $agentsScript @params
    }
    if ($LASTEXITCODE -ne 0) { throw "multica-agents.ps1 reported failures (exit code $LASTEXITCODE)." }
    Write-Ok 'Projects, agents, skills and autopilots are in place'
}

# --------------------------------------------------------------------- Main ----

Test-Prerequisites
Sync-Source
Test-BaseImages
Push-Location $InstallDir
try {
    Initialize-EnvFile
    Start-Server
    Build-Cli
    Install-Cli
    Set-DaemonEnvironment
    Connect-Cli
    try {
        Import-Agents
    } catch {
        $script:AgentsError = $_.Exception.Message
    }
} finally {
    Pop-Location
}

$composeCmd = "docker compose -f `"$InstallDir\docker-compose.selfhost.yml`" -f `"$InstallDir\docker-compose.selfhost.build.yml`""
Write-Host ''
Write-Host '  ==========================================================' -ForegroundColor Green
Write-Host "  Multica $script:Version ($Branch) is running" -ForegroundColor Green
Write-Host '  ==========================================================' -ForegroundColor Green
Write-Host "  Web:      http://localhost:$script:FrontendPort"
Write-Host "  Backend:  http://localhost:$script:BackendPort"
Write-Host "  Source:   $InstallDir"
Write-Host "  CLI:      $CliPath"
Write-Host ''
Write-Host '  Update:   re-run this script'
Write-Host "  Logs:     $composeCmd logs -f backend"
Write-Host "  Stop:     $composeCmd down   (data is kept)"
Write-Host '  Daemon:   multica daemon status | start | stop'
Write-Host "  Worktree: shared per issue, branches $script:BranchPrefix/<work item or issue key>"
if ($SkipSetup) {
    Write-Host ''
    Write-Host "  Next:     multica setup self-host --port $script:BackendPort --frontend-port $script:FrontendPort"
}
if ($AgentsSpec -and -not $SkipSetup) {
    Write-Host ''
    if ($script:AgentsError) {
        Write-Host "  Agents import did not finish: $script:AgentsError" -ForegroundColor Yellow
        Write-Host '  Fix the cause and re-run this script (it skips what already exists), or run only the import:'
        $wsArg = if ($script:AgentsWorkspaceId) { " -WorkspaceId $script:AgentsWorkspaceId" } else { '' }
        Write-Host "    pwsh -File `"$InstallDir\scripts\multica-agents.ps1`" -Path `"$AgentsSpec`"$wsArg"
    } else {
        Write-Host "  Agents:   imported from $AgentsSpec into workspace $script:AgentsWorkspaceId"
    }
}
Write-Host ''
Write-Host '  Use this standalone daemon, not the Multica Desktop app''s bundled one: only this' -ForegroundColor Yellow
Write-Host "  build includes the changes on $Branch." -ForegroundColor Yellow
Write-Host ''
if ($script:AgentsError) { exit 1 }
