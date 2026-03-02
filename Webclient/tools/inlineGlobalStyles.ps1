<#
.SYNOPSIS
    PowerShell equivalent of inlineGlobalStyles.sh for Windows Server
    environments that do not have bash available.

.DESCRIPTION
    Finds the compiled global stylesheet (dist/Webclient/styles.*.css),
    inlines its content directly into dist/Webclient/index.html inside a
    <style> element, then removes the external CSS file and the <link> tag
    that referenced it.

    This replicates the behaviour of inlineGlobalStyles.sh:
        sed -i "s/<link rel="stylesheet"href="styles.<hash>.css">/<style>CSS_CONTENT<\/style>/" ...
        rm dist/Webclient/styles.*.css

    Must be run from the Webclient directory (same working directory that
    npm uses when running postbuild hooks).
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$distDir   = Join-Path (Get-Location) "dist\Webclient"
$indexPath = Join-Path $distDir "index.html"

if (-not (Test-Path $indexPath)) {
    Write-Error "index.html not found at: $indexPath`nRun 'npm run build:windows-server' first."
    exit 1
}

# Locate the global stylesheet produced by the Angular build
$cssFiles = Get-ChildItem -Path $distDir -Filter "styles.*.css" -ErrorAction SilentlyContinue
if ($cssFiles.Count -eq 0) {
    Write-Warning "No styles.*.css file found in $distDir – skipping CSS inlining."
    exit 0
}
if ($cssFiles.Count -gt 1) {
    Write-Warning "Multiple styles.*.css files found; using the first: $($cssFiles[0].Name)"
}
$cssFile = $cssFiles[0]

Write-Host "Inlining $($cssFile.Name) into index.html ..."

# Read both files as UTF-8
$html       = [System.IO.File]::ReadAllText($indexPath, [System.Text.Encoding]::UTF8)
$cssContent = [System.IO.File]::ReadAllText($cssFile.FullName, [System.Text.Encoding]::UTF8)

# Build the replacement: <style>...css content...</style>
# Use a verbatim .NET Regex replacement so special characters in $cssContent
# are not interpreted as regex back-references.
$linkPattern = [regex]'<link rel="stylesheet"href="styles\.[^"]*\.css">'

if (-not $linkPattern.IsMatch($html)) {
    Write-Warning "Could not find <link> stylesheet tag in index.html – skipping inlining."
    exit 0
}

$inlineTag  = "<style>$cssContent</style>"
$newHtml    = $linkPattern.Replace($html, $inlineTag)

[System.IO.File]::WriteAllText($indexPath, $newHtml, [System.Text.Encoding]::UTF8)

# Remove the now-inlined CSS file
Remove-Item $cssFile.FullName -Force
Write-Host "Removed $($cssFile.Name)"

Write-Host "CSS inlining complete."
