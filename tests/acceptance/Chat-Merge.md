# Chat merge acceptance

Use two disposable Windows profiles with different usernames and computer names. Keep your everyday profile separate. Start with matching project folders, a renamed main chat with side chats, a second renamed chat in a legacy project and a third chat for divergence. Pin one. Back up the common starting state and restore it to the VM. Use short unique message markers and wait for every reply to finish.

Create the changes below. Exit Codex on both machines. Back up and verify both states, then merge the VM backup on the host. Review preview and results, reopen Codex twice and verify the sidebar, search, chat contents and project folder. These are release targets. Record failures even when the console reports success.

| ID | Setup | Expected result |
|---|---|---|
| T1 | Create a VM chat under TestRail Runs | Correct title and project |
| T2 | Create a VM chat under a differently named project and folder | Correct project and host path |
| T3 | Continue only the VM copy of the pinned main chat | Same ID, title, pin, active state, new turn and all previous side chats |
| T4 | Create a side chat under T1 | Opens from T1 without first using search |
| T5 | Create a standalone VM chat under Documents/Codex | Opens without a stale VM working directory |
| T6 | Extend the legacy chat, whose title exists only in SQLite | Original title and project retained |
| T7 | Send one different message per machine in the third chat | Two active histories with their machine names in brackets and correct messages |
| T8 | Create a host-only conversation | Unchanged after merge |
| T9 | Repeat the same merge, then back up and merge in reverse | No duplicate versions, accumulated prefixes or unexpected renames |
| T10 | Extend a segmented history and add two side chats at different points | Both children open with the correct inherited history |
| T11 | Remove a project folder only on the VM | Preserve the host association on return without inventing a folder |
| T12 | Cancel preview, then test a simulated verification failure in isolation | Cancellation leaves data unchanged. Failed verification preserves the previous history and links |
| T13 | On separate copies, choose L, B and K for a conflict | L keeps the local chat unchanged, B uses the incoming history with a recovery copy, K preserves both with labels |
| T14 | Decide the first conflict, then choose A on the second | Earlier choices remain and all outstanding conflicts keep both copies |
| T15 | Review a conflict affecting a side chat | See affected links before confirmation. Block uncertain replacements and verify archived parents retain incompatible children |
| T16 | Stop during replacement, then change the file before recovery | Automatic detection and U show the incident. Rollback refuses to overwrite the new content |
| T17 | Fail a second child import in a disposable group | Original parent and index restored, no orphan child, prior successful groups intact |
| T18 | Merge both labelled versions back to the other profile and return | Exactly two versions remain with their original machine labels |
| T19 | Compare heartbeat-only differences, then repeat with an actual user message | Background activity alone leaves local history unchanged. The user message is considered for merge |
| T20 | Import a side chat with its source tab open, then repeat with a destination layout | Check the parent panel before search and after restart. Existing destination tabs remain unchanged |

Before retrying, reset only the disposable profiles to their pre-merge snapshots. Keep the original backups until all cases have been checked.

## v0.5.0 desktop validation

The first host run at df6455d passed the visible T1 through T8 checks. T4 opened beside T1 before search. T3 retained its existing side conversation. The baseline did not have an individually pinned T3 thread, so test that case separately. After restart, the repeat preview for the same VM backup proposed zero changes and no further conflicts. The menu appeared after staging cleanup. On the first reverse merge, the local choice (formerly H, now L) retained the VM ending and the host-only chat imported with its project mapped to the VM. The user reviewed the keep-both preview on the VM and cancelled before applying. The isolated round trip covered duplicate prevention. The live VM sidebar after keeping both was not checked. Explicit pin persistence and preservation of an existing destination tab layout remain open.
