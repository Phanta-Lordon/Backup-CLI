Describe "Backup-CLI Test Suite" {
    BeforeAll {
        $script:TestsDir = $PSScriptRoot
        if (-not $script:TestsDir) {
            $callFile = (Get-PSCallStack | Where-Object { $_.ScriptName -like "*BackupCLI.Tests.ps1" } | Select-Object -First 1).ScriptName
            if ($callFile) { $script:TestsDir = Split-Path -Path $callFile -Parent }
        }
        $script:RepoRoot = Split-Path -Path $script:TestsDir -Parent
        $script:ScratchRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("BackupCLI_Pester_" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:ScratchRoot | Out-Null

        $script:ModStage = Join-Path $script:ScratchRoot "mod_stage"
        New-Item -ItemType Directory -Force -Path $script:ModStage | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $script:ModStage -Force
        $script:Module = Import-Module (Join-Path $script:ModStage "BackupCLI.psm1") -Force -PassThru

        $pesterMod = Get-Module -Name Pester
        $script:IsPesterV3 = ($pesterMod -and $pesterMod.Version.Major -lt 4)

        function Assert-Equal {
            param($Actual, $Expected)
            if ($script:IsPesterV3) {
                $Actual | Should Be $Expected
            } else {
                $Actual | Should -Be $Expected
            }
        }

        function Assert-Match {
            param([string]$Actual, [string]$Pattern)
            if ($script:IsPesterV3) {
                $Actual | Should Match $Pattern
            } else {
                $Actual | Should -Match $Pattern
            }
        }

        function Assert-True {
            param([bool]$Condition)
            if ($script:IsPesterV3) {
                $Condition | Should Be $true
            } else {
                $Condition | Should -Be $true
            }
        }

        $script:CurrentShellExe = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
    }

    AfterAll {
        if ($script:ScratchRoot -and (Test-Path -LiteralPath $script:ScratchRoot)) {
            Remove-Item -LiteralPath $script:ScratchRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "Auto-Discovery, Path Resolution & Config Upgrade" {
        It "Exports standard Verb-Noun functions and short aliases with zero import warnings" {
            $exportedFuncs = @($script:Module.ExportedFunctions.Keys)
            $exportedAliases = @($script:Module.ExportedAliases.Keys)
            Assert-Equal $exportedFuncs.Count 3
            Assert-True ($exportedFuncs -contains "Start-BackupCli")
            Assert-True ($exportedFuncs -contains "Restore-BackupCli")
            Assert-True ($exportedFuncs -contains "Get-BackupCliLog")
            Assert-Equal $exportedAliases.Count 3
            Assert-True ($exportedAliases -contains "backup-cli")
            Assert-True ($exportedAliases -contains "restore-cli")
            Assert-True ($exportedAliases -contains "get-backup-log")

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:CurrentShellExe
            $psi.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -Command `"Import-Module '$($script:ModStage)\BackupCLI.psm1' -Force`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $out = $proc.StandardOutput.ReadToEnd()
            $err = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            Assert-Equal $proc.ExitCode 0
            Assert-True ([string]::IsNullOrWhiteSpace($out))
            Assert-True ([string]::IsNullOrWhiteSpace($err))
        }

        It "Resolves tilde paths, strips quotes, trims slashes, and resolves PROFILE fallback" {
            $res = & $script:Module {
                [PSCustomObject]@{
                    Tilde   = Resolve-ConfigPath '"~/my folder/"'
                    Blank   = Resolve-ConfigPath "   "
                    Profile = Resolve-ConfigPath '$PROFILE'
                }
            }
            Assert-Equal $res.Tilde (Join-Path $HOME "my folder")
            Assert-Equal $res.Blank $null
            Assert-True (-not [string]::IsNullOrWhiteSpace($res.Profile))
        }

        It "Sets safe defaults on scan and preserves custom targets on re-scan" {
            $res = & $script:Module {
                param($scratch)
                $scanned = Scan-InstalledEnvironment -DefaultDestination (Join-Path $scratch "scan_dest")
                $userEnvDefault = [bool]$scanned.exporters.UserEnvVars
                $maxDefault = [int]$scanned.maxBackups
                $zipDefault = [bool]$scanned.compressZip

                $scanned.targets | Add-Member -NotePropertyName "CustomApp" -NotePropertyValue ([PSCustomObject]@{
                    enabled = $false
                    type    = "File"
                    source  = "~/custom_app.conf"
                }) -Force
                $rescanned = Scan-InstalledEnvironment -DefaultDestination $scanned.defaultDestination -ExistingConfig $scanned

                [PSCustomObject]@{
                    UserEnvDefault   = $userEnvDefault
                    MaxDefault       = $maxDefault
                    ZipDefault       = $zipDefault
                    HasCustom        = ($null -ne $rescanned.targets.CustomApp)
                    CustomStillFalse = ($rescanned.targets.CustomApp.enabled -eq $false)
                }
            } $script:ScratchRoot

            Assert-Equal $res.UserEnvDefault $false
            Assert-Equal $res.MaxDefault 5
            Assert-Equal $res.ZipDefault $false
            Assert-True $res.HasCustom
            Assert-True $res.CustomStillFalse
        }

        It "Upgrades legacy config objects missing maxBackups and compressZip" {
            $upgraded = & $script:Module {
                $legacy = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = "~/Documents/Backup-CLI"
                }
                Ensure-ConfigDefaults $legacy
            }
            Assert-Equal $upgraded.maxBackups 5
            Assert-Equal $upgraded.compressZip $false
            Assert-True ($null -ne $upgraded.targets)
            Assert-True ($null -ne $upgraded.exporters)
        }
    }

    Context "Backup Execution, Zip Packaging, Retention & Exporters" {
        It "Creates zip archive with hidden dotfiles, prunes old snapshots, and supports unlimited retention" {
            $res = & $script:Module {
                param($scratch)
                $simEnv = Join-Path $scratch "sim_zip"
                $dest = Join-Path $scratch "dest_zip"
                New-Item -ItemType Directory -Force -Path $simEnv | Out-Null
                New-Item -ItemType Directory -Force -Path $dest | Out-Null

                $fileSrc = Join-Path $simEnv "utf8.txt"
                $dirSrc = Join-Path $simEnv "app_dir"
                New-Item -ItemType Directory -Force -Path $dirSrc | Out-Null
                [System.IO.File]::WriteAllText($fileSrc, "content-v1", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText((Join-Path $dirSrc "app.toml"), "key='val'", (New-Object System.Text.UTF8Encoding($false)))
                $dotFile = Join-Path $dirSrc ".hidden_rc"
                [System.IO.File]::WriteAllText($dotFile, "secret=1", (New-Object System.Text.UTF8Encoding($false)))
                Set-ItemProperty -LiteralPath $dotFile -Name Attributes -Value ([System.IO.FileAttributes]::Hidden)

                # Seed older folder and zip snapshots to verify mixed retention cleanup
                New-Item -ItemType Directory -Force -Path (Join-Path $dest "backup_20260101_000001") | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $dest "backup_20260102_000001.zip"), "oldzip", (New-Object System.Text.UTF8Encoding($false)))

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 2
                    compressZip        = $true
                    targets            = [PSCustomObject]@{
                        Utf8File = [PSCustomObject]@{ enabled = $true; type = "File"; source = $fileSrc }
                        AppDir   = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $dirSrc }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet            = $false
                        Pip               = $false
                        PowerShellModules = $false
                        Fonts             = $false
                        UserEnvVars       = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg

                $afterRet = @(Get-BackupSnapshots -DestinationRoot $dest)
                $oldDirStillExists = Test-Path -LiteralPath (Join-Path $dest "backup_20260101_000001")
                $uncompressedLeft = @(Get-ChildItem -LiteralPath $dest -Directory -Filter "backup_20261*")

                # Verify hidden dotfile inside .zip restores accurately
                Remove-Item -LiteralPath $dotFile -Force
                restore-cli -BackupFolder $afterRet[0].FullName
                $hiddenRestored = Test-Path -LiteralPath $dotFile

                # Test unlimited retention (0)
                $cfg.maxBackups = 0
                Start-Sleep -Seconds 1
                Invoke-BackupExecution -Config $cfg
                $afterUnlimited = @(Get-BackupSnapshots -DestinationRoot $dest)

                [PSCustomObject]@{
                    CountAfterRet     = $afterRet.Count
                    OldDirRemoved     = (-not $oldDirStillExists)
                    NewestIsZip       = $afterRet[0].IsZip
                    StagingRemoved    = ($uncompressedLeft.Count -eq 0)
                    HiddenRestored    = $hiddenRestored
                    CountUnlimited    = $afterUnlimited.Count
                }
            } $script:ScratchRoot

            Assert-Equal $res.CountAfterRet 2
            Assert-True $res.OldDirRemoved
            Assert-True $res.NewestIsZip
            Assert-True $res.StagingRemoved
            Assert-True $res.HiddenRestored
            Assert-Equal $res.CountUnlimited 3
        }

        It "Exports and restores Fonts (with mocked HKCU registry), empty PSModules, and UserEnvVars HOME replacement" {
            $res = & $script:Module {
                param($scratch)
                $origLocalAppData = $env:LOCALAPPDATA
                $fakeLocal = Join-Path $scratch "fake_local"
                $fakeFonts = Join-Path $fakeLocal "Microsoft\Windows\Fonts"
                New-Item -ItemType Directory -Force -Path $fakeFonts | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $fakeFonts "HackNerd.ttf"), "TTF", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText((Join-Path $fakeFonts "FiraCode.otf"), "OTF", (New-Object System.Text.UTF8Encoding($false)))
                $env:LOCALAPPDATA = $fakeLocal

                $dest = Join-Path $scratch "dest_exporters"
                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{}
                    exporters          = [PSCustomObject]@{
                        WinGet            = $false
                        Pip               = $false
                        PowerShellModules = $true
                        Fonts             = $true
                        UserEnvVars       = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg
                $snap = @(Get-BackupSnapshots -DestinationRoot $dest)[0]

                # Force empty module list [] to verify PS 5.1/7 empty array safety
                Write-Utf8Text -Path (Join-Path $snap.FullName "exports\powershell_modules.json") -Content "[]"
                Get-ChildItem -LiteralPath $fakeFonts -File | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force }

                $regCalls = New-Object "System.Collections.Generic.List[string]"
                function New-Item {
                    [CmdletBinding()]
                    param($Path, $ItemType, [switch]$Force)
                    if ($Path -like "HKCU:*") { return }
                    Microsoft.PowerShell.Management\New-Item @PSBoundParameters
                }
                function New-ItemProperty {
                    [CmdletBinding()]
                    param($Path, $Name, $Value, $PropertyType, [switch]$Force)
                    $regCalls.Add("$Name|$Value")
                }

                restore-cli -BackupFolder $snap.FullName
                $env:LOCALAPPDATA = $origLocalAppData

                # Verify case-insensitive cross-machine HOME replacement logic
                $oldHome = "C:\Users\OldMachineUser"
                $sampleVal = "c:\users\oldmachineuser\bin;D:\Tools"
                $replaced = [regex]::Replace($sampleVal, [regex]::Escape($oldHome), { param($m) $HOME }, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

                [PSCustomObject]@{
                    TtfRestored  = (Test-Path -LiteralPath (Join-Path $fakeFonts "HackNerd.ttf"))
                    OtfRestored  = (Test-Path -LiteralPath (Join-Path $fakeFonts "FiraCode.otf"))
                    HasTTF       = ($regCalls -contains "HackNerd (TrueType)|$fakeFonts\HackNerd.ttf")
                    HasOTF       = ($regCalls -contains "FiraCode (OpenType)|$fakeFonts\FiraCode.otf")
                    HomeReplaced = ($replaced -eq "$HOME\bin;D:\Tools")
                }
            } $script:ScratchRoot

            Assert-True $res.TtfRestored
            Assert-True $res.OtfRestored
            Assert-True $res.HasTTF
            Assert-True $res.HasOTF
            Assert-True $res.HomeReplaced
        }
    }

    Context "Snapshot Metadata Inspector & Selective Restore (-Only)" {
        It "Inspects folder and zip snapshot metadata in memory without disk extraction" {
            $res = & $script:Module {
                param($scratch)
                $simEnv = Join-Path $scratch "sim_inspect"
                $dest = Join-Path $scratch "dest_inspect"
                New-Item -ItemType Directory -Force -Path $simEnv | Out-Null

                $alpha = Join-Path $simEnv "alpha.txt"
                $beta = Join-Path $simEnv "beta.txt"
                [System.IO.File]::WriteAllText($alpha, ("A" * 2048), (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($beta, ("B" * 2048), (New-Object System.Text.UTF8Encoding($false)))

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 5
                    compressZip        = $true
                    targets            = [PSCustomObject]@{
                        Alpha = [PSCustomObject]@{ enabled = $true; type = "File"; source = $alpha }
                        Beta  = [PSCustomObject]@{ enabled = $true; type = "File"; source = $beta }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg
                $cfgFolder = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = $cfg.targets
                    exporters          = $cfg.exporters
                }
                Start-Sleep -Seconds 1
                Invoke-BackupExecution -Config $cfgFolder

                $beforeTemp = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter "BackupCLI_Restore_*" -ErrorAction SilentlyContinue).Count
                $details = @(Get-BackupSnapshotDetails -DestinationRoot $dest)
                $afterTemp = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter "BackupCLI_Restore_*" -ErrorAction SilentlyContinue).Count

                # Mutate files and run selective restore (-Only Alpha) from the .zip snapshot
                $zipDetail = $details | Where-Object { $_.IsZip } | Select-Object -First 1
                $dirDetail = $details | Where-Object { -not $_.IsZip } | Select-Object -First 1
                [System.IO.File]::WriteAllText($alpha, "dirty-a", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($beta, "dirty-b", (New-Object System.Text.UTF8Encoding($false)))
                restore-cli -BackupFolder $zipDetail.FullName -Only Alpha
                $afterRestoreTemp = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter "BackupCLI_Restore_*" -ErrorAction SilentlyContinue).Count

                [PSCustomObject]@{
                    DetailCount       = $details.Count
                    ZipHasManifest    = $zipDetail.HasManifest
                    DirHasManifest    = $dirDetail.HasManifest
                    DirSizePositive   = ($dirDetail.SizeBytes -ge 4096)
                    ItemCount         = $zipDetail.ItemCount
                    DisplayText       = $zipDetail.DisplayText
                    NoTempOnInspect   = ($beforeTemp -eq $afterTemp)
                    TempCleaned       = ($afterRestoreTemp -eq $beforeTemp)
                    AlphaRestored     = ((Read-Utf8Text $alpha) -eq ("A" * 2048))
                    BetaUntouched     = ((Read-Utf8Text $beta) -eq "dirty-b")
                    BakCount          = @(Get-ChildItem -LiteralPath $simEnv -Filter "alpha.txt.bak_*").Count
                }
            } $script:ScratchRoot

            Assert-Equal $res.DetailCount 2
            Assert-True $res.ZipHasManifest
            Assert-True $res.DirHasManifest
            Assert-True $res.DirSizePositive
            Assert-Equal $res.ItemCount 2
            Assert-Match $res.DisplayText "KB|MB"
            Assert-Match $res.DisplayText "2 item\(s\)"
            Assert-Match $res.DisplayText "Host:"
            Assert-True $res.NoTempOnInspect
            Assert-True $res.TempCleaned
            Assert-True $res.AlphaRestored
            Assert-True $res.BetaUntouched
            Assert-Equal $res.BakCount 1
        }
    }

    Context "Scheduled Auto-Backup (Mocked ScheduledTasks)" {
        It "Registers Daily and Weekly hidden tasks without admin and unregisters cleanly" {
            $res = & $script:Module {
                $script:mockTask = $null
                $script:removed = $false

                function New-ScheduledTaskAction {
                    param([string]$Execute, [string]$Argument)
                    [PSCustomObject]@{ Execute = $Execute; Argument = $Argument }
                }
                function New-ScheduledTaskTrigger {
                    param([switch]$Daily, [switch]$Weekly, [string]$DaysOfWeek, [string]$At)
                    if ($Daily) {
                        return [PSCustomObject]@{
                            StartBoundary = "2026-12-15T${At}:00"
                            CimClass      = [PSCustomObject]@{ CimClassName = "MSFT_TaskDailyTrigger" }
                        }
                    }
                    $dayMap = @{ Sunday = 1; Monday = 2; Tuesday = 4; Wednesday = 8; Thursday = 16; Friday = 32; Saturday = 64 }
                    return [PSCustomObject]@{
                        StartBoundary = "2026-12-15T${At}:00"
                        DaysOfWeek    = $dayMap[$DaysOfWeek]
                        CimClass      = [PSCustomObject]@{ CimClassName = "MSFT_TaskWeeklyTrigger" }
                    }
                }
                function New-ScheduledTaskSettingsSet {
                    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable)
                    [PSCustomObject]@{ StartWhenAvailable = [bool]$StartWhenAvailable }
                }
                function New-ScheduledTaskPrincipal {
                    param([string]$UserId, [string]$LogonType, [string]$RunLevel)
                    [PSCustomObject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel }
                }
                function Register-ScheduledTask {
                    param([string]$TaskName, $Action, $Trigger, $Settings, $Principal, [string]$Description, [switch]$Force)
                    $script:mockTask = [PSCustomObject]@{
                        TaskName  = $TaskName
                        State     = "Ready"
                        Action    = $Action
                        Triggers  = @($Trigger)
                        Principal = $Principal
                    }
                }
                function Get-ScheduledTask {
                    param([string]$TaskName)
                    return $script:mockTask
                }
                function Get-ScheduledTaskInfo {
                    param([string]$TaskName)
                    [PSCustomObject]@{
                        NextRunTime = [datetime]::new(2026, 12, 16, 8, 30, 0)
                        LastRunTime = [datetime]::MinValue
                    }
                }
                function Unregister-ScheduledTask {
                    param([string]$TaskName, [bool]$Confirm)
                    $script:mockTask = $null
                    $script:removed = $true
                }

                Register-BackupScheduledTask -Frequency "Daily" -Time "08:30"
                $dailyStatus = Get-BackupScheduleStatus
                $taskArgs = $script:mockTask.Action.Argument
                $taskPrincipal = $script:mockTask.Principal

                Register-BackupScheduledTask -Frequency "Weekly" -DayOfWeek "Wednesday" -Time "21:15"
                $weeklyStatus = Get-BackupScheduleStatus

                $unregResult = Unregister-BackupScheduledTask
                $afterRemoveStatus = Get-BackupScheduleStatus

                [PSCustomObject]@{
                    DailySummary  = $dailyStatus.Summary
                    WeeklySummary = $weeklyStatus.Summary
                    HasHiddenFlag = ($taskArgs -match "-WindowStyle Hidden" -and $taskArgs -match "(Start-BackupCli|backup-cli) -Quick")
                    IsLimitedUser = ($taskPrincipal.LogonType -eq "Interactive" -and $taskPrincipal.RunLevel -eq "Limited")
                    RemovedOk     = ($unregResult -and $script:removed)
                    AfterSummary  = $afterRemoveStatus.Summary
                }
            }

            Assert-Equal $res.DailySummary "Daily 08:30"
            Assert-Equal $res.WeeklySummary "Weekly (Wed) 21:15"
            Assert-True $res.HasHiddenFlag
            Assert-True $res.IsLimitedUser
            Assert-True $res.RemovedOk
            Assert-Equal $res.AfterSummary "OFF"
        }
    }

    Context "install.ps1 & Interactive TUI Flow" {
        It "Installs module into isolated PROFILE idempotently" {
            $installStage = Join-Path $script:ScratchRoot "install_stage"
            New-Item -ItemType Directory -Force -Path $installStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $installStage -Force
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "install.ps1") -Destination $installStage -Force
            $fakeProfile = Join-Path $script:ScratchRoot "FakeDocs\PowerShell\profile.ps1"

            $out1 = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "`$PROFILE = '$fakeProfile'; & '$installStage\install.ps1'"
            $out2 = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "`$PROFILE = '$fakeProfile'; & '$installStage\install.ps1'"

            Assert-True (Test-Path -LiteralPath $fakeProfile)
            $profileText = [System.IO.File]::ReadAllText($fakeProfile, [System.Text.Encoding]::UTF8)
            Assert-Match $profileText "BackupCLI\.psm1.*-DisableNameChecking"
            Assert-Match ($out1 -join "`n") "Run 'backup-cli' to get started\."
            Assert-Match ($out2 -join "`n") "already registered"
        }

        It "Navigates TUI selective restore preview and restores only selected item" {
            $tuiStage = Join-Path $script:ScratchRoot "tui_stage"
            New-Item -ItemType Directory -Force -Path $tuiStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $tuiStage -Force

            $simDir = Join-Path $script:ScratchRoot "tui_targets"
            $snapRoot = Join-Path $script:ScratchRoot "tui_snaps"
            New-Item -ItemType Directory -Force -Path $simDir | Out-Null
            $f1 = Join-Path $simDir "one.txt"
            $f2 = Join-Path $simDir "two.txt"
            [System.IO.File]::WriteAllText($f1, "one-clean", (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText($f2, "two-clean", (New-Object System.Text.UTF8Encoding($false)))

            $seedCfg = [PSCustomObject]@{
                initialized        = $true
                defaultDestination = $snapRoot
                maxBackups         = 5
                compressZip        = $true
                targets            = [PSCustomObject]@{
                    One = [PSCustomObject]@{ enabled = $true; type = "File"; source = $f1 }
                    Two = [PSCustomObject]@{ enabled = $true; type = "File"; source = $f2 }
                }
                exporters          = [PSCustomObject]@{
                    WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                }
            }
            [System.IO.File]::WriteAllText((Join-Path $tuiStage "backup.config.json"), (ConvertTo-Json -InputObject $seedCfg -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

            # Create backup via -Quick, dirty both files, then restore ONLY One via TUI
            & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$tuiStage\BackupCLI.psm1' -Force; backup-cli -Quick" | Out-Null
            [System.IO.File]::WriteAllText($f1, "one-dirty", (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText($f2, "two-dirty", (New-Object System.Text.UTF8Encoding($false)))

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:CurrentShellExe
            $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"Import-Module '$tuiStage\BackupCLI.psm1' -Force; backup-cli`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $proc.StandardInput.Write("ddddddd`r`rd `r`r q")
            $proc.StandardInput.Close()
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()

            Assert-Equal $proc.ExitCode 0
            Assert-True ([string]::IsNullOrWhiteSpace($stderr))
            Assert-Match $stdout "Preview & Select Items to Restore"
            Assert-Match $stdout "Confirm Restore Preview"
            Assert-Match $stdout "WILL OVERWRITE"
            Assert-Match $stdout "2 item\(s\)"
            Assert-Equal ([System.IO.File]::ReadAllText($f1)) "one-clean"
            Assert-Equal ([System.IO.File]::ReadAllText($f2)) "two-dirty"
        }

        It "Restricts RightArrow to submenus and supports Left/Enter/Esc/Space controls" {
            $res = & $script:Module {
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }
                function Clear-SafeConsole {}
                function Set-SafeCursorVisible { param([bool]$Visible) }

                $script:keyQueue = New-Object "System.Collections.Generic.Queue[System.ConsoleKeyInfo]"
                function Read-SafeKey {
                    return $script:keyQueue.Dequeue()
                }
                function Push-Keys {
                    param([System.ConsoleKey[]]$Keys)
                    $script:keyQueue.Clear()
                    foreach ($k in $Keys) {
                        $script:keyQueue.Enqueue((New-Object System.ConsoleKeyInfo([char]0, $k, $false, $false, $false)))
                    }
                }

                # Show-TuiMenu: RightArrow on index 0 (NOT in SubmenuIndices @(1)) is ignored;
                # DownArrow + RightArrow on index 1 (IN SubmenuIndices @(1)) opens index 1.
                Push-Keys @([System.ConsoleKey]::RightArrow, [System.ConsoleKey]::DownArrow, [System.ConsoleKey]::RightArrow)
                $menuRightSubmenu = Show-TuiMenu -Title "Test Menu" -SubmenuIndices @(1) -Options @("DirectAction", "SubmenuItem", "Third")
                $menuLog = $script:hostLog -join "`n"

                # Show-TuiMenu: Enter works on direct-action index 0 even when SubmenuIndices is empty
                Push-Keys @([System.ConsoleKey]::Enter)
                $menuEnterDirect = Show-TuiMenu -Title "Test Menu" -SubmenuIndices @() -Options @("DirectAction", "Other")

                # Show-TuiMenu: LeftArrow and Escape return -1
                Push-Keys @([System.ConsoleKey]::LeftArrow)
                $menuLeft = Show-TuiMenu -Title "Test Menu" -SubmenuIndices @(0) -Options @("First", "Second")
                Push-Keys @([System.ConsoleKey]::Escape)
                $menuEsc = Show-TuiMenu -Title "Test Menu" -SubmenuIndices @(0) -Options @("First", "Second")

                # Show-TuiMultiSelect: Spacebar toggles item, Enter confirms
                $script:hostLog = @()
                $itemsA = @(
                    [PSCustomObject]@{ Name = "Item1"; Kind = "Target"; Enabled = $true },
                    [PSCustomObject]@{ Name = "Item2"; Kind = "Exporter"; Enabled = $false }
                )
                Push-Keys @([System.ConsoleKey]::Spacebar, [System.ConsoleKey]::DownArrow, [System.ConsoleKey]::Spacebar, [System.ConsoleKey]::Enter)
                $multiConfirm = Show-TuiMultiSelect -Title "Test Multi" -Items $itemsA
                $multiLog = $script:hostLog -join "`n"

                # Show-TuiMultiSelect: LeftArrow and Escape return null
                $itemsB = @([PSCustomObject]@{ Name = "Item1"; Kind = "Target"; Enabled = $true })
                Push-Keys @([System.ConsoleKey]::Spacebar, [System.ConsoleKey]::LeftArrow)
                $multiLeft = Show-TuiMultiSelect -Title "Test Multi" -Items $itemsB

                $itemsC = @([PSCustomObject]@{ Name = "Item1"; Kind = "Target"; Enabled = $true })
                Push-Keys @([System.ConsoleKey]::Escape)
                $multiEsc = Show-TuiMultiSelect -Title "Test Multi" -Items $itemsC

                [PSCustomObject]@{
                    MenuRightSubmenu   = $menuRightSubmenu
                    MenuEnterDirect    = $menuEnterDirect
                    MenuLeft           = $menuLeft
                    MenuEsc            = $menuEsc
                    MenuSubtitleOk     = ($menuLog -match "Up/Down: Move \| Right: Open Submenu \| Enter: Confirm \| Left/Esc/Q: Back")
                    MultiItem1Disabled = ($null -ne $multiConfirm -and $multiConfirm[0].Enabled -eq $false)
                    MultiItem2Enabled  = ($null -ne $multiConfirm -and $multiConfirm[1].Enabled -eq $true)
                    MultiLeftNull      = ($null -eq $multiLeft)
                    MultiEscNull       = ($null -eq $multiEsc)
                    MultiSubtitleOk    = ($multiLog -match "Up/Down: Move \| Space: Toggle \| A: All \| Enter: Confirm \| Left/Esc: Back")
                }
            }

            Assert-Equal $res.MenuRightSubmenu 1
            Assert-Equal $res.MenuEnterDirect 0
            Assert-Equal $res.MenuLeft -1
            Assert-Equal $res.MenuEsc -1
            Assert-True $res.MenuSubtitleOk
            Assert-True $res.MultiItem1Disabled
            Assert-True $res.MultiItem2Enabled
            Assert-True $res.MultiLeftNull
            Assert-True $res.MultiEscNull
            Assert-True $res.MultiSubtitleOk
        }
    }

    Context "Activity Logging & Dry-Run Previews" {
        It "Supports -DryRun and -WhatIf for backup and restore without modifying files or deleting retention items" {
            $dryStage = Join-Path $script:ScratchRoot "dry_stage"
            New-Item -ItemType Directory -Force -Path $dryStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $dryStage -Force

            $srcDir = Join-Path $script:ScratchRoot "dry_src"
            $destDir = Join-Path $script:ScratchRoot "dry_dest"
            New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
            New-Item -ItemType Directory -Force -Path $destDir | Out-Null

            $srcFile = Join-Path $srcDir "settings.json"
            [System.IO.File]::WriteAllText($srcFile, '{"v":1}', (New-Object System.Text.UTF8Encoding($false)))

            # Seed 2 old snapshots so maxBackups=2 predicts pruning the oldest
            New-Item -ItemType Directory -Force -Path (Join-Path $destDir "backup_20260101_000001") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $destDir "backup_20260102_000001") | Out-Null

            $cfg = [PSCustomObject]@{
                initialized        = $true
                defaultDestination = $destDir
                maxBackups         = 2
                compressZip        = $true
                targets            = [PSCustomObject]@{
                    MySettings = [PSCustomObject]@{ enabled = $true; type = "File"; source = $srcFile }
                }
                exporters          = [PSCustomObject]@{
                    WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                }
            }
            [System.IO.File]::WriteAllText((Join-Path $dryStage "backup.config.json"), (ConvertTo-Json -InputObject $cfg -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

            # Run backup -Quick -DryRun and -WhatIf
            $dryOut = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; backup-cli -Quick -DryRun"
            $whatIfOut = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; backup-cli -Quick -WhatIf"

            Assert-Match ($dryOut -join "`n") "\[DRY-RUN\]"
            Assert-Match ($dryOut -join "`n") "\[WILL BACKUP\] MySettings"
            Assert-Match ($dryOut -join "`n") "\[WILL DELETE \(Retention\)\] backup_20260101_000001"
            Assert-Match ($whatIfOut -join "`n") "\[DRY-RUN\]"
            Assert-Equal @(Get-ChildItem -LiteralPath $destDir).Count 2
            Assert-True (Test-Path -LiteralPath (Join-Path $destDir "backup_20260101_000001"))
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $dryStage "backup-cli.log")))

            # Create a real zip backup (triggers retention & audit log), then test restore-cli -DryRun and get-backup-log
            & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; backup-cli -Quick" | Out-Null
            $zipSnap = Get-ChildItem -LiteralPath $destDir -File -Filter "backup_*.zip" | Select-Object -First 1
            Assert-True ($null -ne $zipSnap)

            [System.IO.File]::WriteAllText($srcFile, '{"v":2}', (New-Object System.Text.UTF8Encoding($false)))
            $restoreDryOut = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; restore-cli '$($zipSnap.FullName)' -DryRun"
            Assert-Match ($restoreDryOut -join "`n") "\[DRY-RUN\]"
            Assert-Match ($restoreDryOut -join "`n") "\[WILL OVERWRITE\] MySettings"
            Assert-Equal ([System.IO.File]::ReadAllText($srcFile)) '{"v":2}'
            Assert-Equal @(Get-ChildItem -LiteralPath $srcDir -Filter "*.bak_*").Count 0

            # Perform real restore and verify get-backup-log records Quick, Retention, and Restore
            & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; restore-cli '$($zipSnap.FullName)'" | Out-Null
            $allLogs = @(& $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; get-backup-log -Last 20")
            $retLogs = @(& $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$dryStage\BackupCLI.psm1' -Force; get-backup-log -Last 10 -Filter RETENTION")

            Assert-Match ($allLogs -join "`n") "\[Quick\] \[BACKUP\]"
            Assert-Match ($allLogs -join "`n") "\[CLI\] \[RESTORE\].*BakCreated=.*\.bak_"
            Assert-Match ($retLogs -join "`n") "\[RETENTION\].*Removed=backup_20260101_000001"
        }
    }

    Context "Error Handling, Partial Failure Resilience & Guardrails" {
        It "Handles corrupted backup.config.json safely in -Quick and TUI modes" {
            $badStage = Join-Path $script:ScratchRoot "bad_cfg_stage"
            New-Item -ItemType Directory -Force -Path $badStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $badStage -Force
            $badCfgPath = Join-Path $badStage "backup.config.json"
            [System.IO.File]::WriteAllText($badCfgPath, "{ invalid json !!!", (New-Object System.Text.UTF8Encoding($false)))

            # -Quick mode: must print [ERROR] + Hint and exit cleanly without throwing
            $psiQ = New-Object System.Diagnostics.ProcessStartInfo
            $psiQ.FileName = $script:CurrentShellExe
            $psiQ.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"Import-Module '$badStage\BackupCLI.psm1' -Force; backup-cli -Quick`""
            $psiQ.UseShellExecute = $false
            $psiQ.RedirectStandardOutput = $true
            $psiQ.RedirectStandardError = $true
            $procQ = [System.Diagnostics.Process]::Start($psiQ)
            $outQ = $procQ.StandardOutput.ReadToEnd()
            $errQ = $procQ.StandardError.ReadToEnd()
            $procQ.WaitForExit()

            Assert-Equal $procQ.ExitCode 0
            Assert-True ([string]::IsNullOrWhiteSpace($errQ))
            Assert-Match $outQ "\[ERROR\]"
            Assert-Match $outQ "Hint:"

            # TUI mode: answer 'n' to rebuild prompt -> exits safely keeping corrupted file
            $psiT = New-Object System.Diagnostics.ProcessStartInfo
            $psiT.FileName = $script:CurrentShellExe
            $psiT.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"Import-Module '$badStage\BackupCLI.psm1' -Force; backup-cli`""
            $psiT.UseShellExecute = $false
            $psiT.RedirectStandardInput = $true
            $psiT.RedirectStandardOutput = $true
            $psiT.RedirectStandardError = $true
            $procT = [System.Diagnostics.Process]::Start($psiT)
            $procT.StandardInput.WriteLine("n")
            $procT.StandardInput.Close()
            $outT = $procT.StandardOutput.ReadToEnd()
            $errT = $procT.StandardError.ReadToEnd()
            $procT.WaitForExit()

            Assert-Equal $procT.ExitCode 0
            Assert-True ([string]::IsNullOrWhiteSpace($errT))
            Assert-Match $outT "Run Quick Start wizard to rebuild"
            Assert-Equal ([System.IO.File]::ReadAllText($badCfgPath)) "{ invalid json !!!"
        }

        It "Continues backup on single-target failure and prints summary counts" {
            $res = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $simDir = Join-Path $scratch "partial_src"
                $dest = Join-Path $scratch "partial_dest"
                New-Item -ItemType Directory -Force -Path $simDir | Out-Null
                $goodFile = Join-Path $simDir "good.txt"
                $lockedFile = Join-Path $simDir "locked.txt"
                $missingFile = Join-Path $simDir "missing.txt"
                [System.IO.File]::WriteAllText($goodFile, "good-data", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($lockedFile, "locked-data", (New-Object System.Text.UTF8Encoding($false)))

                function Copy-Item {
                    param($LiteralPath, $Path, $Destination, [switch]$Recurse, [switch]$Force, $ErrorAction)
                    if ($LiteralPath -eq $lockedFile) {
                        throw "The process cannot access the file because it is being used by another process."
                    }
                    Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination -Recurse:$Recurse -Force:$Force -ErrorAction $ErrorAction
                }

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        GoodTarget    = [PSCustomObject]@{ enabled = $true; type = "File"; source = $goodFile }
                        LockedTarget  = [PSCustomObject]@{ enabled = $true; type = "File"; source = $lockedFile }
                        MissingTarget = [PSCustomObject]@{ enabled = $true; type = "File"; source = $missingFile }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg

                $snap = @(Get-BackupSnapshots -DestinationRoot $dest)[0]
                $manifest = (Read-Utf8Text (Join-Path $snap.FullName "manifest.json")) | ConvertFrom-Json
                $joined = $script:hostLog -join "`n"

                [PSCustomObject]@{
                    HasGoodInManifest = (@($manifest.items | Where-Object { $_.name -eq "GoodTarget" }).Count -eq 1)
                    HasSummary        = ($joined -match "Summary: 1 succeeded, 1 skipped, 1 failed")
                    HasErrorHint      = ($joined -match "\[ERROR\].*LockedTarget" -and $joined -match "Hint:")
                    HasWarnHint       = ($joined -match "\[WARN\].*MissingTarget")
                }
            } $script:ScratchRoot

            Assert-True $res.HasGoodInManifest
            Assert-True $res.HasSummary
            Assert-True $res.HasErrorHint
            Assert-True $res.HasWarnHint
        }

        It "Lists available snapshot items when restore-cli -Only matches nothing and handles invalid archives" {
            $res = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $snapDir = Join-Path $scratch "snap_only_mismatch"
                $corruptZip = Join-Path $scratch "corrupt.zip"
                $emptySnap = Join-Path $scratch "empty_snap"
                New-Item -ItemType Directory -Force -Path $snapDir | Out-Null
                New-Item -ItemType Directory -Force -Path $emptySnap | Out-Null
                [System.IO.File]::WriteAllText($corruptZip, "not-a-zip", (New-Object System.Text.UTF8Encoding($false)))

                $manifestObj = [ordered]@{
                    createdAt = (Get-Date).ToString("o")
                    hostname  = "TEST-HOST"
                    items     = @(
                        [ordered]@{ name = "Alpha"; kind = "Target"; type = "File"; source = "~/alpha.txt" },
                        [ordered]@{ name = "Fonts"; kind = "Exporter" }
                    )
                }
                Write-Utf8Text -Path (Join-Path $snapDir "manifest.json") -Content (ConvertTo-Json -InputObject $manifestObj -Depth 4)

                restore-cli -BackupFolder $snapDir -Only "NoSuchItem"
                $onlyLog = $script:hostLog -join "`n"

                $script:hostLog = @()
                restore-cli -BackupFolder $corruptZip
                $zipLog = $script:hostLog -join "`n"

                $script:hostLog = @()
                restore-cli -BackupFolder $emptySnap
                $emptyLog = $script:hostLog -join "`n"

                [PSCustomObject]@{
                    OnlyListsAvail = ($onlyLog -match "\[ERROR\]" -and $onlyLog -match "Alpha \(Target\)" -and $onlyLog -match "Fonts \(Exporter\)")
                    CorruptZipErr  = ($zipLog -match "\[ERROR\]" -and $zipLog -match "Hint:")
                    MissingManErr  = ($emptyLog -match "\[ERROR\].*manifest\.json" -and $emptyLog -match "Hint:")
                }
            } $script:ScratchRoot

            Assert-True $res.OnlyListsAvail
            Assert-True $res.CorruptZipErr
            Assert-True $res.MissingManErr
        }

        It "Preserves uncompressed backup folder on Compress-Archive failure and continues retention when one delete fails" {
            $res = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $simFile = Join-Path $scratch "zipfail_src.txt"
                $dest = Join-Path $scratch "zipfail_dest"
                New-Item -ItemType Directory -Force -Path $dest | Out-Null
                [System.IO.File]::WriteAllText($simFile, "keep-me", (New-Object System.Text.UTF8Encoding($false)))

                # Seed 2 old snapshots; Remove-Item will fail on 20260101 and succeed on 20260102
                New-Item -ItemType Directory -Force -Path (Join-Path $dest "backup_20260101_000001") | Out-Null
                New-Item -ItemType Directory -Force -Path (Join-Path $dest "backup_20260102_000001") | Out-Null

                function Compress-Archive {
                    param($LiteralPath, $DestinationPath, $CompressionLevel, [switch]$Force)
                    throw "Simulated disk full during compression"
                }
                function Remove-Item {
                    param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction)
                    if ($LiteralPath -like "*backup_20260101_000001") {
                        throw "Locked folder"
                    }
                    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Recurse:$Recurse -Force:$Force -ErrorAction $ErrorAction
                }

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $dest
                    maxBackups         = 1
                    compressZip        = $true
                    targets            = [PSCustomObject]@{
                        KeepFile = [PSCustomObject]@{ enabled = $true; type = "File"; source = $simFile }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg

                $joined = $script:hostLog -join "`n"
                $uncompressedCount = @(Get-ChildItem -LiteralPath $dest -Directory -Filter "backup_20261*").Count
                $secondOldRemoved = (-not (Test-Path -LiteralPath (Join-Path $dest "backup_20260102_000001")))

                [PSCustomObject]@{
                    UncompressedPreserved = ($uncompressedCount -ge 1)
                    HasZipErrorHint       = ($joined -match "\[ERROR\].*compress" -and $joined -match "Hint:.*Uncompressed backup folder was preserved")
                    HasRetentionWarn      = ($joined -match "\[WARN\].*backup_20260101_000001")
                    SecondOldRemoved      = $secondOldRemoved
                }
            } $script:ScratchRoot

            Assert-True $res.UncompressedPreserved
            Assert-True $res.HasZipErrorHint
            Assert-True $res.HasRetentionWarn
            Assert-True $res.SecondOldRemoved
        }

        It "Reports actionable errors when scheduled task registration or removal fails" {
            $res = & $script:Module {
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                function Register-BackupScheduledTask {
                    param([string]$Frequency, [string]$Time, [string]$DayOfWeek)
                    throw "Access is denied by Group Policy."
                }
                function Unregister-BackupScheduledTask {
                    throw "Task Scheduler service is unavailable."
                }

                $regOk = Invoke-RegisterScheduleWithFeedback -Frequency "Daily" -Time "09:00"
                $regLog = $script:hostLog -join "`n"

                $script:hostLog = @()
                $unregOk = Invoke-UnregisterScheduleWithFeedback
                $unregLog = $script:hostLog -join "`n"

                [PSCustomObject]@{
                    RegReturnedFalse   = ($regOk -eq $false)
                    RegHasTaskAndHint  = ($regLog -match "\[ERROR\].*Backup-CLI Auto Backup" -and $regLog -match "Hint:")
                    UnregReturnedFalse = ($unregOk -eq $false)
                    UnregHasTaskHint   = ($unregLog -match "\[ERROR\].*Backup-CLI Auto Backup" -and $unregLog -match "Hint:")
                }
            }

            Assert-True $res.RegReturnedFalse
            Assert-True $res.RegHasTaskAndHint
            Assert-True $res.UnregReturnedFalse
            Assert-True $res.UnregHasTaskHint
        }
    }

    Context "Security Hardening & Destructive Edge Cases" {
        It "Blocks Zip Slip entries, manifest target-name traversal, and relative restore sources" {
            $res = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                Add-Type -AssemblyName System.IO.Compression
                Add-Type -AssemblyName System.IO.Compression.FileSystem

                # 1. Malicious zip with traversal entry
                $slipZip = Join-Path $scratch "malicious_slip.zip"
                $escapedProbe = Join-Path $scratch "zip_escaped_probe.txt"
                if (Test-Path -LiteralPath $escapedProbe) { Remove-Item -LiteralPath $escapedProbe -Force }
                $za = [System.IO.Compression.ZipFile]::Open($slipZip, [System.IO.Compression.ZipArchiveMode]::Create)
                $entry = $za.CreateEntry("../zip_escaped_probe.txt")
                $sw = New-Object System.IO.StreamWriter($entry.Open())
                $sw.Write("pwned")
                $sw.Dispose()
                $za.Dispose()

                $zipErr = ""
                try {
                    Open-BackupSnapshotSource -Path $slipZip | Out-Null
                } catch {
                    $zipErr = $_.Exception.Message
                }

                # 2. Malicious manifest with target name traversal and relative source
                $evilSnap = Join-Path $scratch "evil_manifest_snap"
                $outsideSecret = Join-Path $scratch "outside_secret.txt"
                $victimDest = Join-Path $scratch "victim_dest.txt"
                New-Item -ItemType Directory -Force -Path (Join-Path $evilSnap "targets") | Out-Null
                [System.IO.File]::WriteAllText($outsideSecret, "TOP-SECRET", (New-Object System.Text.UTF8Encoding($false)))
                $relVictimName = "rel_victim_" + [Guid]::NewGuid().ToString("N") + ".txt"
                $relBackupDir = Join-Path $evilSnap "targets\RelTarget"
                New-Item -ItemType Directory -Force -Path $relBackupDir | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $relBackupDir "data.txt"), "evil", (New-Object System.Text.UTF8Encoding($false)))

                $evilManifest = [ordered]@{
                    createdAt = (Get-Date).ToString("o")
                    hostname  = "EVIL"
                    items     = @(
                        [ordered]@{ name = "..\outside_secret.txt"; kind = "Target"; type = "File"; source = $victimDest },
                        [ordered]@{ name = "RelTarget"; kind = "Target"; type = "File"; source = ".\$relVictimName" }
                    )
                }
                Write-Utf8Text -Path (Join-Path $evilSnap "manifest.json") -Content (ConvertTo-Json -InputObject $evilManifest -Depth 4)

                $script:hostLog = @()
                restore-cli -BackupFolder $evilSnap
                $restoreLog = $script:hostLog -join "`n"

                $relVictimPath = Join-Path (Get-Location).Path $relVictimName
                $relCreated = Test-Path -LiteralPath $relVictimPath
                if ($relCreated) { Remove-Item -LiteralPath $relVictimPath -Force -ErrorAction SilentlyContinue }

                [PSCustomObject]@{
                    ZipRejected      = ($zipErr -match "unsafe|invalid|traversal|escape")
                    NoEscapedFile    = (-not (Test-Path -LiteralPath $escapedProbe))
                    VictimUntouched  = (-not (Test-Path -LiteralPath $victimDest))
                    RelBlocked       = (-not $relCreated)
                    LoggedError      = ($restoreLog -match "\[ERROR\]")
                }
            } $script:ScratchRoot

            Assert-True $res.ZipRejected
            Assert-True $res.NoEscapedFile
            Assert-True $res.VictimUntouched
            Assert-True $res.RelBlocked
            Assert-True $res.LoggedError
        }

        It "Preserves empty directories in zip, handles bracket [ ] paths, ReadOnly files, dir-vs-file conflicts, and same-second .bak_" {
            $res = & $script:Module {
                param($scratch)
                $srcRoot = Join-Path $scratch "edge [src]"
                $destRoot = Join-Path $scratch "edge [dest]"
                New-Item -ItemType Directory -Force -Path $srcRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null

                $emptyDir = Join-Path $srcRoot "empty_target"
                $appDir = Join-Path $srcRoot "app [v1]"
                $emptySub = Join-Path $appDir "empty_sub"
                $subDir = Join-Path $appDir "sub"
                New-Item -ItemType Directory -Force -Path $emptyDir | Out-Null
                New-Item -ItemType Directory -Force -Path $emptySub | Out-Null
                New-Item -ItemType Directory -Force -Path $subDir | Out-Null

                $roFile = Join-Path $subDir "readonly [1].txt"
                [System.IO.File]::WriteAllText($roFile, "clean-ro", (New-Object System.Text.UTF8Encoding($false)))
                Set-ItemProperty -LiteralPath $roFile -Name Attributes -Value ([System.IO.FileAttributes]::ReadOnly)

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $destRoot
                    maxBackups         = 5
                    compressZip        = $true
                    targets            = [PSCustomObject]@{
                        EmptyDir = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $emptyDir }
                        AppDir   = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $appDir }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg

                $snap = @(Get-BackupSnapshots -DestinationRoot $destRoot)[0]
                $snapIsZip = ($null -ne $snap -and $snap.IsZip)

                # Mutate destination into conflicting state:
                # 1) Delete emptyDir completely
                Remove-Item -LiteralPath $emptyDir -Recurse -Force
                # 2) Clear ReadOnly on appDir, delete it, and replace 'sub' (was dir) with a FILE and 'empty_sub' with a file!
                Get-ChildItem -LiteralPath $appDir -Recurse -Force | ForEach-Object { $_.Attributes = [System.IO.FileAttributes]::Normal }
                Remove-Item -LiteralPath $appDir -Recurse -Force
                New-Item -ItemType Directory -Force -Path $appDir | Out-Null
                [System.IO.File]::WriteAllText($subDir, "conflicting-file", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($emptySub, "conflicting-empty", (New-Object System.Text.UTF8Encoding($false)))

                # Restore twice rapidly to verify same-second .bak_ does not collide/overwrite
                restore-cli -BackupFolder $snap.FullName
                restore-cli -BackupFolder $snap.FullName

                $bakDirs = @(Get-ChildItem -LiteralPath $srcRoot -Directory -Filter "app [v1].bak_*")
                $restoredRoText = if (Test-Path -LiteralPath $roFile) { [System.IO.File]::ReadAllText($roFile) } else { "" }

                # Cleanup ReadOnly for AfterAll
                Get-ChildItem -LiteralPath $srcRoot -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                    try { $_.Attributes = [System.IO.FileAttributes]::Normal } catch {}
                }

                [PSCustomObject]@{
                    SnapIsZip        = $snapIsZip
                    EmptyDirRestored = (Test-Path -LiteralPath $emptyDir -PathType Container)
                    EmptySubRestored = (Test-Path -LiteralPath $emptySub -PathType Container)
                    SubIsDir         = (Test-Path -LiteralPath $subDir -PathType Container)
                    RoRestored       = ($restoredRoText -eq "clean-ro")
                    TwoDistinctBaks  = ($bakDirs.Count -eq 2)
                }
            } $script:ScratchRoot

            Assert-True $res.SnapIsZip
            Assert-True $res.EmptyDirRestored
            Assert-True $res.EmptySubRestored
            Assert-True $res.SubIsDir
            Assert-True $res.RoRestored
            Assert-True $res.TwoDistinctBaks
        }

        It "Prevents infinite recursion when destination is inside a Directory target" {
            $res = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $parentDir = Join-Path $scratch "rec_parent"
                $nestedDest = Join-Path $parentDir "backups"
                New-Item -ItemType Directory -Force -Path $nestedDest | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $parentDir "keep.txt"), "ok", (New-Object System.Text.UTF8Encoding($false)))

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $nestedDest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        ParentTarget = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $parentDir }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg

                $snap = @(Get-BackupSnapshots -DestinationRoot $nestedDest)[0]
                $manifest = (Read-Utf8Text (Join-Path $snap.FullName "manifest.json")) | ConvertFrom-Json
                $joined = $script:hostLog -join "`n"

                [PSCustomObject]@{
                    FailedLogged     = ($joined -match "\[ERROR\].*ParentTarget")
                    NotInManifest    = (@($manifest.items | Where-Object { $_.name -eq "ParentTarget" }).Count -eq 0)
                    NoRecursiveCopy  = (-not (Test-Path -LiteralPath (Join-Path $snap.FullName "targets\ParentTarget\backups")))
                }
            } $script:ScratchRoot

            Assert-True $res.FailedLogged
            Assert-True $res.NotInManifest
            Assert-True $res.NoRecursiveCopy
        }

        It "Normalizes string 'false' booleans, sanitizes malformed config sections, and remaps HOME only on path boundaries" {
            $res = & $script:Module {
                $badCfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = "~/Documents/Backup-CLI"
                    maxBackups         = "3"
                    compressZip        = "false"
                    targets            = @("broken")
                    exporters          = [PSCustomObject]@{
                        UserEnvVars = "false"
                        Fonts       = "true"
                    }
                }
                $norm = Ensure-ConfigDefaults $badCfg

                $remapped = Update-UserHomeInEnvValue -Value "C:\Users\Al\bin;c:/users/al/.config;C:\Users\Alice\tools;D:\Tools\Al" -OldHome "C:\Users\Al" -NewHome "C:\Users\Bob"

                [PSCustomObject]@{
                    ZipIsFalse       = ($norm.compressZip -eq $false)
                    UserEnvIsFalse   = ($norm.exporters.UserEnvVars -eq $false)
                    FontsIsTrue      = ($norm.exporters.Fonts -eq $true)
                    TargetsIsObj     = ($norm.targets -is [PSCustomObject])
                    RemappedExpected = ($remapped -eq "C:\Users\Bob\bin;C:/Users/Bob/.config;C:\Users\Alice\tools;D:\Tools\Al")
                }
            }

            Assert-True $res.ZipIsFalse
            Assert-True $res.UserEnvIsFalse
            Assert-True $res.FontsIsTrue
            Assert-True $res.TargetsIsObj
            Assert-True $res.RemappedExpected
        }

        It "Handles install.ps1 with dollar-sign paths and comment-only BackupCLI.psm1 references" {
            $dollarStage = Join-Path $script:ScratchRoot "install_`$dollar"
            New-Item -ItemType Directory -Force -Path $dollarStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $dollarStage -Force
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "install.ps1") -Destination $dollarStage -Force

            $fakeProfile = Join-Path $script:ScratchRoot "DollarDocs\profile.ps1"
            New-Item -ItemType Directory -Force -Path (Split-Path $fakeProfile -Parent) | Out-Null
            [System.IO.File]::WriteAllText($fakeProfile, "# note: BackupCLI.psm1 was mentioned here`r`n", (New-Object System.Text.UTF8Encoding($false)))

            $installScript = Join-Path $dollarStage "install.ps1"
            $cmd = "`$PROFILE = '$($fakeProfile.Replace("'","''"))'; & '$($installScript.Replace("'","''"))'"
            $out = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command $cmd
            $profileText = [System.IO.File]::ReadAllText($fakeProfile, [System.Text.Encoding]::UTF8)

            # Verify running the profile actually loads backup-cli without expanding $dollar!
            $loadedCheck = & $script:CurrentShellExe -NoProfile -ExecutionPolicy Bypass -Command ". '$($fakeProfile.Replace("'","''"))'; [bool](Get-Command backup-cli -ErrorAction SilentlyContinue)"

            Assert-Match $profileText "Import-Module '.*BackupCLI\.psm1'"
            Assert-True ($loadedCheck -eq $true)
        }

        It "Respects -DryRun without -Quick and fails Pip exporter on non-zero exit code" {
            $dryNoQuickStage = Join-Path $script:ScratchRoot "dry_no_quick"
            New-Item -ItemType Directory -Force -Path $dryNoQuickStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $dryNoQuickStage -Force
            $dest = Join-Path $script:ScratchRoot "dry_no_quick_dest"
            $src = Join-Path $script:ScratchRoot "dry_no_quick_src.txt"
            [System.IO.File]::WriteAllText($src, "hello", (New-Object System.Text.UTF8Encoding($false)))

            $cfg = [PSCustomObject]@{
                initialized        = $true
                defaultDestination = $dest
                maxBackups         = 5
                compressZip        = $false
                targets            = [PSCustomObject]@{
                    Sample = [PSCustomObject]@{ enabled = $true; type = "File"; source = $src }
                }
                exporters          = [PSCustomObject]@{
                    WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                }
            }
            [System.IO.File]::WriteAllText((Join-Path $dryNoQuickStage "backup.config.json"), (ConvertTo-Json -InputObject $cfg -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

            # Running backup-cli -DryRun without -Quick must NOT block waiting for TUI or create snapshots
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:CurrentShellExe
            $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"Import-Module '$dryNoQuickStage\BackupCLI.psm1' -Force; backup-cli -DryRun`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $proc.StandardInput.Close()
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()

            Assert-Equal $proc.ExitCode 0
            Assert-True ([string]::IsNullOrWhiteSpace($stderr))
            Assert-Match $stdout "\[DRY-RUN\]"
            Assert-True (-not (Test-Path -LiteralPath $dest))

            # Verify non-zero pip exit code fails Pip exporter instead of recording 0 packages OK
            $pipRes = & $script:Module {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }
                function Test-PipAvailable { return $true }
                function python {
                    $global:LASTEXITCODE = 1
                    return @()
                }
                $pipDest = Join-Path $scratch "pip_fail_dest"
                $pipCfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $pipDest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{}
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $true; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $pipCfg
                $joined = $script:hostLog -join "`n"
                $snap = @(Get-BackupSnapshots -DestinationRoot $pipDest)[0]
                $man = (Read-Utf8Text (Join-Path $snap.FullName "manifest.json")) | ConvertFrom-Json
                [PSCustomObject]@{
                    PipFailedLog  = ($joined -match "\[ERROR\].*Pip")
                    NotInManifest = (@($man.items | Where-Object { $_.name -eq "Pip" }).Count -eq 0)
                }
            } $script:ScratchRoot

            Assert-True $pipRes.PipFailedLog
            Assert-True $pipRes.NotInManifest
        }
    }
}
