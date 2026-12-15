# BackupCLI PowerShell Module: Zero-dependency TUI for Windows terminal backup & restore

$script:ScheduledTaskName = "Backup-CLI Auto Backup"

function Get-DefaultPowerShellProfilePath {
    if (-not [string]::IsNullOrWhiteSpace($PROFILE)) {
        return $PROFILE
    }
    $docsDir = [Environment]::GetFolderPath("MyDocuments")
    if ([string]::IsNullOrWhiteSpace($docsDir)) {
        $docsDir = Join-Path $HOME "Documents"
    }
    $psFolder = if ($PSVersionTable.PSEdition -eq "Core") { "PowerShell" } else { "WindowsPowerShell" }
    return (Join-Path $docsDir "$psFolder\Microsoft.PowerShell_profile.ps1")
}

function Strip-SurroundingQuotes {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    $t = $Text.Trim()
    if (($t.Length -ge 2) -and (($t.StartsWith('"') -and $t.EndsWith('"')) -or ($t.StartsWith("'") -and $t.EndsWith("'")))) {
        return $t.Substring(1, $t.Length - 2).Trim()
    }
    return $t
}

function Resolve-ConfigPath {
    param([string]$RawPath)
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return $null }
    $trimmed = Strip-SurroundingQuotes $RawPath
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return $null }
    if ($trimmed -eq '$PROFILE') { return Get-DefaultPowerShellProfilePath }
    $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
    if ($expanded -eq "~") {
        $expanded = $HOME
    } elseif ($expanded.StartsWith("~/") -or $expanded.StartsWith("~\")) {
        $expanded = Join-Path $HOME $expanded.Substring(2)
    }
    $normalized = $expanded.Replace("/", "\")
    if ($normalized.Length -gt 3) {
        $normalized = $normalized.TrimEnd("\")
    }
    return $normalized
}

function Read-Utf8Text {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Write-Utf8Text {
    param(
        [string]$Path,
        [string]$Content
    )
    $parent = Split-Path -Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function ConvertTo-StrictBoolean {
    param(
        $Value,
        [bool]$Default = $false
    )
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) {
        $t = $Value.Trim().ToLowerInvariant()
        if ($t -in @("true", "1", "yes", "on")) { return $true }
        if ($t -in @("false", "0", "no", "off", "")) { return $false }
        return $Default
    }
    try { return [bool]$Value } catch { return $Default }
}

function Test-SafeTargetName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $trimmed = $Name.Trim()
    if ($trimmed -eq "." -or $trimmed -eq "..") { return $false }
    if ($trimmed.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) { return $false }
    if ($trimmed -match '[/\\:]') { return $false }
    return $true
}

function Test-PathIsWithinRoot {
    param(
        [string]$CandidatePath,
        [string]$RootPath
    )
    if ([string]::IsNullOrWhiteSpace($CandidatePath) -or [string]::IsNullOrWhiteSpace($RootPath)) { return $false }
    try {
        $fullRoot = [System.IO.Path]::GetFullPath($RootPath).TrimEnd('\', '/')
        $fullCand = [System.IO.Path]::GetFullPath($CandidatePath).TrimEnd('\', '/')
        if ($fullCand.Equals($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        $rootPrefix = $fullRoot + "\"
        return $fullCand.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Test-SafeRestoreDestinationPath {
    param([string]$ResolvedPath)
    if ([string]::IsNullOrWhiteSpace($ResolvedPath)) { return $false }
    if (-not [System.IO.Path]::IsPathRooted($ResolvedPath)) { return $false }
    try {
        $full = [System.IO.Path]::GetFullPath($ResolvedPath)
        $root = [System.IO.Path]::GetPathRoot($full)
        if ($full.TrimEnd('\').Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
        return $true
    } catch {
        return $false
    }
}

function New-UniqueIndexedPath {
    param(
        [string]$BasePath,
        [string]$AlsoAvoidExtension = ""
    )
    $exists = (Test-Path -LiteralPath $BasePath) -or ($AlsoAvoidExtension -and (Test-Path -LiteralPath ($BasePath + $AlsoAvoidExtension)))
    if (-not $exists) { return $BasePath }
    $idx = 1
    while ($true) {
        $cand = "${BasePath}_$idx"
        $candExists = (Test-Path -LiteralPath $cand) -or ($AlsoAvoidExtension -and (Test-Path -LiteralPath ($cand + $AlsoAvoidExtension)))
        if (-not $candExists) { return $cand }
        $idx++
    }
}

function Test-IsReparsePoint {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch {
        return $false
    }
}

function Test-ContainsReparsePoint {
    param([string]$RootPath)
    if ([string]::IsNullOrWhiteSpace($RootPath) -or -not (Test-Path -LiteralPath $RootPath)) { return $false }
    if (Test-IsReparsePoint -Path $RootPath) { return $true }
    if (-not (Test-Path -LiteralPath $RootPath -PathType Container -ErrorAction SilentlyContinue)) { return $false }

    # Walk subdirectories iteratively without -Recurse because PS 5.1 follows directory junctions
    $queue = New-Object "System.Collections.Generic.Queue[string]"
    $queue.Enqueue($RootPath)
    while ($queue.Count -gt 0) {
        $curr = $queue.Dequeue()
        $children = @(Get-ChildItem -LiteralPath $curr -Force -ErrorAction SilentlyContinue)
        foreach ($child in $children) {
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                return $true
            }
            if ($child.PSIsContainer) {
                $queue.Enqueue($child.FullName)
            }
        }
    }
    return $false
}

function Clear-FileAttributesSafe {
    param([string]$TargetPath)
    if (-not (Test-Path -LiteralPath $TargetPath)) { return }
    if (Test-IsReparsePoint -Path $TargetPath) { return }
    try {
        $item = Get-Item -LiteralPath $TargetPath -Force -ErrorAction Stop
        $item.Attributes = [System.IO.FileAttributes]::Normal
    } catch {}
    if (Test-Path -LiteralPath $TargetPath -PathType Container -ErrorAction SilentlyContinue) {
        # Traverse iteratively to avoid following ReparsePoints (junctions/symlinks) in PS 5.1
        $queue = New-Object "System.Collections.Generic.Queue[string]"
        $queue.Enqueue($TargetPath)
        while ($queue.Count -gt 0) {
            $curr = $queue.Dequeue()
            $children = @(Get-ChildItem -LiteralPath $curr -Force -ErrorAction SilentlyContinue)
            foreach ($c in $children) {
                if (($c.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }
                try { $c.Attributes = [System.IO.FileAttributes]::Normal } catch {}
                if ($c.PSIsContainer) {
                    $queue.Enqueue($c.FullName)
                }
            }
        }
    }
}

function Test-ValidRollbackBakPath {
    param(
        [string]$OriginalPath,
        [string]$BakPath
    )
    if (-not (Test-SafeRestoreDestinationPath $OriginalPath) -or -not (Test-SafeRestoreDestinationPath $BakPath)) {
        return $false
    }
    try {
        $origFull = [System.IO.Path]::GetFullPath($OriginalPath).TrimEnd('\', '/')
        $bakFull = [System.IO.Path]::GetFullPath($BakPath).TrimEnd('\', '/')
    } catch {
        return $false
    }
    $origParent = (Split-Path -Path $origFull -Parent).TrimEnd('\', '/')
    $bakParent = (Split-Path -Path $bakFull -Parent).TrimEnd('\', '/')
    if (-not $origParent.Equals($bakParent, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $origLeaf = Split-Path -Path $origFull -Leaf
    $bakLeaf = Split-Path -Path $bakFull -Leaf
    $pattern = '^' + [regex]::Escape($origLeaf) + '\.bak_\d{14}(_\d+)?$'
    return ($bakLeaf -imatch $pattern)
}

function Format-MetadataTimestamp {
    param(
        $Value,
        [string]$OutputFormat = "yyyy-MM-dd HH:mm"
    )
    if ($null -eq $Value) { return "Unknown" }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Value -is [datetimeoffset]) {
        return $Value.ToLocalTime().ToString($OutputFormat, $inv)
    }
    if ($Value -is [datetime]) {
        $dt = $Value
        if ($dt.Kind -eq [System.DateTimeKind]::Utc) {
            $dt = $dt.ToLocalTime()
        }
        return $dt.ToString($OutputFormat, $inv)
    }
    $raw = [string]$Value
    if ([string]::IsNullOrWhiteSpace($raw)) { return "Unknown" }
    $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
    $parsedDto = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($raw, $inv, $styles, [ref]$parsedDto)) {
        return $parsedDto.ToLocalTime().ToString($OutputFormat, $inv)
    }
    $parsedDt = [datetime]::MinValue
    if ([datetime]::TryParse($raw, $inv, $styles, [ref]$parsedDt)) {
        if ($parsedDt.Kind -eq [System.DateTimeKind]::Utc) {
            $parsedDt = $parsedDt.ToLocalTime()
        }
        return $parsedDt.ToString($OutputFormat, $inv)
    }
    return $raw
}

function Update-UserHomeInEnvValue {
    param(
        [string]$Value,
        [string]$OldHome,
        [string]$NewHome
    )
    if ([string]::IsNullOrEmpty($Value) -or [string]::IsNullOrWhiteSpace($OldHome) -or [string]::IsNullOrWhiteSpace($NewHome)) {
        return $Value
    }
    if ($OldHome -ieq $NewHome) { return $Value }

    $oldBack = $OldHome.Replace("/", "\").TrimEnd("\")
    $oldFwd = $oldBack.Replace("\", "/")
    $newBack = $NewHome.Replace("/", "\").TrimEnd("\")
    $newFwd = $newBack.Replace("\", "/")
    $escapedBack = [regex]::Escape($oldBack)
    $escapedFwd = [regex]::Escape($oldFwd)
    $pattern = "(?:(?<=^)|(?<=[\s;""'=,]))(?:$escapedBack|$escapedFwd)(?=$|[\\/;""'\s])"
    return [regex]::Replace($Value, $pattern, {
        param($m)
        if ($m.Value.Contains("/") -and -not $m.Value.Contains("\")) { return $newFwd }
        return $newBack
    }, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Assert-SafeZipArchiveEntries {
    param(
        [string]$ZipPath,
        [string]$DestinationRoot
    )
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    $fullDest = [System.IO.Path]::GetFullPath($DestinationRoot).TrimEnd('\', '/') + "\"
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            $rawName = [string]$entry.FullName
            if ([string]::IsNullOrWhiteSpace($rawName)) { continue }
            $normName = $rawName.Replace("/", "\")
            if ([System.IO.Path]::IsPathRooted($normName) -or $normName -match '^[A-Za-z]:' -or $normName.StartsWith("\")) {
                throw (New-HintException -Message "Blocked unsafe zip entry '$rawName' (rooted path)." -Hint "The archive contains an invalid or malicious path entry.")
            }
            $segments = @($normName -split '[\\/]')
            if ($segments -contains "..") {
                throw (New-HintException -Message "Blocked unsafe zip entry '$rawName' (path traversal)." -Hint "The archive contains an unsafe path traversal entry.")
            }
            $combined = [System.IO.Path]::GetFullPath((Join-Path $DestinationRoot $normName))
            if (-not $combined.StartsWith($fullDest, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (New-HintException -Message "Blocked unsafe zip entry '$rawName' escaping extraction directory." -Hint "The archive contains an unsafe Zip Slip entry.")
            }
        }
    } finally {
        $zip.Dispose()
    }
}

function New-ZipArchiveFromDirectory {
    param(
        [string]$SourceDir,
        [string]$DestinationZip
    )
    $compressCmd = Get-Command Compress-Archive -ErrorAction SilentlyContinue
    if ($compressCmd -and $compressCmd.CommandType -eq "Function" -and $compressCmd.ModuleName -ne "Microsoft.PowerShell.Archive") {
        $archiveInputs = @(Get-ChildItem -LiteralPath $SourceDir -Force | ForEach-Object { $_.FullName })
        Compress-Archive -LiteralPath $archiveInputs -DestinationPath $DestinationZip -CompressionLevel Optimal -Force
        return
    }

    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $DestinationZip) {
        Remove-Item -LiteralPath $DestinationZip -Force -ErrorAction Stop
    }

    $fullSrc = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $prefixLen = $fullSrc.Length + 1
    $zip = [System.IO.Compression.ZipFile]::Open($DestinationZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $allItems = @(Get-ChildItem -LiteralPath $fullSrc -Recurse -Force -ErrorAction Stop)
        foreach ($it in $allItems) {
            $rel = $it.FullName.Substring($prefixLen).Replace("\", "/")
            if ($it.PSIsContainer) {
                $subItems = @(Get-ChildItem -LiteralPath $it.FullName -Force -ErrorAction SilentlyContinue)
                if ($subItems.Count -eq 0) {
                    $dirEntryName = $rel.TrimEnd("/") + "/"
                    [void]$zip.CreateEntry($dirEntryName)
                }
            } else {
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $it.FullName, $rel, [System.IO.Compression.CompressionLevel]::Optimal)
            }
        }
    } finally {
        $zip.Dispose()
    }
}

function Expand-ZipArchiveSafe {
    param(
        [string]$ZipPath,
        [string]$DestinationRoot
    )
    Assert-SafeZipArchiveEntries -ZipPath $ZipPath -DestinationRoot $DestinationRoot
    $fullDest = [System.IO.Path]::GetFullPath($DestinationRoot).TrimEnd('\', '/') + "\"
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            $rawName = [string]$entry.FullName
            if ([string]::IsNullOrWhiteSpace($rawName)) { continue }
            $normName = $rawName.Replace("/", "\")
            $targetPath = [System.IO.Path]::GetFullPath((Join-Path $DestinationRoot $normName))
            if (-not $targetPath.StartsWith($fullDest, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (New-HintException -Message "Blocked unsafe zip entry '$rawName' escaping extraction directory." -Hint "The archive contains an unsafe Zip Slip entry.")
            }
            if ($rawName.EndsWith("/") -or $rawName.EndsWith("\")) {
                [System.IO.Directory]::CreateDirectory($targetPath) | Out-Null
                continue
            }
            $parentDir = Split-Path -Path $targetPath -Parent
            if ($parentDir) {
                [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $targetPath, $true)
        }
    } finally {
        $zip.Dispose()
    }
}

function Write-BackupError {
    param(
        [string]$Message,
        [string]$Hint = ""
    )
    Write-Host "  [ERROR] $Message" -ForegroundColor Red
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        Write-Host "  Hint: $Hint" -ForegroundColor Yellow
    }
}

function Write-BackupWarning {
    param(
        [string]$Message,
        [string]$Hint = ""
    )
    Write-Host "  [WARN] $Message" -ForegroundColor Yellow
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        Write-Host "  Hint: $Hint" -ForegroundColor DarkYellow
    }
}

function New-HintException {
    param(
        [string]$Message,
        [string]$Hint
    )
    $ex = New-Object System.InvalidOperationException($Message)
    $ex.Data["Hint"] = $Hint
    return $ex
}

function Test-PipAvailable {
    $pyCmd = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pyCmd) { return $false }
    try {
        & $pyCmd.Source -m pip --version 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

function Get-KnownTargetsCatalog {
    # Built-in catalog of common Windows terminal & CLI tools for auto-discovery
    return [ordered]@{
        "WindowsTerminal" = @{ type = "File";      source = "%LOCALAPPDATA%/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState/settings.json" }
        "PowerShell"      = @{ type = "File";      source = '$PROFILE' }
        "Yazi"            = @{ type = "Directory"; source = "%APPDATA%/yazi" }
        "GitConfig"       = @{ type = "File";      source = "~/.gitconfig" }
        "SSHConfig"       = @{ type = "File";      source = "~/.ssh/config" }
        "WSLConfig"       = @{ type = "File";      source = "~/.wslconfig" }
        "Neovim"          = @{ type = "Directory"; source = "%LOCALAPPDATA%/nvim" }
        "Starship"        = @{ type = "File";      source = "~/.config/starship.toml" }
        "OhMyPosh"        = @{ type = "Directory"; source = "%LOCALAPPDATA%/Programs/oh-my-posh/themes" }
        "WezTerm"         = @{ type = "File";      source = "~/.wezterm.lua" }
        "Alacritty"       = @{ type = "Directory"; source = "%APPDATA%/alacritty" }
        "VSCode"          = @{ type = "File";      source = "%APPDATA%/Code/User/settings.json" }
        "OfficeTextView"  = @{ type = "Directory"; source = "%LOCALAPPDATA%/Programs/OfficeTextView" }
    }
}

function Get-ConfigFilePath {
    return Join-Path $PSScriptRoot "backup.config.json"
}

function Get-ProfilesDirectory {
    return Join-Path $PSScriptRoot "profiles"
}

function Get-LastRestoreFilePath {
    return Join-Path $PSScriptRoot "last-restore.json"
}

function Test-SafeProfileName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    $trimmed = $Name.Trim()
    if ($trimmed -notmatch '^[A-Za-z0-9_-]+$') { return $false }
    if ($trimmed -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') { return $false }
    return (Test-SafeTargetName $trimmed)
}

function Get-ProfileConfigPath {
    param([string]$ProfileName = "default")
    $trimmed = if ([string]::IsNullOrWhiteSpace($ProfileName)) { "default" } else { $ProfileName.Trim() }
    if ($trimmed -ieq "default") {
        return (Get-ConfigFilePath)
    }
    if (-not (Test-SafeProfileName $trimmed)) {
        throw (New-HintException -Message "Invalid profile name '$ProfileName'." -Hint "Profile names cannot be empty, contain path separators, or use traversal characters.")
    }
    return (Join-Path (Get-ProfilesDirectory) "$trimmed.json")
}

function Get-ActiveProfileName {
    $cfgFile = Get-ConfigFilePath
    if (-not (Test-Path -LiteralPath $cfgFile)) { return "default" }
    try {
        $raw = Read-Utf8Text -Path $cfgFile
        if ([string]::IsNullOrWhiteSpace($raw)) { return "default" }
        $parsed = $raw | ConvertFrom-Json
        if ($parsed -and $parsed.PSObject.Properties["activeProfile"]) {
            $cand = [string]$parsed.activeProfile
            if ((Test-SafeProfileName $cand) -and ($cand -ieq "default")) { return "default" }
            if (Test-SafeProfileName $cand) {
                $profPath = Get-ProfileConfigPath -ProfileName $cand
                if (Test-Path -LiteralPath $profPath) { return $cand.Trim() }
            }
        }
    } catch {}
    return "default"
}

function Set-ActiveProfileName {
    param([string]$ProfileName)
    if (-not (Test-SafeProfileName $ProfileName)) {
        throw (New-HintException -Message "Invalid profile name '$ProfileName'." -Hint "Use letters, digits, hyphens, or underscores.")
    }
    $normalized = if ($ProfileName.Trim() -ieq "default") { "default" } else { $ProfileName.Trim() }
    $targetPath = Get-ProfileConfigPath -ProfileName $normalized
    if ($normalized -ine "default" -and -not (Test-Path -LiteralPath $targetPath)) {
        throw (New-HintException -Message "Profile '$normalized' does not exist." -Hint "Create the profile before switching to it.")
    }

    $rootPath = Get-ConfigFilePath
    $rootObj = $null
    if (Test-Path -LiteralPath $rootPath) {
        try {
            $raw = Read-Utf8Text -Path $rootPath
            if (-not [string]::IsNullOrWhiteSpace($raw)) { $rootObj = $raw | ConvertFrom-Json }
        } catch { $rootObj = $null }
    }
    if (-not $rootObj -or ($rootObj -is [System.Array]) -or ($rootObj -is [string]) -or ($rootObj -is [ValueType])) {
        $rootObj = Scan-InstalledEnvironment
    } else {
        $rootObj = Ensure-ConfigDefaults $rootObj
    }
    $rootObj | Add-Member -NotePropertyName "activeProfile" -NotePropertyValue $normalized -Force
    Write-Utf8Text -Path $rootPath -Content (ConvertTo-Json -InputObject $rootObj -Depth 6)
    return $normalized
}

function Get-AllProfileNames {
    $names = New-Object "System.Collections.Generic.List[string]"
    $names.Add("default")
    $profDir = Get-ProfilesDirectory
    if (Test-Path -LiteralPath $profDir -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $profDir -File -Filter "*.json" -ErrorAction SilentlyContinue | Sort-Object BaseName)
        foreach ($f in $files) {
            if (($f.BaseName -ine "default") -and (Test-SafeProfileName $f.BaseName)) {
                $names.Add($f.BaseName)
            }
        }
    }
    return @($names)
}

function New-BackupProfile {
    param(
        [string]$Name,
        $CloneFromConfig = $null
    )
    if (-not (Test-SafeProfileName $Name)) {
        throw (New-HintException -Message "Invalid profile name '$Name'." -Hint "Use alphanumeric characters, hyphens, or underscores without path separators.")
    }
    $trimmed = $Name.Trim()
    if ($trimmed -ieq "default") {
        throw (New-HintException -Message "Profile name 'default' is reserved." -Hint "Choose a different profile name.")
    }
    $profPath = Get-ProfileConfigPath -ProfileName $trimmed
    if (Test-Path -LiteralPath $profPath) {
        throw (New-HintException -Message "Profile '$trimmed' already exists." -Hint "Choose a unique profile name or rename the existing profile.")
    }

    $cfg = if ($CloneFromConfig) {
        $copy = ((ConvertTo-Json -InputObject $CloneFromConfig -Depth 6) | ConvertFrom-Json)
        if ($copy.PSObject.Properties["activeProfile"]) {
            $copy.PSObject.Properties.Remove("activeProfile")
        }
        $copy | Add-Member -NotePropertyName "initialized" -NotePropertyValue $true -Force
        Ensure-ConfigDefaults $copy
    } else {
        Scan-InstalledEnvironment
    }
    Save-BackupConfig -Config $cfg -ProfileName $trimmed
    Write-ActivityLog -Trigger "Interactive" -Action "PROFILE" -Status "OK" -Details "Action=Created | Profile=$trimmed"
    return $trimmed
}

function Rename-BackupProfile {
    param(
        [string]$OldName,
        [string]$NewName
    )
    if ([string]::IsNullOrWhiteSpace($OldName) -or ($OldName.Trim() -ieq "default")) {
        throw (New-HintException -Message "The 'default' profile cannot be renamed." -Hint "Select a custom profile to rename.")
    }
    if (-not (Test-SafeProfileName $OldName) -or -not (Test-SafeProfileName $NewName)) {
        throw (New-HintException -Message "Invalid profile name." -Hint "Use letters, digits, hyphens, or underscores, and avoid Windows reserved device names.")
    }
    $oldTrim = $OldName.Trim()
    $newTrim = $NewName.Trim()
    if ($newTrim -ieq "default") {
        throw (New-HintException -Message "Profile name 'default' is reserved." -Hint "Choose a different name.")
    }
    if ($oldTrim -ceq $newTrim) {
        throw (New-HintException -Message "Target profile '$newTrim' already has that exact name." -Hint "Choose a different name.")
    }
    $oldPath = Get-ProfileConfigPath -ProfileName $oldTrim
    $newPath = Get-ProfileConfigPath -ProfileName $newTrim
    if (-not (Test-Path -LiteralPath $oldPath)) {
        throw (New-HintException -Message "Profile '$oldTrim' not found." -Hint "Check existing profiles before renaming.")
    }
    $isCaseOnlyRename = ($oldTrim -ieq $newTrim) -and ($oldTrim -cne $newTrim)
    if (-not $isCaseOnlyRename -and (Test-Path -LiteralPath $newPath)) {
        throw (New-HintException -Message "Target profile '$newTrim' already exists." -Hint "Choose a different name.")
    }
    $wasActive = ((Get-ActiveProfileName) -ieq $oldTrim)
    if ($isCaseOnlyRename) {
        $tempPath = Join-Path (Get-ProfilesDirectory) ("." + [System.Guid]::NewGuid().ToString("N") + ".tmp.json")
        Move-Item -LiteralPath $oldPath -Destination $tempPath -Force -ErrorAction Stop
        Move-Item -LiteralPath $tempPath -Destination $newPath -Force -ErrorAction Stop
    } else {
        Move-Item -LiteralPath $oldPath -Destination $newPath -Force -ErrorAction Stop
    }
    if ($wasActive) {
        [void](Set-ActiveProfileName -ProfileName $newTrim)
    }
    Write-ActivityLog -Trigger "Interactive" -Action "PROFILE" -Status "OK" -Details "Action=Renamed | From=$oldTrim | To=$newTrim"
    return $newTrim
}

function Remove-BackupProfile {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or ($Name.Trim() -ieq "default")) {
        throw (New-HintException -Message "The 'default' profile cannot be deleted." -Hint "Select a custom profile to delete.")
    }
    if (-not (Test-SafeProfileName $Name)) {
        throw (New-HintException -Message "Invalid profile name '$Name'." -Hint "Provide a valid custom profile name.")
    }
    $all = @(Get-AllProfileNames)
    if ($all.Count -le 1) {
        throw (New-HintException -Message "Cannot delete the last remaining profile." -Hint "At least one profile must remain configured.")
    }
    $trimmed = $Name.Trim()
    $profPath = Get-ProfileConfigPath -ProfileName $trimmed
    if (-not (Test-Path -LiteralPath $profPath)) {
        throw (New-HintException -Message "Profile '$trimmed' not found." -Hint "Verify the profile name.")
    }
    $wasActive = ((Get-ActiveProfileName) -ieq $trimmed)
    Remove-Item -LiteralPath $profPath -Force -ErrorAction Stop
    if ($wasActive) {
        [void](Set-ActiveProfileName -ProfileName "default")
    }
    Write-ActivityLog -Trigger "Interactive" -Action "PROFILE" -Status "OK" -Details "Action=Deleted | Profile=$trimmed | ActiveSwitchedToDefault=$wasActive"
    return $wasActive
}

function Get-ActivityLogPath {
    return Join-Path $PSScriptRoot "backup-cli.log"
}

function Write-ActivityLog {
    param(
        [string]$Trigger = "CLI",
        [string]$Action,
        [string]$Status = "OK",
        [string]$Details
    )
    try {
        $logPath = Get-ActivityLogPath
        $stamp = (Get-Date).ToString("o")
        $line = "[$stamp] [$Trigger] [$Action] [$Status] $Details"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($logPath, ($line + [Environment]::NewLine), $utf8NoBom)
    } catch {}
}

function Get-BackupCliLog {
    [CmdletBinding()]
    param(
        [int]$Last = 20,
        [string]$Filter = ""
    )

    $logPath = Get-ActivityLogPath
    if (-not (Test-Path -LiteralPath $logPath)) {
        Write-Host "No activity log found at '$logPath'." -ForegroundColor DarkGray
        return @()
    }

    $lines = @([System.IO.File]::ReadAllLines($logPath, [System.Text.Encoding]::UTF8) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if (-not [string]::IsNullOrWhiteSpace($Filter)) {
        $lines = @($lines | Where-Object { $_ -imatch [regex]::Escape($Filter) })
    }
    if ($Last -gt 0 -and $lines.Count -gt $Last) {
        $lines = @($lines | Select-Object -Last $Last)
    }
    [array]::Reverse($lines)
    return $lines
}

function Save-BackupConfig {
    param(
        $Config,
        [string]$ProfileName = ""
    )
    if ([string]::IsNullOrWhiteSpace($ProfileName)) {
        $ProfileName = Get-ActiveProfileName
    }
    $targetPath = Get-ProfileConfigPath -ProfileName $ProfileName
    if ($ProfileName -ieq "default") {
        $active = if ($Config.PSObject.Properties["activeProfile"] -and (Test-SafeProfileName ([string]$Config.activeProfile))) {
            $cand = [string]$Config.activeProfile
            if ($cand -ieq "default" -or (Test-Path -LiteralPath (Get-ProfileConfigPath -ProfileName $cand))) { $cand.Trim() } else { "default" }
        } else {
            Get-ActiveProfileName
        }
        $Config | Add-Member -NotePropertyName "activeProfile" -NotePropertyValue $active -Force
    }
    $json = ConvertTo-Json -InputObject $Config -Depth 6
    Write-Utf8Text -Path $targetPath -Content $json
}

function Ensure-ConfigDefaults {
    param($Config)
    if (-not $Config -or ($Config -is [System.Array]) -or ($Config -is [string]) -or ($Config -is [ValueType])) { return $null }

    if (-not $Config.PSObject.Properties["defaultDestination"] -or [string]::IsNullOrWhiteSpace([string]$Config.defaultDestination)) {
        $Config | Add-Member -NotePropertyName "defaultDestination" -NotePropertyValue "~/Documents/Backup-CLI" -Force
    }

    if (-not $Config.PSObject.Properties["maxBackups"] -or $null -eq $Config.maxBackups) {
        $Config | Add-Member -NotePropertyName "maxBackups" -NotePropertyValue 5 -Force
    } else {
        $parsedMax = 5
        if ([int]::TryParse([string]$Config.maxBackups, [ref]$parsedMax)) {
            $Config.maxBackups = if ($parsedMax -lt 0) { 0 } else { $parsedMax }
        } else {
            $Config.maxBackups = 5
        }
    }

    if (-not $Config.PSObject.Properties["compressZip"] -or $null -eq $Config.compressZip) {
        $Config | Add-Member -NotePropertyName "compressZip" -NotePropertyValue $false -Force
    } else {
        $Config.compressZip = ConvertTo-StrictBoolean $Config.compressZip $false
    }

    $sanitizedTargets = [ordered]@{}
    if ($Config.PSObject.Properties["targets"] -and ($Config.targets -is [PSCustomObject])) {
        foreach ($prop in $Config.targets.PSObject.Properties) {
            if (-not (Test-SafeTargetName $prop.Name)) { continue }
            $val = $prop.Value
            if ($null -eq $val -or ($val -is [System.Array]) -or ($val -is [string]) -or ($val -is [ValueType])) { continue }
            $srcVal = if ($val.PSObject.Properties["source"]) { [string]$val.source } else { "" }
            if ([string]::IsNullOrWhiteSpace($srcVal)) { continue }
            $typeVal = if ($val.PSObject.Properties["type"] -and ([string]$val.type -ieq "Directory")) { "Directory" } else { "File" }
            $enabledVal = if ($val.PSObject.Properties["enabled"]) { ConvertTo-StrictBoolean $val.enabled $false } else { $false }
            $sanitizedTargets[$prop.Name] = [PSCustomObject]@{
                enabled = $enabledVal
                type    = $typeVal
                source  = $srcVal
            }
        }
    }
    $Config | Add-Member -NotePropertyName "targets" -NotePropertyValue ([PSCustomObject]$sanitizedTargets) -Force

    $sanitizedExporters = [ordered]@{}
    if ($Config.PSObject.Properties["exporters"] -and ($Config.exporters -is [PSCustomObject])) {
        foreach ($prop in $Config.exporters.PSObject.Properties) {
            if ([string]::IsNullOrWhiteSpace($prop.Name)) { continue }
            $sanitizedExporters[$prop.Name] = ConvertTo-StrictBoolean $prop.Value $false
        }
    }
    $Config | Add-Member -NotePropertyName "exporters" -NotePropertyValue ([PSCustomObject]$sanitizedExporters) -Force

    return $Config
}

function Scan-InstalledEnvironment {
    param(
        [string]$DefaultDestination = "~/Documents/Backup-CLI",
        $ExistingConfig = $null
    )

    if ([string]::IsNullOrWhiteSpace($DefaultDestination)) {
        $DefaultDestination = "~/Documents/Backup-CLI"
    }

    $normalizedExisting = if ($ExistingConfig) { Ensure-ConfigDefaults $ExistingConfig } else { $null }
    $catalog = Get-KnownTargetsCatalog
    $targets = [ordered]@{}

    foreach ($name in $catalog.Keys) {
        $entry = $catalog[$name]
        $resolved = Resolve-ConfigPath $entry.source
        $exists = $false
        if ($resolved) {
            try { $exists = Test-Path -LiteralPath $resolved -ErrorAction SilentlyContinue } catch { $exists = $false }
        }
        if ($exists) {
            $enabled = $true
            if ($normalizedExisting -and $normalizedExisting.targets -and $normalizedExisting.targets.PSObject.Properties[$name]) {
                $enabled = ConvertTo-StrictBoolean $normalizedExisting.targets.$name.enabled $true
            }
            $targets[$name] = [PSCustomObject]@{
                enabled = $enabled
                type    = $entry.type
                source  = $entry.source
            }
        }
    }

    # Preserve user-defined custom targets from existing configuration
    if ($normalizedExisting -and $normalizedExisting.targets) {
        foreach ($prop in $normalizedExisting.targets.PSObject.Properties) {
            if (-not $catalog.Contains($prop.Name) -and (Test-SafeTargetName $prop.Name)) {
                $targets[$prop.Name] = [PSCustomObject]@{
                    enabled = ConvertTo-StrictBoolean $prop.Value.enabled $false
                    type    = [string]$prop.Value.type
                    source  = [string]$prop.Value.source
                }
            }
        }
    }

    $exporters = [ordered]@{
        "WinGet"            = [bool](Get-Command winget -ErrorAction SilentlyContinue)
        "Pip"               = Test-PipAvailable
        "PowerShellModules" = $true
        "Fonts"             = $true
        "UserEnvVars"       = $false
    }

    if ($normalizedExisting -and $normalizedExisting.exporters) {
        foreach ($key in @($exporters.Keys)) {
            if ($normalizedExisting.exporters.PSObject.Properties[$key]) {
                $exporters[$key] = ConvertTo-StrictBoolean $normalizedExisting.exporters.$key $exporters[$key]
            }
        }
    }

    $maxBackups = 5
    $compressZip = $false
    if ($normalizedExisting) {
        $maxBackups = [int]$normalizedExisting.maxBackups
        $compressZip = [bool]$normalizedExisting.compressZip
    }

    return [PSCustomObject]@{
        initialized        = $true
        defaultDestination = $DefaultDestination
        maxBackups         = $maxBackups
        compressZip        = $compressZip
        targets            = [PSCustomObject]$targets
        exporters          = [PSCustomObject]$exporters
    }
}

function Get-BackupSnapshots {
    param([string]$DestinationRoot)

    if ([string]::IsNullOrWhiteSpace($DestinationRoot) -or -not (Test-Path -LiteralPath $DestinationRoot -ErrorAction SilentlyContinue)) {
        return @()
    }

    $dirs = @(Get-ChildItem -LiteralPath $DestinationRoot -Directory -Filter "backup_*" -ErrorAction SilentlyContinue | ForEach-Object {
        [PSCustomObject]@{
            Name          = $_.Name
            FullName      = $_.FullName
            IsZip         = $false
            SortKey       = $_.Name
            LastWriteTime = $_.LastWriteTimeUtc
        }
    })

    $zips = @(Get-ChildItem -LiteralPath $DestinationRoot -File -Filter "backup_*.zip" -ErrorAction SilentlyContinue | ForEach-Object {
        [PSCustomObject]@{
            Name          = $_.Name
            FullName      = $_.FullName
            IsZip         = $true
            SortKey       = ($_.Name -replace '\.zip$', '')
            LastWriteTime = $_.LastWriteTimeUtc
        }
    })

    $all = @($dirs + $zips | Sort-Object -Property @(
        @{ Expression = { $_.SortKey }; Descending = $true },
        @{ Expression = { $_.LastWriteTime }; Descending = $true }
    ))
    return $all
}

function Format-ByteSize {
    param([long]$Bytes)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1GB) {
        return ([string]::Format($inv, "{0:0.0} GB", ($Bytes / 1GB)))
    } elseif ($Bytes -ge 1MB) {
        return ([string]::Format($inv, "{0:0.0} MB", ($Bytes / 1MB)))
    }
    $kb = [math]::Round($Bytes / 1KB, 1)
    if ($Bytes -gt 0 -and $kb -lt 0.1) { $kb = 0.1 }
    return ([string]::Format($inv, "{0:0.0} KB", $kb))
}

function Read-SnapshotManifestInMemory {
    param(
        [string]$SnapshotPath,
        [bool]$IsZip
    )
    if (-not $IsZip) {
        $manifestPath = Join-Path $SnapshotPath "manifest.json"
        if (-not (Test-Path -LiteralPath $manifestPath)) { return $null }
        try {
            return ((Read-Utf8Text -Path $manifestPath) | ConvertFrom-Json)
        } catch {
            return $null
        }
    }

    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $zip = [System.IO.Compression.ZipFile]::OpenRead($SnapshotPath)
        try {
            $entries = @($zip.Entries)
            $targetEntry = $entries | Where-Object { ($_.FullName -replace '\\', '/') -ieq 'manifest.json' } | Select-Object -First 1
            if (-not $targetEntry) {
                $targetEntry = $entries | Where-Object { ($_.FullName -replace '\\', '/') -imatch '^[^/]+/manifest\.json$' } | Select-Object -First 1
            }
            if (-not $targetEntry) { return $null }

            $stream = $targetEntry.Open()
            try {
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                try {
                    $raw = $reader.ReadToEnd()
                    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
                    return ($raw | ConvertFrom-Json)
                } finally {
                    $reader.Dispose()
                }
            } finally {
                $stream.Dispose()
            }
        } finally {
            $zip.Dispose()
        }
    } catch {
        return $null
    }
}

function Get-BackupSnapshotDetails {
    param([string]$DestinationRoot)

    $snapshots = @(Get-BackupSnapshots -DestinationRoot $DestinationRoot)
    $results = @()
    foreach ($snap in $snapshots) {
        $sizeBytes = 0L
        if ($snap.IsZip) {
            try { $sizeBytes = (Get-Item -LiteralPath $snap.FullName -Force -ErrorAction Stop).Length } catch { $sizeBytes = 0L }
        } else {
            try {
                $measure = Get-ChildItem -LiteralPath $snap.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
                if ($measure -and $null -ne $measure.Sum) { $sizeBytes = [long]$measure.Sum }
            } catch { $sizeBytes = 0L }
        }

        $sizeText = Format-ByteSize $sizeBytes
        $manifest = Read-SnapshotManifestInMemory -SnapshotPath $snap.FullName -IsZip $snap.IsZip
        $hasManifest = ($null -ne $manifest)
        $itemCount = 0
        $hostName = "Unknown"
        $createdDisplay = "-"

        if ($hasManifest) {
            $rawItems = if ($manifest.PSObject.Properties["items"]) { $manifest.items } else { @() }
            $itemCount = @($rawItems | Where-Object { $null -ne $_ -and $_.PSObject.Properties["name"] -and $_.name }).Count
            if ($manifest.PSObject.Properties["hostname"] -and -not [string]::IsNullOrWhiteSpace([string]$manifest.hostname)) {
                $hostName = [string]$manifest.hostname
            }
            $createdRaw = if ($manifest.PSObject.Properties["createdAt"]) { $manifest.createdAt } else { $null }
            $createdDisplay = Format-MetadataTimestamp -Value $createdRaw -OutputFormat "yyyy-MM-dd HH:mm"
        }

        $metaText = if ($hasManifest) {
            "$sizeText  |  $itemCount item(s)  |  $createdDisplay  |  Host: $hostName"
        } else {
            "$sizeText  |  No manifest"
        }
        $displayText = "$($snap.Name)  |  $metaText"

        $results += [PSCustomObject]@{
            Name        = $snap.Name
            FullName    = $snap.FullName
            IsZip       = $snap.IsZip
            SizeBytes   = $sizeBytes
            SizeText    = $sizeText
            HasManifest = $hasManifest
            ItemCount   = $itemCount
            CreatedAt   = $createdDisplay
            Hostname    = $hostName
            DisplayText = $displayText
        }
    }
    return $results
}

function Get-RetentionPruneCandidates {
    param(
        [string]$DestinationRoot,
        [int]$MaxBackups,
        [int]$ReserveSlots = 0
    )

    if ($MaxBackups -le 0) { return @() }
    $snapshots = @(Get-BackupSnapshots -DestinationRoot $DestinationRoot)
    $keepExisting = [math]::Max(0, ($MaxBackups - $ReserveSlots))
    if ($snapshots.Count -le $keepExisting) { return @() }
    return @($snapshots | Select-Object -Skip $keepExisting)
}

function Invoke-BackupRetention {
    param(
        [string]$DestinationRoot,
        [int]$MaxBackups,
        [string]$TriggerMode = "CLI",
        [string]$ProfileName = ""
    )

    if ($MaxBackups -le 0) { return }
    $resolvedProfile = if ([string]::IsNullOrWhiteSpace($ProfileName)) { Get-ActiveProfileName } else { $ProfileName.Trim() }
    $toRemove = @(Get-RetentionPruneCandidates -DestinationRoot $DestinationRoot -MaxBackups $MaxBackups -ReserveSlots 0)
    foreach ($old in $toRemove) {
        if (Test-ContainsReparsePoint -RootPath $old.FullName) {
            Write-BackupWarning -Message "Skipped removing old backup '$($old.Name)': path is or contains a ReparsePoint (junction/symlink)." -Hint "Inspect and remove junctions/symlinks manually before deleting '$($old.FullName)'."
            Write-ActivityLog -Trigger $TriggerMode -Action "RETENTION" -Status "WARN" -Details "Profile=$resolvedProfile | Skipped=$($old.Name) | Error=Contains ReparsePoint"
            continue
        }
        try {
            Clear-FileAttributesSafe -TargetPath $old.FullName
            Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction Stop
            Write-Host "  [Retention] Removed old backup: $($old.Name)" -ForegroundColor DarkGray
            Write-ActivityLog -Trigger $TriggerMode -Action "RETENTION" -Status "OK" -Details "Profile=$resolvedProfile | Removed=$($old.Name) | Reason=Exceeded maxBackups ($MaxBackups)"
        } catch {
            Write-BackupWarning -Message "Failed to remove old backup '$($old.Name)': $($_.Exception.Message)" -Hint "Close any process or Explorer window locking '$($old.FullName)' and delete it manually if needed."
            Write-ActivityLog -Trigger $TriggerMode -Action "RETENTION" -Status "WARN" -Details "Profile=$resolvedProfile | FailedToRemove=$($old.Name) | Error=$($_.Exception.Message)"
        }
    }
}

function Resolve-ExtractedBackupRoot {
    param([string]$ExtractDir)
    if (Test-Path -LiteralPath (Join-Path $ExtractDir "manifest.json")) {
        return $ExtractDir
    }
    $subDirs = @(Get-ChildItem -LiteralPath $ExtractDir -Directory -Force -ErrorAction SilentlyContinue)
    foreach ($dir in $subDirs) {
        if (Test-Path -LiteralPath (Join-Path $dir.FullName "manifest.json")) {
            return $dir.FullName
        }
    }
    return $ExtractDir
}

function Open-BackupSnapshotSource {
    param([string]$Path)

    $cleaned = Strip-SurroundingQuotes $Path
    if ([string]::IsNullOrWhiteSpace($cleaned) -or -not (Test-Path -LiteralPath $cleaned)) {
        throw (New-HintException -Message "Backup source not found: '$Path'." -Hint "Verify the folder or .zip path exists, or run 'backup-cli' to pick from available snapshots.")
    }

    $resolvedSource = (Resolve-Path -LiteralPath $cleaned).Path
    $tempExtractDir = $null
    $workingDir = $resolvedSource

    if ((Test-Path -LiteralPath $resolvedSource -PathType Leaf) -and ($resolvedSource -imatch '\.zip$')) {
        $tempExtractDir = Join-Path ([System.IO.Path]::GetTempPath()) ("BackupCLI_Restore_" + [Guid]::NewGuid().ToString("N"))
        [System.IO.Directory]::CreateDirectory($tempExtractDir) | Out-Null
        $prevProgress = $global:ProgressPreference
        $global:ProgressPreference = "SilentlyContinue"
        try {
            Expand-ZipArchiveSafe -ZipPath $resolvedSource -DestinationRoot $tempExtractDir
        } catch {
            Remove-Item -LiteralPath $tempExtractDir -Recurse -Force -ErrorAction SilentlyContinue
            if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) {
                throw
            }
            throw (New-HintException -Message "Failed to extract backup archive '$resolvedSource': $($_.Exception.Message)" -Hint "The .zip archive may be corrupted, unsafe, or locked by another process. Try an earlier snapshot.")
        } finally {
            $global:ProgressPreference = $prevProgress
        }
        $workingDir = Resolve-ExtractedBackupRoot -ExtractDir $tempExtractDir
    }

    $manifestPath = Join-Path $workingDir "manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        if ($tempExtractDir -and (Test-Path -LiteralPath $tempExtractDir)) {
            Remove-Item -LiteralPath $tempExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw (New-HintException -Message "manifest.json not found in '$workingDir'." -Hint "Select a valid Backup-CLI snapshot folder or .zip archive created by 'backup-cli'.")
    }

    $manifest = $null
    try {
        $rawManifest = Read-Utf8Text -Path $manifestPath
        if ([string]::IsNullOrWhiteSpace($rawManifest)) {
            throw "manifest.json is empty."
        }
        $manifest = $rawManifest | ConvertFrom-Json
    } catch {
        if ($tempExtractDir -and (Test-Path -LiteralPath $tempExtractDir)) {
            Remove-Item -LiteralPath $tempExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw (New-HintException -Message "Failed to parse manifest.json in '$workingDir': $($_.Exception.Message)" -Hint "The snapshot manifest is corrupted. Try restoring from an earlier snapshot.")
    }

    return [PSCustomObject]@{
        WorkingDir = $workingDir
        TempDir    = $tempExtractDir
        Manifest   = $manifest
    }
}

function Close-BackupSnapshotSource {
    param($Context)
    if ($Context -and $Context.TempDir -and (Test-Path -LiteralPath $Context.TempDir)) {
        Remove-Item -LiteralPath $Context.TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- Windows Scheduled Task Helpers ---

function Decode-WeeklyDaysMask {
    param($DaysValue)
    $parsedMask = 0
    if (-not [int]::TryParse([string]$DaysValue, [ref]$parsedMask)) {
        $text = [string]$DaysValue
        if ([string]::IsNullOrWhiteSpace($text)) { return "Weekly" }
        return $text
    }

    $entries = @(
        @{ Bit = 1;  Name = "Sun" },
        @{ Bit = 2;  Name = "Mon" },
        @{ Bit = 4;  Name = "Tue" },
        @{ Bit = 8;  Name = "Wed" },
        @{ Bit = 16; Name = "Thu" },
        @{ Bit = 32; Name = "Fri" },
        @{ Bit = 64; Name = "Sat" }
    )
    $names = @()
    foreach ($e in $entries) {
        if (($parsedMask -band $e.Bit) -ne 0) { $names += $e.Name }
    }
    if ($names.Count -eq 0) { return "Weekly" }
    return ($names -join ",")
}

function Get-BackupScheduleStatus {
    param([string]$TaskName = $script:ScheduledTaskName)

    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [PSCustomObject]@{
            Available = $false
            Enabled   = $false
            Summary   = "Unavailable"
            Frequency = "N/A"
            Time      = "N/A"
            NextRun   = "N/A"
            LastRun   = "N/A"
        }
    }

    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $task) {
            return [PSCustomObject]@{
                Available = $true
                Enabled   = $false
                Summary   = "OFF"
                Frequency = "Not configured"
                Time      = "-"
                NextRun   = "-"
                LastRun   = "-"
            }
        }

        $freq = "Custom"
        $timeStr = "-"
        $trigger = if ($task.Triggers) { @($task.Triggers | Select-Object -First 1)[0] } else { $null }
        if ($trigger) {
            if ($trigger.StartBoundary) {
                try { $timeStr = ([datetime]::Parse([string]$trigger.StartBoundary)).ToString("HH:mm") } catch {}
            }
            $cimName = $trigger.CimClass.CimClassName
            if ($cimName -eq "MSFT_TaskDailyTrigger") {
                $freq = "Daily"
            } elseif ($cimName -eq "MSFT_TaskWeeklyTrigger") {
                $dayText = Decode-WeeklyDaysMask $trigger.DaysOfWeek
                $freq = "Weekly ($dayText)"
            }
        }

        $nextRun = "-"
        $lastRun = "-"
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($info) {
            if ($info.NextRunTime -and $info.NextRunTime.Year -gt 1900) { $nextRun = $info.NextRunTime.ToString("yyyy-MM-dd HH:mm") }
            if ($info.LastRunTime -and $info.LastRunTime.Year -gt 1900) { $lastRun = $info.LastRunTime.ToString("yyyy-MM-dd HH:mm") }
        }

        $isEnabled = ($task.State -ne "Disabled")
        $summary = if ($isEnabled) { "$freq $timeStr" } else { "Disabled ($freq $timeStr)" }

        return [PSCustomObject]@{
            Available = $true
            Enabled   = $isEnabled
            Summary   = $summary
            Frequency = $freq
            Time      = $timeStr
            NextRun   = $nextRun
            LastRun   = $lastRun
        }
    } catch {
        return [PSCustomObject]@{
            Available = $false
            Enabled   = $false
            Summary   = "Unavailable"
            Frequency = "Unavailable"
            Time      = "-"
            NextRun   = "-"
            LastRun   = "-"
        }
    }
}

function Register-BackupScheduledTask {
    param(
        [ValidateSet("Daily", "Weekly")]
        [string]$Frequency,
        [string]$Time = "09:00",
        [string]$DayOfWeek = "Sunday",
        [string]$TaskName = $script:ScheduledTaskName
    )

    $psExe = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
    $cmdInfo = Get-Command $psExe -ErrorAction SilentlyContinue
    if ($cmdInfo) { $psExe = $cmdInfo.Source }

    $moduleFile = Join-Path $PSScriptRoot "BackupCLI.psm1"
    $escapedModule = $moduleFile.Replace("'", "''")
    $taskArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command `"Import-Module '$escapedModule' -Force; Start-BackupCli -Quick -Scheduled`""

    $action = New-ScheduledTaskAction -Execute $psExe -Argument $taskArgs
    if ($Frequency -eq "Daily") {
        $trigger = New-ScheduledTaskTrigger -Daily -At $Time
    } else {
        $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DayOfWeek -At $Time
    }
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description "Automatic terminal environment backup via Backup-CLI" -Force | Out-Null
}

function Unregister-BackupScheduledTask {
    param([string]$TaskName = $script:ScheduledTaskName)
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        return $true
    }
    return $false
}

# --- Pure PowerShell TUI Components ---

function Set-SafeCursorVisible {
    param([bool]$Visible)
    try { [Console]::CursorVisible = $Visible } catch {}
}

function Clear-SafeConsole {
    try { [Console]::Clear() } catch {}
}

function Read-SafeKey {
    if (-not [Console]::IsInputRedirected) {
        return [Console]::ReadKey($true)
    }

    $code = [Console]::In.Read()
    if ($code -eq -1) {
        throw "Interactive TUI requires an interactive console terminal. Use 'backup-cli -Quick' for headless execution."
    }
    if ($code -eq 13 -and [Console]::In.Peek() -eq 10) {
        [void][Console]::In.Read()
    }

    $ch = [char]$code
    switch ($code) {
        13 { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::Enter, $false, $false, $false) }
        10 { return New-Object System.ConsoleKeyInfo([char]13, [System.ConsoleKey]::Enter, $false, $false, $false) }
        27 { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::Escape, $false, $false, $false) }
        32 { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::Spacebar, $false, $false, $false) }
        default {
            $upper = [char]::ToUpperInvariant($ch)
            switch ($upper) {
                'U' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::UpArrow, $false, $false, $false) }
                'D' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::DownArrow, $false, $false, $false) }
                'L' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::LeftArrow, $false, $false, $false) }
                'R' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::RightArrow, $false, $false, $false) }
                'A' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::A, $false, $false, $false) }
                'Q' { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::Q, $false, $false, $false) }
                default { return New-Object System.ConsoleKeyInfo($ch, [System.ConsoleKey]::Enter, $false, $false, $false) }
            }
        }
    }
}

function Show-TuiMenu {
    param(
        [string]$Title,
        [string]$Subtitle = "Up/Down: Move | Right: Open Submenu | Enter: Confirm | Left/Esc/Q: Back",
        [string[]]$InfoLines = @(),
        [int[]]$SubmenuIndices = @(),
        [string[]]$Options
    )

    if (-not $Options -or $Options.Count -eq 0) { return -1 }

    $index = 0
    Set-SafeCursorVisible $false
    try {
        while ($true) {
            Clear-SafeConsole
            Write-Host "==================================================" -ForegroundColor Cyan
            Write-Host "  $Title" -ForegroundColor White
            Write-Host "==================================================" -ForegroundColor Cyan
            if ($InfoLines -and $InfoLines.Count -gt 0) {
                foreach ($info in $InfoLines) {
                    Write-Host "  $info" -ForegroundColor Yellow
                }
                Write-Host "--------------------------------------------------" -ForegroundColor DarkCyan
            }
            Write-Host "  $Subtitle`n" -ForegroundColor DarkGray

            for ($i = 0; $i -lt $Options.Count; $i++) {
                if ($i -eq $index) {
                    Write-Host "  > $($Options[$i])" -ForegroundColor Black -BackgroundColor Cyan
                } else {
                    Write-Host "    $($Options[$i])" -ForegroundColor Gray
                }
            }

            $key = Read-SafeKey
            switch ($key.Key) {
                "UpArrow"    { $index = if ($index -gt 0) { $index - 1 } else { $Options.Count - 1 } }
                "DownArrow"  { $index = if ($index -lt ($Options.Count - 1)) { $index + 1 } else { 0 } }
                "Home"       { $index = 0 }
                "End"        { $index = $Options.Count - 1 }
                "RightArrow" {
                    if ($SubmenuIndices -contains $index) {
                        return $index
                    }
                }
                "Enter"      { return $index }
                "LeftArrow"  { return -1 }
                "Escape"     { return -1 }
                "Q"          { return -1 }
            }
        }
    } finally {
        Set-SafeCursorVisible $true
    }
}

function Show-TuiMultiSelect {
    param(
        [string]$Title,
        [string[]]$InfoLines = @(),
        [string]$ActionHint = "Enter: Confirm",
        [array]$Items
    )

    if (-not $Items -or $Items.Count -eq 0) { return @() }

    $index = 0
    Set-SafeCursorVisible $false
    try {
        while ($true) {
            Clear-SafeConsole
            Write-Host "==================================================" -ForegroundColor Cyan
            Write-Host "  $Title" -ForegroundColor White
            Write-Host "==================================================" -ForegroundColor Cyan
            if ($InfoLines -and $InfoLines.Count -gt 0) {
                foreach ($info in $InfoLines) {
                    Write-Host "  $info" -ForegroundColor Yellow
                }
                Write-Host "--------------------------------------------------" -ForegroundColor DarkCyan
            }
            Write-Host "  Up/Down: Move | Space: Toggle | A: All | ${ActionHint} | Left/Esc: Back`n" -ForegroundColor DarkGray

            for ($i = 0; $i -lt $Items.Count; $i++) {
                $box = if ($Items[$i].Enabled) { "[x]" } else { "[ ]" }
                $itemName = if ($null -ne $Items[$i].Name) { [string]$Items[$i].Name } else { "" }
                $line = "$box $($itemName.PadRight(20)) ($($Items[$i].Kind))"
                if ($i -eq $index) {
                    Write-Host "  > $line" -ForegroundColor Black -BackgroundColor Cyan
                } else {
                    $color = if ($Items[$i].Enabled) { "Green" } else { "DarkGray" }
                    Write-Host "    $line" -ForegroundColor $color
                }
            }

            $key = Read-SafeKey
            switch ($key.Key) {
                "UpArrow"   { $index = if ($index -gt 0) { $index - 1 } else { $Items.Count - 1 } }
                "DownArrow" { $index = if ($index -lt ($Items.Count - 1)) { $index + 1 } else { 0 } }
                "Home"      { $index = 0 }
                "End"       { $index = $Items.Count - 1 }
                "Spacebar"  { $Items[$index].Enabled = -not $Items[$index].Enabled }
                "A" {
                    $anyUnchecked = @($Items | Where-Object { -not $_.Enabled }).Count -gt 0
                    foreach ($it in $Items) { $it.Enabled = $anyUnchecked }
                }
                "Enter"     { return ,$Items }
                "LeftArrow" { return $null }
                "Escape"    { return $null }
                "Q"         { return $null }
            }
        }
    } finally {
        Set-SafeCursorVisible $true
    }
}

function Start-QuickStartWizard {
    param([string]$ProfileName = "default")

    Clear-SafeConsole
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  Welcome to Backup-CLI - Quick Start Setup" -ForegroundColor White
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host ""

    $defaultPath = "~/Documents/Backup-CLI"
    $userInput = Read-Host "Enter default backup folder (Press Enter for '$defaultPath')"
    $chosenPath = if ([string]::IsNullOrWhiteSpace($userInput)) { $defaultPath } else { Strip-SurroundingQuotes $userInput }

    Write-Host "`nScanning your system for installed terminal tools..." -ForegroundColor Yellow
    $config = Scan-InstalledEnvironment -DefaultDestination $chosenPath
    Save-BackupConfig -Config $config -ProfileName $ProfileName

    $detectedNames = @($config.targets.PSObject.Properties | ForEach-Object { $_.Name })
    $summary = if ($detectedNames.Count -gt 0) { $detectedNames -join ", " } else { "None" }
    Write-Host "Detected $($detectedNames.Count) tool(s): $summary" -ForegroundColor Green
    Write-Host "Defaults: Max backups = $($config.maxBackups), Zip compression = $($config.compressZip)" -ForegroundColor DarkGray
    Write-Host "Configuration saved to $(Get-ProfileConfigPath -ProfileName $ProfileName)" -ForegroundColor DarkGray
    Write-Host "`nPress any key to open the Backup-CLI menu..."
    [void](Read-SafeKey)
    return $config
}

function Add-CustomTargetInteractive {
    param(
        $Config,
        [string]$ProfileName = ""
    )

    Clear-SafeConsole
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  Add Custom Target" -ForegroundColor White
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  Leave any prompt blank to cancel.`n" -ForegroundColor DarkGray

    $name = Read-Host "Target name (e.g., MyDotfiles)"
    if ([string]::IsNullOrWhiteSpace($name)) { return }
    $name = $name.Trim()
    if (-not (Test-SafeTargetName $name)) {
        Write-BackupError -Message "Invalid target name '$name'." -Hint "Use only valid filename characters without slashes, colons, or '..'."
        Start-Sleep -Seconds 1
        return
    }

    $rawPath = Read-Host "Local file or directory path (supports ~ and %ENVVAR%)"
    if ([string]::IsNullOrWhiteSpace($rawPath)) { return }
    $rawPath = Strip-SurroundingQuotes $rawPath

    $resolved = Resolve-ConfigPath $rawPath
    $targetType = "File"
    if ($resolved -and (Test-Path -LiteralPath $resolved -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath $resolved -PathType Container -ErrorAction SilentlyContinue) {
            $targetType = "Directory"
        }
        Write-Host "Detected $targetType at: $resolved" -ForegroundColor Green
    } else {
        Write-Warning "Path does not currently exist: $resolved"
        $typeChoice = Read-Host "Specify type ([F]ile / [D]irectory, default: F)"
        if ($typeChoice -match '^[Dd]') { $targetType = "Directory" }
    }

    if (-not $Config.targets) {
        $Config | Add-Member -NotePropertyName "targets" -NotePropertyValue ([PSCustomObject]@{}) -Force
    }

    $targetEntry = [PSCustomObject]@{
        enabled = $true
        type    = $targetType
        source  = $rawPath
    }
    $Config.targets | Add-Member -NotePropertyName $name -NotePropertyValue $targetEntry -Force
    Save-BackupConfig -Config $Config -ProfileName $ProfileName
    Write-Host "Saved custom target '$name' ($targetType)." -ForegroundColor Green
    Start-Sleep -Seconds 1
}

function Set-RetentionLimitInteractive {
    param(
        $Config,
        [string]$ProfileName = ""
    )

    Clear-SafeConsole
    $curLabel = if ([int]$Config.maxBackups -gt 0) { "$($Config.maxBackups)" } else { "0 (Unlimited)" }
    Write-Host "Current retention limit (maxBackups): $curLabel" -ForegroundColor Cyan
    $raw = Read-Host "Enter max number of backups to keep (0 = unlimited, leave blank to cancel)"
    if ([string]::IsNullOrWhiteSpace($raw)) { return }

    $parsed = 0
    if ([int]::TryParse($raw.Trim(), [ref]$parsed) -and $parsed -ge 0) {
        $Config.maxBackups = $parsed
        Save-BackupConfig -Config $Config -ProfileName $ProfileName
        $newLabel = if ($parsed -gt 0) { "keep latest $parsed" } else { "unlimited" }
        Write-Host "Updated retention limit to: $newLabel" -ForegroundColor Green
    } else {
        Write-Warning "Invalid value. Please enter a non-negative integer (e.g., 5 or 0)."
    }
    Start-Sleep -Seconds 1
}

function Read-ScheduleTimeInput {
    $raw = Read-Host "Enter backup time in 24-hour HH:mm format (Press Enter for 09:00)"
    if ([string]::IsNullOrWhiteSpace($raw)) { return "09:00" }
    $trimmed = $raw.Trim()
    $dt = [datetime]::MinValue
    if ([datetime]::TryParseExact($trimmed, "H:mm", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$dt) -or
        [datetime]::TryParseExact($trimmed, "HH:mm", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
        return $dt.ToString("HH:mm")
    }
    Write-Warning "Invalid time format '$trimmed'. Expected HH:mm (e.g., 09:00 or 22:30)."
    Start-Sleep -Seconds 1
    return $null
}

function Invoke-RegisterScheduleWithFeedback {
    param(
        [ValidateSet("Daily", "Weekly")]
        [string]$Frequency,
        [string]$Time = "09:00",
        [string]$DayOfWeek = "Sunday"
    )
    try {
        Register-BackupScheduledTask -Frequency $Frequency -DayOfWeek $DayOfWeek -Time $Time
        if ($Frequency -eq "Daily") {
            Write-Host "Scheduled daily backup at $Time." -ForegroundColor Green
            Write-ActivityLog -Trigger "Interactive" -Action "SCHEDULE" -Status "OK" -Details "Task=$($script:ScheduledTaskName) | Frequency=Daily | Time=$Time"
        } else {
            Write-Host "Scheduled weekly backup every $DayOfWeek at $Time." -ForegroundColor Green
            Write-ActivityLog -Trigger "Interactive" -Action "SCHEDULE" -Status "OK" -Details "Task=$($script:ScheduledTaskName) | Frequency=Weekly | Day=$DayOfWeek | Time=$Time"
        }
        return $true
    } catch {
        Write-BackupError -Message "Failed to register scheduled task '$($script:ScheduledTaskName)': $($_.Exception.Message)" -Hint "Verify the Task Scheduler service is running and check user permissions or Group Policy restrictions."
        Write-ActivityLog -Trigger "Interactive" -Action "SCHEDULE" -Status "ERROR" -Details "Task=$($script:ScheduledTaskName) | Action=Register | Error=$($_.Exception.Message)"
        return $false
    }
}

function Invoke-UnregisterScheduleWithFeedback {
    try {
        $removed = Unregister-BackupScheduledTask
        if ($removed) {
            Write-Host "Removed auto-backup scheduled task '$($script:ScheduledTaskName)'." -ForegroundColor Green
            Write-ActivityLog -Trigger "Interactive" -Action "SCHEDULE" -Status "OK" -Details "Task=$($script:ScheduledTaskName) | Action=Removed"
        } else {
            Write-BackupWarning -Message "Scheduled task '$($script:ScheduledTaskName)' was not found." -Hint "Create a Daily or Weekly schedule first if you want automatic backups."
        }
        return $true
    } catch {
        Write-BackupError -Message "Failed to remove scheduled task '$($script:ScheduledTaskName)': $($_.Exception.Message)" -Hint "Verify the Task Scheduler service is running and check permissions for '$($script:ScheduledTaskName)'."
        Write-ActivityLog -Trigger "Interactive" -Action "SCHEDULE" -Status "ERROR" -Details "Task=$($script:ScheduledTaskName) | Action=Remove | Error=$($_.Exception.Message)"
        return $false
    }
}

function Show-ScheduleMenuInteractive {
    while ($true) {
        $status = Get-BackupScheduleStatus
        $stateText = if (-not $status.Available) { "Unavailable" } elseif ($status.Enabled) { "Enabled" } else { "Disabled" }
        $infoLines = @(
            "Task Name : $($script:ScheduledTaskName)",
            "Status    : $stateText ($($status.Frequency) at $($status.Time))",
            "Next Run  : $($status.NextRun) | Last Run: $($status.LastRun)"
        )
        $options = @(
            "Set Daily Auto-Backup",
            "Set Weekly Auto-Backup",
            "Remove Auto-Backup Schedule",
            "Back to Main Menu"
        )

        $pick = Show-TuiMenu -Title "Configure Auto-Backup Schedule" -InfoLines $infoLines -SubmenuIndices @(1) -Options $options
        if ($pick -eq -1 -or $pick -eq 3) { break }

        if (-not $status.Available) {
            Clear-SafeConsole
            Write-BackupError -Message "Windows Task Scheduler cmdlets are unavailable in this environment." -Hint "Ensure the Windows ScheduledTasks module is installed and the Task Scheduler service is running."
            Write-Host "`nPress any key to continue..."
            [void](Read-SafeKey)
            continue
        }

        switch ($pick) {
            0 {
                Clear-SafeConsole
                Write-Host "Configure Daily Auto-Backup" -ForegroundColor Cyan
                $timeVal = Read-ScheduleTimeInput
                if ($timeVal) {
                    [void](Invoke-RegisterScheduleWithFeedback -Frequency "Daily" -Time $timeVal)
                    Write-Host "`nPress any key to continue..."
                    [void](Read-SafeKey)
                }
            }
            1 {
                $days = @("Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday")
                $dayIdx = Show-TuiMenu -Title "Select Day of Week for Weekly Backup" -Subtitle "Up/Down: Move | Enter: Confirm | Left/Esc/Q: Back" -SubmenuIndices @() -Options $days
                if ($dayIdx -ge 0) {
                    Clear-SafeConsole
                    Write-Host "Configure Weekly Auto-Backup ($($days[$dayIdx]))" -ForegroundColor Cyan
                    $timeVal = Read-ScheduleTimeInput
                    if ($timeVal) {
                        [void](Invoke-RegisterScheduleWithFeedback -Frequency "Weekly" -DayOfWeek $days[$dayIdx] -Time $timeVal)
                        Write-Host "`nPress any key to continue..."
                        [void](Read-SafeKey)
                    }
                }
            }
            2 {
                Clear-SafeConsole
                [void](Invoke-UnregisterScheduleWithFeedback)
                Write-Host "`nPress any key to continue..."
                [void](Read-SafeKey)
            }
        }
    }
}

function Show-ActivityLogInteractive {
    Clear-SafeConsole
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  Backup-CLI - Recent Activity Log (Latest 20)" -ForegroundColor White
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  Log file: $(Get-ActivityLogPath)`n" -ForegroundColor DarkGray

    $entries = @(Get-BackupCliLog -Last 20)
    if ($entries.Count -eq 0) {
        Write-Host "  No activity records found yet." -ForegroundColor Yellow
    } else {
        foreach ($line in $entries) {
            $color = if ($line -match '\[ERROR\]') { "Red" } elseif ($line -match '\[WARN\]') { "Yellow" } else { "Green" }
            Write-Host "  $line" -ForegroundColor $color
        }
    }
    Write-Host "`nPress Left/Esc/Q/Enter to return to menu..." -ForegroundColor DarkGray
    [void](Read-SafeKey)
}

function Get-BackupPreviewLines {
    param($Config)

    $Config = Ensure-ConfigDefaults $Config
    $destRoot = Resolve-ConfigPath $Config.defaultDestination
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $suffix = if ($Config.compressZip) { ".zip" } else { "" }
    $plannedArtifact = if ($destRoot) { Join-Path $destRoot "backup_$timestamp$suffix" } else { "(Invalid Destination)" }
    $retText = if ([int]$Config.maxBackups -gt 0) { "Keep $($Config.maxBackups)" } else { "Unlimited" }
    $zipText = if ($Config.compressZip) { "ON" } else { "OFF" }

    $lines = @(
        "Destination : $plannedArtifact",
        "Options     : Zip=$zipText | Retention=$retText"
    )

    if ($Config.targets) {
        foreach ($prop in $Config.targets.PSObject.Properties) {
            if (-not $prop.Value.enabled) { continue }
            $srcPath = Resolve-ConfigPath $prop.Value.source
            if ($srcPath -and (Test-Path -LiteralPath $srcPath -ErrorAction SilentlyContinue)) {
                $lines += "[WILL BACKUP] $($prop.Name) ($($prop.Value.type)): $srcPath"
            } else {
                $lines += "[WILL SKIP]   $($prop.Name): not found at $srcPath"
            }
        }
    }

    if ($Config.exporters) {
        foreach ($prop in $Config.exporters.PSObject.Properties) {
            if (-not $prop.Value) { continue }
            switch ($prop.Name) {
                "WinGet" {
                    if (Get-Command winget -ErrorAction SilentlyContinue) { $lines += "[WILL EXPORT] WinGet" }
                    else { $lines += "[WILL SKIP]   WinGet (winget not found)" }
                }
                "Pip" {
                    if (Test-PipAvailable) { $lines += "[WILL EXPORT] Pip" }
                    else { $lines += "[WILL SKIP]   Pip (python/pip unavailable)" }
                }
                default { $lines += "[WILL EXPORT] $($prop.Name)" }
            }
        }
    }

    if ($destRoot -and [int]$Config.maxBackups -gt 0) {
        $toPrune = @(Get-RetentionPruneCandidates -DestinationRoot $destRoot -MaxBackups ([int]$Config.maxBackups) -ReserveSlots 1)
        foreach ($old in $toPrune) {
            $lines += "[WILL DELETE (Retention)] $($old.Name)"
        }
    }

    return $lines
}

function Get-RestorePreviewLines {
    param(
        $Manifest,
        [string[]]$Only = @(),
        [switch]$SkipPackages
    )

    $rawItems = if ($Manifest.PSObject.Properties["items"]) { $Manifest.items } else { @() }
    $allItems = @($rawItems | Where-Object { $null -ne $_ -and $_.PSObject.Properties["name"] -and $_.name })
    $items = $allItems
    if ($Only -and $Only.Count -gt 0) {
        $onlySet = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $Only) {
            foreach ($part in ($entry -split ",")) {
                $trimmedPart = $part.Trim()
                if (-not [string]::IsNullOrWhiteSpace($trimmedPart)) {
                    [void]$onlySet.Add($trimmedPart)
                }
            }
        }
        if ($onlySet.Count -gt 0) {
            $items = @($allItems | Where-Object { $onlySet.Contains([string]$_.name) })
        }
    }

    $lines = @("Selected items: $($items.Count)")
    foreach ($item in $items) {
        if ($item.kind -eq "Target") {
            if (-not (Test-SafeTargetName ([string]$item.name))) {
                $lines += "[BLOCKED]        $($item.name): unsafe target name"
                continue
            }
            $destPath = Resolve-ConfigPath $item.source
            if (-not (Test-SafeRestoreDestinationPath $destPath)) {
                $lines += "[BLOCKED]        $($item.name): unsafe or relative destination '$($item.source)'"
                continue
            }
            if ($destPath -and (Test-Path -LiteralPath $destPath -ErrorAction SilentlyContinue)) {
                $lines += "[WILL OVERWRITE] $($item.name): $destPath (backup: $destPath.bak_<timestamp>)"
            } else {
                $lines += "[WILL CREATE]    $($item.name): $destPath"
            }
        } elseif ($item.kind -eq "Exporter") {
            if ($SkipPackages -and ($item.name -in @("WinGet", "Pip", "PowerShellModules"))) {
                $lines += "[WILL SKIP]      $($item.name) (-SkipPackages)"
            } else {
                $lines += "[WILL RESTORE]   $($item.name) (Exporter)"
            }
        }
    }
    return $lines
}

function Invoke-SelectiveRestoreInteractive {
    param(
        [string]$DestinationRoot,
        [string]$ProfileName = "default"
    )

    $snapshots = @(Get-BackupSnapshotDetails -DestinationRoot $DestinationRoot)
    if ($snapshots.Count -eq 0) {
        Clear-SafeConsole
        Write-Warning "No backup snapshots found in $DestinationRoot."
        Write-Host "`nPress any key to return to menu..."
        [void](Read-SafeKey)
        return
    }

    $snapLabels = @($snapshots | ForEach-Object { $_.DisplayText })
    $snapIndices = @(0..($snapLabels.Count - 1))
    $pick = Show-TuiMenu -Title "Select a Backup Snapshot to Restore" -SubmenuIndices $snapIndices -Options $snapLabels
    if ($pick -lt 0) { return }

    $chosenSnap = $snapshots[$pick]
    Clear-SafeConsole
    if ($chosenSnap.IsZip) {
        Write-Host "Inspecting backup archive $($chosenSnap.Name)..." -ForegroundColor Cyan
    }

    $ctx = $null
    try {
        $ctx = Open-BackupSnapshotSource -Path $chosenSnap.FullName
        $manifestItems = @($ctx.Manifest.items | Where-Object { $null -ne $_ -and $_.name })
        if ($manifestItems.Count -eq 0) {
            Write-Warning "Selected snapshot contains no restorable items."
            Write-Host "`nPress any key to return to menu..."
            [void](Read-SafeKey)
            return
        }

        $createdRaw = if ($ctx.Manifest.PSObject.Properties["createdAt"]) { $ctx.Manifest.createdAt } else { $null }
        $createdDisplay = Format-MetadataTimestamp -Value $createdRaw -OutputFormat "yyyy-MM-dd HH:mm:ss"
        $hostDisplay = if ([string]::IsNullOrWhiteSpace([string]$ctx.Manifest.hostname)) { "Unknown" } else { [string]$ctx.Manifest.hostname }

        $selectItems = @()
        foreach ($mi in $manifestItems) {
            $selectItems += [PSCustomObject]@{
                Name    = [string]$mi.name
                Kind    = [string]$mi.kind
                Enabled = $true
            }
        }

        $infoLines = @(
            "Snapshot : $($chosenSnap.Name)",
            "Created  : $createdDisplay",
            "Host     : $hostDisplay",
            "Items    : $($selectItems.Count) available"
        )
        $updated = Show-TuiMultiSelect -Title "Preview & Select Items to Restore" -InfoLines $infoLines -ActionHint "Enter: Restore Selected" -Items $selectItems
        if ($null -eq $updated) { return }

        $selectedNames = @($updated | Where-Object { $_.Enabled } | ForEach-Object { $_.Name })
        if ($selectedNames.Count -eq 0) {
            Clear-SafeConsole
            Write-Host "No items selected. Restore cancelled." -ForegroundColor Yellow
            Write-Host "`nPress any key to return to menu..."
            [void](Read-SafeKey)
            return
        }

        $previewLines = @(Get-RestorePreviewLines -Manifest $ctx.Manifest -Only $selectedNames)
        $confirm = Show-TuiMenu -Title "Confirm Restore Preview" -Subtitle "Up/Down: Move | Enter: Confirm | Left/Esc/Q: Cancel" -InfoLines $previewLines -SubmenuIndices @() -Options @("Confirm & Restore Now", "Cancel")
        if ($confirm -ne 0) {
            Clear-SafeConsole
            Write-Host "Restore cancelled." -ForegroundColor Yellow
            Write-Host "`nPress any key to return to menu..."
            [void](Read-SafeKey)
            return
        }

        Clear-SafeConsole
        Restore-BackupCli -BackupFolder $ctx.WorkingDir -Only $selectedNames -Profile $ProfileName -TriggerMode "Interactive" -DisplaySourceName $chosenSnap.Name
        Write-Host "`nPress any key to return to menu..."
        [void](Read-SafeKey)
    } catch {
        Clear-SafeConsole
        $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Verify the snapshot is valid and not locked by another process." }
        Write-BackupError -Message "Failed to open snapshot '$($chosenSnap.Name)': $($_.Exception.Message)" -Hint $hint
        Write-Host "`nPress any key to return to menu..."
        [void](Read-SafeKey)
    } finally {
        Close-BackupSnapshotSource $ctx
    }
}

function Clear-HiddenAttributeRecursively {
    param([string]$RootPath)
    # PowerShell 5.1 Compress-Archive omits items with the Hidden attribute
    $entries = @(Get-ChildItem -LiteralPath $RootPath -Recurse -Force -ErrorAction SilentlyContinue)
    foreach ($entry in $entries) {
        if (($entry.Attributes -band [System.IO.FileAttributes]::Hidden) -ne 0) {
            try {
                $entry.Attributes = $entry.Attributes -band (-bnot [System.IO.FileAttributes]::Hidden)
            } catch {}
        }
    }
}

function Invoke-BackupExecution {
    param(
        $Config,
        [switch]$DryRun,
        [string]$TriggerMode = "CLI",
        [string]$ProfileName = ""
    )

    $Config = Ensure-ConfigDefaults $Config
    Clear-SafeConsole
    $destRoot = Resolve-ConfigPath $Config.defaultDestination
    if ([string]::IsNullOrWhiteSpace($destRoot)) {
        Write-BackupError -Message "Invalid backup destination configured." -Hint "Set a valid folder path via 'Change Backup Destination' in the Backup-CLI menu."
        return
    }

    if ($DryRun) {
        Write-Host "[DRY-RUN] Backup & Retention Preview (no files will be written or deleted):" -ForegroundColor Cyan
        $previewLines = @(Get-BackupPreviewLines -Config $Config)
        foreach ($pl in $previewLines) {
            $color = if ($pl -match '^\[WILL DELETE') { "Yellow" } elseif ($pl -match '^\[WILL SKIP') { "DarkGray" } else { "Green" }
            Write-Host "  $pl" -ForegroundColor $color
        }
        return
    }

    Write-Host "Starting backup..." -ForegroundColor Cyan
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupFolder = New-UniqueIndexedPath -BasePath (Join-Path $destRoot "backup_$timestamp") -AlsoAvoidExtension ".zip"
    try {
        [System.IO.Directory]::CreateDirectory($backupFolder) | Out-Null
    } catch {
        Write-BackupError -Message "Cannot create backup folder '$backupFolder': $($_.Exception.Message)" -Hint "Verify the destination path is writable or change it in the Backup-CLI menu."
        Write-ActivityLog -Trigger $TriggerMode -Action "BACKUP" -Status "ERROR" -Details "Dest=$backupFolder | Error=$($_.Exception.Message)"
        return
    }

    $manifest = [ordered]@{
        createdAt = (Get-Date).ToString("o")
        hostname  = $env:COMPUTERNAME
        userHome  = $HOME
        items     = @()
    }

    $succeededCount = 0
    $skippedCount = 0
    $failedCount = 0
    $failedItems = @()
    $skippedItems = @()
    $backedTargets = @()
    $backedExporters = @()

    if ($Config.targets) {
        foreach ($prop in $Config.targets.PSObject.Properties) {
            if (-not $prop.Value.enabled) { continue }
            if (-not (Test-SafeTargetName $prop.Name)) {
                $failedCount++
                $failedItems += $prop.Name
                Write-BackupError -Message "Target '$($prop.Name)' failed: unsafe target name." -Hint "Rename the target to remove path separators or '..'."
                continue
            }
            $srcPath = Resolve-ConfigPath $prop.Value.source
            if (-not $srcPath -or -not (Test-Path -LiteralPath $srcPath -ErrorAction SilentlyContinue)) {
                Write-BackupWarning -Message "Skipped Target '$($prop.Name)': source not found at '$srcPath'." -Hint "Check the path or toggle this target off in 'Select Items to Backup'."
                $skippedCount++
                $skippedItems += $prop.Name
                continue
            }

            try {
                $destPath = Join-Path $backupFolder "targets\$($prop.Name)"
                $isDir = Test-Path -LiteralPath $srcPath -PathType Container -ErrorAction SilentlyContinue
                $effectiveType = if ($isDir) { "Directory" } else { "File" }
                if ($isDir) {
                    if (Test-PathIsWithinRoot -CandidatePath $destRoot -RootPath $srcPath) {
                        throw "Backup destination '$destRoot' is inside target directory '$srcPath' (infinite recursion prevented)."
                    }
                    Copy-Item -LiteralPath $srcPath -Destination $destPath -Recurse -Force -ErrorAction Stop
                } else {
                    [System.IO.Directory]::CreateDirectory($destPath) | Out-Null
                    Copy-Item -LiteralPath $srcPath -Destination $destPath -Force -ErrorAction Stop
                }
                Write-Host "  [OK] Target: $($prop.Name)" -ForegroundColor Green
                $manifest.items += [ordered]@{ name = $prop.Name; kind = "Target"; type = $effectiveType; source = $prop.Value.source }
                $backedTargets += $prop.Name
                $succeededCount++
            } catch {
                $failedCount++
                $failedItems += $prop.Name
                Write-BackupError -Message "Target '$($prop.Name)' failed: $($_.Exception.Message)" -Hint "Close applications locking files under '$srcPath' and check destination/permissions."
            }
        }
    }

    $exportDir = Join-Path $backupFolder "exports"
    if ($Config.exporters) {
        foreach ($prop in $Config.exporters.PSObject.Properties) {
            if (-not $prop.Value) { continue }
            try {
                [System.IO.Directory]::CreateDirectory($exportDir) | Out-Null

                switch ($prop.Name) {
                    "WinGet" {
                        if (Get-Command winget -ErrorAction SilentlyContinue) {
                            $outFile = Join-Path $exportDir "winget_packages.json"
                            $global:LASTEXITCODE = 0
                            winget export -o $outFile --accept-source-agreements | Out-Null
                            if ($LASTEXITCODE -ne 0) {
                                throw "winget export failed with exit code $LASTEXITCODE."
                            }
                            if (Test-Path -LiteralPath $outFile) {
                                Write-Host "  [OK] Exporter: WinGet" -ForegroundColor Green
                                $manifest.items += [ordered]@{ name = "WinGet"; kind = "Exporter" }
                                $backedExporters += "WinGet"
                                $succeededCount++
                            } else {
                                Write-BackupWarning -Message "Skipped Exporter 'WinGet': export produced no output file." -Hint "Run 'winget export' manually to verify WinGet source agreements."
                                $skippedItems += "WinGet"
                                $skippedCount++
                            }
                        } else {
                            Write-BackupWarning -Message "Skipped Exporter 'WinGet': winget command not found." -Hint "Install App Installer from Microsoft Store or disable WinGet in 'Select Items to Backup'."
                            $skippedItems += "WinGet"
                            $skippedCount++
                        }
                    }
                    "Pip" {
                        if (Test-PipAvailable) {
                            $global:LASTEXITCODE = 0
                            $pipOut = @(python -m pip freeze)
                            if ($LASTEXITCODE -ne 0) {
                                throw "python -m pip freeze failed with exit code $LASTEXITCODE."
                            }
                            Write-Utf8Text -Path (Join-Path $exportDir "pip_requirements.txt") -Content ($pipOut -join [Environment]::NewLine)
                            Write-Host "  [OK] Exporter: Pip ($($pipOut.Count) package(s))" -ForegroundColor Green
                            $manifest.items += [ordered]@{ name = "Pip"; kind = "Exporter" }
                            $backedExporters += "Pip"
                            $succeededCount++
                        } else {
                            Write-BackupWarning -Message "Skipped Exporter 'Pip': python/pip is unavailable." -Hint "Ensure Python and pip are in PATH or disable Pip in 'Select Items to Backup'."
                            $skippedItems += "Pip"
                            $skippedCount++
                        }
                    }
                    "PowerShellModules" {
                        $psMods = @()
                        try {
                            $psMods = @(Get-InstalledModule -ErrorAction Stop |
                                Select-Object Name, @{ Name = "Version"; Expression = { "$($_.Version)" } }, Repository)
                        } catch {
                            Write-BackupWarning -Message "Could not query PowerShellGet modules: $($_.Exception.Message)" -Hint "Ensure the PowerShellGet module is available; exporting empty module list."
                        }
                        $modsJson = ConvertTo-Json -InputObject $psMods -Depth 3
                        Write-Utf8Text -Path (Join-Path $exportDir "powershell_modules.json") -Content $modsJson
                        Write-Host "  [OK] Exporter: PowerShellModules ($($psMods.Count) module(s))" -ForegroundColor Green
                        $manifest.items += [ordered]@{ name = "PowerShellModules"; kind = "Exporter" }
                        $backedExporters += "PowerShellModules"
                        $succeededCount++
                    }
                    "Fonts" {
                        $fontsDest = Join-Path $exportDir "Fonts"
                        [System.IO.Directory]::CreateDirectory($fontsDest) | Out-Null
                        $userFonts = Join-Path $env:LOCALAPPDATA "Microsoft\Windows\Fonts"
                        $fontCount = 0
                        if (Test-Path -LiteralPath $userFonts) {
                            $fontFiles = @(Get-ChildItem -LiteralPath $userFonts -File -Force -ErrorAction SilentlyContinue |
                                Where-Object { $_.Extension -in @(".ttf", ".otf", ".ttc") })
                            foreach ($ff in $fontFiles) {
                                Copy-Item -LiteralPath $ff.FullName -Destination $fontsDest -Force -ErrorAction Stop
                                $fontCount++
                            }
                        }
                        Write-Host "  [OK] Exporter: Fonts ($fontCount file(s))" -ForegroundColor Green
                        $manifest.items += [ordered]@{ name = "Fonts"; kind = "Exporter" }
                        $backedExporters += "Fonts"
                        $succeededCount++
                    }
                    "UserEnvVars" {
                        $rawVars = [Environment]::GetEnvironmentVariables("User")
                        $envHash = [ordered]@{}
                        foreach ($key in ($rawVars.Keys | Sort-Object)) {
                            $envHash[$key] = [string]$rawVars[$key]
                        }
                        $envJson = ConvertTo-Json -InputObject $envHash -Depth 5
                        Write-Utf8Text -Path (Join-Path $exportDir "user_env_vars.json") -Content $envJson
                        Write-Host "  [OK] Exporter: UserEnvVars (Private)" -ForegroundColor Yellow
                        $manifest.items += [ordered]@{ name = "UserEnvVars"; kind = "Exporter" }
                        $backedExporters += "UserEnvVars"
                        $succeededCount++
                    }
                }
            } catch {
                $failedCount++
                $failedItems += $prop.Name
                Write-BackupError -Message "Exporter '$($prop.Name)' failed: $($_.Exception.Message)" -Hint "Check permissions and tool availability for '$($prop.Name)', or toggle it off in 'Select Items to Backup'."
            }
        }
    }

    try {
        $manifestJson = ConvertTo-Json -InputObject $manifest -Depth 5
        Write-Utf8Text -Path (Join-Path $backupFolder "manifest.json") -Content $manifestJson
    } catch {
        Write-BackupError -Message "Failed to write manifest.json in '$backupFolder': $($_.Exception.Message)" -Hint "Verify disk space and write permissions in '$destRoot'."
        return
    }

    $finalArtifact = $backupFolder
    $isCompressed = $false
    if ($Config.compressZip) {
        $zipPath = "$backupFolder.zip"
        try {
            $prevProgress = $global:ProgressPreference
            $global:ProgressPreference = "SilentlyContinue"
            try {
                New-ZipArchiveFromDirectory -SourceDir $backupFolder -DestinationZip $zipPath
            } finally {
                $global:ProgressPreference = $prevProgress
            }
            if (Test-Path -LiteralPath $zipPath) {
                Clear-FileAttributesSafe -TargetPath $backupFolder
                Remove-Item -LiteralPath $backupFolder -Recurse -Force -ErrorAction Stop
                $finalArtifact = $zipPath
                $isCompressed = $true
                Write-Host "  [OK] Compressed backup: $zipPath" -ForegroundColor Green
            } else {
                Write-BackupError -Message "Compression did not create '$zipPath'." -Hint "Uncompressed backup folder was preserved at '$backupFolder'."
            }
        } catch {
            Write-BackupError -Message "Failed to compress backup archive '$zipPath': $($_.Exception.Message)" -Hint "Uncompressed backup folder was preserved at '$backupFolder'. Check disk space and file locks."
        }
    }

    $resolvedProfileName = if ([string]::IsNullOrWhiteSpace($ProfileName)) { Get-ActiveProfileName } else { $ProfileName.Trim() }
    if ($resolvedProfileName -ieq "default") { $resolvedProfileName = "default" }

    Invoke-BackupRetention -DestinationRoot $destRoot -MaxBackups ([int]$Config.maxBackups) -TriggerMode $TriggerMode -ProfileName $resolvedProfileName
    Write-Host "`nSummary: $succeededCount succeeded, $skippedCount skipped, $failedCount failed" -ForegroundColor Cyan
    if ($failedCount -gt 0) {
        Write-Host "  Failed items: $($failedItems -join ', ')" -ForegroundColor Red
    }
    Write-Host "Backup completed at: $finalArtifact" -ForegroundColor Cyan

    $logStatus = if ($failedCount -gt 0) { "ERROR" } elseif ($skippedCount -gt 0) { "WARN" } else { "OK" }
    $snapLeaf = Split-Path -Path $finalArtifact -Leaf
    $targetsText = if ($backedTargets.Count -gt 0) { $backedTargets -join "," } else { "None" }
    $exportersText = if ($backedExporters.Count -gt 0) { $backedExporters -join "," } else { "None" }
    $logDetails = "Profile=$resolvedProfileName | Snapshot=$snapLeaf | Compressed=$isCompressed | Targets=$targetsText | Exporters=$exportersText | Summary=$succeededCount succeeded, $skippedCount skipped, $failedCount failed"
    if ($skippedItems.Count -gt 0) { $logDetails += " | Skipped=$($skippedItems -join ',')" }
    if ($failedItems.Count -gt 0) { $logDetails += " | Failed=$($failedItems -join ',')" }
    Write-ActivityLog -Trigger $TriggerMode -Action "BACKUP" -Status $logStatus -Details $logDetails
}

function Restore-BackupCli {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$BackupFolder,
        [switch]$SkipPackages,
        [string[]]$Only,
        [string]$Profile = "",
        [switch]$DryRun,
        [string]$TriggerMode = "CLI",
        [string]$DisplaySourceName = ""
    )

    $isDryRun = [bool]$DryRun -or [bool]$WhatIfPreference
    $WhatIfPreference = $false

    $resolvedBackupInput = Strip-SurroundingQuotes $BackupFolder
    if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        if (-not (Test-SafeProfileName $Profile)) {
            Write-BackupError -Message "Invalid profile name '$Profile'." -Hint "Profile names cannot contain path separators or traversal segments."
            return
        }
        $profCfg = Get-LoadedBackupConfig -Quick -ProfileName $Profile -TriggerMode $TriggerMode
        if (-not $profCfg) { return }
        if (-not [string]::IsNullOrWhiteSpace($resolvedBackupInput) -and -not (Test-Path -LiteralPath $resolvedBackupInput) -and ($resolvedBackupInput -notmatch '[\\/]')) {
            $profRoot = Resolve-ConfigPath $profCfg.defaultDestination
            if ($profRoot) {
                $cand = Join-Path $profRoot $resolvedBackupInput
                if (Test-Path -LiteralPath $cand) {
                    $resolvedBackupInput = $cand
                }
            }
        }
    }

    $auditProfile = if (-not [string]::IsNullOrWhiteSpace($Profile)) { $Profile.Trim() } else { Get-ActiveProfileName }
    if ($auditProfile -ieq "default") { $auditProfile = "default" }
    $srcLeaf = if (-not [string]::IsNullOrWhiteSpace($DisplaySourceName)) { $DisplaySourceName } else { Split-Path -Path $resolvedBackupInput -Leaf }

    if ($isDryRun) {
        if ([string]::IsNullOrWhiteSpace($resolvedBackupInput) -or -not (Test-Path -LiteralPath $resolvedBackupInput)) {
            Write-BackupError -Message "Backup source not found: '$BackupFolder'." -Hint "Verify the folder or .zip path exists, or run 'backup-cli' to pick from available snapshots."
            return
        }
        $resolvedSrc = (Resolve-Path -LiteralPath $resolvedBackupInput).Path
        $isZipSrc = (Test-Path -LiteralPath $resolvedSrc -PathType Leaf) -and ($resolvedSrc -imatch '\.zip$')
        if ($isZipSrc) {
            try {
                Assert-SafeZipArchiveEntries -ZipPath $resolvedSrc -DestinationRoot (Join-Path ([System.IO.Path]::GetTempPath()) "BackupCLI_Preview")
            } catch {
                $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Archive contains unsafe entries." }
                Write-BackupError -Message $_.Exception.Message -Hint $hint
                return
            }
        }
        $manifestPreview = Read-SnapshotManifestInMemory -SnapshotPath $resolvedSrc -IsZip $isZipSrc
        if (-not $manifestPreview) {
            Write-BackupError -Message "manifest.json was not found or is invalid in '$resolvedSrc'." -Hint "Select a valid Backup-CLI snapshot folder or .zip archive."
            return
        }
        $rawPreviewItems = if ($manifestPreview.PSObject.Properties["items"]) { $manifestPreview.items } else { @() }
        $allPreviewItems = @($rawPreviewItems | Where-Object { $null -ne $_ -and $_.PSObject.Properties["name"] -and $_.name })
        if ($Only -and $Only.Count -gt 0) {
            $onlySet = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($entry in $Only) {
                foreach ($part in ($entry -split ",")) {
                    $trimmedPart = $part.Trim()
                    if (-not [string]::IsNullOrWhiteSpace($trimmedPart)) { [void]$onlySet.Add($trimmedPart) }
                }
            }
            if ($onlySet.Count -gt 0 -and @($allPreviewItems | Where-Object { $onlySet.Contains([string]$_.name) }).Count -eq 0) {
                $avail = @($allPreviewItems | ForEach-Object { "$($_.name) ($($_.kind))" }) -join ", "
                Write-BackupError -Message "No items in snapshot matched -Only filter: $($Only -join ', ')." -Hint "Available items in this snapshot: $avail"
                return
            }
        }
        Write-Host "[DRY-RUN] Restore Preview for '$resolvedSrc' (no files will be modified):" -ForegroundColor Cyan
        $previewLines = @(Get-RestorePreviewLines -Manifest $manifestPreview -Only $Only -SkipPackages:$SkipPackages)
        foreach ($pl in $previewLines) {
            $color = if ($pl -match '^\[WILL OVERWRITE|^\[BLOCKED') { "Yellow" } elseif ($pl -match '^\[WILL SKIP') { "DarkGray" } else { "Green" }
            Write-Host "  $pl" -ForegroundColor $color
        }
        return
    }

    $ctx = $null
    try {
        try {
            $ctx = Open-BackupSnapshotSource -Path $resolvedBackupInput
        } catch {
            $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Verify the snapshot path or .zip archive is valid." }
            Write-BackupError -Message $_.Exception.Message -Hint $hint
            Write-ActivityLog -Trigger $TriggerMode -Action "RESTORE" -Status "ERROR" -Details "Source=$srcLeaf | Error=$($_.Exception.Message)"
            return
        }

        $resolvedBackup = $ctx.WorkingDir
        $manifest = $ctx.Manifest
        $rawItems = if ($manifest.PSObject.Properties["items"]) { $manifest.items } else { @() }
        $allItems = @($rawItems | Where-Object { $null -ne $_ -and $_.PSObject.Properties["name"] -and $_.name })
        $items = $allItems

        if ($Only -and $Only.Count -gt 0) {
            $onlySet = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($entry in $Only) {
                foreach ($part in ($entry -split ",")) {
                    $trimmedPart = $part.Trim()
                    if (-not [string]::IsNullOrWhiteSpace($trimmedPart)) {
                        [void]$onlySet.Add($trimmedPart)
                    }
                }
            }
            if ($onlySet.Count -gt 0) {
                $items = @($allItems | Where-Object { $onlySet.Contains([string]$_.name) })
                if ($items.Count -eq 0) {
                    $availableNames = @($allItems | ForEach-Object { "$($_.name) ($($_.kind))" })
                    $availText = if ($availableNames.Count -gt 0) { $availableNames -join ", " } else { "None" }
                    Write-BackupError -Message "No items in snapshot matched -Only filter: $($Only -join ', ')." -Hint "Available items in this snapshot: $availText"
                    Write-ActivityLog -Trigger $TriggerMode -Action "RESTORE" -Status "ERROR" -Details "Source=$srcLeaf | Error=No items matched -Only filter ($($Only -join ','))"
                    return
                }
            }
        }

        $succeededCount = 0
        $skippedCount = 0
        $failedCount = 0
        $failedItems = @()
        $restoredItems = @()
        $bakCreatedPaths = @()
        $rollbackEntries = @()
        $targetsRoot = Join-Path $resolvedBackup "targets"

        foreach ($item in $items) {
            if ($item.kind -eq "Target") {
                if (-not (Test-SafeTargetName ([string]$item.name))) {
                    $failedCount++
                    $failedItems += [string]$item.name
                    Write-BackupError -Message "Blocked Target '$($item.name)': unsafe target name in manifest." -Hint "Target names cannot contain path traversal segments or separators."
                    continue
                }
                $srcDir = Join-Path $targetsRoot ([string]$item.name)
                if (-not (Test-PathIsWithinRoot -CandidatePath $srcDir -RootPath $targetsRoot)) {
                    $failedCount++
                    $failedItems += [string]$item.name
                    Write-BackupError -Message "Blocked Target '$($item.name)': snapshot source path escapes targets root." -Hint "The snapshot manifest appears tampered or invalid."
                    continue
                }
                $destPath = Resolve-ConfigPath ([string]$item.source)
                if (-not (Test-SafeRestoreDestinationPath $destPath)) {
                    $failedCount++
                    $failedItems += [string]$item.name
                    Write-BackupError -Message "Blocked Target '$($item.name)': unsafe or relative destination path '$($item.source)'." -Hint "Restore destinations must be rooted, non-root filesystem paths."
                    continue
                }
                if (-not (Test-Path -LiteralPath $srcDir)) {
                    Write-BackupWarning -Message "Skipped Target '$($item.name)': backup source missing in snapshot." -Hint "Verify the target folder exists inside the snapshot."
                    $skippedCount++
                    continue
                }

                try {
                    if ($item.type -eq "Directory") {
                        $bakPath = $null
                        if (Test-Path -LiteralPath $destPath) {
                            $bakPath = New-UniqueIndexedPath -BasePath "$destPath.bak_$(Get-Date -Format 'yyyyMMddHHmmss')"
                            if (Test-Path -LiteralPath $destPath -PathType Container -ErrorAction SilentlyContinue) {
                                Copy-Item -LiteralPath $destPath -Destination $bakPath -Recurse -Force -ErrorAction Stop
                            } else {
                                Copy-Item -LiteralPath $destPath -Destination $bakPath -Force -ErrorAction Stop
                            }
                            $bakCreatedPaths += $bakPath
                            $bakType = if (Test-Path -LiteralPath $bakPath -PathType Container -ErrorAction SilentlyContinue) { "Directory" } else { "File" }
                            $rollbackEntries += [ordered]@{
                                TargetName   = [string]$item.name
                                OriginalPath = [string]$destPath
                                BakPath      = [string]$bakPath
                                Type         = $bakType
                            }
                            Clear-FileAttributesSafe -TargetPath $destPath
                            Remove-Item -LiteralPath $destPath -Recurse -Force -ErrorAction Stop
                        }
                        [System.IO.Directory]::CreateDirectory($destPath) | Out-Null
                        try {
                            $childItems = @(Get-ChildItem -LiteralPath $srcDir -Force -ErrorAction SilentlyContinue)
                            foreach ($ci in $childItems) {
                                Copy-Item -LiteralPath $ci.FullName -Destination $destPath -Recurse -Force -ErrorAction Stop
                            }
                        } catch {
                            if ($bakPath -and (Test-Path -LiteralPath $bakPath)) {
                                try {
                                    Clear-FileAttributesSafe -TargetPath $destPath
                                    Remove-Item -LiteralPath $destPath -Recurse -Force -ErrorAction SilentlyContinue
                                    if (Test-Path -LiteralPath $bakPath -PathType Container) {
                                        Copy-Item -LiteralPath $bakPath -Destination $destPath -Recurse -Force -ErrorAction SilentlyContinue
                                    } else {
                                        Copy-Item -LiteralPath $bakPath -Destination $destPath -Force -ErrorAction SilentlyContinue
                                    }
                                } catch {}
                            }
                            throw
                        }
                        Write-Host "  [Restored] Target: $($item.name)" -ForegroundColor Green
                        $restoredItems += $item.name
                        $succeededCount++
                    } else {
                        $backedFile = Get-ChildItem -LiteralPath $srcDir -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($backedFile) {
                            $parent = Split-Path -Path $destPath -Parent
                            if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                                [System.IO.Directory]::CreateDirectory($parent) | Out-Null
                            }
                            if (Test-Path -LiteralPath $destPath) {
                                $bakPath = New-UniqueIndexedPath -BasePath "$destPath.bak_$(Get-Date -Format 'yyyyMMddHHmmss')"
                                if (Test-Path -LiteralPath $destPath -PathType Container -ErrorAction SilentlyContinue) {
                                    Copy-Item -LiteralPath $destPath -Destination $bakPath -Recurse -Force -ErrorAction Stop
                                    $bakCreatedPaths += $bakPath
                                    $rollbackEntries += [ordered]@{
                                        TargetName   = [string]$item.name
                                        OriginalPath = [string]$destPath
                                        BakPath      = [string]$bakPath
                                        Type         = "Directory"
                                    }
                                    Clear-FileAttributesSafe -TargetPath $destPath
                                    Remove-Item -LiteralPath $destPath -Recurse -Force -ErrorAction Stop
                                } else {
                                    Copy-Item -LiteralPath $destPath -Destination $bakPath -Force -ErrorAction Stop
                                    $bakCreatedPaths += $bakPath
                                    $rollbackEntries += [ordered]@{
                                        TargetName   = [string]$item.name
                                        OriginalPath = [string]$destPath
                                        BakPath      = [string]$bakPath
                                        Type         = "File"
                                    }
                                    Clear-FileAttributesSafe -TargetPath $destPath
                                }
                            }
                            Copy-Item -LiteralPath $backedFile.FullName -Destination $destPath -Force -ErrorAction Stop
                            Write-Host "  [Restored] Target: $($item.name)" -ForegroundColor Green
                            $restoredItems += $item.name
                            $succeededCount++
                        } else {
                            Write-BackupWarning -Message "Skipped Target '$($item.name)': no backed-up file found in '$srcDir'." -Hint "The backup snapshot may have captured an empty folder."
                            $skippedCount++
                        }
                    }
                } catch {
                    $failedCount++
                    $failedItems += $item.name
                    Write-BackupError -Message "Failed to restore Target '$($item.name)': $($_.Exception.Message)" -Hint "Close applications using '$destPath' and verify write permissions."
                }
            }
            elseif ($item.kind -eq "Exporter") {
                $exportDir = Join-Path $resolvedBackup "exports"
                try {
                    switch ($item.name) {
                        "WinGet" {
                            if ($SkipPackages) {
                                Write-Host "  [Skipped] Exporter: WinGet (-SkipPackages)" -ForegroundColor DarkGray
                                $skippedCount++
                            } else {
                                $f = Join-Path $exportDir "winget_packages.json"
                                if ((Test-Path -LiteralPath $f) -and (Get-Command winget -ErrorAction SilentlyContinue)) {
                                    $global:LASTEXITCODE = 0
                                    winget import -i $f --accept-package-agreements --accept-source-agreements --ignore-unavailable
                                    if ($LASTEXITCODE -ne 0) {
                                        throw "winget import exited with code $LASTEXITCODE."
                                    }
                                    Write-Host "  [Restored] Exporter: WinGet" -ForegroundColor Green
                                    $restoredItems += "WinGet"
                                    $succeededCount++
                                } else {
                                    Write-BackupWarning -Message "Skipped WinGet restore: manifest or winget unavailable." -Hint "Install App Installer (winget) and re-run with '-Only WinGet'."
                                    $skippedCount++
                                }
                            }
                        }
                        "Pip" {
                            if ($SkipPackages) {
                                Write-Host "  [Skipped] Exporter: Pip (-SkipPackages)" -ForegroundColor DarkGray
                                $skippedCount++
                            } else {
                                $f = Join-Path $exportDir "pip_requirements.txt"
                                if ((Test-Path -LiteralPath $f) -and (Test-PipAvailable)) {
                                    $rawReq = Read-Utf8Text -Path $f
                                    if (-not [string]::IsNullOrWhiteSpace($rawReq)) {
                                        $global:LASTEXITCODE = 0
                                        python -m pip install -r $f
                                        if ($LASTEXITCODE -ne 0) {
                                            throw "python -m pip install exited with code $LASTEXITCODE."
                                        }
                                        Write-Host "  [Restored] Exporter: Pip" -ForegroundColor Green
                                    } else {
                                        Write-Host "  [Restored] Exporter: Pip (0 packages)" -ForegroundColor Green
                                    }
                                    $restoredItems += "Pip"
                                    $succeededCount++
                                } else {
                                    Write-BackupWarning -Message "Skipped Pip restore: requirements file or python/pip unavailable." -Hint "Ensure Python/pip is installed and re-run with '-Only Pip'."
                                    $skippedCount++
                                }
                            }
                        }
                        "PowerShellModules" {
                            if ($SkipPackages) {
                                Write-Host "  [Skipped] Exporter: PowerShellModules (-SkipPackages)" -ForegroundColor DarkGray
                                $skippedCount++
                            } else {
                                $f = Join-Path $exportDir "powershell_modules.json"
                                if (Test-Path -LiteralPath $f) {
                                    $rawJson = Read-Utf8Text -Path $f
                                    $mods = if ([string]::IsNullOrWhiteSpace($rawJson)) { @() } else { @($rawJson | ConvertFrom-Json | Where-Object { $_ -and $_.Name }) }
                                    $installedCount = 0
                                    $alreadyCount = 0
                                    $modFailures = 0
                                    foreach ($m in $mods) {
                                        if (Get-Module -ListAvailable -Name $m.Name) {
                                            $alreadyCount++
                                        } else {
                                            try {
                                                Install-Module -Name $m.Name -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
                                                $installedCount++
                                            } catch {
                                                $modFailures++
                                                Write-BackupWarning -Message "Failed to install PowerShell module '$($m.Name)': $($_.Exception.Message)" -Hint "Check network connectivity and PSGallery trust settings."
                                            }
                                        }
                                    }
                                    Write-Host "  [Restored] Exporter: PowerShellModules ($installedCount installed, $alreadyCount already present)" -ForegroundColor Green
                                    if ($modFailures -gt 0) { $failedCount++; $failedItems += "PowerShellModules" } else { $restoredItems += "PowerShellModules"; $succeededCount++ }
                                } else {
                                    $skippedCount++
                                }
                            }
                        }
                        "Fonts" {
                            $fontsSrc = Join-Path $exportDir "Fonts"
                            if (Test-Path -LiteralPath $fontsSrc) {
                                $userFonts = Join-Path $env:LOCALAPPDATA "Microsoft\Windows\Fonts"
                                $regPath = "HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts"
                                [System.IO.Directory]::CreateDirectory($userFonts) | Out-Null
                                if (-not (Test-Path -LiteralPath $regPath)) {
                                    New-Item -Path $regPath -Force -ErrorAction Stop | Out-Null
                                }
                                $fontFiles = @(Get-ChildItem -LiteralPath $fontsSrc -File -Force -ErrorAction SilentlyContinue)
                                foreach ($ff in $fontFiles) {
                                    $destFont = Join-Path $userFonts $ff.Name
                                    if (Test-Path -LiteralPath $destFont) {
                                        Clear-FileAttributesSafe -TargetPath $destFont
                                    }
                                    Copy-Item -LiteralPath $ff.FullName -Destination $destFont -Force -ErrorAction Stop
                                    $fontTypeLabel = if ($ff.Extension -ieq ".otf") { "OpenType" } else { "TrueType" }
                                    New-ItemProperty -Path $regPath -Name "$($ff.BaseName) ($fontTypeLabel)" -Value $destFont -PropertyType String -Force -ErrorAction Stop | Out-Null
                                }
                                Write-Host "  [Restored] Exporter: Fonts ($($fontFiles.Count) file(s))" -ForegroundColor Green
                                $restoredItems += "Fonts"
                                $succeededCount++
                            } else {
                                $skippedCount++
                            }
                        }
                        "UserEnvVars" {
                            $f = Join-Path $exportDir "user_env_vars.json"
                            if (Test-Path -LiteralPath $f) {
                                $rawEnv = Read-Utf8Text -Path $f
                                $envObj = if ([string]::IsNullOrWhiteSpace($rawEnv)) { $null } else { $rawEnv | ConvertFrom-Json }
                                if ($envObj) {
                                    $oldHome = if ($manifest.PSObject.Properties["userHome"] -and -not [string]::IsNullOrWhiteSpace([string]$manifest.userHome)) {
                                        [string]$manifest.userHome
                                    } else {
                                        $null
                                    }
                                    if (-not $oldHome) {
                                        foreach ($p in $envObj.PSObject.Properties) {
                                            if ([string]$p.Value -match '([A-Za-z]:\\Users\\[^\\;]+)') {
                                                $candHome = $Matches[1]
                                                $leafUser = Split-Path -Path $candHome -Leaf
                                                if ($leafUser -notin @("Public", "Default", "Default User", "All Users")) {
                                                    $oldHome = $candHome
                                                    break
                                                }
                                            }
                                        }
                                    }

                                    $varCount = 0
                                    foreach ($p in $envObj.PSObject.Properties) {
                                        if ([string]::IsNullOrWhiteSpace($p.Name) -or $null -eq $p.Value) { continue }
                                        $val = Update-UserHomeInEnvValue -Value ([string]$p.Value) -OldHome $oldHome -NewHome $HOME
                                        if ($p.Name -ieq "Path") {
                                            $cur = [Environment]::GetEnvironmentVariable("Path", "User")
                                            $seen = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
                                            $merged = New-Object "System.Collections.Generic.List[string]"
                                            foreach ($seg in (@($cur -split ";") + @($val -split ";"))) {
                                                $trimmedSeg = $seg.Trim()
                                                if (-not [string]::IsNullOrWhiteSpace($trimmedSeg) -and $seen.Add($trimmedSeg)) {
                                                    $merged.Add($trimmedSeg)
                                                }
                                            }
                                            [Environment]::SetEnvironmentVariable("Path", ($merged -join ";"), "User")
                                        } else {
                                            [Environment]::SetEnvironmentVariable($p.Name, $val, "User")
                                        }
                                        $varCount++
                                    }
                                    Write-Host "  [Restored] Exporter: UserEnvVars ($varCount variable(s))" -ForegroundColor Green
                                } else {
                                    Write-Host "  [Restored] Exporter: UserEnvVars (0 variable(s))" -ForegroundColor Green
                                }
                                $restoredItems += "UserEnvVars"
                                $succeededCount++
                            } else {
                                $skippedCount++
                            }
                        }
                    }
                } catch {
                    $failedCount++
                    $failedItems += $item.name
                    Write-BackupError -Message "Failed to restore Exporter '$($item.name)': $($_.Exception.Message)" -Hint "Check permissions and try re-running with '-Only $($item.name)'."
                }
            }
        }

        if ($rollbackEntries.Count -gt 0) {
            try {
                $lastRestoreObj = [ordered]@{
                    restoredAt = (Get-Date).ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
                    profile    = $auditProfile
                    source     = $srcLeaf
                    entries    = $rollbackEntries
                }
                Write-Utf8Text -Path (Get-LastRestoreFilePath) -Content (ConvertTo-Json -InputObject $lastRestoreObj -Depth 5)
            } catch {
                Write-BackupWarning -Message "Could not save rollback metadata to '$(Get-LastRestoreFilePath)': $($_.Exception.Message)" -Hint "The .bak_* files are still preserved on disk."
            }
        } elseif ($succeededCount -gt 0) {
            $staleLastRestorePath = Get-LastRestoreFilePath
            if (Test-Path -LiteralPath $staleLastRestorePath) {
                Remove-Item -LiteralPath $staleLastRestorePath -Force -ErrorAction SilentlyContinue
            }
        }

        Write-Host "`nSummary: $succeededCount succeeded, $skippedCount skipped, $failedCount failed" -ForegroundColor Cyan
        if ($failedCount -gt 0) {
            Write-Host "  Failed items: $($failedItems -join ', ')" -ForegroundColor Red
        }
        Write-Host "Restore completed. Restart your terminal to apply all changes." -ForegroundColor Cyan

        $logStatus = if ($failedCount -gt 0) { "ERROR" } elseif ($skippedCount -gt 0) { "WARN" } else { "OK" }
        $restoredText = if ($restoredItems.Count -gt 0) { $restoredItems -join "," } else { "None" }
        $bakText = if ($bakCreatedPaths.Count -gt 0) { $bakCreatedPaths -join ";" } else { "None" }
        $restoreDetails = "Profile=$auditProfile | Source=$srcLeaf | Restored=$restoredText | BakCreated=$bakText | Summary=$succeededCount succeeded, $skippedCount skipped, $failedCount failed"
        if ($failedItems.Count -gt 0) { $restoreDetails += " | Failed=$($failedItems -join ',')" }
        Write-ActivityLog -Trigger $TriggerMode -Action "RESTORE" -Status $logStatus -Details $restoreDetails
    } finally {
        Close-BackupSnapshotSource $ctx
    }
}

function Remove-BackupSnapshot {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = "ByName")]
    param(
        [Parameter(ParameterSetName = "ByName", Mandatory = $true, Position = 0)]
        [string]$Name,
        [Parameter(ParameterSetName = "ByPath", Mandatory = $true)]
        [string]$Path,
        [string]$Profile = "",
        [switch]$DryRun,
        [switch]$Force,
        [string]$TriggerMode = "CLI"
    )

    $isDryRun = [bool]$DryRun -or [bool]$WhatIfPreference
    $WhatIfPreference = $false

    $profToUse = if ([string]::IsNullOrWhiteSpace($Profile)) { Get-ActiveProfileName } else { $Profile.Trim() }
    if (-not (Test-SafeProfileName $profToUse)) {
        Write-BackupError -Message "Invalid profile name '$Profile'." -Hint "Provide a valid profile name without path separators."
        return
    }
    $cfg = Get-LoadedBackupConfig -Quick -ProfileName $profToUse -ExplicitProfile:(-not [string]::IsNullOrWhiteSpace($Profile)) -TriggerMode $TriggerMode
    if (-not $cfg) { return }

    $destRoot = Resolve-ConfigPath $cfg.defaultDestination
    if ([string]::IsNullOrWhiteSpace($destRoot) -or -not (Test-Path -LiteralPath $destRoot -PathType Container -ErrorAction SilentlyContinue)) {
        Write-BackupError -Message "Backup destination root does not exist: '$destRoot'." -Hint "Verify defaultDestination in your active profile configuration."
        return
    }
    $fullDestRoot = [System.IO.Path]::GetFullPath($destRoot).TrimEnd('\', '/')

    $candidatePath = $null
    if ($PSCmdlet.ParameterSetName -eq "ByName") {
        $trimmedName = Strip-SurroundingQuotes $Name
        if (-not (Test-SafeTargetName $trimmedName)) {
            Write-BackupError -Message "Rejected unsafe snapshot name '$Name'." -Hint "Snapshot names cannot contain path separators or traversal segments."
            return
        }
        $candidatePath = Join-Path $fullDestRoot $trimmedName
    } else {
        $cleanedPath = Strip-SurroundingQuotes $Path
        if ([string]::IsNullOrWhiteSpace($cleanedPath)) {
            Write-BackupError -Message "Snapshot path cannot be empty." -Hint "Provide a valid snapshot folder or .zip archive path."
            return
        }
        $candidatePath = if ([System.IO.Path]::IsPathRooted($cleanedPath)) { $cleanedPath } else { Join-Path (Get-Location).Path $cleanedPath }
    }

    $fullTarget = $null
    try {
        $fullTarget = [System.IO.Path]::GetFullPath($candidatePath).TrimEnd('\', '/')
    } catch {
        Write-BackupError -Message "Invalid snapshot path '$candidatePath': $($_.Exception.Message)" -Hint "Provide a valid filesystem path inside '$fullDestRoot'."
        return
    }

    if ($fullTarget.Equals($fullDestRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-BackupError -Message "Refused to delete the backup destination root '$fullDestRoot'." -Hint "Specify an individual snapshot folder or .zip file inside '$fullDestRoot'."
        return
    }
    if (-not (Test-PathIsWithinRoot -CandidatePath $fullTarget -RootPath $fullDestRoot)) {
        Write-BackupError -Message "Refused to delete '$fullTarget': path is outside backup destination root '$fullDestRoot'." -Hint "Safe snapshot deletion only permits removing snapshots stored directly under '$fullDestRoot'."
        return
    }
    $parentDir = (Split-Path -Path $fullTarget -Parent).TrimEnd('\', '/')
    if (-not $parentDir.Equals($fullDestRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-BackupError -Message "Refused to delete '$fullTarget': target must be a direct snapshot inside '$fullDestRoot'." -Hint "Specify a top-level snapshot folder or .zip file under '$fullDestRoot'."
        return
    }

    $leafName = Split-Path -Path $fullTarget -Leaf
    if ($leafName -inotmatch '^backup_\d{8}_\d{6}(_\d+)?(\.zip)?$') {
        Write-BackupError -Message "Refused to delete '$leafName': name does not match snapshot pattern 'backup_YYYYMMDD_HHMMSS[.zip]'." -Hint "Only Backup-CLI snapshot directories and .zip archives can be deleted with this command."
        return
    }

    if (-not (Test-Path -LiteralPath $fullTarget)) {
        Write-BackupError -Message "Snapshot not found: '$fullTarget'." -Hint "Verify the snapshot name or path and try again."
        return
    }
    if (Test-ContainsReparsePoint -RootPath $fullTarget) {
        Write-BackupError -Message "Refused to delete snapshot '$leafName': path is or contains a ReparsePoint (junction/symlink)." -Hint "Inspect and remove junctions/symlinks inside '$fullTarget' manually before deleting."
        Write-ActivityLog -Trigger $TriggerMode -Action "DELETE" -Status "ERROR" -Details "Profile=$profToUse | Snapshot=$leafName | Path=$fullTarget | Error=Contains ReparsePoint"
        return
    }

    if ($isDryRun) {
        Write-Host "[DRY-RUN] Would delete snapshot '$leafName' at '$fullTarget' (no files deleted)." -ForegroundColor Cyan
        return
    }

    if (-not $Force) {
        $confirm = Read-Host "Delete snapshot '$leafName' permanently? ([Y]es / [N]o)"
        if ($confirm -notmatch '^[Yy]') {
            Write-Host "Snapshot deletion cancelled." -ForegroundColor Yellow
            return
        }
    }

    try {
        Clear-FileAttributesSafe -TargetPath $fullTarget
        Remove-Item -LiteralPath $fullTarget -Recurse -Force -ErrorAction Stop
        Write-Host "  [OK] Deleted snapshot: $leafName" -ForegroundColor Green
        Write-ActivityLog -Trigger $TriggerMode -Action "DELETE" -Status "OK" -Details "Profile=$profToUse | Snapshot=$leafName | Path=$fullTarget"
    } catch {
        Write-BackupError -Message "Failed to delete snapshot '$leafName': $($_.Exception.Message)" -Hint "Close any application locking '$fullTarget' and verify permissions."
        Write-ActivityLog -Trigger $TriggerMode -Action "DELETE" -Status "ERROR" -Details "Profile=$profToUse | Snapshot=$leafName | Path=$fullTarget | Error=$($_.Exception.Message)"
    }
}

function Show-SnapshotDeleteInteractive {
    param(
        [string]$DestinationRoot,
        [string]$ProfileName = "default"
    )

    $snapshots = @(Get-BackupSnapshotDetails -DestinationRoot $DestinationRoot)
    if ($snapshots.Count -eq 0) {
        Clear-SafeConsole
        Write-Warning "No backup snapshots found in $DestinationRoot."
        Write-Host "`nPress any key to return to menu..."
        [void](Read-SafeKey)
        return
    }

    $snapLabels = @($snapshots | ForEach-Object { $_.DisplayText })
    $pick = Show-TuiMenu -Title "Select a Backup Snapshot to Delete" -Subtitle "Up/Down: Move | Enter: Select | Left/Esc/Q: Back" -SubmenuIndices @() -Options $snapLabels
    if ($pick -lt 0) { return }

    $chosenSnap = $snapshots[$pick]
    $infoLines = @(
        "Snapshot : $($chosenSnap.Name)",
        "Path     : $($chosenSnap.FullName)",
        "Size     : $($chosenSnap.SizeText) | Items: $($chosenSnap.ItemCount)",
        "Created  : $($chosenSnap.CreatedAt) | Host: $($chosenSnap.Hostname)"
    )
    $confirm = Show-TuiMenu -Title "Confirm Snapshot Deletion" -Subtitle "Up/Down: Move | Enter: Confirm | Left/Esc/Q: Cancel" -InfoLines $infoLines -SubmenuIndices @() -Options @("Confirm & Delete Permanently", "Cancel")
    if ($confirm -ne 0) { return }

    Clear-SafeConsole
    Remove-BackupSnapshot -Path $chosenSnap.FullName -Profile $ProfileName -Force -TriggerMode "Interactive"
    Write-Host "`nPress any key to return to menu..."
    [void](Read-SafeKey)
}

function Get-LoadedLastRestoreRecord {
    $lastRestorePath = Get-LastRestoreFilePath
    if (-not (Test-Path -LiteralPath $lastRestorePath)) {
        Write-BackupError -Message "No rollback metadata found at '$lastRestorePath'." -Hint "Rollback is only available after a restore operation creates .bak_* backups."
        return $null
    }
    try {
        $raw = Read-Utf8Text -Path $lastRestorePath
        if ([string]::IsNullOrWhiteSpace($raw)) {
            throw "last-restore.json is empty."
        }
        $parsed = $raw | ConvertFrom-Json
        if (-not $parsed -or -not $parsed.PSObject.Properties["entries"]) {
            throw "last-restore.json is missing entries."
        }
        $entries = @($parsed.entries | Where-Object { $null -ne $_ })
        if ($entries.Count -eq 0) {
            throw "No rollback target entries were recorded."
        }
        return $parsed
    } catch {
        Write-BackupError -Message "Invalid rollback metadata at '$lastRestorePath': $($_.Exception.Message)" -Hint "Restore .bak_* files manually if needed or perform a new restore."
        return $null
    }
}

function Get-RollbackPreviewLines {
    param($Record)

    $entries = @($Record.entries | Where-Object { $null -ne $_ })
    $restoredDisplay = Format-MetadataTimestamp -Value $Record.restoredAt -OutputFormat "yyyy-MM-dd HH:mm:ss"
    $lines = @(
        "Source Snapshot : $($Record.source)",
        "Restored At     : $restoredDisplay",
        "Scope           : Target files/directories only (packages are not rolled back)"
    )

    foreach ($e in $entries) {
        $tName = [string]$e.TargetName
        $origPath = [string]$e.OriginalPath
        $bakPath = [string]$e.BakPath
        if (-not (Test-ValidRollbackBakPath -OriginalPath $origPath -BakPath $bakPath)) {
            $lines += "[BLOCKED]       ${tName}: invalid or mismatched backup path in rollback metadata"
        } elseif (-not (Test-Path -LiteralPath $bakPath)) {
            $lines += "[WILL SKIP]     ${tName}: backup '$bakPath' not found"
        } elseif ((Test-ContainsReparsePoint -RootPath $bakPath) -or ((Test-Path -LiteralPath $origPath) -and (Test-ContainsReparsePoint -RootPath $origPath))) {
            $lines += "[BLOCKED]       ${tName}: path is or contains a ReparsePoint (junction/symlink)"
        } elseif (Test-Path -LiteralPath $origPath) {
            $lines += "[WILL ROLLBACK] ${tName}: '$bakPath' -> '$origPath' (current saved as .pre_rollback_*)"
        } else {
            $lines += "[WILL ROLLBACK] ${tName}: '$bakPath' -> '$origPath'"
        }
    }
    return $lines
}

function Undo-LastRestore {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [switch]$DryRun,
        [string]$Profile = "",
        [string]$TriggerMode = "CLI"
    )

    $isDryRun = [bool]$DryRun -or [bool]$WhatIfPreference
    $WhatIfPreference = $false

    $record = Get-LoadedLastRestoreRecord
    if (-not $record) { return }

    if ($isDryRun) {
        Write-Host "[DRY-RUN] Rollback Preview (no files will be modified):" -ForegroundColor Cyan
        $previewLines = @(Get-RollbackPreviewLines -Record $record)
        foreach ($pl in $previewLines) {
            $color = if ($pl -match '^\[BLOCKED') { "Red" } elseif ($pl -match '^\[WILL SKIP') { "DarkGray" } elseif ($pl -match '^\[WILL ROLLBACK') { "Yellow" } else { "Cyan" }
            Write-Host "  $pl" -ForegroundColor $color
        }
        return
    }

    $auditProfile = if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        $Profile.Trim()
    } elseif ($record.PSObject.Properties["profile"] -and -not [string]::IsNullOrWhiteSpace([string]$record.profile)) {
        [string]$record.profile
    } else {
        Get-ActiveProfileName
    }
    if ($auditProfile -ieq "default") { $auditProfile = "default" }

    $entries = @($record.entries | Where-Object { $null -ne $_ })
    $succeededCount = 0
    $skippedCount = 0
    $failedCount = 0
    $rolledBackItems = @()
    $failedItems = @()

    Write-Host "Rolling back last restore (Targets only; package installers are not rolled back)..." -ForegroundColor Cyan

    foreach ($e in $entries) {
        $tName = [string]$e.TargetName
        $origPath = [string]$e.OriginalPath
        $bakPath = [string]$e.BakPath

        if (-not (Test-SafeRestoreDestinationPath $origPath) -or -not (Test-SafeRestoreDestinationPath $bakPath)) {
            $failedCount++
            $failedItems += $tName
            Write-BackupError -Message "Blocked rollback for '$tName': unsafe path in rollback record." -Hint "Rollback paths must be rooted, non-root filesystem paths."
            continue
        }
        if (-not (Test-ValidRollbackBakPath -OriginalPath $origPath -BakPath $bakPath)) {
            $failedCount++
            $failedItems += $tName
            Write-BackupError -Message "Blocked rollback for '$tName': BakPath '$bakPath' does not match expected '<OriginalLeaf>.bak_<timestamp>' in the parent directory of '$origPath'." -Hint "Rollback only accepts matching .bak_* snapshots created alongside the original path."
            continue
        }
        if (-not (Test-Path -LiteralPath $bakPath)) {
            $skippedCount++
            Write-BackupWarning -Message "Skipped rollback for '$tName': backup path '$bakPath' no longer exists." -Hint "The .bak_* backup may have been moved or deleted."
            continue
        }
        if ((Test-ContainsReparsePoint -RootPath $bakPath) -or ((Test-Path -LiteralPath $origPath) -and (Test-ContainsReparsePoint -RootPath $origPath))) {
            $failedCount++
            $failedItems += $tName
            Write-BackupError -Message "Blocked rollback for '$tName': path is or contains a ReparsePoint (junction/symlink)." -Hint "Remove junctions/symlinks before rolling back '$origPath'."
            continue
        }

        $preRollback = $null
        $origIsDir = $false
        $origRemoved = $false
        try {
            $bakIsDir = Test-Path -LiteralPath $bakPath -PathType Container -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $origPath) {
                $preRollback = New-UniqueIndexedPath -BasePath "$origPath.pre_rollback_$(Get-Date -Format 'yyyyMMddHHmmss')"
                $origIsDir = Test-Path -LiteralPath $origPath -PathType Container -ErrorAction SilentlyContinue
                if ($origIsDir) {
                    Copy-Item -LiteralPath $origPath -Destination $preRollback -Recurse -Force -ErrorAction Stop
                    Clear-FileAttributesSafe -TargetPath $origPath
                    Remove-Item -LiteralPath $origPath -Recurse -Force -ErrorAction Stop
                    $origRemoved = $true
                } else {
                    Copy-Item -LiteralPath $origPath -Destination $preRollback -Force -ErrorAction Stop
                    Clear-FileAttributesSafe -TargetPath $origPath
                    if ($bakIsDir) {
                        Remove-Item -LiteralPath $origPath -Force -ErrorAction Stop
                        $origRemoved = $true
                    }
                }
            }

            if ($bakIsDir) {
                [System.IO.Directory]::CreateDirectory($origPath) | Out-Null
                $children = @(Get-ChildItem -LiteralPath $bakPath -Force -ErrorAction SilentlyContinue)
                foreach ($ch in $children) {
                    Copy-Item -LiteralPath $ch.FullName -Destination $origPath -Recurse -Force -ErrorAction Stop
                }
            } else {
                $parent = Split-Path -Path $origPath -Parent
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    [System.IO.Directory]::CreateDirectory($parent) | Out-Null
                }
                Copy-Item -LiteralPath $bakPath -Destination $origPath -Force -ErrorAction Stop
            }

            Clear-FileAttributesSafe -TargetPath $bakPath
            Remove-Item -LiteralPath $bakPath -Recurse -Force -ErrorAction SilentlyContinue

            Write-Host "  [Rolled Back] Target: $tName" -ForegroundColor Green
            $rolledBackItems += $tName
            $succeededCount++
        } catch {
            $origErr = $_.Exception.Message
            $recoveryNote = ""
            if ($origRemoved -and $preRollback -and (Test-Path -LiteralPath $preRollback)) {
                try {
                    if (Test-Path -LiteralPath $origPath) {
                        Clear-FileAttributesSafe -TargetPath $origPath
                        Remove-Item -LiteralPath $origPath -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    if ($origIsDir) {
                        [System.IO.Directory]::CreateDirectory($origPath) | Out-Null
                        $preChildren = @(Get-ChildItem -LiteralPath $preRollback -Force -ErrorAction SilentlyContinue)
                        foreach ($pc in $preChildren) {
                            Copy-Item -LiteralPath $pc.FullName -Destination $origPath -Recurse -Force -ErrorAction Stop
                        }
                    } else {
                        Copy-Item -LiteralPath $preRollback -Destination $origPath -Force -ErrorAction Stop
                    }
                    $recoveryNote = " Original path was recovered from '$preRollback'."
                } catch {
                    $recoveryNote = " Recovery from '$preRollback' also failed: $($_.Exception.Message)"
                }
            }
            $failedCount++
            $failedItems += $tName
            Write-BackupError -Message "Failed to roll back Target '$tName': $origErr$recoveryNote" -Hint "Close applications using '$origPath' and verify permissions."
        }
    }

    if ($failedCount -eq 0 -and $succeededCount -gt 0) {
        Remove-Item -LiteralPath (Get-LastRestoreFilePath) -Force -ErrorAction SilentlyContinue
    }

    Write-Host "`nSummary: $succeededCount succeeded, $skippedCount skipped, $failedCount failed" -ForegroundColor Cyan
    if ($failedCount -gt 0) {
        Write-Host "  Failed items: $($failedItems -join ', ')" -ForegroundColor Red
    }

    $logStatus = if ($failedCount -gt 0) { "ERROR" } elseif ($skippedCount -gt 0) { "WARN" } else { "OK" }
    $rolledText = if ($rolledBackItems.Count -gt 0) { $rolledBackItems -join "," } else { "None" }
    $details = "Profile=$auditProfile | Source=$($record.source) | RolledBack=$rolledText | Summary=$succeededCount succeeded, $skippedCount skipped, $failedCount failed"
    if ($failedItems.Count -gt 0) { $details += " | Failed=$($failedItems -join ',')" }
    Write-ActivityLog -Trigger $TriggerMode -Action "ROLLBACK" -Status $logStatus -Details $details
}

function Show-RollbackInteractive {
    param([string]$ProfileName = "")
    $record = Get-LoadedLastRestoreRecord
    if (-not $record) {
        Write-Host "`nPress any key to return to menu..."
        [void](Read-SafeKey)
        return
    }

    $previewLines = @(Get-RollbackPreviewLines -Record $record)
    $confirm = Show-TuiMenu -Title "Confirm Rollback Preview" -Subtitle "Up/Down: Move | Enter: Confirm | Left/Esc/Q: Cancel" -InfoLines $previewLines -SubmenuIndices @() -Options @("Confirm & Rollback Now", "Cancel")
    if ($confirm -ne 0) { return }

    Clear-SafeConsole
    Undo-LastRestore -Profile $ProfileName -TriggerMode "Interactive"
    Write-Host "`nPress any key to return to menu..."
    [void](Read-SafeKey)
}

function Show-ProfileMenuInteractive {
    param(
        [string]$CurrentProfile = "default",
        $CurrentConfig = $null
    )

    $activeProf = $CurrentProfile
    while ($true) {
        $allProfiles = @(Get-AllProfileNames)
        $infoLines = @(
            "Active Profile    : $activeProf",
            "Available Profiles: $($allProfiles -join ', ')"
        )
        $options = @(
            "Switch Active Profile",
            "Create New Profile",
            "Rename Profile",
            "Delete Profile",
            "Back to Main Menu"
        )
        $pick = Show-TuiMenu -Title "Switch Profile [$activeProf]" -InfoLines $infoLines -SubmenuIndices @(0, 2, 3) -Options $options
        if ($pick -eq -1 -or $pick -eq 4) { break }

        switch ($pick) {
            0 {
                $profIdx = Show-TuiMenu -Title "Select Active Profile" -Subtitle "Up/Down: Move | Enter: Activate | Left/Esc/Q: Back" -SubmenuIndices @() -Options $allProfiles
                if ($profIdx -ge 0) {
                    try {
                        $activeProf = Set-ActiveProfileName -ProfileName $allProfiles[$profIdx]
                        Write-ActivityLog -Trigger "Interactive" -Action "PROFILE" -Status "OK" -Details "Action=Switched | Profile=$activeProf"
                    } catch {
                        Clear-SafeConsole
                        Write-BackupError -Message $_.Exception.Message -Hint "Verify the profile configuration file exists."
                        Write-Host "`nPress any key to continue..."
                        [void](Read-SafeKey)
                    }
                }
            }
            1 {
                Clear-SafeConsole
                Write-Host "Create New Profile" -ForegroundColor Cyan
                $newName = Read-Host "Enter new profile name (leave blank to cancel)"
                if (-not [string]::IsNullOrWhiteSpace($newName)) {
                    try {
                        $createdName = New-BackupProfile -Name $newName -CloneFromConfig $CurrentConfig
                        $activeProf = Set-ActiveProfileName -ProfileName $createdName
                        Write-Host "Created and activated profile '$createdName'." -ForegroundColor Green
                    } catch {
                        $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Check the profile name and try again." }
                        Write-BackupError -Message $_.Exception.Message -Hint $hint
                    }
                    Write-Host "`nPress any key to continue..."
                    [void](Read-SafeKey)
                }
            }
            2 {
                $customProfs = @($allProfiles | Where-Object { $_ -ine "default" })
                if ($customProfs.Count -eq 0) {
                    Clear-SafeConsole
                    Write-BackupWarning -Message "No custom profiles available to rename." -Hint "The 'default' profile cannot be renamed. Create a new profile first."
                    Write-Host "`nPress any key to continue..."
                    [void](Read-SafeKey)
                } else {
                    $renIdx = Show-TuiMenu -Title "Select Profile to Rename" -Subtitle "Up/Down: Move | Enter: Select | Left/Esc/Q: Back" -SubmenuIndices @() -Options $customProfs
                    if ($renIdx -ge 0) {
                        Clear-SafeConsole
                        $oldName = $customProfs[$renIdx]
                        Write-Host "Renaming profile '$oldName'" -ForegroundColor Cyan
                        $newName = Read-Host "Enter new profile name (leave blank to cancel)"
                        if (-not [string]::IsNullOrWhiteSpace($newName)) {
                            try {
                                $renamedTo = Rename-BackupProfile -OldName $oldName -NewName $newName
                                if ($activeProf -ieq $oldName) { $activeProf = $renamedTo }
                                Write-Host "Renamed profile '$oldName' to '$renamedTo'." -ForegroundColor Green
                            } catch {
                                $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Choose a unique, valid profile name." }
                                Write-BackupError -Message $_.Exception.Message -Hint $hint
                            }
                            Write-Host "`nPress any key to continue..."
                            [void](Read-SafeKey)
                        }
                    }
                }
            }
            3 {
                $customProfs = @($allProfiles | Where-Object { $_ -ine "default" })
                if ($customProfs.Count -eq 0) {
                    Clear-SafeConsole
                    Write-BackupWarning -Message "No custom profiles available to delete." -Hint "The 'default' profile cannot be deleted."
                    Write-Host "`nPress any key to continue..."
                    [void](Read-SafeKey)
                } else {
                    $delIdx = Show-TuiMenu -Title "Select Profile to Delete" -Subtitle "Up/Down: Move | Enter: Select | Left/Esc/Q: Back" -SubmenuIndices @() -Options $customProfs
                    if ($delIdx -ge 0) {
                        $delTarget = $customProfs[$delIdx]
                        $delConfirm = Show-TuiMenu -Title "Confirm Profile Deletion" -InfoLines @("Profile: $delTarget") -SubmenuIndices @() -Options @("Confirm & Delete Profile", "Cancel")
                        if ($delConfirm -eq 0) {
                            try {
                                $switchedToDefault = Remove-BackupProfile -Name $delTarget
                                if ($switchedToDefault -or ($activeProf -ieq $delTarget)) { $activeProf = "default" }
                                Clear-SafeConsole
                                Write-Host "Deleted profile '$delTarget'." -ForegroundColor Green
                            } catch {
                                Clear-SafeConsole
                                $hint = if ($_.Exception.Data -and $_.Exception.Data.Contains("Hint")) { [string]$_.Exception.Data["Hint"] } else { "Verify profile state." }
                                Write-BackupError -Message $_.Exception.Message -Hint $hint
                            }
                            Write-Host "`nPress any key to continue..."
                            [void](Read-SafeKey)
                        }
                    }
                }
            }
        }
    }
    return $activeProf
}

function Get-LoadedBackupConfig {
    param(
        [switch]$Quick,
        [string]$TriggerMode = "CLI",
        [string]$ProfileName = "",
        [switch]$ExplicitProfile
    )

    $resolvedProfile = if ([string]::IsNullOrWhiteSpace($ProfileName)) { Get-ActiveProfileName } else { $ProfileName.Trim() }
    if (-not (Test-SafeProfileName $resolvedProfile)) {
        Write-BackupError -Message "Invalid profile name '$ProfileName'." -Hint "Profile names cannot contain path separators or traversal characters."
        return $null
    }
    if ($resolvedProfile -ieq "default") { $resolvedProfile = "default" }

    $cfgFile = Get-ProfileConfigPath -ProfileName $resolvedProfile
    if (-not (Test-Path -LiteralPath $cfgFile)) {
        if ($ExplicitProfile -and $resolvedProfile -ine "default") {
            Write-BackupError -Message "Profile '$resolvedProfile' was not found at '$cfgFile'." -Hint "Run 'backup-cli' -> 'Switch Profile' to create it, or omit -Profile."
            Write-ActivityLog -Trigger $TriggerMode -Action "CONFIG" -Status "ERROR" -Details "MissingProfile=$resolvedProfile | Path=$cfgFile"
            return $null
        }
        if ($Quick) {
            Write-BackupError -Message "Configuration file not found at '$cfgFile'." -Hint "Run 'backup-cli' interactively first to complete the Quick Start wizard."
            Write-ActivityLog -Trigger $TriggerMode -Action "CONFIG" -Status "ERROR" -Details "MissingConfig=$cfgFile"
            return $null
        }
        return (Start-QuickStartWizard -ProfileName $resolvedProfile)
    }

    $parsed = $null
    try {
        $rawCfg = Read-Utf8Text -Path $cfgFile
        if ([string]::IsNullOrWhiteSpace($rawCfg)) {
            throw "Configuration file is empty."
        }
        $parsed = $rawCfg | ConvertFrom-Json
        if ($null -eq $parsed -or ($parsed -is [System.Array]) -or ($parsed -is [string]) -or ($parsed -is [ValueType])) {
            throw "Configuration root must be a JSON object."
        }
    } catch {
        Write-BackupError -Message "Corrupted or invalid configuration file at '$cfgFile': $($_.Exception.Message)" -Hint "Fix the JSON syntax in '$cfgFile', or delete it and run 'backup-cli' to rebuild via Quick Start."
        Write-ActivityLog -Trigger $TriggerMode -Action "CONFIG" -Status "ERROR" -Details "CorruptedConfig=$cfgFile | Error=$($_.Exception.Message)"
        if ($Quick) {
            return $null
        }
        Write-Host "  Run Quick Start wizard to rebuild configuration?" -ForegroundColor Yellow
        $rebuild = Read-Host "Rebuild configuration? ([Y]es / [N]o)"
        if ($rebuild -match '^[Yy]') {
            try {
                Copy-Item -LiteralPath $cfgFile -Destination "$cfgFile.bak_$(Get-Date -Format 'yyyyMMddHHmmss')" -Force -ErrorAction SilentlyContinue
            } catch {}
            return (Start-QuickStartWizard -ProfileName $resolvedProfile)
        }
        return $null
    }

    if (-not $parsed.PSObject.Properties["initialized"] -or -not $parsed.initialized) {
        if ($Quick) {
            Write-BackupError -Message "Backup-CLI configuration at '$cfgFile' is not initialized." -Hint "Run 'backup-cli' interactively to finish Quick Start setup."
            Write-ActivityLog -Trigger $TriggerMode -Action "CONFIG" -Status "ERROR" -Details "UninitializedConfig=$cfgFile"
            return $null
        }
        return (Start-QuickStartWizard -ProfileName $resolvedProfile)
    }

    return (Ensure-ConfigDefaults $parsed)
}

function Start-BackupCli {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [switch]$Quick,
        [switch]$DryRun,
        [switch]$Scheduled,
        [string]$Profile = ""
    )

    $isDryRun = [bool]$DryRun -or [bool]$WhatIfPreference
    $WhatIfPreference = $false
    $triggerMode = if ($Scheduled) { "Scheduled" } elseif ($Quick) { "Quick" } elseif ($isDryRun) { "DryRun" } else { "Interactive" }

    $explicitProfile = -not [string]::IsNullOrWhiteSpace($Profile)
    $activeProfile = if ($explicitProfile) { $Profile.Trim() } else { Get-ActiveProfileName }
    if ($activeProfile -ieq "default") { $activeProfile = "default" }

    $config = Get-LoadedBackupConfig -Quick:($Quick -or $isDryRun) -TriggerMode $triggerMode -ProfileName $activeProfile -ExplicitProfile:$explicitProfile
    if (-not $config) {
        return
    }

    if ($Quick -or $isDryRun) {
        Invoke-BackupExecution -Config $config -DryRun:$isDryRun -TriggerMode $triggerMode -ProfileName $activeProfile
        return
    }

    while ($true) {
        $targetCount = if ($config.targets) { @($config.targets.PSObject.Properties | Where-Object { $_.Value.enabled }).Count } else { 0 }
        $exporterCount = if ($config.exporters) { @($config.exporters.PSObject.Properties | Where-Object { $_.Value }).Count } else { 0 }
        $enabledCount = $targetCount + $exporterCount
        $retLabel = if ([int]$config.maxBackups -gt 0) { "Keep $($config.maxBackups)" } else { "Unlimited" }
        $zipLabel = if ($config.compressZip) { "ON" } else { "OFF" }
        $schedStatus = Get-BackupScheduleStatus

        $menuOptions = @(
            "Start Backup Now ($enabledCount items enabled)",
            "Select Items to Backup (Detected Tools & Exporters)",
            "Add Custom Target",
            "Change Backup Destination [$($config.defaultDestination)]",
            "Set Retention Limit (Max Backups: $retLabel)",
            "Toggle Zip Compression [$zipLabel]",
            "Configure Auto-Backup Schedule [$($schedStatus.Summary)]",
            "Restore from Existing Backup",
            "Delete Backup Snapshot",
            "Undo Last Restore",
            "Switch Profile [$activeProfile]",
            "View Activity Log",
            "Re-scan Installed Tools",
            "Exit"
        )

        $choice = Show-TuiMenu -Title "Backup-CLI - Terminal Environment Manager [$activeProfile]" -SubmenuIndices @(1, 6, 7, 8, 10, 11) -Options $menuOptions
        if ($choice -eq -1 -or $choice -eq ($menuOptions.Count - 1)) {
            Clear-SafeConsole
            break
        }

        switch ($choice) {
            0 {
                $previewLines = @(Get-BackupPreviewLines -Config $config)
                $confirm = Show-TuiMenu -Title "Backup & Retention Preview" -Subtitle "Up/Down: Move | Enter: Confirm | Left/Esc/Q: Cancel" -InfoLines $previewLines -SubmenuIndices @() -Options @("Proceed with Backup", "Cancel")
                if ($confirm -eq 0) {
                    Invoke-BackupExecution -Config $config -TriggerMode "Interactive" -ProfileName $activeProfile
                    Write-Host "`nPress any key to return to menu..."
                    [void](Read-SafeKey)
                }
            }
            1 {
                $items = @()
                if ($config.targets) {
                    foreach ($p in $config.targets.PSObject.Properties) {
                        $items += [PSCustomObject]@{ Name = $p.Name; Kind = "Target"; Enabled = [bool]$p.Value.enabled }
                    }
                }
                if ($config.exporters) {
                    foreach ($p in $config.exporters.PSObject.Properties) {
                        $items += [PSCustomObject]@{ Name = $p.Name; Kind = "Exporter"; Enabled = [bool]$p.Value }
                    }
                }
                $updated = Show-TuiMultiSelect -Title "Select Items to Backup" -Items $items
                if ($null -ne $updated) {
                    foreach ($u in $updated) {
                        if ($u.Kind -eq "Target") { $config.targets.($u.Name).enabled = $u.Enabled }
                        else { $config.exporters.($u.Name) = $u.Enabled }
                    }
                    Save-BackupConfig -Config $config -ProfileName $activeProfile
                }
            }
            2 {
                Add-CustomTargetInteractive -Config $config -ProfileName $activeProfile
            }
            3 {
                Clear-SafeConsole
                Write-Host "Current destination: $($config.defaultDestination)" -ForegroundColor Cyan
                $newPath = Read-Host "Enter new backup destination path (leave blank to cancel)"
                if (-not [string]::IsNullOrWhiteSpace($newPath)) {
                    $config.defaultDestination = Strip-SurroundingQuotes $newPath
                    Save-BackupConfig -Config $config -ProfileName $activeProfile
                    Write-Host "Updated destination to: $($config.defaultDestination)" -ForegroundColor Green
                    Start-Sleep -Seconds 1
                }
            }
            4 {
                Set-RetentionLimitInteractive -Config $config -ProfileName $activeProfile
            }
            5 {
                $config.compressZip = -not [bool]$config.compressZip
                Save-BackupConfig -Config $config -ProfileName $activeProfile
            }
            6 {
                Show-ScheduleMenuInteractive
            }
            7 {
                $destRoot = Resolve-ConfigPath $config.defaultDestination
                Invoke-SelectiveRestoreInteractive -DestinationRoot $destRoot -ProfileName $activeProfile
            }
            8 {
                $destRoot = Resolve-ConfigPath $config.defaultDestination
                Show-SnapshotDeleteInteractive -DestinationRoot $destRoot -ProfileName $activeProfile
            }
            9 {
                Show-RollbackInteractive -ProfileName $activeProfile
            }
            10 {
                $activeProfile = Show-ProfileMenuInteractive -CurrentProfile $activeProfile -CurrentConfig $config
                $reloaded = Get-LoadedBackupConfig -Quick -ProfileName $activeProfile -TriggerMode "Interactive"
                if ($reloaded) { $config = $reloaded }
            }
            11 {
                Show-ActivityLogInteractive
            }
            12 {
                Clear-SafeConsole
                Write-Host "Re-scanning installed terminal tools..." -ForegroundColor Yellow
                $config = Scan-InstalledEnvironment -DefaultDestination $config.defaultDestination -ExistingConfig $config
                Save-BackupConfig -Config $config -ProfileName $activeProfile
                Write-Host "Scan complete. Press any key to continue..." -ForegroundColor Green
                [void](Read-SafeKey)
            }
        }
    }
}

Set-Alias -Name backup-cli -Value Start-BackupCli
Set-Alias -Name restore-cli -Value Restore-BackupCli
Set-Alias -Name get-backup-log -Value Get-BackupCliLog
Set-Alias -Name remove-backup -Value Remove-BackupSnapshot
Set-Alias -Name undo-restore -Value Undo-LastRestore

Export-ModuleMember -Function Start-BackupCli, Restore-BackupCli, Get-BackupCliLog, Remove-BackupSnapshot, Undo-LastRestore -Alias backup-cli, restore-cli, get-backup-log, remove-backup, undo-restore
