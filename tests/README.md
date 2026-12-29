# Testing Codex Backup and Restore

Use Windows PowerShell 5.1 and a Node.js runtime with node:sqlite on PATH. From the repository root run

```powershell
.\tests\Run-Tests.ps1
.\tests\Run-Tests.ps1 -Filter 'Test-Chat*'
```

Each Test-*.ps1 suite runs in a new process. A failed assertion produces a nonzero exit code. Use synthetic, disposable data for automated tests. Keep real backups, logs, paths and databases out of Git. Run the focused tests after each change and the full suite before merging.

For release testing follow [Chat merge acceptance](acceptance/Chat-Merge.md). Record the commit, Windows and Codex versions, test ID, actual result and screenshot or log reference privately. An automated pass alone does not establish desktop behavior.
