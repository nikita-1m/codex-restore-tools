# Codex Backup and Restore

Back up local Codex work before a VM rollback, restore a workspace, or bring conversations from one Windows machine to another.

[Download the latest release](https://github.com/nikita-1m/codex-restore-tools/releases/latest) · [Quick start](#quick-start) · [Changelog](CHANGELOG.md)

I built this while automating desktop application tests. Each time I reverted a virtual machine, I lost the investigation notes, Codex chats and project changes created since the snapshot. I wanted to bring those findings back to my host PC and keep the work I’d done there too.

## What it does

| Goal | Choose | What happens |
| --- | --- | --- |
| Save work before a rollback | **B** | Previews the sources, writes a ZIP and checks each archived file before publishing it. |
| Recover a workspace | **R** to choose a backup (newest marked **(latest)**) | Previews the destinations, verifies the staged files, then replaces the selected folders. Keeps the previous folders for recovery. |
| Combine chats from two machines | **C** | Compares histories, skips duplicates and lets you review conflicts. |
| Reconnect chats to projects | **P** | Previews working folder fixes and can restore missing sidebar projects and pins. |

**Merge or restore?** Choose **C** to keep working on the destination PC with chats from both machines. Choose **R** to replace entire folders with their backed-up versions. A chat merge leaves project files and sign-in settings in place.

## Quick start

These instructions cover v0.5.0. Earlier v0.4.x launchers create folder backups on the host.

You’ll need Windows, Windows PowerShell 5.1 and Robocopy. Chat merging also needs a compatible Codex installation.

1. Download the **Source code (zip)** from the [latest release](https://github.com/nikita-1m/codex-restore-tools/releases/latest) and extract the whole folder. For a VM, put it in a shared folder that survives rollback.
2. Close ChatGPT and Codex, including the CLI. Double-click **Codex Backup and Restore.cmd** and approve the administrator prompt using the same Windows account.
3. Press **B** to review the source folders, destination, estimated size and free space. Press **N** to add a label, **M** to go back or **B** to start. Wait for **BACKUP VERIFIED** before reverting the VM.
4. On success, press **O** to open this backup or **L** to inspect its log. Press **M** for the main menu, where **V** verifies a saved backup, or **Q** to quit.

Backup names include the date, time and computer name, for example `20261227-1530-W11COOP18-Before VM rollback`. At the rename prompt, Enter keeps the current name and `-` removes the label. A duplicate gets a suffix such as `-2`. The size estimate covers uncompressed source files. The local ZIP and the destination copy coexist during verification. If both use the same drive, allow space for two copies of the archive.

The backup includes your Codex home, roaming app data and the `ChatGPT` and `Codex` folders under Documents, where present. **Keep backups private.** They can contain credentials, conversations and project files.

## Restore under a different Windows account

Choose **R** and review the automatic path migration counts before confirming. When the destination differs, Windows PowerShell 5.1 uses the SQLite library included with Windows to update chat paths, working directories and sidebar locations in the staged copy. It checks ordinary and compressed chat files before activation. The original backup stays unchanged. Legacy backups without source paths cannot be mapped automatically.

You can keep host-only projects off the VM. The tool preserves their paths and project assignments and lists unavailable locations in `logs\restore-*.log`. It does not create empty projects or change network paths. A linked project still needs its files at an accessible path before you can work on them. Sharing a folder under a different path does not automatically connect it to a project.

Use **C** to bring conversations back while retaining host files. **R** replaces the selected folder trees, including Documents folders in the backup. Host-only files under those trees can end up in the previous-folder snapshots. Keep a current host backup before restoring.

## Bring VM chats back to your PC

**LOCAL** is the computer running the merge. **INCOMING** is the computer that created the backup. If both computers continued the same main chat independently, review the last user messages and timestamps before choosing **K** to keep both versions, **L** to keep the local version or **B** to use the backup. **D** toggles a detailed view of up to 12 recent divergent turns with assistant reply excerpts, **A** keeps both for this conflict and all remaining ones, and **Q** cancels the merge. A final confirmation covers all choices. Wait for temporary file cleanup to finish before returning to the menu. Using a backup path directly without the menu keeps both versions of a conflict.

**K** labels both copies with their computer names. **B** saves a recovery copy before replacing a compatible local history. When dependent histories require the original parent, the preview can instead offer to archive that parent and activate a verified separate copy. If the tool cannot verify the relationships, replacement is unavailable. Keep the source backup until you have checked the desktop.

When the incoming version simply continues the local chat, the merger can extend a single matching segment on a fixed local drive after checking an exact byte prefix and the conversation turns. This keeps the chat ID. Ambiguous extensions are skipped for review.

On a return merge, the tool checks saved version relationships and histories to avoid creating another copy of a known branch. When both sides differ only by recognized background heartbeats, the local conversation stays unchanged.

Project repair can map standalone workspaces under Documents/Codex and recognize existing legacy projects under Documents/Claude. A linked side chat can reopen in its parent’s panel when the source saved that tab, the desktop account matches and the destination has no existing layout to preserve.

### Recovery

Choose **U** to inspect recovery records in `%LOCALAPPDATA%\Codex Backup and Restore\Recovery`. The launcher also checks for interruptions at startup. Close Codex before recovery. Review the affected paths first.

- For an interrupted history replacement, rollback checks the saved hashes and refuses to overwrite subsequent edits. Interrupted folder restores can put previous folders back while retaining displaced folders under their staging names.
- Related imports share a checkpoint. If a child fails verification, the tool attempts to restore that group’s histories and index. Previously verified groups remain. A sudden exit before the tool records the changed files requires review. Desktop project repairs run separately.
- Other interruption records provide a review step. Check the operation log and retry unfinished imports from the same backup. ZIP staging cleanup is separate. A review acknowledgement does not undo changes.
- Removing a completed record also removes its local rollback file. Keep independent verified backups. The tool does not provide a general undo of a completed merge or a transaction spanning all chat files and databases.

See [testing instructions](tests/README.md) for isolated tests and desktop acceptance cases.

1. Run **B** on the VM and note the backup timestamp. Run **B** on the host too, so you have a recovery point.
2. On the host, open the same shared launcher. Press **C** and select the **VM backup** by computer name and timestamp.
3. Press **Enter** for the default selection. Review the chat counts, warnings and proposed project paths. Press **Y** to apply or **Enter** to cancel.
4. Reopen Codex and check the imported chats and sidebar. Use **P** if an existing chat still points to the wrong folder.

## Technical details

PowerShell coordinates file copies with Robocopy and compares chat histories through the Codex app server. Windows PowerShell compiles the included DirectZip.cs helper at runtime. Hosts and guests both create a local ZIP before copying it to the destination. Restore and merge need enough temporary space for the archive and extracted files.

<details>
<summary>Chat selection and merge rules</summary>

The default includes main chats and side conversations with turns. Automated reviews, other subagents and empty side conversations stay in the backup. At the **C** options prompt, combine letters as needed or press **Q** to cancel.

| Key | Effect | PowerShell switch |
| --- | --- | --- |
| M | Main chats only | `-MainOnly` |
| E | Include empty side conversations | `-IncludeEmptySideChats` |
| S | Include other automated subagents | `-IncludeSubagents` |
| G | Include Guardian reviews | `-IncludeGuardianReviews` |
| N | Leave new projects unpinned | `-SkipPinRestore` |
| X | Skip project repair | `-SkipProjectRepair` |

**M** and **E** are mutually exclusive. Use **ESG** to include every category.

A missing main chat is imported. An identical or longer local history is kept. Side conversations retain their IDs and parent links. The merger checks the history at the fork and flags missing ancestors, mismatched histories or unverifiable turns for review.

Compressed chats require Node.js with Zstandard support (Node 24 or newer). Codex may start configured integrations when resuming chats.

</details>

<details>
<summary>Project repair, sidebar recovery and pins</summary>

**C** previews repairs for incoming chats and applies them after import verification. **P** handles existing chats. Close both apps, back up the destination and select the same verified source backup. Review the proposed paths, select one number or **ALL**, then confirm with **Y**. Repair parents before side conversations.

Repair maps direct subfolders of `Documents\ChatGPT`. Recover missing project files separately. The tool skips ambiguous assignments and can register missing local projects while preserving existing sidebar order and manual unpins. Decline the pin prompt in **P** or use **N** in **C** to leave new projects unpinned.

Repair requires Node.js with `node:sqlite` (tested on Node 26) and a compatible Codex app server. Sidebar registration requires matching account settings. The tool verifies a private recovery copy under `CODEX_HOME\sidebar-recovery-…\desktop.sqlite` before updating settings in a SQLite transaction. If registration fails, earlier imports and project changes can remain. Review the log and run **P** again.

</details>

<details>
<summary>Recovery, logs and updates</summary>

- **Interrupted merge:** Select the same backup again to retry unfinished imports. Keep the source backup and pending import files until verification succeeds.
- **Full restore:** Previous folders are saved beside their replacements with `.before-codex-restore-` in their names. On another machine, check project paths and sign in again if prompted.
- **Logs:** Backup and merge logs in `logs\` record the tool version, progress and errors. Review paths and chat titles before sharing logs.
- **Updates:** Extract the entire release, including `VERSION` and `scripts\`. Keep your existing `backups\` and `logs\` folders. Older backups need no conversion.
- **Compatibility:** Cross-machine merging is still being tested. Codex versions can differ in how they store chats and desktop settings.

</details>

## ZIP backups and recovery

Keep ChatGPT and Codex closed until **BACKUP VERIFIED** appears. The tool hashes each file as it writes the archive, reopens the ZIP to verify its contents, then checks the destination copy. It compares source paths, sizes, timestamps and attributes again before publishing. Changes that preserve all these properties can go undetected. The scanner skips and logs nested directory junctions without following them. A target inside the source folders is backed up under its own path. Symbolic links, other reparse points and linked source roots still stop the backup.

After an interruption, the launcher offers to remove inactive staging folders. Keep any folder you are unsure about. Free space or reconnect the share as needed and retry from the preview. Existing verified backups are never overwritten by a new backup.

### Optional conversion

Older folder backups remain readable. If a VM cannot open long paths in a host backup, run this command on the host from the tool directory. Replace the example with a verified folder that has a SHA-256 inventory. Allow temporary space for extraction as well as the ZIP copies.

```powershell
.\scripts\Convert-FolderBackup.ps1 -BackupPath '.\backups\20261227-1530-PC'
```

Conversion verifies the source and compares the extracted archive with its inventory. Press Enter to leave the original in place and save the new backup under `backups\converted\`. Type `INSTALL` to use the ZIP under the original name and move the folder to `backups\originals\`. Press Enter at the next prompt to keep that folder. Only `DELETE ORIGINAL` permanently removes it.
