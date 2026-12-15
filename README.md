# Backup-CLI

[![CI](https://github.com/Phanta-Lordon/Backup-CLI/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Phanta-Lordon/Backup-CLI/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Phanta-Lordon/Backup-CLI)](https://github.com/Phanta-Lordon/Backup-CLI/releases/latest)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE?logo=powershell&logoColor=white)

Backup-CLI (`v0.3.0`) is a lightweight, zero-dependency PowerShell module and keyboard-driven Terminal UI (TUI) for backing up, inspecting, transferring, and restoring your Windows terminal environment.

## Requirements & Compatibility
- **OS**: Windows
- **PowerShell**: Windows PowerShell 5.1 and PowerShell 7+
- **Dependencies**: None (uses built-in PowerShell cmdlets and standard .NET APIs)

## Installation
```powershell
git clone https://github.com/Phanta-Lordon/Backup-CLI.git
cd Backup-CLI
.\install.ps1
```

`install.ps1` preserves your `$PROFILE` encoding (or creates it as UTF-8 without BOM), registers `Import-Module '<path>\BackupCLI.psm1' -Force -DisableNameChecking` idempotently, and loads the module immediately so `backup-cli` is ready to run.

## Core Workflows & Features

### 1. Quick Start, Auto-Discovery & Interactive TUI
- Launching `backup-cli` for the first time runs the **Quick Start** wizard, prompts for a default backup destination (default: `~/Documents/Backup-CLI`), and scans for installed terminal tools.
- The TUI main header displays `Backup-CLI v0.3.0 - Terminal Environment Manager [<activeProfile>]` and supports full keyboard navigation without CLI flags.
- **Auto-Detected Config Targets**: Windows Terminal, PowerShell (`$PROFILE`), Yazi, Git (`.gitconfig`), SSH (`~/.ssh/config`), WSL (`.wslconfig`), Neovim, Starship, Oh My Posh, WezTerm, Alacritty, VS Code, OfficeTextView, plus custom user-added files or directories (**Add Custom Target**).
- **Exporters**:
  - `WinGet` (`winget export` / `winget import`)
  - `Pip` (`python -m pip freeze` / `pip install -r`)
  - `PowerShellModules` (`Get-InstalledModule` / `Install-Module -Scope CurrentUser`)
  - `Fonts` (user `.ttf`/`.otf`/`.ttc` fonts with `HKCU` registry registration on restore)
  - `UserEnvVars` (disabled by default to avoid exposing secrets; remaps old `$HOME` prefixes on path boundaries and merges `Path` entries without overwriting existing segments on restore)

### 2. Multi-Configuration Profiles & Templates
- `backup.config.json` stores the `default` profile and tracks `activeProfile`. Additional profiles live under `profiles/<name>.json`.
- Create profiles by cloning the current config, starting `-Blank` (`0` targets, `maxBackups = 10`, isolated destination `~/Documents/Backup-CLI/profiles/<name>`), or using built-in presets (`MinimalPowerShell`, `TerminalGit`) filtered to paths that exist locally.
- Profile names enforce `^[A-Za-z0-9_-]+$`, block Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`-`COM9`, `LPT1`-`LPT9`), prevent deleting/renaming `default` or the last remaining profile, and support case-only renames on NTFS.

### 3. Snapshots, Retention, Zip Packaging & Scheduled Backups
- **Compression (`compressZip`)**: Optional `.zip` packaging (`backup_YYYYMMDD_HHMMSS.zip`) implemented with `.NET ZipFile` so dotfiles and empty directories are preserved on both PowerShell 5.1 and 7+. If compression fails, the uncompressed snapshot folder is preserved.
- **Retention (`maxBackups`)**: Keeps the newest `maxBackups` snapshots (`5` by default; `10` for `-Blank`/`-Preset`; `0` for unlimited) and prunes older `backup_*` folders and `backup_*.zip` archives after each backup.
- **In-Memory Snapshot Inspector**: The restore list reads `manifest.json` from `.zip` snapshots in memory (via `ZipFile::OpenRead`) to show total size (KB/MB), item count, timestamp, and source host without extracting archives first.
- **Scheduled Auto-Backup**: Configure Daily or Weekly background runs (`Start-BackupCli -Quick -Scheduled` with `-WindowStyle Hidden` and `RunLevel Limited`) under the task name `Backup-CLI Auto Backup` via Windows Task Scheduler.

### 4. Selective Restore, Rollback & Safe Snapshot Deletion
- **Selective Restore & Preview**: Pick specific Targets/Exporters in the TUI (or `-Only` on CLI), review the impact preview (`-DryRun` / `-WhatIf`), and automatically create `.bak_<timestamp>` copies before overwriting existing targets.
- **Rollback Last Restore (`Undo-LastRestore` / `undo-restore`)**: Uses `last-restore.json` to roll back Target files/directories from `.bak_*` backups (package installers are not rolled back). Saves current targets to `.pre_rollback_<timestamp>` first and automatically recovers `OriginalPath` if a mid-way rollback copy fails. Stale `last-restore.json` entries are cleared when a subsequent real restore creates zero `.bak_*` files.
- **Safe Snapshot Deletion (`Remove-BackupSnapshot` / `remove-backup`)**: Deletes only top-level snapshots directly inside the active/selected profile destination root matching `^backup_\d{8}_\d{6}(_\d+)?(\.zip)?$`.

### 5. Health Check, Snapshot Diff & Portable Bundles
- **Target Health Check (`Test-BackupTargetsHealth`)**: Read-only audit reporting `OK`, `Missing`, `Broken Link`, `Warning: ReparsePoint`, read-lock status (`Locked`), and estimated size.
- **Snapshot Diff (`Compare-BackupSnapshot`)**: Compares two snapshots (`SnapshotVsSnapshot`) or a snapshot against live local files (`-AgainstLive` / `SnapshotVsLive`) using SHA-256 content hashes to list `Added`, `Modified`, `Removed`, and byte deltas.
- **Modular Export / Import (`Export-BackupBundle` / `Import-BackupBundle`)**: Packages selectable modules (`profile.manifest.json` with `~/` home-prefix normalization, `snapshot/`, and read-only `tools.json` inventory for `git`/`winget`/`npm`). Imports validate `OrdinalIgnoreCase` profile collisions (`Rename`, `SkipConfig`, `Overwrite -Force`) and preview tool installation commands before execution.

## TUI Keyboard Controls
- `Up` / `Down` / `Home` / `End`: Move selection cursor
- `Right`: Enter submenu or next-level screen only (ignored on direct-execution actions to avoid accidental runs)
- `Enter`: Confirm or execute the selected option
- `Left` / `Esc` / `Q`: Go back, cancel, or exit
- `Space`: Toggle item checkbox in multi-select lists
- `A`: Select all / deselect all in multi-select lists

## CLI Usage & Examples

### Backup & TUI (`Start-BackupCli` / `backup-cli`)
```powershell
# Launch interactive TUI (runs Quick Start on first launch)
backup-cli

# Run immediate non-interactive backup for active or named profile
backup-cli -Quick
backup-cli -Quick -Profile work

# Preview backup and retention changes without modifying or deleting files
backup-cli -DryRun
backup-cli -Quick -DryRun -Profile work
backup-cli -Quick -WhatIf
```

### Restore (`Restore-BackupCli` / `restore-cli`)
```powershell
# Preview restore actions and .bak_* paths without writing files
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000.zip" -DryRun

# Restore all items, specific items (-Only), or skip package managers (-SkipPackages)
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000.zip"
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000.zip" -Only PowerShell,GitConfig
restore-cli "backup_20261215_093000.zip" -Profile work -SkipPackages
```

### Snapshot Deletion & Rollback (`Remove-BackupSnapshot`, `Undo-LastRestore`)
```powershell
# Preview or permanently delete a snapshot inside the profile's destination root
remove-backup -Name "backup_20261215_093000.zip" -DryRun
remove-backup -Name "backup_20261215_093000.zip" -Profile work -Force
remove-backup -Path "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000" -Force

# Preview or roll back the last restore's Target .bak_* backups
undo-restore -DryRun
undo-restore
undo-restore -Profile work
```

### Target Health & Snapshot Diff (`Test-BackupTargetsHealth`, `Compare-BackupSnapshot`)
```powershell
# Check local target health without modifying files
Test-BackupTargetsHealth
Test-BackupTargetsHealth -Profile work -Quiet

# Compare a snapshot against live local files or against another snapshot
Compare-BackupSnapshot -ReferenceSnapshot "backup_20261215_093000.zip" -AgainstLive
Compare-BackupSnapshot -ReferenceSnapshot "backup_20261214_090000.zip" -DifferenceSnapshot "backup_20261215_093000.zip" -Profile work
```

### Portable Bundles (`Export-BackupBundle`, `Import-BackupBundle`)
```powershell
# Export portable config + snapshot files + tools.json inventory
Export-BackupBundle -DestinationPath ".\work_bundle.zip" -Profile work -IncludeConfig -IncludeFiles -IncludeTools -CompressZip

# Preview bundle import and tool installation commands
Import-BackupBundle -BundlePath ".\work_bundle.zip" -OnConflict Rename -DryRun

# Import with explicit conflict policy (Rename, SkipConfig, or Overwrite -Force)
Import-BackupBundle -BundlePath ".\work_bundle.zip" -TargetProfile work_migrated -OnConflict Rename -SkipTools
Import-BackupBundle -BundlePath ".\work_bundle.zip" -OnConflict Overwrite -Force -SkipTools
```

### Activity Log (`Get-BackupCliLog` / `get-backup-log`)
```powershell
# Show the latest 20 audit log entries (reverse chronological)
get-backup-log

# Filter entries by action, profile, or status
get-backup-log -Last 30 -Filter RETENTION
```

## Safety & Audit Behavior
- **Audit Trail (`backup-cli.log`)**: Every `BACKUP`, `RESTORE`, `RETENTION`, `DELETE`, `ROLLBACK`, `PROFILE`, `SCHEDULE`, `CONFIG`, `EXPORT`, and `IMPORT` operation is logged with ISO-8601 timestamp, trigger (`Interactive`, `CLI`, `Quick`, `DryRun`, `Scheduled`), status (`OK`, `WARN`, `ERROR`), and details (including `Profile=<name>`).
- **Path & Archive Validation**: Blocks Zip Slip entries (rooted paths or `..` traversal), unsafe target/profile names, non-rooted or drive-root restore destinations, and forged rollback `.bak_*` paths outside the original parent directory.
- **ReparsePoint Guardrails**: Iteratively detects `FileAttributes.ReparsePoint` (NTFS junctions and symlinks) without `-Recurse` traversal so deletion, retention, rollback, and bundle export never delete or follow linked external directories.
- **Partial Failure Resilience**: Single-target or exporter failures are captured with actionable `[ERROR]` / `Hint:` output while remaining items finish, reporting `Summary: X succeeded, Y skipped, Z failed`.
- **Git Hygiene**: Runtime state files (`backup.config.json`, `profiles/`, `last-restore.json`, `backup-cli.log`, `*.bak*`, `user_env_vars.json`, `backup_*/`, `backup_*.zip`) are excluded by `.gitignore`.

## Testing & CI
Run the Pester test suite locally (compatible with Pester v3 and v5):

```powershell
$ProgressPreference = "SilentlyContinue"
Invoke-Pester -Path .\tests\BackupCLI.Tests.ps1
```

GitHub Actions (`.github/workflows/ci.yml`) runs AST syntax validation, pure ASCII verification, and all 34 Pester test cases on `windows-latest` across both `powershell` (5.1) and `pwsh` (7+).

## License
MIT
