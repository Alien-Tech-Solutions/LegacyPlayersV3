<#
.SYNOPSIS
    LegacyPlayers V3 – Windows Server Start Script (no Docker required).

.DESCRIPTION
    Starts (or verifies) each service that LegacyPlayers V3 needs:

      1. MariaDB  – started via the Windows Service Manager.
      2. Backend  – Backend\target\release\backend.exe, reading .env for
                    configuration.  Launched as a background process.
      3. Nginx    – launched from NginxPath, serving on port 80.

    The script waits until Ctrl+C is pressed, then gracefully stops the
    backend process and sends `nginx -s stop`.

    Run .\windows-setup.ps1 first to build the application.

.PARAMETER NginxPath
    Directory where Nginx for Windows is installed.  Default: C:\nginx

.PARAMETER MariaDBServiceName
    Name of the Windows Service for MariaDB.  Default: MariaDB
    Common alternatives: MySQL, MariaDB10, MariaDB11

.EXAMPLE
    .\windows-start.ps1

.EXAMPLE
    .\windows-start.ps1 -NginxPath "D:\tools\nginx" -MariaDBServiceName "MySQL"
#>

[CmdletBinding()]
param(
    [string]$NginxPath          = "C:\nginx",
    [string]$MariaDBServiceName = "MariaDB"
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ── Helpers ────────────────────────────────────────────────────────────────

function Write-Step { param([string]$M) Write-Host "`n$M" -ForegroundColor Cyan   }
function Write-Ok   { param([string]$M) Write-Host "  [OK]   $M" -ForegroundColor Green  }
function Write-Warn { param([string]$M) Write-Host "  [WARN] $M" -ForegroundColor Yellow }
function Write-Fail { param([string]$M) Write-Host "  [ERR]  $M" -ForegroundColor Red    }

# ── Step 1 – MariaDB ──────────────────────────────────────────────────────

Write-Step "[1/3] Starting MariaDB..."

$dbSvc = Get-Service -Name $MariaDBServiceName -ErrorAction SilentlyContinue

if ($null -eq $dbSvc) {
    # Try common alternative service names automatically
    $alternatives = @("MySQL", "MariaDB10", "MariaDB11", "mariadbd")
    $found = $false
    foreach ($alt in $alternatives) {
        $altSvc = Get-Service -Name $alt -ErrorAction SilentlyContinue
        if ($null -ne $altSvc) {
            Write-Warn "Service '$MariaDBServiceName' not found; using '$alt' instead."
            $dbSvc = $altSvc
            $found = $true
            break
        }
    }
    if (-not $found) {
        Write-Warn "No known MariaDB/MySQL Windows service was found."
        Write-Warn "Assuming MariaDB is already running (e.g. started manually)."
        Write-Warn "If it is not, re-run with: -MariaDBServiceName <ServiceName>"
    }
}

if ($null -ne $dbSvc) {
    if ($dbSvc.Status -ne 'Running') {
        Write-Host "  Starting service '$($dbSvc.Name)'..." -ForegroundColor Gray
        Start-Service -Name $dbSvc.Name
        # Wait up to 30 s for the service to reach Running state
        $dbSvc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        Write-Ok "MariaDB service '$($dbSvc.Name)' started"
    } else {
        Write-Ok "MariaDB service '$($dbSvc.Name)' is already running"
    }
}

# ── Step 2 – Backend ──────────────────────────────────────────────────────

Write-Step "[2/3] Starting backend..."

$backendExe = Join-Path $ScriptDir "Backend\target\release\backend.exe"
if (-not (Test-Path $backendExe)) {
    Write-Fail "backend.exe not found: $backendExe"
    Write-Fail "Run .\windows-setup.ps1 first to build the backend."
    exit 1
}

# Load .env into the current process environment so the backend inherits them
$envFile = Join-Path $ScriptDir ".env"
if (Test-Path $envFile) {
    foreach ($line in Get-Content $envFile -Encoding UTF8) {
        if ($line -match '^\s*([^#=\s][^=]*)=(.*)$') {
            $envKey   = $Matches[1].Trim()
            $envValue = $Matches[2].Trim()
            [System.Environment]::SetEnvironmentVariable($envKey, $envValue, "Process")
        }
    }
    Write-Ok ".env loaded"
} else {
    Write-Warn ".env not found – backend will use its compiled-in defaults."
    Write-Warn "Run .\windows-setup.ps1 to generate the .env file."
}

# Launch backend as a child process; capture the Process object so we can
# stop it cleanly on exit.
$backendPsi                       = New-Object System.Diagnostics.ProcessStartInfo
$backendPsi.FileName              = $backendExe
$backendPsi.WorkingDirectory      = Join-Path $ScriptDir "Backend"
$backendPsi.UseShellExecute       = $false
$backendPsi.RedirectStandardOutput = $false
$backendPsi.RedirectStandardError  = $false
$backendPsi.CreateNoWindow        = $false

$backendProcess = [System.Diagnostics.Process]::Start($backendPsi)

if ($null -eq $backendProcess -or $backendProcess.HasExited) {
    Write-Fail "Failed to launch backend.exe"
    exit 1
}

Write-Ok "Backend started (PID $($backendProcess.Id))"

# ── Step 3 – Nginx ────────────────────────────────────────────────────────

Write-Step "[3/3] Starting Nginx..."

$nginxExe = Join-Path $NginxPath "nginx.exe"
if (-not (Test-Path $nginxExe)) {
    Write-Fail "nginx.exe not found at: $nginxExe"
    Write-Fail "Download Nginx for Windows from https://nginx.org/en/download.html"
    Write-Fail "and extract so that nginx.exe is at: $nginxExe"
    # Kill backend before exiting
    if (-not $backendProcess.HasExited) { $backendProcess.Kill() }
    exit 1
}

# Stop any previous nginx instance that may still be holding port 80
$existingNginx = Get-Process -Name "nginx" -ErrorAction SilentlyContinue
if ($existingNginx) {
    Write-Warn "Stopping existing nginx processes..."
    & $nginxExe -p $NginxPath -s stop 2>$null
    Start-Sleep -Seconds 2
    # Force-kill any survivors
    Get-Process -Name "nginx" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# Validate the config before starting
& $nginxExe -p $NginxPath -t
if ($LASTEXITCODE -ne 0) {
    Write-Fail "nginx -t reported configuration errors (see above)."
    Write-Fail "Check: $NginxPath\conf\nginx.conf"
    if (-not $backendProcess.HasExited) { $backendProcess.Kill() }
    exit 1
}

# Start nginx as a background process (nginx daemonises itself on Windows)
$nginxPsi                  = New-Object System.Diagnostics.ProcessStartInfo
$nginxPsi.FileName         = $nginxExe
$nginxPsi.Arguments        = "-p `"$NginxPath`""
$nginxPsi.WorkingDirectory = $NginxPath
$nginxPsi.UseShellExecute  = $false
$nginxPsi.CreateNoWindow   = $true

$nginxProcess = [System.Diagnostics.Process]::Start($nginxPsi)
Start-Sleep -Seconds 1  # Give nginx a moment to bind port 80

# Verify nginx is still running (it daemonises, so the launcher PID may exit)
$nginxRunning = [bool](Get-Process -Name "nginx" -ErrorAction SilentlyContinue)
if (-not $nginxRunning) {
    Write-Fail "nginx failed to start.  Check $NginxPath\logs\error.log for details."
    if (-not $backendProcess.HasExited) { $backendProcess.Kill() }
    exit 1
}

Write-Ok "Nginx started (serving on http://localhost)"

# ── Running ───────────────────────────────────────────────────────────────

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " LegacyPlayers V3 is running!" -ForegroundColor Green
Write-Host " Open: http://localhost" -ForegroundColor White
Write-Host ""
Write-Host " Press Ctrl+C to stop the backend and Nginx." -ForegroundColor Gray
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

# ── Cleanup on Ctrl+C ─────────────────────────────────────────────────────

try {
    # Keep the script alive; Wait-Process blocks until the backend exits
    # (or the user presses Ctrl+C)
    $backendProcess.WaitForExit()
} finally {
    Write-Host "`nStopping services..." -ForegroundColor Yellow

    # Stop backend
    if ($null -ne $backendProcess -and -not $backendProcess.HasExited) {
        $backendProcess.Kill()
        $backendProcess.WaitForExit(5000) | Out-Null
        Write-Host "  Backend stopped." -ForegroundColor Gray
    }

    # Stop nginx gracefully
    if (Test-Path $nginxExe) {
        & $nginxExe -p $NginxPath -s stop 2>$null
        Write-Host "  Nginx stopped." -ForegroundColor Gray
    }
}
