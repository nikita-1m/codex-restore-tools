# Changelog

## Unreleased

## v0.5.0

- Distinguish local and incoming conversations. Use **L** to keep the local history and **D** to view recent prompts and assistant excerpts.
- Report cleanup before showing the final merge result. Read chat headers in blocks and record comparison and cleanup times in the log.
- Explain disk-full and network share errors while retaining the system message where available.

- Checkpoint related chats together and roll back the group on a failed child import. Show per-group progress and summarize the actions taken.
- Recognize previously imported versions on return merges and skip confirmed heartbeat-only differences.
- Repair standalone Codex workspaces and existing legacy Claude projects. Restore eligible side chat tabs without replacing a saved desktop layout.

- Add local recovery records and a **U** menu for interrupted operations, including rollback checks for replaced histories and restore folders.
- Preserve original chat IDs for verified single-segment extensions. Compare divergent main chats before applying changes, show recent messages, and label separately kept versions by machine.
- Preserve saved chat titles including older SQLite-only names. Report skipped imports as warnings and count history replacements separately.
- Publish ZIP backups on network shares by moving the verified completion marker last.

- Automatically update chat paths, project roots and sidebar locations when restoring under a different Windows profile. Preserve unavailable project references and report them without interrupting restore.
- Show verification and restore progress, including the path migration step before activation.

- Write ZIP backups directly on hosts and guests. Check source changes, archived contents and the published copy before marking success.
- Show uncompressed size and space warnings. Offer to clean up interrupted ZIP staging folders and retry from the beginning.
- Add an optional verified folder-to-ZIP conversion script. Keep older backups readable.

## v0.4.1

- Use the same progress checklist for Backup, Restore and Verify, with one elapsed-time line.
- Accept periods and other Windows-safe punctuation in backup labels.

## v0.4.0

- Preview sources, estimated size, file count and available destination space before starting a backup. Add an optional label to a shorter timestamped name. Keep older backups readable.
- Show backup steps, elapsed time, verification results and shortcuts to the folder and log. Retry from preview after a failure.
- Use **R** to choose a backup explicitly. The shared list marks the newest entry **(latest)**. Return to the main menu or quit after an operation.

## v0.3.0

- Preview and fix project assignments and working folders during a chat merge with **C**. Use **P** for chats already on your PC.
- Add missing projects to the sidebar and optionally restore their pins. Verify a recovery copy of desktop settings and undo sidebar changes if the update fails.
- Log merge decisions and cleanup warnings. Remove read-only staging files and skip temporary merge folders during backup and restore.
- Check that the same Windows account approves the administrator prompt. Close the original launcher window once the new one opens.
- Use the same Node.js installation throughout the merge to decompress chats.
- Show the tool version in the launcher and include it in new backups, backup logs and merge logs.

See the [v0.3.0 release notes](releases/v0.3.0.md) for setup and examples.

## v0.2.0

- Pack VMware backups into verified ZIP files to handle long paths. Add detailed backup logs.
- Find the CLI bundled with Codex, read compressed chats and preserve the history side conversations inherit from their parent chats.
- Add chat filters to the merge preview, identify damaged chats by title and fix retries for chats stored across multiple files.

## v0.1.0

- Create and verify local backups, preview and restore selected folders, and merge chat histories across machines.
