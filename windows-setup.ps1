<#
.SYNOPSIS
    LegacyPlayers V3 - Windows Server Setup Script (no Docker required)

.DESCRIPTION
    Sets up all components of LegacyPlayers V3 on a Windows Server natively:
      - Validates prerequisites (MariaDB, Rust/Cargo, Node.js, Nginx)
      - Initialises the MariaDB database and applies all SQL patches
      - Builds the Rust backend
      - Builds the Angular webclient
      - Configures Nginx to serve the site on port 80

.PARAMETER MariaDBHost
    Hostname or IP of the MariaDB/MySQL server. Default: 127.0.0.1

.PARAMETER MariaDBPort
    Port of the MariaDB/MySQL server. Default: 3306

.PARAMETER MariaDBRootPassword
    Root password for MariaDB. Default: vagrant

.PARAMETER DatabaseName
    Name of the database to create/use. Default: main

.PARAMETER StoragePath
    Path used by the backend to store instance files. Default: .\Storage

.PARAMETER NginxPath
    Installation directory of Nginx for Windows. Default: C:\nginx

.EXAMPLE
    .\windows-setup.ps1

.EXAMPLE
    .\windows-setup.ps1 -MariaDBRootPassword "MySecretPass" -NginxPath "C:\tools\nginx"
#>

param(
    [string]$MariaDBHost         = "127.0.0.1",
    [string]$MariaDBPort         = "3306",
    [string]$MariaDBRootPassword = "vagrant",
    [string]$DatabaseName        = "main",
    [string]$StoragePath         = ".\Storage",
    [string]$NginxPath           = "C:\nginx"
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------

function Write-Step {
    param([string]$Message)
    Write-Host "`n$Message" -ForegroundColor Cyan
}

function Write-Ok   { param([string]$M) Write-Host "  [OK] $M"   -ForegroundColor Green  }
function Write-Warn { param([string]$M) Write-Host "  [!!] $M"   -ForegroundColor Yellow }
function Write-Fail { param([string]$M) Write-Host "  [ERROR] $M" -ForegroundColor Red    }

function Test-Command {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Invoke-MySQL {
    param([string]$Sql, [string]$Database = "")
    $args = @("-h", $MariaDBHost, "-P", $MariaDBPort, "-u", "root", "-p$MariaDBRootPassword")
    if ($Database) { $args += $Database }
    $Sql | & mysql @args
    if ($LASTEXITCODE -ne 0) { throw "MySQL command failed." }
}

# ---------------------------------------------------------------------------
# Step 1 - Prerequisites
# ---------------------------------------------------------------------------

Write-Step "[1/6] Checking prerequisites..."

$missing = @()
foreach ($cmd in @("mysql", "cargo", "rustup", "node", "npm")) {
    if (Test-Command $cmd) {
        Write-Ok "$cmd found"
    } else {
        Write-Fail "$cmd not found"
        $missing += $cmd
    }
}

# Nginx does not need to be on PATH; we only check the install directory later
if (-not (Test-Path (Join-Path $NginxPath "nginx.exe"))) {
    Write-Warn "nginx.exe not found under $NginxPath"
    Write-Warn "Download Nginx for Windows from https://nginx.org/en/download.html and extract to $NginxPath"
    $missing += "nginx (not found at $NginxPath)"
}

if ($missing.Count -gt 0) {
    Write-Host "`nThe following required tools are missing. Please install them and re-run this script:" -ForegroundColor Red
    Write-Host "  - MariaDB  : https://mariadb.org/download/" -ForegroundColor White
    Write-Host "  - Rust     : https://rustup.rs/" -ForegroundColor White
    Write-Host "  - Node.js  : https://nodejs.org/" -ForegroundColor White
    Write-Host "  - Nginx    : https://nginx.org/en/download.html  (extract to $NginxPath)" -ForegroundColor White
    exit 1
}

# ---------------------------------------------------------------------------
# Step 2 - Rust nightly toolchain
# ---------------------------------------------------------------------------

Write-Step "[2/6] Configuring Rust nightly toolchain..."

rustup install nightly
rustup default nightly
rustup component add clippy  --toolchain nightly
rustup component add rustfmt --toolchain nightly
Write-Ok "Rust nightly toolchain ready"

# ---------------------------------------------------------------------------
# Step 3 - Database initialisation
# ---------------------------------------------------------------------------

Write-Step "[3/6] Initialising database..."

# Create database (idempotent)
Invoke-MySQL "CREATE DATABASE IF NOT EXISTS \`$DatabaseName\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
Write-Ok "Database '$DatabaseName' ready"

# Apply SQL patches in version order
$patchDir = Join-Path $ScriptDir "Database\patches"
$patches  = Get-ChildItem -Path $patchDir -Filter "*.sql.gz" | Sort-Object Name

if ($patches.Count -eq 0) {
    Write-Warn "No SQL patch files found in $patchDir"
} else {
    Write-Host "  Applying $($patches.Count) patches..." -ForegroundColor Gray
    foreach ($patch in $patches) {
        Write-Host "    $($patch.Name)" -ForegroundColor DarkGray
        # gunzip is built-in on Windows 10 1803+ / Server 2019+
        $decompressed = & cmd /c "gunzip -c `"$($patch.FullName)`"" 2>&1
        if ($LASTEXITCODE -ne 0) {
            # Fallback: use .NET GZipStream
            $fs  = [System.IO.File]::OpenRead($patch.FullName)
            $gz  = New-Object System.IO.Compression.GZipStream($fs, [System.IO.Compression.CompressionMode]::Decompress)
            $sr  = New-Object System.IO.StreamReader($gz)
            $decompressed = $sr.ReadToEnd()
            $sr.Close(); $gz.Close(); $fs.Close()
        }
        $decompressed | & mysql -h $MariaDBHost -P $MariaDBPort -u root -p"$MariaDBRootPassword" $DatabaseName
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "Failed to apply patch: $($patch.Name)"
            exit 1
        }
    }
    Write-Ok "All patches applied"
}

# ---------------------------------------------------------------------------
# Step 4 - Build the Rust backend
# ---------------------------------------------------------------------------

Write-Step "[4/6] Building the backend (this may take several minutes)..."

Push-Location (Join-Path $ScriptDir "Backend")
try {
    cargo build --release
    if ($LASTEXITCODE -ne 0) { throw "cargo build failed" }
    Write-Ok "Backend built: Backend\target\release\backend.exe"
} finally {
    Pop-Location
}

# ---------------------------------------------------------------------------
# Step 5 - Build the Angular webclient
# ---------------------------------------------------------------------------

Write-Step "[5/6] Building the webclient..."

Push-Location (Join-Path $ScriptDir "Webclient")
try {
    # Run the PowerShell prepare script (equivalent of prepare.sh)
    $prepareScript = Join-Path $ScriptDir "Webclient\tools\prepare.ps1"
    if (Test-Path $prepareScript) {
        & powershell -ExecutionPolicy Bypass -File $prepareScript
    } else {
        Write-Warn "prepare.ps1 not found; skipping template generation"
    }

    npm ci
    if ($LASTEXITCODE -ne 0) { throw "npm ci failed" }

    npm run build
    if ($LASTEXITCODE -ne 0) { throw "npm build failed" }

    Write-Ok "Webclient built: Webclient\dist\Webclient"
} finally {
    Pop-Location
}

# ---------------------------------------------------------------------------
# Step 6 - Configure Nginx
# ---------------------------------------------------------------------------

Write-Step "[6/6] Configuring Nginx..."

$distPath    = Join-Path $ScriptDir "Webclient\dist\Webclient"
$nginxConf   = Join-Path $ScriptDir "ReverseProxy\nginx-windows.conf"
$nginxTarget = Join-Path $NginxPath "conf\nginx.conf"

# Replace the placeholder in the template with the actual dist path
$confContent = Get-Content $nginxConf -Raw
# Nginx on Windows requires forward slashes
$nginxDistPath = $distPath -replace '\\', '/'
$confContent   = $confContent -replace 'WEBCLIENT_DIST_PATH', $nginxDistPath

# Back up existing nginx.conf if present
if (Test-Path $nginxTarget) {
    Copy-Item $nginxTarget "$nginxTarget.bak" -Force
    Write-Warn "Existing nginx.conf backed up to nginx.conf.bak"
}

Set-Content -Path $nginxTarget -Value $confContent
Write-Ok "Nginx configured: $nginxTarget"

# Create .env file for the backend (if not already present)
$envFile = Join-Path $ScriptDir ".env"
if (-not (Test-Path $envFile)) {
    $resolvedStorage = (Resolve-Path -LiteralPath $ScriptDir).Path + "\Storage"
    $envContent = @"
MYSQL_URL=mysql://root:$MariaDBRootPassword@$MariaDBHost/main
ROCKET_DATABASES={main={url="mysql://root:$MariaDBRootPassword@$MariaDBHost/main"}}
SMTP_DNS=127.0.0.1:25
HOST=http://localhost
MODEL_GENERATOR=http://localhost:5555
INSTANCE_STORAGE_PATH=$resolvedStorage
"@
    Set-Content -Path $envFile -Value $envContent
    Write-Ok ".env file created at $envFile"
} else {
    Write-Warn ".env already exists – not overwritten. Verify its contents."
}

# Create Storage directory
$resolvedStoragePath = Join-Path $ScriptDir "Storage"
if (-not (Test-Path $resolvedStoragePath)) {
    New-Item -ItemType Directory -Path $resolvedStoragePath | Out-Null
    Write-Ok "Storage directory created: $resolvedStoragePath"
}

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host " Setup complete!  Run .\windows-start.ps1 to start all services." -ForegroundColor Green
Write-Host "============================================================`n"  -ForegroundColor Cyan
