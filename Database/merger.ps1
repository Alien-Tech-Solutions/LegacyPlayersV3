<#
.SYNOPSIS
    PowerShell equivalent of Database/merger.sh.
    Applies un-applied SQL patches to a MariaDB/MySQL database without
    needing Docker, bash, or gzip command-line tools.

.DESCRIPTION
    Reads the patch counter from ./db_patch_count (same file that merger.sh
    uses), decompresses every *.sql.gz patch whose numeric version exceeds
    the counter, concatenates them into a single merge.sql file, and then
    feeds that file to mysql.

    After a successful run the counter file is updated so that re-running
    the script skips already-applied patches.

.PARAMETER Host
    MariaDB/MySQL hostname or IP.  Default: 127.0.0.1

.PARAMETER Port
    MariaDB/MySQL port.  Default: 3306

.PARAMETER User
    Database user.  Default: root

.PARAMETER Password
    Database user password.  Default: vagrant

.PARAMETER Database
    Target database name.  Default: main

.PARAMETER PatchDir
    Directory containing *.sql.gz patch files.
    Default: <script dir>\patches

.EXAMPLE
    .\merger.ps1

.EXAMPLE
    .\merger.ps1 -Password "MyPass" -Database "mydb"
#>

param(
    [string]$Host     = "127.0.0.1",
    [string]$Port     = "3306",
    [string]$User     = "root",
    [string]$Password = "vagrant",
    [string]$Database = "main",
    [string]$PatchDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $PatchDir) {
    $PatchDir = Join-Path $ScriptDir "patches"
}

if (-not (Test-Path $PatchDir)) {
    Write-Error "Patch directory not found: $PatchDir"
    exit 1
}

# ---------------------------------------------------------------------------
# Read the current patch counter (mirrors merger.sh logic)
# ---------------------------------------------------------------------------

$counterFile = Join-Path $ScriptDir "db_patch_count"
$currentCount = -1

if (Test-Path $counterFile) {
    $raw = (Get-Content $counterFile -Raw).Trim()
    if ($raw -match '^\d+$') {
        $currentCount = [int]$raw
    }
}

Write-Host "Current patch level: $currentCount"

# ---------------------------------------------------------------------------
# Collect patches newer than currentCount, sorted by version number
# ---------------------------------------------------------------------------

$patches = Get-ChildItem -Path $PatchDir -Filter "*.sql.gz" |
           Where-Object {
               # Extract the leading 5-digit version number from the filename
               if ($_.Name -match '^(\d{5})') {
                   return [int]$Matches[1] -gt $currentCount
               }
               return $false
           } |
           Sort-Object Name

if ($patches.Count -eq 0) {
    Write-Host "Database is already up-to-date (no new patches found)."
    exit 0
}

Write-Host "Applying $($patches.Count) patch(es)..."

# ---------------------------------------------------------------------------
# Decompress and concatenate patches into merge.sql
# ---------------------------------------------------------------------------

$mergeSql = Join-Path $ScriptDir "merge.sql"
if (Test-Path $mergeSql) { Remove-Item $mergeSql -Force }

$highestVersion = $currentCount

foreach ($patch in $patches) {
    Write-Host "  Decompressing: $($patch.Name)"

    # Use .NET GZipStream – no external gunzip required
    $inStream  = [System.IO.File]::OpenRead($patch.FullName)
    try {
        $gzStream  = New-Object System.IO.Compression.GZipStream(
                         $inStream,
                         [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $reader  = New-Object System.IO.StreamReader($gzStream, [System.Text.Encoding]::UTF8)
            try {
                $sql = $reader.ReadToEnd()
            } finally {
                $reader.Close()
            }
        } finally {
            $gzStream.Close()
        }
    } finally {
        $inStream.Close()
    }

    # Append to merge file with a trailing newline (matches merger.sh behaviour)
    Add-Content -Path $mergeSql -Value $sql -Encoding UTF8
    Add-Content -Path $mergeSql -Value ""   -Encoding UTF8

    # Track the highest version we have processed
    if ($patch.Name -match '^(\d{5})') {
        $ver = [int]$Matches[1]
        if ($ver -gt $highestVersion) { $highestVersion = $ver }
    }
}

# ---------------------------------------------------------------------------
# Apply merge.sql to the database
# ---------------------------------------------------------------------------

Write-Host "Applying patches to database '$Database' on ${Host}:${Port} ..."

# Verify mysql client is on PATH
if (-not (Get-Command "mysql" -ErrorAction SilentlyContinue)) {
    Write-Error "mysql client not found on PATH.`nInstall MariaDB and ensure its bin directory is in PATH."
    exit 1
}

Get-Content $mergeSql -Raw | & mysql `
    --host=$Host `
    --port=$Port `
    --user=$User `
    "--password=$Password" `
    $Database

if ($LASTEXITCODE -ne 0) {
    Write-Error "mysql returned exit code $LASTEXITCODE.  Patches were NOT marked as applied."
    exit $LASTEXITCODE
}

# ---------------------------------------------------------------------------
# Update the counter file and clean up
# ---------------------------------------------------------------------------

Set-Content -Path $counterFile -Value $highestVersion -NoNewline
Remove-Item $mergeSql -Force

Write-Host "All patches applied successfully. New patch level: $highestVersion"
