# Changelog

All notable changes to this project will be documented in this file.

## [0.3.0] - 2026-12-15

### Added
- Release version display (`Backup-CLI v0.3.0`) in the main interactive TUI header powered by `$script:BackupCliVersion`.
- Blank profile creation (`New-BackupProfile -Blank`) and environment preset templates (`-Preset MinimalPowerShell | TerminalGit | Blank`) filtered to paths that exist locally, plus template selection in the TUI (`Show-ProfileMenuInteractive`) and clean `0 targets configured` guidance.
- Read-only target health check (`Test-BackupTargetsHealth` and TUI **Target Health Check**) reporting existence, `ReparsePoint` / `Broken Link` warnings, read-only file lock detection, and estimated backup size.
- Read-only snapshot diff / inspect (`Compare-BackupSnapshot` and TUI **Snapshot Diff / Inspect**) supporting Snapshot vs. Snapshot and Snapshot vs. Live Local Files across folder and `.zip` snapshots with SHA-256 change detection and size deltas.
- Modular bundle export and import (`Export-BackupBundle`, `Import-BackupBundle`, and TUI **Export Backup Bundle** / **Import Backup Bundle**) with `~/` portable home-path normalization, read-only `tools.json` inventory (`git`, `winget`, `npm`), Quick Default (`Enter`) export selection, tool install command previews (`-DryRun` / `-SkipTools`), and `OrdinalIgnoreCase` profile conflict protection (`Rename`, `SkipConfig`, `Overwrite` with `.bak_<timestamp>` backup).
- Audit log tracking for `EXPORT` and `IMPORT` events with `Profile=<name>` metadata.

## [0.2.0] - 2026-12-15

### Added
- Multi-configuration profile management (`profiles/<name>.json`, TUI Switch Profile, and `-Profile` parameter on `backup-cli` and `restore-cli`).
- Safe snapshot deletion (`Remove-BackupSnapshot` / `remove-backup`) with `-DryRun`, `-WhatIf`, confirmation prompts, root-boundary validation, and `DELETE` audit logging.
- Rollback support (`Undo-LastRestore` / `undo-restore`) using `.bak_<timestamp>` backups recorded in `last-restore.json`, with `.pre_rollback_<timestamp>` failure recovery.

### Security & Compatibility
- Blocked recursive traversal across NTFS junctions and symbolic links (`ReparsePoint`) in deletion, retention, and rollback routines.
- Enforced same-directory `.bak_<timestamp>` matching, Windows reserved device name checks (`CON`, `NUL`, `AUX`, `COM1`-`COM9`, `LPT1`-`LPT9`), and `-LiteralPath` handling for wildcard/Unicode paths.
- Standardized ISO-8601 / `[datetime]` formatting across Windows PowerShell 5.1 and PowerShell 7+ and included `Profile=<name>` in audit log entries.

## [0.1.0] - 2026-12-15

### Added
- Initial release of Backup-CLI zero-dependency PowerShell TUI module (`backup-cli`, `restore-cli`, `get-backup-log`).
