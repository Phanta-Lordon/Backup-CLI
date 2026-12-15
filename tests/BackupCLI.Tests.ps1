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
            Assert-Equal $exportedFuncs.Count 9
            Assert-True ($exportedFuncs -contains "Start-BackupCli")
            Assert-True ($exportedFuncs -contains "Restore-BackupCli")
            Assert-True ($exportedFuncs -contains "Get-BackupCliLog")
            Assert-True ($exportedFuncs -contains "Remove-BackupSnapshot")
            Assert-True ($exportedFuncs -contains "Undo-LastRestore")
            Assert-True ($exportedFuncs -contains "Test-BackupTargetsHealth")
            Assert-True ($exportedFuncs -contains "Compare-BackupSnapshot")
            Assert-True ($exportedFuncs -contains "Export-BackupBundle")
            Assert-True ($exportedFuncs -contains "Import-BackupBundle")
            Assert-Equal $exportedAliases.Count 5
            Assert-True ($exportedAliases -contains "backup-cli")
            Assert-True ($exportedAliases -contains "restore-cli")
            Assert-True ($exportedAliases -contains "get-backup-log")
            Assert-True ($exportedAliases -contains "remove-backup")
            Assert-True ($exportedAliases -contains "undo-restore")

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
            Assert-Match $stdout "Backup-CLI v0\.3\.0 - Terminal Environment Manager"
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

    Context "v0.2.0 Profiles, Safe Snapshot Deletion & Rollback" {
        It "Creates, switches, renames, validates, and deletes profiles safely with -Profile isolation" {
            $profStage = Join-Path $script:ScratchRoot "prof_stage"
            New-Item -ItemType Directory -Force -Path $profStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $profStage -Force
            $profMod = Import-Module (Join-Path $profStage "BackupCLI.psm1") -Force -PassThru

            $res = & $profMod {
                param($scratch)
                $defaultDest = Join-Path $scratch "prof_default_dest"
                $workDest = Join-Path $scratch "prof_work_dest"
                $workFile = Join-Path $scratch "work_only.txt"
                New-Item -ItemType Directory -Force -Path $defaultDest | Out-Null
                New-Item -ItemType Directory -Force -Path $workDest | Out-Null
                [System.IO.File]::WriteAllText($workFile, "work-secret-v1", (New-Object System.Text.UTF8Encoding($false)))

                $defaultCfg = [PSCustomObject]@{
                    initialized        = $true
                    activeProfile      = "default"
                    defaultDestination = $defaultDest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{}
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Save-BackupConfig -Config $defaultCfg -ProfileName "default"

                $initialActive = Get-ActiveProfileName

                # Reject unsafe profile names
                $badRejected = $false
                try { New-BackupProfile -Name "../evil" | Out-Null } catch { $badRejected = $true }
                $defDelRejected = $false
                try { Remove-BackupProfile -Name "default" | Out-Null } catch { $defDelRejected = $true }

                # Create 'work' profile with its own destination and target
                $workCfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $workDest
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        WorkFile = [PSCustomObject]@{ enabled = $true; type = "File"; source = $workFile }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                New-BackupProfile -Name "work" -CloneFromConfig $workCfg | Out-Null
                [void](Set-ActiveProfileName -ProfileName "work")
                $activeAfterSwitch = Get-ActiveProfileName

                # Rename active 'work' -> 'office'
                [void](Rename-BackupProfile -OldName "work" -NewName "office")
                $activeAfterRename = Get-ActiveProfileName

                # Run backup-cli -Quick -Profile office, mutate file, then restore via -Profile office by snapshot leaf name
                backup-cli -Quick -Profile office
                $officeSnap = @(Get-BackupSnapshots -DestinationRoot $workDest)[0]
                [System.IO.File]::WriteAllText($workFile, "dirty-work", (New-Object System.Text.UTF8Encoding($false)))
                restore-cli $officeSnap.Name -Profile office
                $restoredWorkText = [System.IO.File]::ReadAllText($workFile)

                # Delete active 'office' profile -> must revert activeProfile to 'default'
                $switchedBack = Remove-BackupProfile -Name "office"
                $activeAfterDelete = Get-ActiveProfileName

                [PSCustomObject]@{
                    InitialActive       = $initialActive
                    BadRejected         = $badRejected
                    DefDelRejected      = $defDelRejected
                    ActiveAfterSwitch   = $activeAfterSwitch
                    ActiveAfterRename   = $activeAfterRename
                    OfficeBackupCreated = ($null -ne $officeSnap)
                    DefaultUntouched    = (@(Get-BackupSnapshots -DestinationRoot $defaultDest).Count -eq 0)
                    WorkRestored        = ($restoredWorkText -eq "work-secret-v1")
                    SwitchedBack        = $switchedBack
                    ActiveAfterDelete   = $activeAfterDelete
                }
            } $script:ScratchRoot

            Assert-Equal $res.InitialActive "default"
            Assert-True $res.BadRejected
            Assert-True $res.DefDelRejected
            Assert-Equal $res.ActiveAfterSwitch "work"
            Assert-Equal $res.ActiveAfterRename "office"
            Assert-True $res.OfficeBackupCreated
            Assert-True $res.DefaultUntouched
            Assert-True $res.WorkRestored
            Assert-True $res.SwitchedBack
            Assert-Equal $res.ActiveAfterDelete "default"
        }

        It "Enforces strict safety checks, DryRun, ReadOnly cleanup, and DELETE audit logging in Remove-BackupSnapshot" {
            $delStage = Join-Path $script:ScratchRoot "del_stage"
            New-Item -ItemType Directory -Force -Path $delStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $delStage -Force
            $delMod = Import-Module (Join-Path $delStage "BackupCLI.psm1") -Force -PassThru

            $res = & $delMod {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $destRoot = Join-Path $scratch "del_dest"
                $outsideDir = Join-Path $scratch "del_outside"
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $outsideDir | Out-Null

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    activeProfile      = "default"
                    defaultDestination = $destRoot
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{}
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Save-BackupConfig -Config $cfg -ProfileName "default"

                $snapDir = Join-Path $destRoot "backup_20261215_140000"
                $snapZip = Join-Path $destRoot "backup_20261215_140100.zip"
                $nonSnapFile = Join-Path $destRoot "notes.txt"
                $outsideSnap = Join-Path $outsideDir "backup_20261215_140200"
                New-Item -ItemType Directory -Force -Path $snapDir | Out-Null
                New-Item -ItemType Directory -Force -Path $outsideSnap | Out-Null
                [System.IO.File]::WriteAllText($snapZip, "zipbytes", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($nonSnapFile, "keep", (New-Object System.Text.UTF8Encoding($false)))
                $roInner = Join-Path $snapDir "readonly.txt"
                [System.IO.File]::WriteAllText($roInner, "ro", (New-Object System.Text.UTF8Encoding($false)))
                Set-ItemProperty -LiteralPath $roInner -Name Attributes -Value ([System.IO.FileAttributes]::ReadOnly)

                # Safety rejections: root itself, outside root, non-snapshot name, traversal name
                $script:hostLog = @()
                remove-backup -Path $destRoot -Force
                $rootErr = ($script:hostLog -join "`n") -match "\[ERROR\].*destination root"

                $script:hostLog = @()
                remove-backup -Path $outsideSnap -Force
                $outsideErr = ($script:hostLog -join "`n") -match "\[ERROR\].*outside"

                $script:hostLog = @()
                remove-backup -Path $nonSnapFile -Force
                $patternErr = ($script:hostLog -join "`n") -match "\[ERROR\].*pattern"

                $script:hostLog = @()
                remove-backup -Name "..\del_outside\backup_20261215_140200" -Force
                $travErr = ($script:hostLog -join "`n") -match "\[ERROR\].*unsafe"

                # DryRun / WhatIf preserves snapshot and does not log DELETE
                $script:hostLog = @()
                remove-backup -Name "backup_20261215_140000" -DryRun
                $dryOut = $script:hostLog -join "`n"
                $dryKept = Test-Path -LiteralPath $snapDir

                # Real deletion with -Force clears ReadOnly and writes DELETE audit log
                remove-backup -Name "backup_20261215_140000" -Force
                remove-backup -Path $snapZip -Force
                $delLogs = @(get-backup-log -Last 10 -Filter DELETE)

                [PSCustomObject]@{
                    RootRejected    = $rootErr
                    OutsideRejected = $outsideErr
                    PatternRejected = $patternErr
                    TravRejected    = $travErr
                    DryRunPreview   = ($dryOut -match "\[DRY-RUN\]")
                    DryRunKept      = $dryKept
                    OutsideStillOk  = (Test-Path -LiteralPath $outsideSnap)
                    NonSnapStillOk  = (Test-Path -LiteralPath $nonSnapFile)
                    SnapDirDeleted  = (-not (Test-Path -LiteralPath $snapDir))
                    SnapZipDeleted  = (-not (Test-Path -LiteralPath $snapZip))
                    DeleteLogged    = ($delLogs.Count -eq 2)
                }
            } $script:ScratchRoot

            Assert-True $res.RootRejected
            Assert-True $res.OutsideRejected
            Assert-True $res.PatternRejected
            Assert-True $res.TravRejected
            Assert-True $res.DryRunPreview
            Assert-True $res.DryRunKept
            Assert-True $res.OutsideStillOk
            Assert-True $res.NonSnapStillOk
            Assert-True $res.SnapDirDeleted
            Assert-True $res.SnapZipDeleted
            Assert-True $res.DeleteLogged
        }

        It "Records last-restore.json on restore and supports DryRun, safety checks, and rollback via Undo-LastRestore" {
            $rbStage = Join-Path $script:ScratchRoot "rb_stage"
            New-Item -ItemType Directory -Force -Path $rbStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $rbStage -Force
            $rbMod = Import-Module (Join-Path $rbStage "BackupCLI.psm1") -Force -PassThru

            $res = & $rbMod {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                # Rollback without last-restore.json fails cleanly
                undo-restore
                $missingErr = ($script:hostLog -join "`n") -match "\[ERROR\].*No rollback metadata"

                $srcRoot = Join-Path $scratch "rb_targets"
                $destRoot = Join-Path $scratch "rb_dest"
                New-Item -ItemType Directory -Force -Path $srcRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null

                $fileTarget = Join-Path $srcRoot "cfg.txt"
                $dirTarget = Join-Path $srcRoot "folder"
                New-Item -ItemType Directory -Force -Path $dirTarget | Out-Null
                [System.IO.File]::WriteAllText($fileTarget, "v1-from-backup", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText((Join-Path $dirTarget "item.txt"), "dir-v1", (New-Object System.Text.UTF8Encoding($false)))

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    activeProfile      = "default"
                    defaultDestination = $destRoot
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        FileT = [PSCustomObject]@{ enabled = $true; type = "File"; source = $fileTarget }
                        DirT  = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $dirTarget }
                    }
                    exporters          = [PSCustomObject]@{
                        WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false
                    }
                }
                Invoke-BackupExecution -Config $cfg
                $snap = @(Get-BackupSnapshots -DestinationRoot $destRoot)[0]

                # Simulate newer user edits prior to restore
                [System.IO.File]::WriteAllText($fileTarget, "v2-pre-restore", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText((Join-Path $dirTarget "item.txt"), "dir-v2", (New-Object System.Text.UTF8Encoding($false)))

                restore-cli -BackupFolder $snap.FullName
                $afterRestoreFile = [System.IO.File]::ReadAllText($fileTarget)
                $lastRestoreExists = Test-Path -LiteralPath (Get-LastRestoreFilePath)

                # DryRun preview must not modify files or delete last-restore.json
                $script:hostLog = @()
                undo-restore -DryRun
                $dryLog = $script:hostLog -join "`n"
                $stillRestored = ([System.IO.File]::ReadAllText($fileTarget) -eq "v1-from-backup")

                # Execute real rollback
                $script:hostLog = @()
                undo-restore
                $rolledFile = [System.IO.File]::ReadAllText($fileTarget)
                $rolledDirFile = [System.IO.File]::ReadAllText((Join-Path $dirTarget "item.txt"))
                $lastRestoreConsumed = (-not (Test-Path -LiteralPath (Get-LastRestoreFilePath)))
                $rbLogs = @(get-backup-log -Last 5 -Filter ROLLBACK)

                # Unsafe OriginalPath in last-restore.json must be blocked
                $unsafeMeta = [ordered]@{
                    restoredAt = (Get-Date).ToString("o")
                    source     = "evil"
                    entries    = @(
                        [ordered]@{ TargetName = "RootDrive"; OriginalPath = "C:\"; BakPath = $fileTarget; Type = "File" }
                    )
                }
                Write-Utf8Text -Path (Get-LastRestoreFilePath) -Content (ConvertTo-Json -InputObject $unsafeMeta -Depth 4)
                $script:hostLog = @()
                undo-restore
                $unsafeBlocked = ($script:hostLog -join "`n") -match "\[ERROR\].*Blocked rollback"
                Remove-Item -LiteralPath (Get-LastRestoreFilePath) -Force -ErrorAction SilentlyContinue

                [PSCustomObject]@{
                    MissingHandled      = $missingErr
                    RestoredToV1        = ($afterRestoreFile -eq "v1-from-backup")
                    LastRestoreRecorded = $lastRestoreExists
                    DryRunPreviewed     = ($dryLog -match "\[DRY-RUN\]" -and $dryLog -match "\[WILL ROLLBACK\]")
                    DryRunNoChange      = $stillRestored
                    RolledBackFile      = ($rolledFile -eq "v2-pre-restore")
                    RolledBackDir       = ($rolledDirFile -eq "dir-v2")
                    LastRestoreConsumed = $lastRestoreConsumed
                    RollbackLogged      = ($rbLogs.Count -eq 1)
                    UnsafeBlocked       = $unsafeBlocked
                }
            } $script:ScratchRoot

            Assert-True $res.MissingHandled
            Assert-True $res.RestoredToV1
            Assert-True $res.LastRestoreRecorded
            Assert-True $res.DryRunPreviewed
            Assert-True $res.DryRunNoChange
            Assert-True $res.RolledBackFile
            Assert-True $res.RolledBackDir
            Assert-True $res.LastRestoreConsumed
            Assert-True $res.RollbackLogged
            Assert-True $res.UnsafeBlocked
        }
    }

    Context "Security, Rollback Safety, Profile Naming & Cross-Version Hardening" {
        It "Blocks ReparsePoint junctions in Clear-FileAttributesSafe, Remove-BackupSnapshot, Invoke-BackupRetention, and Undo-LastRestore" {
            $rpStage = Join-Path $script:ScratchRoot "rp_stage"
            New-Item -ItemType Directory -Force -Path $rpStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $rpStage -Force
            $rpMod = Import-Module (Join-Path $rpStage "BackupCLI.psm1") -Force -PassThru

            $res = & $rpMod {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $destRoot = Join-Path $scratch "rp_dest"
                $canaryDir = Join-Path $scratch "rp_canary"
                $origTarget = Join-Path $scratch "rp_orig"
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $canaryDir | Out-Null
                New-Item -ItemType Directory -Force -Path $origTarget | Out-Null

                $canaryFile = Join-Path $canaryDir "sentinel.txt"
                [System.IO.File]::WriteAllText($canaryFile, "keep-me", (New-Object System.Text.UTF8Encoding($false)))
                $ci = Get-Item -LiteralPath $canaryFile -Force
                $ci.Attributes = $ci.Attributes -bor [System.IO.FileAttributes]::ReadOnly

                $snapOldJunc = Join-Path $destRoot "backup_20261215_100000"
                $snapNewClean = Join-Path $destRoot "backup_20261215_110000"
                $snapToDelete = Join-Path $destRoot "backup_20261215_120000"
                New-Item -ItemType Directory -Force -Path $snapOldJunc | Out-Null
                New-Item -ItemType Directory -Force -Path $snapNewClean | Out-Null
                New-Item -ItemType Directory -Force -Path $snapToDelete | Out-Null

                $junc1 = Join-Path $snapOldJunc "link_out"
                $junc2 = Join-Path $snapToDelete "link_out"
                $bakWithJunc = Join-Path $scratch "rp_orig.bak_20261215120000"
                New-Item -ItemType Directory -Force -Path $bakWithJunc | Out-Null
                $junc3 = Join-Path $bakWithJunc "link_out"

                $realJuncCreated = $false
                try {
                    try {
                        $null = New-Item -ItemType Junction -Path $junc1 -Value $canaryDir -ErrorAction Stop
                        $null = New-Item -ItemType Junction -Path $junc2 -Value $canaryDir -ErrorAction Stop
                        $null = New-Item -ItemType Junction -Path $junc3 -Value $canaryDir -ErrorAction Stop
                        $realJuncCreated = $true
                    } catch {
                        # Fallback for restricted sandboxes that disallow FSCTL_SET_REPARSE_POINT:
                        # create regular dirs named link_out + sentinel and expose ReparsePoint via Get-Item/Get-ChildItem wrappers
                        New-Item -ItemType Directory -Force -Path $junc1 | Out-Null
                        New-Item -ItemType Directory -Force -Path $junc2 | Out-Null
                        New-Item -ItemType Directory -Force -Path $junc3 | Out-Null
                        $subCanary = Join-Path $junc2 "sentinel.txt"
                        [System.IO.File]::WriteAllText($subCanary, "keep-me", (New-Object System.Text.UTF8Encoding($false)))
                        $sci = Microsoft.PowerShell.Management\Get-Item -LiteralPath $subCanary -Force
                        $sci.Attributes = $sci.Attributes -bor [System.IO.FileAttributes]::ReadOnly

                        function Get-Item {
                            param([string]$LiteralPath, [string]$Path, [switch]$Force, $ErrorAction)
                            $resItem = Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
                            if ($resItem -and $resItem.Name -eq "link_out") {
                                return [PSCustomObject]@{
                                    FullName      = $resItem.FullName
                                    Name          = $resItem.Name
                                    PSIsContainer = $true
                                    Attributes    = ($resItem.Attributes -bor [System.IO.FileAttributes]::ReparsePoint)
                                }
                            }
                            return $resItem
                        }
                        function Get-ChildItem {
                            param([string]$LiteralPath, [string]$Path, [switch]$Force, [switch]$Recurse, [switch]$Directory, [switch]$File, [string]$Filter, $ErrorAction)
                            $items = @(Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters)
                            $wrapped = @()
                            foreach ($it in $items) {
                                if ($it.Name -eq "link_out") {
                                    $wrapped += [PSCustomObject]@{
                                        FullName      = $it.FullName
                                        Name          = $it.Name
                                        PSIsContainer = $true
                                        Attributes    = ($it.Attributes -bor [System.IO.FileAttributes]::ReparsePoint)
                                    }
                                } else {
                                    $wrapped += $it
                                }
                            }
                            return $wrapped
                        }
                    }

                    $targetCanaryToCheck = if ($realJuncCreated) { $canaryFile } else { Join-Path $junc2 "sentinel.txt" }

                    # 1. Clear-FileAttributesSafe must NOT clear ReadOnly inside junction target
                    Clear-FileAttributesSafe -TargetPath $snapToDelete
                    $stillReadOnly = (((Microsoft.PowerShell.Management\Get-Item -LiteralPath $targetCanaryToCheck -Force).Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0)

                    # 2. Remove-BackupSnapshot must block deleting snapshot containing ReparsePoint
                    $cfg = Ensure-ConfigDefaults ([PSCustomObject]@{
                        initialized        = $true
                        activeProfile      = "default"
                        defaultDestination = $destRoot
                        maxBackups         = 1
                        compressZip        = $false
                        targets            = [PSCustomObject]@{}
                        exporters          = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                    })
                    Save-BackupConfig -Config $cfg -ProfileName "default"

                    $script:hostLog = @()
                    remove-backup -Path $snapToDelete -Force
                    $delOut = $script:hostLog -join "`n"
                    $delBlocked = $delOut -match "\[ERROR\].*ReparsePoint"

                    # 3. Invoke-BackupRetention must skip snapshot containing ReparsePoint
                    $script:hostLog = @()
                    Invoke-BackupRetention -DestinationRoot $destRoot -MaxBackups 1 -ProfileName "default"
                    $retSkipped = Test-Path -LiteralPath $snapOldJunc

                    # 4. Undo-LastRestore must block rollback when BakPath contains ReparsePoint
                    $lrMeta = [ordered]@{
                        restoredAt = (Get-Date).ToString("o")
                        profile    = "default"
                        source     = "test"
                        entries    = @(
                            [ordered]@{ TargetName = "RpDir"; OriginalPath = $origTarget; BakPath = $bakWithJunc; Type = "Directory" }
                        )
                    }
                    Write-Utf8Text -Path (Get-LastRestoreFilePath) -Content (ConvertTo-Json -InputObject $lrMeta -Depth 4)
                    $script:hostLog = @()
                    undo-restore
                    $rbBlocked = ($script:hostLog -join "`n") -match "\[ERROR\].*ReparsePoint"
                    Remove-Item -LiteralPath (Get-LastRestoreFilePath) -Force -ErrorAction SilentlyContinue

                    [PSCustomObject]@{
                        DetectedReparse = (Test-ContainsReparsePoint -RootPath $snapToDelete)
                        StillReadOnly   = $stillReadOnly
                        CanaryIntact    = ((Test-Path -LiteralPath $targetCanaryToCheck) -and ([System.IO.File]::ReadAllText($targetCanaryToCheck) -eq "keep-me"))
                        DeleteBlocked   = ($delBlocked -and (Test-Path -LiteralPath $snapToDelete))
                        RetentionSafe   = $retSkipped
                        RollbackBlocked = $rbBlocked
                    }
                } finally {
                    Remove-Item Function:\Get-Item -ErrorAction SilentlyContinue
                    Remove-Item Function:\Get-ChildItem -ErrorAction SilentlyContinue
                    if ($realJuncCreated) {
                        foreach ($jp in @($junc1, $junc2, $junc3)) {
                            if (Test-Path -LiteralPath $jp) { $null = cmd /c "rmdir `"$jp`"" }
                        }
                    }
                    foreach ($cf in @($canaryFile, (Join-Path $junc2 "sentinel.txt"))) {
                        if (Test-Path -LiteralPath $cf) {
                            try { (Microsoft.PowerShell.Management\Get-Item -LiteralPath $cf -Force).Attributes = [System.IO.FileAttributes]::Normal } catch {}
                        }
                    }
                }
            } $script:ScratchRoot

            Assert-True $res.DetectedReparse
            Assert-True $res.StillReadOnly
            Assert-True $res.CanaryIntact
            Assert-True $res.DeleteBlocked
            Assert-True $res.RetentionSafe
            Assert-True $res.RollbackBlocked
        }

        It "Enforces BakPath validation, recovers OriginalPath on mid-way rollback failure, and cleans stale last-restore.json" {
            $rbHardStage = Join-Path $script:ScratchRoot "rbhard_stage"
            New-Item -ItemType Directory -Force -Path $rbHardStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $rbHardStage -Force
            $rbHardMod = Import-Module (Join-Path $rbHardStage "BackupCLI.psm1") -Force -PassThru

            $res = & $rbHardMod {
                param($scratch)
                $script:hostLog = @()
                function Write-Host {
                    param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
                    $script:hostLog += [string]$Object
                }

                $srcRoot = Join-Path $scratch "rbhard_src"
                $destRoot = Join-Path $scratch "rbhard_dest"
                $otherDir = Join-Path $scratch "rbhard_other"
                New-Item -ItemType Directory -Force -Path $srcRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null
                New-Item -ItemType Directory -Force -Path $otherDir | Out-Null

                $dirTarget = Join-Path $srcRoot "mydir"
                New-Item -ItemType Directory -Force -Path $dirTarget | Out-Null
                $dirFile = Join-Path $dirTarget "data.txt"
                [System.IO.File]::WriteAllText($dirFile, "v1-snap", (New-Object System.Text.UTF8Encoding($false)))

                $forgedWrongName = Join-Path $srcRoot "forged_file.txt"
                $forgedWrongParent = Join-Path $otherDir "mydir.bak_20261215120000"
                [System.IO.File]::WriteAllText($forgedWrongName, "bad", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($forgedWrongParent, "bad", (New-Object System.Text.UTF8Encoding($false)))

                # 1. Reject forged/mismatched BakPath
                $badMeta = [ordered]@{
                    restoredAt = (Get-Date).ToString("o")
                    source     = "forged"
                    entries    = @(
                        [ordered]@{ TargetName = "BadName"; OriginalPath = $dirTarget; BakPath = $forgedWrongName; Type = "Directory" },
                        [ordered]@{ TargetName = "BadParent"; OriginalPath = $dirTarget; BakPath = $forgedWrongParent; Type = "Directory" }
                    )
                }
                Write-Utf8Text -Path (Get-LastRestoreFilePath) -Content (ConvertTo-Json -InputObject $badMeta -Depth 4)
                $script:hostLog = @()
                undo-restore
                $forgedOut = $script:hostLog -join "`n"
                $forgedRejected = ($forgedOut -match "BadName") -and ($forgedOut -match "BadParent") -and ($forgedOut -match "does not match expected")
                Remove-Item -LiteralPath (Get-LastRestoreFilePath) -Force -ErrorAction SilentlyContinue

                # 2. Backup v1, overwrite to v2, restore (creates .bak_*), then inject Copy-Item failure mid-way
                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    activeProfile      = "default"
                    defaultDestination = $destRoot
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        DirT = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $dirTarget }
                    }
                    exporters          = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }
                Invoke-BackupExecution -Config $cfg
                $snap = @(Get-BackupSnapshots -DestinationRoot $destRoot)[0]

                [System.IO.File]::WriteAllText($dirFile, "v2-live", (New-Object System.Text.UTF8Encoding($false)))
                restore-cli -BackupFolder $snap.FullName
                $lrObj = Read-Utf8Text -Path (Get-LastRestoreFilePath) | ConvertFrom-Json
                $bakDirPath = [string]$lrObj.entries[0].BakPath

                # Override Copy-Item inside module scope to fail ONLY when restoring children from $bakDirPath -> $dirTarget
                $script:failBakPath = $bakDirPath
                $script:failDestPath = $dirTarget
                function Copy-Item {
                    param([string]$LiteralPath, [string]$Path, [string]$Destination, [switch]$Recurse, [switch]$Force, $ErrorAction)
                    $srcToCheck = if ($LiteralPath) { $LiteralPath } else { $Path }
                    if ($srcToCheck -and $srcToCheck.StartsWith($script:failBakPath, [System.StringComparison]::OrdinalIgnoreCase) -and $Destination -eq $script:failDestPath) {
                        throw "Simulated mid-way I/O failure"
                    }
                    Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
                }

                $script:hostLog = @()
                undo-restore
                $midWayOut = $script:hostLog -join "`n"
                Remove-Item Function:\Copy-Item -ErrorAction SilentlyContinue

                $recoveredOk = (Test-Path -LiteralPath $dirFile) -and ([System.IO.File]::ReadAllText($dirFile) -eq "v1-snap")
                $lastRestoreKeptOnFail = Test-Path -LiteralPath (Get-LastRestoreFilePath)

                # Clean real rollback afterwards restores pre-restore v2-live
                undo-restore
                $finalRolledBackV2 = (Test-Path -LiteralPath $dirFile) -and ([System.IO.File]::ReadAllText($dirFile) -eq "v2-live")

                # 3. Subsequent real restore creating 0 .bak_* must clear stale last-restore.json
                $staleMeta = [ordered]@{
                    restoredAt = (Get-Date).ToString("o")
                    source     = "stale"
                    entries    = @(
                        [ordered]@{ TargetName = "Stale"; OriginalPath = $dirTarget; BakPath = "$dirTarget.bak_20261215010101"; Type = "Directory" }
                    )
                }
                Write-Utf8Text -Path (Get-LastRestoreFilePath) -Content (ConvertTo-Json -InputObject $staleMeta -Depth 4)
                Remove-Item -LiteralPath $dirTarget -Recurse -Force
                restore-cli -BackupFolder $snap.FullName
                $staleCleaned = (-not (Test-Path -LiteralPath (Get-LastRestoreFilePath)))

                [PSCustomObject]@{
                    ForgedRejected      = $forgedRejected
                    RecoveryReported    = ($midWayOut -match "Original path was recovered from")
                    RecoveredLiveData   = ($recoveredOk -and $finalRolledBackV2)
                    LastRestoreKept     = $lastRestoreKeptOnFail
                    StaleMetaCleaned    = $staleCleaned
                }
            } $script:ScratchRoot

            Assert-True $res.ForgedRejected
            Assert-True $res.RecoveryReported
            Assert-True $res.RecoveredLiveData
            Assert-True $res.LastRestoreKept
            Assert-True $res.StaleMetaCleaned
        }

        It "Rejects Windows reserved device profile names and supports case-only profile rename" {
            $profHardStage = Join-Path $script:ScratchRoot "profhard_stage"
            New-Item -ItemType Directory -Force -Path $profHardStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $profHardStage -Force
            $profHardMod = Import-Module (Join-Path $profHardStage "BackupCLI.psm1") -Force -PassThru

            $res = & $profHardMod {
                param($scratch)
                $nullBad = Test-SafeProfileName "NUL"
                $conBad = Test-SafeProfileName "con"
                $comBad = Test-SafeProfileName "COM1"
                $lptBad = Test-SafeProfileName "lpt9"
                $dotBad = Test-SafeProfileName "bad.name"

                $baseWorkCfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = (Join-Path $scratch "pdest")
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{}
                    exporters          = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }

                $reservedThrew = $false
                try {
                    [void](New-BackupProfile -Name "CON" -CloneFromConfig $baseWorkCfg)
                } catch {
                    $reservedThrew = $true
                }

                [void](New-BackupProfile -Name "work" -CloneFromConfig $baseWorkCfg)
                [void](Set-ActiveProfileName -ProfileName "work")
                $renamed = Rename-BackupProfile -OldName "work" -NewName "Work"

                $fileEntry = Get-ChildItem -LiteralPath (Get-ProfilesDirectory) -Filter "*.json" | Where-Object { $_.Name -ieq "Work.json" } | Select-Object -First 1
                $exactCaseOnDisk = ($null -ne $fileEntry) -and ($fileEntry.Name -ceq "Work.json")
                $activeUpdated = ((Get-ActiveProfileName) -ceq "Work")

                [PSCustomObject]@{
                    ReservedFalse   = (-not $nullBad -and -not $conBad -and -not $comBad -and -not $lptBad -and -not $dotBad)
                    ReservedThrew   = $reservedThrew
                    RenamedName     = $renamed
                    ExactCaseOnDisk = $exactCaseOnDisk
                    ActiveUpdated   = $activeUpdated
                }
            } $script:ScratchRoot

            Assert-True $res.ReservedFalse
            Assert-True $res.ReservedThrew
            Assert-Equal $res.RenamedName "Work"
            Assert-True $res.ExactCaseOnDisk
            Assert-True $res.ActiveUpdated
        }

        It "Formats DateTime/DateTimeOffset metadata consistently and logs Profile=<name> across BACKUP, RETENTION, RESTORE, ROLLBACK, DELETE" {
            $auditStage = Join-Path $script:ScratchRoot "audit_stage"
            New-Item -ItemType Directory -Force -Path $auditStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $auditStage -Force
            $auditMod = Import-Module (Join-Path $auditStage "BackupCLI.psm1") -Force -PassThru

            $res = & $auditMod {
                param($scratch)
                function Write-Host { param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline) }

                # 1. Cross-version DateTime (PS 7+ ConvertFrom-Json) and InvariantCulture formatting
                $localDt = New-Object System.DateTime(2026, 12, 25, 14, 5, 0, [System.DateTimeKind]::Local)
                $utcDt = New-Object System.DateTime(2026, 12, 25, 14, 5, 0, [System.DateTimeKind]::Utc)
                $dto = [datetimeoffset]::Parse("2026-12-25T14:05:00+00:00", [System.Globalization.CultureInfo]::InvariantCulture)
                $fmtLocal = Format-MetadataTimestamp -Value $localDt -OutputFormat "yyyy-MM-dd HH:mm"
                $fmtUtc = Format-MetadataTimestamp -Value $utcDt -OutputFormat "yyyy-MM-dd HH:mm"
                $fmtDto = Format-MetadataTimestamp -Value $dto -OutputFormat "yyyy-MM-dd HH:mm"
                $fmtIso = Format-MetadataTimestamp -Value "2026-12-25T14:05:00" -OutputFormat "yyyy-MM-dd HH:mm"
                $fmtUs = Format-MetadataTimestamp -Value "12/25/2026 14:05:00" -OutputFormat "yyyy-MM-dd HH:mm"
                $expectedUtcLocal = $utcDt.ToLocalTime().ToString("yyyy-MM-dd HH:mm", [System.Globalization.CultureInfo]::InvariantCulture)

                # 2. Full lifecycle under custom profile 'DevWork'
                $destRoot = Join-Path $scratch "audit_dest"
                $srcFile = Join-Path $scratch "audit_src.txt"
                New-Item -ItemType Directory -Force -Path $destRoot | Out-Null
                [System.IO.File]::WriteAllText($srcFile, "v1", (New-Object System.Text.UTF8Encoding($false)))

                $baseDevCfg = [PSCustomObject]@{
                    initialized        = $true
                    defaultDestination = $destRoot
                    maxBackups         = 1
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        AuditFile = [PSCustomObject]@{ enabled = $true; type = "File"; source = $srcFile }
                    }
                    exporters          = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }
                [void](New-BackupProfile -Name "DevWork" -CloneFromConfig $baseDevCfg)

                backup-cli -Quick -Profile "DevWork"
                Start-Sleep -Milliseconds 1100
                backup-cli -Quick -Profile "DevWork"

                $snap = @(Get-BackupSnapshots -DestinationRoot $destRoot)[0]
                [System.IO.File]::WriteAllText($srcFile, "v2", (New-Object System.Text.UTF8Encoding($false)))
                restore-cli -BackupFolder $snap.FullName -Profile "DevWork"
                undo-restore -Profile "DevWork"
                remove-backup -Name $snap.Name -Profile "DevWork" -Force

                $logs = @(get-backup-log -Last 30)
                $hasBackup = @($logs | Where-Object { $_ -match "\[BACKUP\]" -and $_ -match "Profile=DevWork\b" }).Count -ge 1
                $hasRetention = @($logs | Where-Object { $_ -match "\[RETENTION\]" -and $_ -match "Profile=DevWork\b" }).Count -ge 1
                $hasRestore = @($logs | Where-Object { $_ -match "\[RESTORE\]" -and $_ -match "Profile=DevWork\b" }).Count -ge 1
                $hasRollback = @($logs | Where-Object { $_ -match "\[ROLLBACK\]" -and $_ -match "Profile=DevWork\b" }).Count -ge 1
                $hasDelete = @($logs | Where-Object { $_ -match "\[DELETE\]" -and $_ -match "Profile=DevWork\b" }).Count -ge 1

                [PSCustomObject]@{
                    FmtLocalOk   = ($fmtLocal -eq "2026-12-25 14:05")
                    FmtUtcOk     = ($fmtUtc -eq $expectedUtcLocal)
                    FmtDtoOk     = ($fmtDto -eq $expectedUtcLocal)
                    FmtIsoOk     = ($fmtIso -eq "2026-12-25 14:05")
                    FmtUsOk      = ($fmtUs -eq "2026-12-25 14:05")
                    HasBackup    = $hasBackup
                    HasRetention = $hasRetention
                    HasRestore   = $hasRestore
                    HasRollback  = $hasRollback
                    HasDelete    = $hasDelete
                }
            } $script:ScratchRoot

            Assert-True $res.FmtLocalOk
            Assert-True $res.FmtUtcOk
            Assert-True $res.FmtDtoOk
            Assert-True $res.FmtIsoOk
            Assert-True $res.FmtUsOk
            Assert-True $res.HasBackup
            Assert-True $res.HasRetention
            Assert-True $res.HasRestore
            Assert-True $res.HasRollback
            Assert-True $res.HasDelete
        }
    }

    Context "v0.3.0 Blank/Preset Profiles, Target Health, Snapshot Diff & Modular Export/Import" {
        It "Creates Blank and Preset profiles with existing-path filtering, isolated destination, and PROFILE audit logs" {
            $pStage = Join-Path $script:ScratchRoot "v021_prof_stage"
            New-Item -ItemType Directory -Force -Path $pStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $pStage -Force
            $pMod = Import-Module (Join-Path $pStage "BackupCLI.psm1") -Force -PassThru

            $res = & $pMod {
                param($scratch)
                $origAppData = $env:APPDATA
                $origLocal = $env:LOCALAPPDATA
                $fakeApp = Join-Path $scratch "v021_appdata"
                $fakeLocal = Join-Path $scratch "v021_local"
                New-Item -ItemType Directory -Force -Path (Join-Path $fakeApp "alacritty") | Out-Null
                New-Item -ItemType Directory -Force -Path $fakeLocal | Out-Null
                $env:APPDATA = $fakeApp
                $env:LOCALAPPDATA = $fakeLocal

                try {
                    $blankName = New-BackupProfile -Name "clean_blank" -Blank
                    $blankPath = Get-ProfileConfigPath -ProfileName $blankName
                    $blankCfg = (Read-Utf8Text -Path $blankPath) | ConvertFrom-Json

                    $presetName = New-BackupProfile -Name "term_preset" -Preset "TerminalGit"
                    $presetPath = Get-ProfileConfigPath -ProfileName $presetName
                    $presetCfg = (Read-Utf8Text -Path $presetPath) | ConvertFrom-Json

                    $minName = New-BackupProfile -Name "min_ps" -Preset "MinimalPowerShell"
                    $minCfg = (Read-Utf8Text -Path (Get-ProfileConfigPath -ProfileName $minName)) | ConvertFrom-Json

                    $logs = @(get-backup-log -Last 10 -Filter PROFILE)

                    [PSCustomObject]@{
                        BlankEmptyTargets   = (@($blankCfg.targets.PSObject.Properties).Count -eq 0)
                        BlankMaxBackups10   = ([int]$blankCfg.maxBackups -eq 10)
                        BlankCompressFalse  = ($blankCfg.compressZip -eq $false)
                        BlankNotifTrue      = ($blankCfg.notifications -eq $true)
                        BlankSchedDisabled  = ($blankCfg.scheduledBackup.enabled -eq $false -and $blankCfg.scheduledBackup.time -eq "02:00")
                        BlankIsolatedDest   = ($blankCfg.defaultDestination -eq "~/Documents/Backup-CLI/profiles/clean_blank")
                        PresetHasAlacritty  = ($null -ne $presetCfg.targets.PSObject.Properties["Alacritty"])
                        PresetSkipsOhMyPosh = ($null -eq $minCfg.targets.PSObject.Properties["OhMyPosh"])
                        PresetIsolatedDest  = ($presetCfg.defaultDestination -eq "~/Documents/Backup-CLI/profiles/term_preset")
                        ProfileLogsCount    = $logs.Count
                        HasBlankAudit       = (($logs -join "`n") -match "Profile=clean_blank \| Mode=Blank")
                        HasPresetAudit      = (($logs -join "`n") -match "Profile=term_preset \| Mode=Preset:TerminalGit")
                    }
                } finally {
                    $env:APPDATA = $origAppData
                    $env:LOCALAPPDATA = $origLocal
                }
            } $script:ScratchRoot

            Assert-True $res.BlankEmptyTargets
            Assert-True $res.BlankMaxBackups10
            Assert-True $res.BlankCompressFalse
            Assert-True $res.BlankNotifTrue
            Assert-True $res.BlankSchedDisabled
            Assert-True $res.BlankIsolatedDest
            Assert-True $res.PresetHasAlacritty
            Assert-True $res.PresetSkipsOhMyPosh
            Assert-True $res.PresetIsolatedDest
            Assert-True ($res.ProfileLogsCount -ge 3)
            Assert-True $res.HasBlankAudit
            Assert-True $res.HasPresetAudit
        }

        It "Detects OK, Missing, Locked, and ReparsePoint targets in Test-BackupTargetsHealth without modifying files" {
            $hStage = Join-Path $script:ScratchRoot "v021_health_stage"
            New-Item -ItemType Directory -Force -Path $hStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $hStage -Force
            $hMod = Import-Module (Join-Path $hStage "BackupCLI.psm1") -Force -PassThru

            $res = & $hMod {
                param($scratch)
                $srcDir = Join-Path $scratch "h_src"
                $destDir = Join-Path $scratch "h_dest"
                $linkTarget = Join-Path $scratch "h_junc_target"
                $juncPath = Join-Path $srcDir "junc_link"
                New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
                New-Item -ItemType Directory -Force -Path $destDir | Out-Null
                New-Item -ItemType Directory -Force -Path $linkTarget | Out-Null

                $okFile = Join-Path $srcDir "ok.txt"
                $lockFile = Join-Path $srcDir "locked.txt"
                $missingFile = Join-Path $srcDir "does_not_exist.txt"
                [System.IO.File]::WriteAllText($okFile, ("X" * 2048), (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($lockFile, "lock-bytes", (New-Object System.Text.UTF8Encoding($false)))

                $realJunc = $false
                try {
                    $null = New-Item -ItemType Junction -Path $juncPath -Value $linkTarget -ErrorAction Stop
                    $realJunc = $true
                } catch {
                    New-Item -ItemType Directory -Force -Path $juncPath | Out-Null
                    function Get-Item {
                        param([string]$LiteralPath, [string]$Path, [switch]$Force, $ErrorAction)
                        $ri = Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
                        if ($ri -and $ri.Name -eq "junc_link") {
                            return [PSCustomObject]@{
                                FullName      = $ri.FullName
                                Name          = $ri.Name
                                PSIsContainer = $true
                                Attributes    = ($ri.Attributes -bor [System.IO.FileAttributes]::ReparsePoint)
                                Length        = 0L
                            }
                        }
                        return $ri
                    }
                }

                $cfg = [PSCustomObject]@{
                    initialized        = $true
                    activeProfile      = "default"
                    defaultDestination = $destDir
                    maxBackups         = 5
                    compressZip        = $false
                    targets            = [PSCustomObject]@{
                        OkT     = [PSCustomObject]@{ enabled = $true; type = "File"; source = $okFile }
                        MissT   = [PSCustomObject]@{ enabled = $true; type = "File"; source = $missingFile }
                        LockT   = [PSCustomObject]@{ enabled = $true; type = "File"; source = $lockFile }
                        LinkT   = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $juncPath }
                    }
                    exporters          = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }
                Save-BackupConfig -Config $cfg -ProfileName "default"

                $fs = $null
                $health = $null
                try {
                    $fs = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    $health = Test-BackupTargetsHealth -Quiet
                } finally {
                    if ($fs) { $fs.Dispose() }
                    Remove-Item Function:\Get-Item -ErrorAction SilentlyContinue
                    if ($realJunc -and (Test-Path -LiteralPath $juncPath)) {
                        $null = cmd /c "rmdir `"$juncPath`""
                    }
                }

                $map = @{}
                foreach ($r in $health.Results) { $map[$r.Target] = $r }

                [PSCustomObject]@{
                    OkStatus       = $map["OkT"].Status
                    OkSizePositive = ($map["OkT"].SizeBytes -eq 2048)
                    MissStatus     = $map["MissT"].Status
                    LockStatus     = $map["LockT"].Status
                    LinkStatus     = $map["LinkT"].Status
                    TotalPositive  = ($health.TotalSizeBytes -ge 2048)
                    LockUntouched  = ([System.IO.File]::ReadAllText($lockFile) -eq "lock-bytes")
                }
            } $script:ScratchRoot

            Assert-Equal $res.OkStatus "OK"
            Assert-True $res.OkSizePositive
            Assert-Equal $res.MissStatus "Missing"
            Assert-Equal $res.LockStatus "Locked"
            Assert-Equal $res.LinkStatus "Warning: ReparsePoint"
            Assert-True $res.TotalPositive
            Assert-True $res.LockUntouched
        }

        It "Compares snapshots vs snapshots and vs live files across folder and zip archives cleanly" {
            $dStage = Join-Path $script:ScratchRoot "v021_diff_stage"
            New-Item -ItemType Directory -Force -Path $dStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $dStage -Force
            $dMod = Import-Module (Join-Path $dStage "BackupCLI.psm1") -Force -PassThru

            $res = & $dMod {
                param($scratch)
                $srcDir = Join-Path $scratch "diff_src"
                $appDir = Join-Path $srcDir "app"
                $destDir = Join-Path $scratch "diff_dest"
                New-Item -ItemType Directory -Force -Path $appDir | Out-Null
                New-Item -ItemType Directory -Force -Path $destDir | Out-Null

                $fKeep = Join-Path $appDir "keep.txt"
                $fMod  = Join-Path $appDir "mod.txt"
                $fDel  = Join-Path $appDir "del.txt"
                [System.IO.File]::WriteAllText($fKeep, "same", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($fMod, "v1", (New-Object System.Text.UTF8Encoding($false)))
                [System.IO.File]::WriteAllText($fDel, "bye", (New-Object System.Text.UTF8Encoding($false)))

                $cfg1 = [PSCustomObject]@{
                    initialized = $true; activeProfile = "default"; defaultDestination = $destDir; maxBackups = 5; compressZip = $true
                    targets = [PSCustomObject]@{ App = [PSCustomObject]@{ enabled = $true; type = "Directory"; source = $appDir } }
                    exporters = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }
                Save-BackupConfig -Config $cfg1 -ProfileName "default"
                Invoke-BackupExecution -Config $cfg1

                # Mutate live files: modify mod.txt, remove del.txt, add new.txt
                [System.IO.File]::WriteAllText($fMod, "v2-longer", (New-Object System.Text.UTF8Encoding($false)))
                Remove-Item -LiteralPath $fDel -Force
                $fNew = Join-Path $appDir "new.txt"
                [System.IO.File]::WriteAllText($fNew, "added", (New-Object System.Text.UTF8Encoding($false)))

                $cfg2 = [PSCustomObject]@{
                    initialized = $true; activeProfile = "default"; defaultDestination = $destDir; maxBackups = 5; compressZip = $false
                    targets = $cfg1.targets
                    exporters = $cfg1.exporters
                }
                Start-Sleep -Milliseconds 1100
                Invoke-BackupExecution -Config $cfg2

                $snaps = @(Get-BackupSnapshots -DestinationRoot $destDir)
                $zipSnap = $snaps | Where-Object { $_.IsZip } | Select-Object -First 1
                $dirSnap = $snaps | Where-Object { -not $_.IsZip } | Select-Object -First 1

                $beforeTemp = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter "BackupCLI_Restore_*" -ErrorAction SilentlyContinue).Count
                $snapDiff = Compare-BackupSnapshot -ReferenceSnapshot $zipSnap.FullName -DifferenceSnapshot $dirSnap.FullName -Quiet
                $liveDiff = Compare-BackupSnapshot -ReferenceSnapshot $zipSnap.FullName -AgainstLive -Quiet
                $afterTemp = @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter "BackupCLI_Restore_*" -ErrorAction SilentlyContinue).Count

                [PSCustomObject]@{
                    SnapAddedOk    = (@($snapDiff.Added | Where-Object { $_.Path -eq "App/new.txt" }).Count -eq 1)
                    SnapModifiedOk = (@($snapDiff.Modified | Where-Object { $_.Path -eq "App/mod.txt" }).Count -eq 1)
                    SnapRemovedOk  = (@($snapDiff.Removed | Where-Object { $_.Path -eq "App/del.txt" }).Count -eq 1)
                    LiveAddedOk    = (@($liveDiff.Added | Where-Object { $_.Path -eq "App/new.txt" }).Count -eq 1)
                    LiveModifiedOk = (@($liveDiff.Modified | Where-Object { $_.Path -eq "App/mod.txt" }).Count -eq 1)
                    LiveRemovedOk  = (@($liveDiff.Removed | Where-Object { $_.Path -eq "App/del.txt" }).Count -eq 1)
                    TempCleaned    = ($beforeTemp -eq $afterTemp)
                }
            } $script:ScratchRoot

            Assert-True $res.SnapAddedOk
            Assert-True $res.SnapModifiedOk
            Assert-True $res.SnapRemovedOk
            Assert-True $res.LiveAddedOk
            Assert-True $res.LiveModifiedOk
            Assert-True $res.LiveRemovedOk
            Assert-True $res.TempCleaned
        }

        It "Exports portable bundles with ~/ normalization & tools.json and enforces case-insensitive conflict policies on import" {
            $eStage = Join-Path $script:ScratchRoot "v021_exp_stage"
            New-Item -ItemType Directory -Force -Path $eStage | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot "BackupCLI.psm1") -Destination $eStage -Force
            $eMod = Import-Module (Join-Path $eStage "BackupCLI.psm1") -Force -PassThru

            $res = & $eMod {
                param($scratch)
                $script:hostLog = @()
                function Write-Host { param([object]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline) $script:hostLog += [string]$Object }

                # Verify exact prefix ~/ normalization (must NOT mangle C:\Users\Alice when HOME=C:\Users\Al)
                $origHome = $HOME
                $prefixSafe = $false
                try {
                    Set-Variable -Name HOME -Scope Global -Value "C:\Users\Al" -Force
                    $p1 = ConvertTo-PortableHomePath "C:\Users\Al\tools\cfg.json"
                    $p2 = ConvertTo-PortableHomePath "C:\Users\Alice\tools\cfg.json"
                    $prefixSafe = ($p1 -eq "~/tools/cfg.json") -and ($p2 -eq "C:\Users\Alice\tools\cfg.json")
                } finally {
                    Set-Variable -Name HOME -Scope Global -Value $origHome -Force
                }

                # Create a target inside a folder under $HOME? No: keep all I/O strictly inside $scratch!
                $srcDir = Join-Path $scratch "exp_src"
                $destDir = Join-Path $scratch "exp_dest"
                New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
                New-Item -ItemType Directory -Force -Path $destDir | Out-Null
                $cfgFile = Join-Path $srcDir "app.conf"
                [System.IO.File]::WriteAllText($cfgFile, "exported-v1", (New-Object System.Text.UTF8Encoding($false)))

                $workCfg = [PSCustomObject]@{
                    initialized = $true; defaultDestination = $destDir; maxBackups = 7; compressZip = $false
                    targets = [PSCustomObject]@{
                        AppConf = [PSCustomObject]@{ enabled = $true; type = "File"; source = $cfgFile }
                    }
                    exporters = [PSCustomObject]@{ WinGet = $false; Pip = $false; PowerShellModules = $false; Fonts = $false; UserEnvVars = $false }
                }
                [void](New-BackupProfile -Name "Work" -CloneFromConfig $workCfg)

                $bundleZip = Join-Path $scratch "work_bundle.zip"
                $expRes = Export-BackupBundle -DestinationPath $bundleZip -Profile "Work" -IncludeConfig -IncludeFiles -IncludeTools -CompressZip

                # Verify bundle contents (profile.manifest.json, snapshot/, tools.json)
                $extractVerify = Join-Path $scratch "bundle_verify"
                [System.IO.Directory]::CreateDirectory($extractVerify) | Out-Null
                Expand-ZipArchiveSafe -ZipPath $bundleZip -DestinationRoot $extractVerify
                $hasProfileMan = Test-Path -LiteralPath (Join-Path $extractVerify "profile.manifest.json")
                $hasToolsJson = Test-Path -LiteralPath (Join-Path $extractVerify "tools.json")
                $hasSnapMan = Test-Path -LiteralPath (Join-Path $extractVerify "snapshot\manifest.json")

                # Inject mock winget package into tools.json inside an unzipped bundle copy to test DryRun command preview deterministically
                $toolsEdit = (Read-Utf8Text -Path (Join-Path $extractVerify "tools.json")) | ConvertFrom-Json
                $toolsEdit.managers.winget.packages = @("Git.Git")
                Write-Utf8Text -Path (Join-Path $extractVerify "tools.json") -Content (ConvertTo-Json -InputObject $toolsEdit -Depth 6)

                # Case-insensitive conflict: profile 'Work' exists, bundle claims 'Work', try importing with -TargetProfile 'work'
                # 1) Abort without -OnConflict
                $script:hostLog = @()
                $abortRes = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work"
                $abortErr = ($script:hostLog -join "`n") -match "Profile conflict"

                # 2) Abort on Overwrite without -Force
                $script:hostLog = @()
                $noForceRes = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work" -OnConflict "Overwrite"
                $noForceErr = ($script:hostLog -join "`n") -match "requires -Force"

                # 3) DryRun with Rename & tools command preview (must not mutate live file or create Work_imported)
                [System.IO.File]::WriteAllText($cfgFile, "live-v2", (New-Object System.Text.UTF8Encoding($false)))
                $script:hostLog = @()
                $dryImp = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work" -OnConflict "Rename" -DryRun
                $dryPreviewOut = $script:hostLog -join "`n"
                $dryNoMutate = ([System.IO.File]::ReadAllText($cfgFile) -eq "live-v2") -and (-not (Test-Path -LiteralPath (Get-ProfileConfigPath -ProfileName "work_imported")))

                # 4) Rename conflict import (restores files + creates work_imported + supports undo-restore)
                $renImp = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work" -OnConflict "Rename" -SkipTools
                $restoredByImport = ([System.IO.File]::ReadAllText($cfgFile) -eq "exported-v1")
                $renamedCreated = Test-Path -LiteralPath (Get-ProfileConfigPath -ProfileName "work_imported")
                undo-restore
                $undoneAfterImport = ([System.IO.File]::ReadAllText($cfgFile) -eq "live-v2")

                # 5) SkipConfig import (keeps Work config intact, restores files)
                $skipImp = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work" -OnConflict "SkipConfig" -SkipTools
                $skipRestored = ([System.IO.File]::ReadAllText($cfgFile) -eq "exported-v1")

                # 6) Overwrite -Force creates .bak_<timestamp> backup of existing Work.json
                $owImp = Import-BackupBundle -BundlePath $extractVerify -TargetProfile "work" -OnConflict "Overwrite" -Force -SkipTools
                $workBakFiles = @(Get-ChildItem -LiteralPath (Get-ProfilesDirectory) -File -Filter "Work.json.bak_*")

                $logs = @(get-backup-log -Last 30)
                $hasExportLog = (@($logs | Where-Object { $_ -match "\[EXPORT\]" -and $_ -match "Profile=Work\b" }).Count -ge 1)
                $hasImportLog = (@($logs | Where-Object { $_ -match "\[IMPORT\]" -and $_ -match "Profile=" }).Count -ge 1)

                [PSCustomObject]@{
                    PrefixSafe       = $prefixSafe
                    BundleCreated    = ($null -ne $expRes -and (Test-Path -LiteralPath $bundleZip))
                    BundlePartsOk    = ($hasProfileMan -and $hasToolsJson -and $hasSnapMan)
                    AbortNoPolicy    = ($null -eq $abortRes -and $abortErr)
                    AbortNoForce     = ($null -eq $noForceRes -and $noForceErr)
                    DryRunOk         = ($dryNoMutate -and ($dryPreviewOut -match "\[INSTALL CMD\] winget install --id `"Git\.Git`""))
                    RenameOk         = ($null -ne $renImp -and $renamedCreated -and $restoredByImport -and $undoneAfterImport)
                    SkipConfigOk     = ($null -ne $skipImp -and $skipImp.ConfigAction -eq "Skipped(Conflict)" -and $skipRestored)
                    OverwriteBakOk   = ($null -ne $owImp -and $workBakFiles.Count -ge 1)
                    AuditLogsOk      = ($hasExportLog -and $hasImportLog)
                }
            } $script:ScratchRoot

            Assert-True $res.PrefixSafe
            Assert-True $res.BundleCreated
            Assert-True $res.BundlePartsOk
            Assert-True $res.AbortNoPolicy
            Assert-True $res.AbortNoForce
            Assert-True $res.DryRunOk
            Assert-True $res.RenameOk
            Assert-True $res.SkipConfigOk
            Assert-True $res.OverwriteBakOk
            Assert-True $res.AuditLogsOk
        }
    }
}
