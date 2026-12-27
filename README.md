# Codex Backup and Restore

A Windows utility for backing up, restoring and merging local OpenAI Codex conversations and workspaces across machines and virtual environments.

## Versions and updates

See the [changelog](CHANGELOG.md) and [GitHub Releases](https://github.com/nikita-1m/codex-restore-tools/releases). Extract the entire release, including `VERSION` and `scripts`. Keep your existing `backups` and `logs` folders.

The launcher and backup and merge logs read the tool version from [VERSION](VERSION). New backups include a checksummed `TOOL-VERSION.txt` in the backup root or inside `Backup.zip`. This label identifies the tool that created the backup. It does not determine the backup format. Older backups do not require the label.

## Why I built this

I built this tool while working with virtual machines for automated testing of desktop applications. Frequently reverting VMs to earlier snapshots meant losing local Codex conversations, configurations and project files created since the snapshot.

I wanted a way to preserve my work between rollbacks and transfer conversations between my VM and host machine without losing progress on either.

## Features

- Create timestamped backups with SHA-256 integrity verification.
- Restore previous backups with the option to roll back changes.
- Merge conversation histories between machines while avoiding duplicates.
- Automatically detect Windows user directories and Codex installations.
- Preview restore and merge operations before applying changes.
- Resume interrupted chat imports.

## Temporary files and merge logs

Backup and restore skip temporary merge staging folders. A confirmed merge also cleans up abandoned staging folders containing only recognized plugin cache files. Pending imports and pre-restore snapshots are preserved. A cleanup warning after successful verification does not invalidate the result.

Each merge writes a timestamped log under `logs` with the selection, planned and verified chat IDs, warnings, errors and cleanup results. Logs may contain local paths and chat titles. Review them before sharing.

## Project repair during and after a merge

**C** previews project assignments and working directories for incoming chats by default. The same confirmation applies the merge and the listed repairs. Only verified imports are eligible, and the tool checks their mappings again after indexing. Choose **X** at the options prompt or use `-SkipProjectRepair` to import chats only. If project metadata or prerequisites are unavailable, a warning explains why the merge will proceed without repairs.

Use **P** for chats already on this machine, including imports where you skipped repairs or a mapping needs another look. A repair failure leaves verified chat imports in place. Check the log and preview again with **P**.

**C** imports chat history. It leaves the host's credentials, plugins, skills, integration settings and project files in place. Codex may update its own indexes and caches and start configured integrations when resuming chats.

1. Make a current host backup. Close Codex and ChatGPT. Choose **P** and select the same verified source backup used for the merge.
2. Review each proposed path and project. Missing project folders must be recovered separately. Check any folder rename, especially when a chat was started in an older folder. Only proceed for trusted projects.
3. Press Enter to cancel, select one number for a trial or enter **ALL**. Confirm with **Y**. Repair parents before their side conversations.

This option requires Node.js with `node:sqlite` (tested on Node 26) and a compatible Codex app server. It compares copies of the two local catalogs, matches shared user chat IDs and maps direct subfolders of `Documents\ChatGPT`. It skips archived chats, ambiguous matches and conflicting host assignments. A missing local project may be created for a recovered folder. Codex applies and verifies chat changes through its app server. The tool does not reorder existing entries, adjust chat timestamps or restore open tabs. Changes are incremental. If interrupted, run a fresh preview before retrying.

### Sidebar and pins

Both **C** and **P** register missing local projects in desktop settings. **P** can do this even when the chats already have the right working directories. A new project is appended once and pinned if both source pin lists agree. **C** accepts **N** to omit pins. **P** prompts when pins are proposed. Both scripts accept `-SkipPinRestore`. Existing projects keep their pin state, including manual unpins. Only selected main chats receive desktop assignments. Side chats retain their parent links.

Keep both apps closed. Registration requires matching, unambiguous account settings and a unique single-folder local project. Linked, conflicting or unsupported registrations are skipped. Check the preview for **add to sidebar** and **restore project pin** before confirming. A preview makes no changes.

The tool verifies a private copy of the desktop settings database under `CODEX_HOME\sidebar-recovery-…\desktop.sqlite` before updating sidebar settings in one SQLite transaction. Keep this copy secure. It covers desktop settings only. Earlier chat imports and project changes can remain if registration fails. Create and verify a full host backup first. Reopen Codex to check the sidebar after completion. Desktop settings are version-dependent.

Direct PowerShell use with `scripts\Repair-CodexProjects.ps1 -BackupPath '<verified backup>'` is preview-only.

## Getting started

Download or clone the repository and double-click `Codex Backup and Restore.cmd`. The menu requests administrator access through Windows UAC automatically. Approve it with the same Windows account. Canceling the prompt or switching accounts stops the launcher. The `/preview` shortcut and direct PowerShell scripts run with your current permissions.

Requires Windows PowerShell 5.1 and Robocopy, both included with modern Windows installations. Chat merging also requires a compatible Codex installation.

| Option | Action |
|---|---|
| **B** | Create and verify a backup |
| **R** | Restore the latest verified backup |
| **M** | Manually select a backup to restore |
| **C** | Merge conversations and repair projects for new chats |
| **P** | Preview and repair projects for already merged chats |
| **V** | Verify an existing backup |
| **O** | Open the backups folder |
| **Q** | Quit |

Close ChatGPT and Codex before performing a backup, restore or merge.

Backups are stored in the `backups/` subfolder, which is excluded from Git. When working with VMs, keep the tool in a shared folder that survives snapshot rollbacks.

## What gets backed up?

- Codex home directory (`.codex`), including conversations, settings, skills and memories
- Codex roaming application data
- `Documents/ChatGPT`
- `Documents/Codex`
- Additional project directories specified through PowerShell

## Merging conversations across machines

For example, to transfer conversations from a VM to your host machine:

1. Place the tool in a shared folder accessible from both machines.
2. Create a backup on the VM using **B**.
3. Open the launcher on the host machine and select **C**.
4. Choose the VM backup. Press **Enter** for main chats and side conversations with turns, with project repair enabled, or select the options below.
5. Review the proposed changes and any warnings. Press **Y** to apply or **Enter** to cancel.

| Option | Effect | PowerShell switch |
|---|---|---|
| **M** | Omit all side conversations | `-MainOnly` |
| **E** | Include empty side conversations | `-IncludeEmptySideChats` |
| **S** | Include other automated subagents | `-IncludeSubagents` |
| **G** | Include Guardian reviews | `-IncludeGuardianReviews` |
| **N** | Leave new projects unpinned | `-SkipPinRestore` |
| **X** | Skip project and working directory repair | `-SkipProjectRepair` |

Combine letters as needed, for example **ESG** to include every category. **M** and **E** are mutually exclusive. **Q** cancels. Excluded chats stay in the backup.

Side conversations keep their original IDs and parent links. The merger checks the exact history inherited at each fork. Changes after the fork are allowed. If an ancestor is missing, its inherited history differs, or the local side conversation lacks turns from the backup, the merger warns and leaves both copies in place. The version rules below apply to main chats.

The same process works in reverse.

| Conversation history | Merge behaviour |
|---|---|
| Missing locally | Imported |
| Identical on both machines | Skipped |
| Local version contains additional messages | Local version retained |
| Backup contains additional messages | Longer version imported and shorter version archived |
| Both versions have diverged | Both versions preserved |

Chat merging is performed manually. Referenced project files and machine-specific paths may need to be configured separately.

## How it works

The tool uses PowerShell and Robocopy to copy and verify files. Full restores are staged and verified before replacing existing directories, with previous copies retained for recovery.

Chat merging uses the Codex app server to compare conversation histories and determine which versions to keep. Conversations that cannot be reliably compared are flagged for review.

## Limitations

- Currently supports Windows only.
- Cross-machine merging is still undergoing testing.
- Restoring onto another machine may require signing in again and updating project paths.
- Compatibility may vary between Codex versions.

> **Note:** Backups may contain authentication credentials, private conversations and project files. Keep them in a secure location.
