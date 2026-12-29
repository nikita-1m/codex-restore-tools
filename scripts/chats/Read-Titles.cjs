// Work on a private SQLite snapshot including committed WAL changes.
'use strict'
const fs = require('node:fs')
const path = require('node:path')
const { DatabaseSync } = require('node:sqlite')
const [root, scratch] = process.argv.slice(2)
const dest = path.join(fs.mkdtempSync(path.join(scratch, 'titles-')), 'state_5.sqlite')
for (const ext of ['', '-wal']) {
  const file = path.join(root, 'state_5.sqlite' + ext)
  if (ext && !fs.existsSync(file)) continue
  if (!fs.lstatSync(file).isFile()) throw Error('Expected a regular database file')
  fs.copyFileSync(file, dest + ext, fs.constants.COPYFILE_EXCL)
}
const db = new DatabaseSync(dest, {readOnly:true})
try {
  db.exec('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON')
  if (db.prepare('PRAGMA quick_check').get().quick_check !== 'ok') throw Error('Invalid title database')
  // Older chats can have NULL thread_source and no session_index entry.
  const rows = db.prepare("SELECT id,name FROM threads WHERE typeof(name)='text' AND name<>''").all()
  process.stdout.write(Buffer.from(JSON.stringify(rows)).toString('base64'))
} finally { db.close() }
