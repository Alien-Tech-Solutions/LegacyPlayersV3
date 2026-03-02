<#
.SYNOPSIS
    PowerShell equivalent of prepare.sh for Windows Server environments that
    do not have bash available.

.DESCRIPTION
    Reads Webclient/configuration.sh, parses all WEBCLIENT_* variables,
    and substitutes {{VAR}} placeholders in every file listed in
    _WEBCLIENT_TEMPLATE_FILES.  Also extracts wow_icon.zip when the
    wow_icon asset directory is missing.

    Variable values are decoded through the same two-phase pipeline that
    prepare.sh uses:
      Phase 1 – bash double-quote escape processing
                (\\->\  \"->")
      Phase 2 – GNU sed replacement-string escape processing
                (\/->/ \:->: \\->\ \n->newline etc.)
    The combined result is what ends up in the generated files.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ScriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$WebclientDir = Split-Path -Parent $ScriptDir

# ---------------------------------------------------------------------------
# Escape-processing helpers (mirror what bash+sed does)
# ---------------------------------------------------------------------------

function ConvertFrom-BashDoubleQuoteEscapes {
    <#
    .SYNOPSIS
        Applies bash double-quote string escape rules.
        In bash double-quoted strings only \\ \" \$ \` are escape sequences;
        every other \X is kept verbatim as \X.
    #>
    param([string]$Value)

    $sb = [System.Text.StringBuilder]::new($Value.Length)
    $i  = 0
    while ($i -lt $Value.Length) {
        if ($Value[$i] -eq '\' -and ($i + 1) -lt $Value.Length) {
            $next = $Value[$i + 1]
            if ($next -eq '\' -or $next -eq '"' -or $next -eq '$' -or $next -eq '`') {
                [void]$sb.Append($next)
                $i += 2
            } else {
                # Not a recognised bash escape – keep the backslash
                [void]$sb.Append('\')
                $i++
            }
        } else {
            [void]$sb.Append($Value[$i])
            $i++
        }
    }
    return $sb.ToString()
}

function ConvertFrom-SedReplacementEscapes {
    <#
    .SYNOPSIS
        Applies GNU sed replacement-string escape rules.
        \n -> newline, \\ -> \, \X -> X for any other character.
    #>
    param([string]$Value)

    $sb = [System.Text.StringBuilder]::new($Value.Length)
    $i  = 0
    while ($i -lt $Value.Length) {
        if ($Value[$i] -eq '\' -and ($i + 1) -lt $Value.Length) {
            $next = $Value[$i + 1]
            switch ($next) {
                'n'  { [void]$sb.Append("`n") }
                '\'  { [void]$sb.Append('\')  }
                default { [void]$sb.Append($next) }
            }
            $i += 2
        } else {
            [void]$sb.Append($Value[$i])
            $i++
        }
    }
    return $sb.ToString()
}

function Resolve-ConfigValue {
    <#
    .SYNOPSIS
        Converts a raw value string read from configuration.sh into the
        final substitution value, applying bash-then-sed escape rules.
    #>
    param([string]$Raw)
    $afterBash = ConvertFrom-BashDoubleQuoteEscapes $Raw
    return ConvertFrom-SedReplacementEscapes $afterBash
}

# ---------------------------------------------------------------------------
# Parse configuration.sh
# ---------------------------------------------------------------------------

$configFile = Join-Path $WebclientDir "configuration.sh"
if (-not (Test-Path $configFile)) {
    Write-Error "configuration.sh not found at: $configFile"
    exit 1
}

$config        = [ordered]@{}
$templateFiles = @()

foreach ($line in (Get-Content $configFile -Encoding UTF8)) {
    # Skip comments and blank lines
    if ($line -match '^\s*#' -or $line -match '^\s*$') { continue }

    # _WEBCLIENT_TEMPLATE_FILES=("path1" "path2" ...)
    if ($line -match '^_WEBCLIENT_TEMPLATE_FILES=\((.+)\)\s*$') {
        $raw = $Matches[1]
        # Extract each double-quoted entry
        $templateFiles = [regex]::Matches($raw, '"([^"]+)"') |
                         ForEach-Object { $_.Groups[1].Value }
        continue
    }

    # WEBCLIENT_FOO="value"
    if ($line -match '^(WEBCLIENT_\w+)="(.*)"$') {
        $key   = $Matches[1]
        $value = Resolve-ConfigValue $Matches[2]
        $config[$key] = $value
        continue
    }

    # WEBCLIENT_FOO=value  (unquoted – rare but handle gracefully)
    if ($line -match '^(WEBCLIENT_\w+)=(.+)$') {
        $key   = $Matches[1]
        $value = Resolve-ConfigValue $Matches[2]
        $config[$key] = $value
    }
}

if ($config.Count -eq 0) {
    Write-Warning "No WEBCLIENT_* variables were found in $configFile"
}
if ($templateFiles.Count -eq 0) {
    Write-Warning "_WEBCLIENT_TEMPLATE_FILES not found or empty in $configFile"
}

# ---------------------------------------------------------------------------
# Substitute placeholders in each template file
# ---------------------------------------------------------------------------

foreach ($template in $templateFiles) {
    # Normalise path separator
    $template   = $template -replace '/', [IO.Path]::DirectorySeparatorChar
    $targetName = $template -replace '_template', ''

    $sourcePath = Join-Path $WebclientDir $template
    $targetPath = Join-Path $WebclientDir $targetName

    if (-not (Test-Path $sourcePath)) {
        Write-Warning "Template not found, skipping: $sourcePath"
        continue
    }

    $content = [System.IO.File]::ReadAllText($sourcePath, [System.Text.Encoding]::UTF8)

    foreach ($key in $config.Keys) {
        # Use String.Replace for exact literal substitution (no regex interpretation)
        $content = $content.Replace("{{$key}}", $config[$key])
    }

    [System.IO.File]::WriteAllText($targetPath, $content, [System.Text.Encoding]::UTF8)
    Write-Host "Generated: $targetName"
}

# ---------------------------------------------------------------------------
# Extract wow_icon.zip if the asset directory is missing
# ---------------------------------------------------------------------------

$wowIconDir = Join-Path $WebclientDir "src${[IO.Path]::DirectorySeparatorChar}assets${[IO.Path]::DirectorySeparatorChar}wow_icon"
$wowIconZip = Join-Path $WebclientDir "src${[IO.Path]::DirectorySeparatorChar}assets${[IO.Path]::DirectorySeparatorChar}wow_icon.zip"

if (-not (Test-Path $wowIconDir)) {
    if (Test-Path $wowIconZip) {
        Write-Host "Extracting wow_icon.zip..."
        Expand-Archive -Path $wowIconZip `
                       -DestinationPath (Join-Path $WebclientDir "src${[IO.Path]::DirectorySeparatorChar}assets") `
                       -Force
        Write-Host "Extracted wow_icon.zip"
    } else {
        Write-Warning "wow_icon.zip not found at: $wowIconZip  (icon assets will be missing)"
    }
}

Write-Host "Preparation complete."
