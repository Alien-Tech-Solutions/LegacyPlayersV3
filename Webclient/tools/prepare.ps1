# PowerShell equivalent of prepare.sh for Windows Server environments without bash
# Reads configuration.sh and applies template variable substitutions

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WebclientDir = Split-Path -Parent $ScriptDir

# Parse configuration.sh and extract WEBCLIENT_ variables
$configFile = Join-Path $WebclientDir "configuration.sh"
if (-not (Test-Path $configFile)) {
    Write-Error "configuration.sh not found at: $configFile"
    exit 1
}

$config = @{}
foreach ($line in Get-Content $configFile) {
    # Match lines like: WEBCLIENT_FOO="bar" or _WEBCLIENT_FOO=("a" "b")
    if ($line -match '^((?:_)?WEBCLIENT_\w+)=(.+)$') {
        $key = $Matches[1]
        $value = $Matches[2].Trim('"').Trim("'")
        $config[$key] = $value
    }
}

# Collect template files from _WEBCLIENT_TEMPLATE_FILES
$templateFilesRaw = ""
foreach ($line in Get-Content $configFile) {
    if ($line -match '^_WEBCLIENT_TEMPLATE_FILES=\((.+)\)$') {
        $templateFilesRaw = $Matches[1]
        break
    }
}

$templateFiles = @()
foreach ($entry in ($templateFilesRaw -split '"')) {
    $entry = $entry.Trim()
    if ($entry -and $entry -notmatch '^\s*$') {
        $templateFiles += $entry
    }
}

# Process each template file
foreach ($template in $templateFiles) {
    $targetName = $template -replace '_template', ''
    $sourcePath = Join-Path $WebclientDir $template
    $targetPath = Join-Path $WebclientDir $targetName

    if (-not (Test-Path $sourcePath)) {
        Write-Warning "Template file not found: $sourcePath"
        continue
    }

    $content = Get-Content $sourcePath -Raw

    foreach ($key in $config.Keys) {
        if ($key -notlike '_*') {
            $content = $content -replace [regex]::Escape("{{$key}}"), $config[$key]
        }
    }

    Set-Content -Path $targetPath -Value $content -NoNewline
    Write-Host "Generated: $targetName"
}

# Extract wow_icon.zip if needed
$wowIconDir = Join-Path $WebclientDir "src\assets\wow_icon"
$wowIconZip = Join-Path $WebclientDir "src\assets\wow_icon.zip"
if (-not (Test-Path $wowIconDir)) {
    if (Test-Path $wowIconZip) {
        Write-Host "Extracting wow_icon.zip..."
        Expand-Archive -Path $wowIconZip -DestinationPath (Join-Path $WebclientDir "src\assets") -Force
    } else {
        Write-Warning "wow_icon.zip not found at: $wowIconZip"
    }
}

Write-Host "Preparation complete."
