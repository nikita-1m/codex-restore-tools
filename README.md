# Codex Backup and Restore

Back up local Codex work before a VM rollback, restore a workspace, or bring conversations from one Windows machine to another.

[Download the latest release](https://github.com/nikita-1m/codex-restore-tools/releases/latest) · [Quick start](#quick-start) · [Changelog](CHANGELOG.md)

I built this while automating desktop application tests. Each time I reverted a virtual machine, I lost the investigation notes, Codex chats and project changes created since the snapshot. I wanted to bring those findings back to my host PC and keep the work I’d done there too.

## What it does

| Goal | Choose | What happens |
| --- | --- | --- |
| Save work before a rollback | **B** | Previews the backup, compares the copy with its sources and saves SHA-256 checksums for later verification. |
| Recover a workspace | **R** to choose a backup (newest marked **(latest)**) | Previews the destinations, verifies the staged files, then replaces the selected folders. Keeps the previous folders for recovery. |
| Combine chats from two machines | **C** | Compares conversation histories, skips duplicates and keeps both versions when they diverge. |
| Reconnect chats to projects | **P** | Previews working folder fixes and can restore missing sidebar projects and pins. |

**Merge or restore?** Choose **C** to keep working on the destination PC with chats from both machines. Choose **R** to replace entire folders with their backed-up versions. A chat merge leaves project files and sign-in settings in place.

## Quick start

You’ll need Windows, Windows PowerShell 5.1 and Robocopy. Chat merging also needs a compatible Codex installation.

1. Download the **Source code (zip)** from the [latest release](https://github.com/nikita-1m/codex-restore-tools/releases/latest) and extract the whole folder. For a VM, put it in a shared folder that survives rollback.
2. Close ChatGPT and Codex, including the CLI. Double-click **Codex Backup and Restore.cmd** and approve the administrator prompt using the same Windows account.
3. Press **B** to review the source folders, destination, estimated size and free space. Press **N** to add a label, **M** to go back or **B** to start. Wait for **BACKUP VERIFIED** before reverting the VM.
4. On success, press **O** to open this backup or **L** to inspect its log. Press **M** for the main menu, where **V** verifies a saved backup, or **Q** to quit.

Backup names include the date, time and computer name, for example `20261227-1530-W11COOP18-Before VM rollback`. At the rename prompt, Enter keeps the current name and `-` removes the label. A duplicate gets a suffix such as `-2`. The size estimate covers uncompressed source files. A VMware ZIP can differ in size and needs local staging space.

The backup includes your Codex home, roaming app data and the `ChatGPT` and `Codex` folders under Documents, where present. **Keep backups private.** They can contain credentials, conversations and project files.

## Bring VM chats back to your PC

Suppose you started debugging a failure on your PC, then tried a different fix in the VM. If both copies of the chat have new messages, the merger keeps both conversations. If the VM simply continued the same chat, it imports the longer version and archives the shorter one.

1. Run **B** on the VM and note the backup timestamp. Run **B** on the host too, so you have a recovery point.
2. On the host, open the same shared launcher. Press **C** and select the **VM backup** by computer name and timestamp.
3. Press **Enter** for the default selection. Review the chat counts, warnings and proposed project paths. Press **Y** to apply or **Enter** to cancel.
4. Reopen Codex and check the imported chats and sidebar. Use **P** if an existing chat still points to the wrong folder.

## Technical details

PowerShell coordinates file copies with Robocopy and compares chat histories through the Codex app server. On VMware shared folders, the tool stages files locally and verifies a ZIP archive to avoid long-path errors. This requires temporary disk space on the guest.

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
