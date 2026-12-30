# Testing Codex Backup and Restore

Use Windows PowerShell 5.1 and a Node.js runtime with node:sqlite on PATH. From the repository root run

```powershell
.\tests\Run-Tests.ps1
.\tests\Run-Tests.ps1 -Filter 'Test-Chat*'
```

Each Test-*.ps1 suite runs in a new process. A failed assertion produces a nonzero exit code. Use synthetic, disposable data for automated tests. Keep real backups, logs, paths and databases out of Git. Run the focused tests after each change and the full suite before merging.

The interruption suite starts a separate PowerShell process over temporary data and exits it during history replacement or restore activation. The parent checks that recovery can reacquire the lock and restore the original data. The storage suite simulates operating system error codes and free-space readings. It does not fill a drive or disconnect a share.

For release testing follow [Chat merge acceptance](acceptance/Chat-Merge.md). Record the commit, Windows and Codex versions, test ID, actual result and screenshot or log reference privately. An automated pass alone does not establish desktop behavior.

## Isolated command replay

Use trusted, verified archives with an installed codex.exe on PATH. Run the harness in a separate Windows PowerShell 5.1 process. It copies selected histories into temporary profiles and redirects Codex, SQLite and LocalAppData. It simulates closed apps in that process. Some modes also read temporary copies of the title index or SQLite database. Only the workspace replay enables project repair. Include all required parent IDs.

```powershell
.\tests\merge\Invoke-MergeReplay.ps1 -HostZip $beforeZip -BackupZip $vmZip -ChatIds @($parent,$child) -Repeat
.\tests\merge\Invoke-MergeReplay.ps1 -HostZip $beforeZip -BackupZip $vmZip -ChatIds @($divergent) -UseBackup -Repeat
```

The second case expects a single independent conflict and simulates D, B and final confirmation. Neither replay exercises the installed desktop UI or the real user profile.

Run each additional mode separately with the same ZIP parameters and compatible chat IDs.

| Switch | Fixture and expected result |
| --- | --- |
| `-Combined -Repeat` | Pass T1 through T7 in order, then a host-only ID. Load saved names, extend two originals, import five versions, preserve both local controls and repeat without changes. |
| `-RoundTrip` | One divergent main chat. Keep both, merge back to the guest and return to the host. Expect two labelled versions throughout. |
| `-FailChild` | One extended parent and two new children. Inject a failure at the second child and check the original files and index state. |
| `-Heartbeat` | A chat with only completed heartbeat differences. Preview and compare local hashes. |
| `-Workspace` | A new standalone workspace and any required control chat. Verify the destination under temporary Documents after an index restart. |

## Optional original-ID experiment

Use trusted local ZIPs from the same starting state. Pick a main chat with one strictly longer active rollout in the incoming backup. Supply the IDs of its direct side chats to check their relationships too. Run in Windows PowerShell 5.1 with the installed Codex CLI available.

```powershell
.\tests\merge\Invoke-ExtensionCheck.ps1 -HostZip $beforeZip -BackupZip $vmZip -ChatId $parent -SideIds @($child1, $child2)
```

The harness reads selected JSONL files from the ZIPs, starts isolated indexers in disposable homes and checks the original ID, a custom test title, parent links and turn digests against an independent read of the VM version. It does not apply a merge to the desktop. Never use the internal replacement helper on live files.

The experiment accepts one extended segment with an exact byte prefix. Other parent segments must already exist. It does not handle compressed sessions, concurrent desktop writes, database recovery after a crash, pins or project repair. The synthetic suite checks rollback of the changed file when verification throws. Use the manual cases for desktop behavior.
