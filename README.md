# Backup-CLI

[![CI](https://github.com/Phanta-Lordon/Backup-CLI/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Phanta-Lordon/Backup-CLI/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Phanta-Lordon/Backup-CLI)](https://github.com/Phanta-Lordon/Backup-CLI/releases/latest)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE?logo=powershell&logoColor=white)

A lightweight, zero-dependency PowerShell **Terminal UI (TUI)** tool to back up and restore your Windows terminal environment.

## Features
- **Quick Start & Auto-Discovery**: On first launch, Backup-CLI guides you to set a default backup folder and automatically scans your machine for installed terminal tools.
- **Interactive TUI**: Navigate menus, toggle backup targets, add custom files or folders via **Add Custom Target**, switch configuration profiles, delete snapshots, undo the last restore, inspect activity logs, and manage scheduled backups using only your keyboard.
- **Multi-Configuration Profiles**: Keep `backup.config.json` as the `default` profile and manage separate profiles under `profiles/<name>.json` via **Switch Profile** in the TUI or `-Profile <name>` on `backup-cli` / `restore-cli`.
- **Safe Snapshot Deletion**: Delete individual snapshot folders or `.zip` archives via **Delete Backup Snapshot** or `remove-backup` (`Remove-BackupSnapshot`) with strict destination-root containment, snapshot naming validation, `-DryRun` / `-WhatIf`, confirmation prompts, and `DELETE` audit logging.
- **Rollback Last Restore**: Automatically records `.bak_*` target backups in `last-restore.json` during restores and lets you revert Target files/directories via **Undo Last Restore** or `undo-restore` (`Undo-LastRestore`) with `-DryRun` / `-WhatIf` preview support.
- **Pre-Execution Preview & Dry-Run**: Displays an impact preview before running a backup (including old snapshots that Retention will delete) or restore (including target paths and `.bak_*` backup copies), with `-DryRun` / `-WhatIf` support on the CLI.
- **Activity & Audit Logging**: Records backup snapshots, Retention deletions, manual snapshot deletions, restore actions (with `.bak_*` paths), rollbacks, schedule changes, and `-Quick` / Scheduled runs in `backup-cli.log` (excluded by `.gitignore`), viewable via `View Activity Log` or `get-backup-log`.
- **Snapshot Metadata & Size Inspector**: The restore list displays each snapshot's total size (KB / MB), item count, creation timestamp, and source host, inspecting `.zip` archives directly from memory without extracting them to disk until selected.
- **Selective Restore & Preview**: Selecting a snapshot folder or `.zip` archive in the TUI displays its metadata and manifest items so you can check/uncheck specific Targets or Exporters before restoring.
- **Scheduled Auto-Backup**: Configure Daily or Weekly silent background backups (`backup-cli -Quick -Scheduled` with `-WindowStyle Hidden`) via Windows Task Scheduler directly from the TUI (typically requires no Administrator privileges).
- **Automatic Retention (`maxBackups`)**: Keeps the newest `maxBackups` snapshots (default `5`; set `0` for unlimited) and automatically removes older `backup_*` folders and `backup_*.zip` archives after each backup.
- **Optional Zip Packaging (`compressZip`)**: Toggle `.zip` archive creation right from the TUI (preserving dotfiles and empty directories) and restore directly from `.zip` snapshots via the TUI or `restore-cli` (with Zip Slip path validation).
- **Modular & Safe**: Back up only what you need. `UserEnvVars` is disabled by default to prevent leaking API keys or tokens, and restoring automatically creates `.bak_<timestamp>` copies before overwriting existing configs.
- **Zero Dependencies**: Pure PowerShell module compatible with Windows PowerShell 5.1 and PowerShell 7+.

## Auto-Detected Tools & Exporters
- **Configs**: Windows Terminal, PowerShell (`$PROFILE`), Yazi, Git (`.gitconfig`), SSH (`config`), WSL (`.wslconfig`), Neovim, Starship, Oh My Posh, WezTerm, Alacritty, VS Code, and custom user-defined files or directories.
- **Exporters**: WinGet package manifest, Python `pip` requirements, PowerShell modules, user-installed fonts (with `HKCU` registry registration on restore), and (optional) User environment variables (with cross-machine `$HOME` path remapping on restore).

## Installation
```powershell
git clone https://github.com/Phanta-Lordon/Backup-CLI.git
cd Backup-CLI
.\install.ps1
```

## Usage

### Launch Interactive TUI (Recommended)
Simply run `backup-cli` with no arguments. First-time users will enter the **Quick Start** wizard automatically:
```powershell
backup-cli
```

**TUI Keyboard Controls:**
- `Up` / `Down` / `Home` / `End`: Move cursor
- `Right`: Open submenu or next-level screen only (ignored on direct-execution actions to prevent accidental triggers)
- `Enter`: Confirm or execute the selected action
- `Left` / `Esc` / `Q`: Go back, cancel, or exit
- `Space`: Toggle item selection (multi-select lists)
- `A`: Toggle all items (multi-select lists)

### Quick / Headless Backup, Profiles & Dry-Run
Run a backup immediately using your active or named profile, or preview without writing/deleting files:
```powershell
backup-cli -Quick
backup-cli -Quick -Profile work
backup-cli -Quick -DryRun
backup-cli -Quick -WhatIf
backup-cli -DryRun
```

### Direct Restore, Rollback & Snapshot Deletion
```powershell
# Preview restore impact without modifying files
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000.zip" -DryRun
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000"
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000.zip" -Only PowerShell,GitConfig -Profile work
restore-cli "C:\Users\<user>\Documents\Backup-CLI\backup_20261215_093000" -SkipPackages

# Preview or roll back the last restore's .bak_* target backups
undo-restore -DryRun
undo-restore

# Safely delete a specific snapshot (with -DryRun or -Force)
remove-backup -Name "backup_20261215_093000.zip" -DryRun
remove-backup -Name "backup_20261215_093000.zip" -Force
```

### Query Activity Log
```powershell
# View the latest 20 audit log entries
get-backup-log
# Filter log entries (e.g. BACKUP, RESTORE, RETENTION, DELETE, ROLLBACK, ERROR)
get-backup-log -Last 10 -Filter RETENTION
```

## Running Tests
Backup-CLI includes a Pester test suite (compatible with Pester v3 and v5) covering discovery, backups, `.zip` inspection, retention, profiles, safe snapshot deletion, rollback recovery, selective restore, dry-run previews, activity logging, error resilience, and scheduled task integration:
```powershell
Invoke-Pester -Path .\tests\BackupCLI.Tests.ps1
```

## License
MIT
