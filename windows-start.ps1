<#
.SYNOPSIS
    LegacyPlayers V3 - Windows Server Start Script (no Docker required)

.DESCRIPTION
    Starts all LegacyPlayers V3 services on Windows Server without Docker:
      - MariaDB (assumes it is already installed as a Windows service)
      - Rust backend  (Backend\target\release\backend.exe)
      - Nginx         (serves static webclient files and proxies API)

    Run windows-setup.ps1 first to build the application and configure Nginx.

.PARAMETER NginxPath
    Installation directory of Nginx for Windows. Default: C:\nginx

.PARAMETER MariaDBServiceName
    Name of the MariaDB Windows service. Default: MariaDB

.EXAMPLE
    .\windows-start.ps1

.EXAMPLE
    .\windows-start.ps1 -NginxPath "C:\tools\nginx" -MariaDBServiceName "MySQL"
#>

param(
    [string]$NginxPath           = "C:\nginx",
    [string]$MariaDBServiceName  = "MariaDB"
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Step { param([string]$M) Write-Host "`n$M" -ForegroundColor Cyan }
function Write-Ok   { param([string]$M) Write-Host "  [OK] $M" -ForegroundColor Green  }
function Write-Warn { param([string]$M) Write-Host "  [!!] $M" -ForegroundColor Yellow }
function Write-Fail { param([string]$M) Write-Host "  [ERROR] $M" -ForegroundColor Red  }

# ---------------------------------------------------------------------------
# 1. MariaDB
# ---------------------------------------------------------------------------

Write-Step "[1/3] Starting MariaDB..."

$dbService = Get-Service -Name $MariaDBServiceName -ErrorAction SilentlyContinue
if ($null -eq $dbService) {
    Write-Warn "Windows service '$MariaDBServiceName' not found."
    Write-Warn "If MariaDB is installed under a different service name, re-run with:"
    Write-Warn "  .\windows-start.ps1 -MariaDBServiceName <ServiceName>"
    Write-Warn "Continuing – assuming MariaDB is already running."
} elseif ($dbService.Status -ne 'Running') {
    Start-Service -Name $MariaDBServiceName
    Write-Ok "MariaDB service started"
} else {
    Write-Ok "MariaDB service is already running"
}

# ---------------------------------------------------------------------------
# 2. Backend
# ---------------------------------------------------------------------------

Write-Step "[2/3] Starting backend..."

$backendExe = Join-Path $ScriptDir "Backend\target\release\backend.exe"
if (-not (Test-Path $backendExe)) {
    Write-Fail "Backend executable not found: $backendExe"
    Write-Fail "Run .\windows-setup.ps1 first to build the backend."
    exit 1
}

# Load .env variables into the current process environment
$envFile = Join-Path $ScriptDir ".env"
if (Test-Path $envFile) {
    foreach ($line in Get-Content $envFile) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            [System.Environment]::SetEnvironmentVariable($Matches[1].Trim(), $Matches[2].Trim(), "Process")
        }
    }
    Write-Ok ".env loaded"
}

# Start the backend as a background job so this script keeps running
$backendJob = Start-Job -ScriptBlock {
    param($exe, $dir, $envFile)
    # Re-apply environment variables inside the job
    if (Test-Path $envFile) {
        foreach ($line in Get-Content $envFile) {
            if ($line -match '^\s*([^#=]+)=(.*)$') {
                [System.Environment]::SetEnvironmentVariable($Matches[1].Trim(), $Matches[2].Trim(), "Process")
            }
        }
    }
    Set-Location $dir
    & $exe
} -ArgumentList $backendExe, $ScriptDir, $envFile

Write-Ok "Backend started (Job ID: $($backendJob.Id))"

# ---------------------------------------------------------------------------
# 3. Nginx
# ---------------------------------------------------------------------------

Write-Step "[3/3] Starting Nginx..."

$nginxExe = Join-Path $NginxPath "nginx.exe"
if (-not (Test-Path $nginxExe)) {
    Write-Fail "nginx.exe not found at: $nginxExe"
    Write-Fail "Download from https://nginx.org/en/download.html and extract to $NginxPath"
    exit 1
}

# Stop any running nginx instance first
$existing = Get-Process -Name "nginx" -ErrorAction SilentlyContinue
if ($existing) {
    Write-Warn "Stopping existing nginx processes..."
    $existing | Stop-Process -Force
    Start-Sleep -Seconds 1
}

Push-Location $NginxPath
try {
    Start-Process -FilePath $nginxExe -WorkingDirectory $NginxPath -WindowStyle Hidden
    Write-Ok "Nginx started from $NginxPath"
} finally {
    Pop-Location
}

# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------

Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host " LegacyPlayers V3 is running!" -ForegroundColor Green
Write-Host " Open http://localhost in your browser." -ForegroundColor White
Write-Host "`n Press Ctrl+C to stop the backend and Nginx." -ForegroundColor Gray
Write-Host "============================================================`n"  -ForegroundColor Cyan

# Wait for Ctrl+C; then clean up
try {
    Wait-Job $backendJob | Out-Null
} finally {
    Write-Host "`nStopping services..." -ForegroundColor Yellow

    # Stop backend job
    Stop-Job  $backendJob -ErrorAction SilentlyContinue
    Remove-Job $backendJob -Force -ErrorAction SilentlyContinue
    Write-Host "  Backend stopped." -ForegroundColor Gray

    # Stop nginx
    $nginxExe = Join-Path $NginxPath "nginx.exe"
    if (Test-Path $nginxExe) {
        & $nginxExe -s stop 2>$null
        Write-Host "  Nginx stopped." -ForegroundColor Gray
    }
}
