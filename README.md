# Codex Backup and Restore

Back up local Codex data, restore a snapshot or merge chat histories on Windows. Use Windows PowerShell 5.1 and Robocopy. Chat merging also requires a compatible Codex app server.

## Quick start

1. Put this folder on storage that survives a rollback, outside the folders being backed up. For a VM, open the shared folder from the guest. Windows resolves the account and destinations on the computer running the launcher.
2. Exit ChatGPT and the Codex CLI. Double-click **Codex Backup and Restore.cmd**.
3. Choose **B** and wait for **BACKUP VERIFIED**. Choose **O** to see the backups. Each snapshot includes the source computer name and local timestamp.
4. To restore, install the same or a newer app version and close it. Use **R** for the latest verified timestamp or **M** to select a backup. Check the source machine and every destination. Enter **Y** to replace those folders.
5. After **RESTORE COMPLETE**, review paths in config.toml, reopen the app, sign in if needed and check recent chats and project files. Reopen relocated workspaces from their new locations. Old paths in settings, databases and chat history are preserved.

The launcher creates `backups\` beside itself. Git ignores this directory. Keep a separate copy before deleting the checkout or cleaning ignored files. Backups may contain credentials, private conversations and project files. Use trusted storage and restore only trusted backups.

## What is included

| Backup folder | Destination on this PC |
| --- | --- |
| Codex-home | CODEX_HOME if configured, otherwise %USERPROFILE%\.codex |
| AppData-Roaming\Codex | %APPDATA%\Codex |
| Documents\ChatGPT | ChatGPT under the Windows Documents folder |
| Documents\Codex | Codex under the Windows Documents folder |

Optional folders are included when present. The catalog also recognizes the older profile-based layout. A full restore replaces each selected directory as a unit. Use local drive paths for restore targets. For a redirected network Documents folder, check the preview first. The restore helper rejects UNC targets.

## Verification and recovery

**V** compares new backups against their saved SHA-256 file hashes and directory list. Legacy copies without hashes get a layout and marker check only. Robocopy checks the copies before the completion marker is written. Incomplete timestamped copies are excluded from selection. Linked content can prevent checksum verification. Use a short backup root if the file system or application rejects deep paths.

During restore, each folder is staged and checked before activation. To undo a restore, close the apps, move each activated folder aside and rename its printed `.before-codex-restore-` sibling to the original name. For a previously absent folder, just move the restored folder aside.

**C** previews a chat-only merge. Missing chats are imported. A longer matching history replaces the active version after verification, preserving the shorter copy in the archive. Diverging versions stay separate. Check skipped chats and retain the source backup. After an interrupted import, select the same backup again to retry.

## PowerShell

Run from the checkout in a separate Windows PowerShell window. The first example previews a restore. The second opens a picker in another backup collection. The third checks a single snapshot.

```powershell
.\scripts\Restore-Codex.ps1
.\scripts\Restore-Codex.ps1 -BackupRoot 'D:\Backups' -ChooseBackup
.\scripts\Verify-Codex.ps1 -BackupPath 'D:\Backups\20260101-120000000-Codex-PC'
```

Use `-BackupRoot` with Backup-Codex.ps1 to write to an existing alternate folder. Use `-BackupPath` with Restore-Codex.ps1 or Merge-CodexChats.ps1 to preview a specific backup. Add `-Apply` only after reviewing that exact selection. For projects outside the standard folders, pass an array of paths with `-AdditionalProject` during backup and supply the corresponding destinations in the same order during restore. See SOURCE-PATHS.txt inside the snapshot.

Keep the checkout outside Codex home. If using SKILL.md from an installed skill directory, point the skill at this external checkout.
