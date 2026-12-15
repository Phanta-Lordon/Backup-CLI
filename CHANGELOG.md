# Changelog

All notable changes to this project will be documented in this file.

## [0.2.0] - 2026-12-15

### Added
- Multi-configuration profile management (profiles/<name>.json, TUI Switch Profile, and -Profile parameter on ackup-cli and estore-cli).
- Safe snapshot deletion (Remove-BackupSnapshot / emove-backup) with -DryRun, -WhatIf, confirmation prompts, root-boundary validation, and DELETE audit logging.
- Rollback support (Undo-LastRestore / undo-restore) using .bak_<timestamp> backups recorded in last-restore.json, with .pre_rollback_<timestamp> failure recovery.

### Security & Compatibility
- Blocked recursive traversal across NTFS junctions and symbolic links (ReparsePoint) in deletion, retention, and rollback routines.
- Enforced same-directory .bak_<timestamp> matching, Windows reserved device name checks (CON, NUL, AUX, COM1-COM9, LPT1-LPT9), and -LiteralPath handling for wildcard/Unicode paths.
- Standardized ISO-8601 / [datetime] formatting across Windows PowerShell 5.1 and PowerShell 7+ and included Profile=<name> in audit log entries.

## [0.1.0] - 2026-12-15

### Added
- Initial release of Backup-CLI zero-dependency PowerShell TUI module (ackup-cli, estore-cli, get-backup-log).