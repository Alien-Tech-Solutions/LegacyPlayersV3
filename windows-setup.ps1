<#
.SYNOPSIS
    LegacyPlayers V3 – Windows Server Setup Script (no Docker required).

.DESCRIPTION
    One-shot script that prepares a Windows Server to run all LegacyPlayers
    V3 components natively without Docker:

      1. Validates that all required tools are installed and reachable.
      2. Installs / configures the Rust nightly toolchain via rustup.
      3. Creates the MariaDB database and applies every SQL patch found in
         Database\patches using the .NET GZipStream (no external gunzip needed).
      4. Builds the Rust backend with `cargo build --release`.
      5. Generates webclient template files, installs npm dependencies, and
         runs `ng build --prod`.
      6. Writes an nginx.conf (from ReverseProxy\nginx-windows.conf) with the
         correct dist path substituted, ready for the local Nginx installation.
      7. Creates the .env file for the backend (if one does not already exist).

    After this script completes, run .\windows-start.ps1 to start all services.

.PARAMETER MariaDBHost
    Hostname or IP of the MariaDB/MySQL server.  Default: 127.0.0.1

.PARAMETER MariaDBPort
    TCP port of MariaDB.  Default: 3306

.PARAMETER MariaDBRootPassword
    Root password for MariaDB.  Default: vagrant
    Change this to a strong password in production!

.PARAMETER DatabaseName
    Name of the application database.  Default: main

.PARAMETER NginxPath
    Directory where Nginx for Windows is installed.
    Default: C:\nginx
    Download from https://nginx.org/en/download.html and extract there.

.PARAMETER SkipBackendBuild
    Skip the Rust backend build step (useful when iterating on webclient only).

.PARAMETER SkipWebclientBuild
    Skip the Angular webclient build step.

.EXAMPLE
    .\windows-setup.ps1

.EXAMPLE
    .\windows-setup.ps1 -MariaDBRootPassword "S3cur3!" -NginxPath "D:\tools\nginx"
#>

[CmdletBinding()]
param(
    [string]$MariaDBHost         = "127.0.0.1",
    [string]$MariaDBPort         = "3306",
    [string]$MariaDBRootPassword = "vagrant",
    [string]$DatabaseName        = "main",
    [string]$NginxPath           = "C:\nginx",
    [switch]$SkipBackendBuild,
    [switch]$SkipWebclientBuild
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ── Helpers ────────────────────────────────────────────────────────────────

function Write-Step  { param([string]$M) Write-Host "`n$M" -ForegroundColor Cyan   }
function Write-Ok    { param([string]$M) Write-Host "  [OK]    $M" -ForegroundColor Green  }
function Write-Warn  { param([string]$M) Write-Host "  [WARN]  $M" -ForegroundColor Yellow }
function Write-Fail  { param([string]$M) Write-Host "  [ERROR] $M" -ForegroundColor Red    }

function Test-Cmd {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Invoke-Mysql {
    param(
        [Parameter(Mandatory)][string]$Sql,
        [string]$Database = ""
    )
    $mysqlArgs = @(
        "--host=$MariaDBHost",
        "--port=$MariaDBPort",
        "--user=root",
        "--password=$MariaDBRootPassword",
        "--batch",
        "--execute=$Sql"
    )
    if ($Database) { $mysqlArgs += $Database }
    & mysql @mysqlArgs
    if ($LASTEXITCODE -ne 0) { throw "MySQL command failed (exit $LASTEXITCODE)." }
}

function Decompress-Gz {
    <#
    Uses .NET's built-in GZipStream – no external gunzip required.
    Returns the decompressed content as a UTF-8 string.
    #>
    param([string]$Path)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $gz  = New-Object System.IO.Compression.GZipStream(
                   $fs, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $sr  = New-Object System.IO.StreamReader($gz, [System.Text.Encoding]::UTF8)
            try   { return $sr.ReadToEnd() }
            finally { $sr.Close() }
        } finally { $gz.Close() }
    } finally { $fs.Close() }
}

# ── Step 1 – Prerequisites ─────────────────────────────────────────────────

Write-Step "[1/6] Checking prerequisites..."

$missing = [System.Collections.Generic.List[string]]::new()

foreach ($cmd in @("mysql", "cargo", "rustup", "node", "npm")) {
    if (Test-Cmd $cmd) { Write-Ok "$cmd found" }
    else {
        Write-Fail "$cmd not found"
        $missing.Add($cmd)
    }
}

$nginxExe = Join-Path $NginxPath "nginx.exe"
if (Test-Path $nginxExe) {
    Write-Ok "nginx.exe found at $NginxPath"
} else {
    Write-Fail "nginx.exe not found at $NginxPath"
    $missing.Add("nginx (expected at $NginxPath)")
}

if ($missing.Count -gt 0) {
    Write-Host ""
    Write-Host "The following required components are missing." -ForegroundColor Red
    Write-Host "Install them and re-run this script:" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  MariaDB : https://mariadb.org/download/" -ForegroundColor White
    Write-Host "            During install, add the bin directory to PATH." -ForegroundColor Gray
    Write-Host "  Rust    : https://rustup.rs/" -ForegroundColor White
    Write-Host "  Node.js : https://nodejs.org/ (LTS recommended)" -ForegroundColor White
    Write-Host "  Nginx   : https://nginx.org/en/download.html" -ForegroundColor White
    Write-Host "            Extract the ZIP so that nginx.exe is at: $NginxPath\nginx.exe" -ForegroundColor Gray
    Write-Host ""
    exit 1
}

# ── Step 2 – Rust nightly toolchain ───────────────────────────────────────

Write-Step "[2/6] Configuring Rust nightly toolchain..."

rustup install nightly
if ($LASTEXITCODE -ne 0) { Write-Fail "rustup install nightly failed"; exit 1 }

rustup default nightly
if ($LASTEXITCODE -ne 0) { Write-Fail "rustup default nightly failed"; exit 1 }

# Add components – ignore if already present (rustup returns 0 either way)
rustup component add clippy  --toolchain nightly
rustup component add rustfmt --toolchain nightly

Write-Ok "Rust nightly toolchain ready"

# ── Step 3 – Database initialisation ──────────────────────────────────────

Write-Step "[3/6] Initialising database..."

# Create DB (idempotent)
Invoke-Mysql "CREATE DATABASE IF NOT EXISTS \`$DatabaseName\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
Write-Ok "Database '$DatabaseName' ready"

# Apply SQL patches using the same logic as Database/merger.ps1
$patchDir    = Join-Path $ScriptDir "Database\patches"
$counterFile = Join-Path $ScriptDir "Database\db_patch_count"

$currentCount = -1
if (Test-Path $counterFile) {
    $raw = (Get-Content $counterFile -Raw).Trim()
    if ($raw -match '^\d+$') { $currentCount = [int]$raw }
}

Write-Host "  Current patch level : $currentCount" -ForegroundColor Gray

$patches = Get-ChildItem -Path $patchDir -Filter "*.sql.gz" |
           Where-Object {
               if ($_.Name -match '^(\d{5})') { return [int]$Matches[1] -gt $currentCount }
               return $false
           } |
           Sort-Object Name

if ($patches.Count -eq 0) {
    Write-Ok "Database already up-to-date (no new patches)"
} else {
    Write-Host "  Applying $($patches.Count) patch(es)..." -ForegroundColor Gray

    $highestVersion = $currentCount
    $mergeSql       = Join-Path $ScriptDir "Database\merge.sql"
    if (Test-Path $mergeSql) { Remove-Item $mergeSql -Force }

    foreach ($patch in $patches) {
        Write-Host "    $($patch.Name)" -ForegroundColor DarkGray
        $sql = Decompress-Gz $patch.FullName
        Add-Content -Path $mergeSql -Value $sql   -Encoding UTF8
        Add-Content -Path $mergeSql -Value ""     -Encoding UTF8
        if ($patch.Name -match '^(\d{5})') {
            $ver = [int]$Matches[1]
            if ($ver -gt $highestVersion) { $highestVersion = $ver }
        }
    }

    # Feed the merged SQL to MySQL
    Get-Content $mergeSql -Raw | & mysql `
        "--host=$MariaDBHost" `
        "--port=$MariaDBPort" `
        "--user=root" `
        "--password=$MariaDBRootPassword" `
        $DatabaseName

    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Failed to apply patches (mysql exit $LASTEXITCODE)"
        Remove-Item $mergeSql -Force -ErrorAction SilentlyContinue
        exit 1
    }

    Set-Content -Path $counterFile -Value $highestVersion -NoNewline
    Remove-Item $mergeSql -Force
    Write-Ok "All patches applied. New patch level: $highestVersion"
}

# ── Step 4 – Build backend ─────────────────────────────────────────────────

if ($SkipBackendBuild) {
    Write-Step "[4/6] Skipping backend build (--SkipBackendBuild set)"
} else {
    Write-Step "[4/6] Building Rust backend (this may take several minutes)..."

    Push-Location (Join-Path $ScriptDir "Backend")
    try {
        cargo build --release
        if ($LASTEXITCODE -ne 0) { throw "cargo build --release failed (exit $LASTEXITCODE)" }
        Write-Ok "Backend binary: Backend\target\release\backend.exe"
    } finally {
        Pop-Location
    }
}

# ── Step 5 – Build Angular webclient ──────────────────────────────────────

if ($SkipWebclientBuild) {
    Write-Step "[5/6] Skipping webclient build (--SkipWebclientBuild set)"
} else {
    Write-Step "[5/6] Building Angular webclient..."

    Push-Location (Join-Path $ScriptDir "Webclient")
    try {
        # Run the PowerShell template-preparation script
        $prepareScript = Join-Path $ScriptDir "Webclient\tools\prepare.ps1"
        Write-Host "  Running template preparation..." -ForegroundColor Gray
        & powershell.exe -ExecutionPolicy Bypass -NonInteractive -File $prepareScript
        if ($LASTEXITCODE -ne 0) { throw "prepare.ps1 failed (exit $LASTEXITCODE)" }

        Write-Host "  Installing npm dependencies (npm ci)..." -ForegroundColor Gray
        npm ci
        if ($LASTEXITCODE -ne 0) { throw "npm ci failed (exit $LASTEXITCODE)" }

        Write-Host "  Building Angular app (npm run build)..." -ForegroundColor Gray
        npm run build
        if ($LASTEXITCODE -ne 0) { throw "npm run build failed (exit $LASTEXITCODE)" }

        # Run post-build optimisation steps
        Write-Host "  Minifying HTML..." -ForegroundColor Gray
        & powershell.exe -ExecutionPolicy Bypass -NonInteractive `
            -File (Join-Path $ScriptDir "Webclient\tools\minifyHtml.ps1")
        if ($LASTEXITCODE -ne 0) { throw "minifyHtml.ps1 failed (exit $LASTEXITCODE)" }

        Write-Host "  Inlining global styles..." -ForegroundColor Gray
        & powershell.exe -ExecutionPolicy Bypass -NonInteractive `
            -File (Join-Path $ScriptDir "Webclient\tools\inlineGlobalStyles.ps1")
        if ($LASTEXITCODE -ne 0) { throw "inlineGlobalStyles.ps1 failed (exit $LASTEXITCODE)" }

        Write-Ok "Webclient built: Webclient\dist\Webclient"
    } finally {
        Pop-Location
    }
}

# ── Step 6 – Configure Nginx ───────────────────────────────────────────────

Write-Step "[6/6] Configuring Nginx..."

$templateConf = Join-Path $ScriptDir "ReverseProxy\nginx-windows.conf"
$nginxConfDir = Join-Path $NginxPath "conf"
$nginxTarget  = Join-Path $nginxConfDir "nginx.conf"
$distPath     = Join-Path $ScriptDir "Webclient\dist\Webclient"

if (-not (Test-Path $templateConf)) {
    Write-Fail "Nginx template not found: $templateConf"
    exit 1
}

if (-not (Test-Path $nginxConfDir)) {
    New-Item -ItemType Directory -Path $nginxConfDir | Out-Null
}

# Nginx requires forward slashes even on Windows
$nginxDistPath = $distPath -replace '\\', '/'

$confContent = (Get-Content $templateConf -Raw -Encoding UTF8) `
               -replace 'WEBCLIENT_DIST_PATH', $nginxDistPath

# Back up existing config
if (Test-Path $nginxTarget) {
    Copy-Item $nginxTarget "$nginxTarget.bak" -Force
    Write-Warn "Previous nginx.conf backed up to nginx.conf.bak"
}

Set-Content -Path $nginxTarget -Value $confContent -Encoding UTF8
Write-Ok "Nginx configured: $nginxTarget"

# ── Create .env for the backend ────────────────────────────────────────────

$envFile = Join-Path $ScriptDir ".env"
if (-not (Test-Path $envFile)) {
    $storagePath = Join-Path $ScriptDir "Storage"
    # Use forward slashes in the path stored in .env (Rocket reads it on Windows too)
    $storagePathFwd = $storagePath -replace '\\', '/'

    $envContent = @"
MYSQL_URL=mysql://root:$MariaDBRootPassword@$MariaDBHost/$DatabaseName
ROCKET_DATABASES={main={url="mysql://root:$MariaDBRootPassword@$MariaDBHost/$DatabaseName"}}
SMTP_DNS=127.0.0.1:25
HOST=http://localhost
MODEL_GENERATOR=http://localhost:5555
INSTANCE_STORAGE_PATH=$storagePathFwd
"@
    Set-Content -Path $envFile -Value $envContent -Encoding UTF8
    Write-Ok ".env created: $envFile"
} else {
    Write-Warn ".env already exists – not overwritten. Verify MYSQL_URL / ROCKET_DATABASES."
}

# Ensure Storage directory exists
$storageDir = Join-Path $ScriptDir "Storage"
if (-not (Test-Path $storageDir)) {
    New-Item -ItemType Directory -Path $storageDir | Out-Null
    Write-Ok "Storage directory created: $storageDir"
}

# ── Done ───────────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " Setup complete!" -ForegroundColor Green
Write-Host " Run .\windows-start.ps1 to start the backend and Nginx." -ForegroundColor White
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
