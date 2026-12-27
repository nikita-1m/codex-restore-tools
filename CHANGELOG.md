# Changelog

## Unreleased

## v0.3.0

- Preview and repair working folders and project assignments during merge or separately with **P**.
- Register missing desktop projects and optionally restore pins, with a verified settings recovery copy and transactional rollback.
- Record merge decisions and cleanup warnings. Clean up read-only staging files and exclude temporary merge folders from backups and restores.
- Check the account during administrator elevation and close the original launcher after handoff.
- Use a consistent Node.js executable when expanding compressed chats.
- Show the tool version in the launcher and record it in new backups and backup and merge logs.

See the [v0.3.0 release notes](releases/v0.3.0.md) for usage and limitations.

## v0.2.0

- Pack VMware backups into verified ZIP files to handle long paths and add detailed backup logs.
- Find the bundled Codex CLI, read compressed chats and preserve side conversations and inherited context.
- Add merge filters, identify damaged chats by title and fix retries for multi-file imports.

## v0.1.0

- Create and verify local backups, preview and restore selected folders, and merge conversation histories across machines.
