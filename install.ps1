# Install Backup-CLI module into the current user's PowerShell $PROFILE
$ErrorActionPreference = "Stop"
$modulePath = Join-Path $PSScriptRoot "BackupCLI.psm1"

if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Error "BackupCLI.psm1 not found in $PSScriptRoot."
    exit 1
}

$targetProfile = if (-not [string]::IsNullOrWhiteSpace($PROFILE)) {
    $PROFILE
} else {
    $docsDir = [Environment]::GetFolderPath("MyDocuments")
    if ([string]::IsNullOrWhiteSpace($docsDir)) {
        $docsDir = Join-Path $HOME "Documents"
    }
    $psFolder = if ($PSVersionTable.PSEdition -eq "Core") { "PowerShell" } else { "WindowsPowerShell" }
    Join-Path $docsDir "$psFolder\Microsoft.PowerShell_profile.ps1"
}

$profileDir = Split-Path -Path $targetProfile -Parent
if ($profileDir -and -not (Test-Path -LiteralPath $profileDir)) {
    [System.IO.Directory]::CreateDirectory($profileDir) | Out-Null
}

$writeEncoding = New-Object System.Text.UTF8Encoding($false)
$content = ""
if (Test-Path -LiteralPath $targetProfile) {
    $rawBytes = [System.IO.File]::ReadAllBytes($targetProfile)
    if ($rawBytes.Length -ge 2 -and $rawBytes[0] -eq 0xFF -and $rawBytes[1] -eq 0xFE) {
        $writeEncoding = [System.Text.Encoding]::Unicode
    } elseif ($rawBytes.Length -ge 2 -and $rawBytes[0] -eq 0xFE -and $rawBytes[1] -eq 0xFF) {
        $writeEncoding = [System.Text.Encoding]::BigEndianUnicode
    } elseif ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        $writeEncoding = New-Object System.Text.UTF8Encoding($true)
    }
    $content = [System.IO.File]::ReadAllText($targetProfile)
} else {
    [System.IO.File]::WriteAllText($targetProfile, "", $writeEncoding)
}

$escapedModulePath = $modulePath.Replace("'", "''")
$importLine = "Import-Module '$escapedModulePath' -Force -DisableNameChecking"
$importPattern = '(?m)^\s*Import-Module\s+[^\r\n]*BackupCLI\.psm1[^\r\n]*\r?$'

if ($content -notmatch $importPattern) {
    $separator = if ([string]::IsNullOrEmpty($content) -or $content.EndsWith("`n") -or $content.EndsWith("`r")) { "" } else { "`r`n" }
    $newContent = $content + $separator + "`r`n# Load Backup-CLI module`r`n$importLine`r`n"
    [System.IO.File]::WriteAllText($targetProfile, $newContent, $writeEncoding)
    Write-Output "Added Backup-CLI module import to `$PROFILE."
} elseif ($content -notmatch [regex]::Escape($importLine)) {
    $updatedContent = [regex]::Replace($content, $importPattern, { param($m) $importLine })
    [System.IO.File]::WriteAllText($targetProfile, $updatedContent, $writeEncoding)
    Write-Output "Updated Backup-CLI module import in `$PROFILE."
} else {
    Write-Output "Backup-CLI module is already registered in `$PROFILE."
}

Import-Module $modulePath -Force -DisableNameChecking
Write-Output "Backup-CLI installed and loaded. Run 'backup-cli' to get started."
