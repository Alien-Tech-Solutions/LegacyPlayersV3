<#
.SYNOPSIS
    PowerShell equivalent of minifyHtml.sh for Windows Server environments
    that do not have bash available.

.DESCRIPTION
    Runs html-minifier (already a devDependency via package.json) on
    dist/Webclient/index.html with the same flags used in minifyHtml.sh.

    Must be run from the Webclient directory (same working directory that
    npm uses when running postbuild hooks).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$indexPath = Join-Path (Get-Location) "dist\Webclient\index.html"

if (-not (Test-Path $indexPath)) {
    Write-Error "index.html not found at: $indexPath`nRun 'npm run build:windows-server' first."
    exit 1
}

# Resolve the html-minifier binary from the local node_modules
$htmlMinifier = Join-Path (Get-Location) "node_modules\.bin\html-minifier.cmd"
if (-not (Test-Path $htmlMinifier)) {
    # Fallback: try without .cmd extension (Git Bash / WSL hybrid)
    $htmlMinifier = Join-Path (Get-Location) "node_modules\.bin\html-minifier"
}
if (-not (Test-Path $htmlMinifier)) {
    Write-Error "html-minifier not found in node_modules\.bin. Run 'npm ci' first."
    exit 1
}

Write-Host "Minifying $indexPath ..."

& $htmlMinifier `
    $indexPath `
    --collapse-whitespace `
    --remove-comments `
    --remove-optional-tags `
    --remove-redundant-attributes `
    --remove-script-type-attributes `
    --remove-tag-whitespace `
    --use-short-doctype `
    -o $indexPath

if ($LASTEXITCODE -ne 0) {
    Write-Error "html-minifier failed with exit code $LASTEXITCODE"
    exit $LASTEXITCODE
}

Write-Host "HTML minification complete."
