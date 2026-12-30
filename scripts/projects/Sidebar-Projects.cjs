// Desktop registrations are separate from the app-server project catalog.
'use strict'
const fs = require('node:fs')
const path = require('node:path')
const crypto = require('node:crypto')
const { DatabaseSync } = require('node:sqlite')
const keys = ['local-projects','app-server-project-id-by-legacy-project-id-by-host',
  'thread-project-assignments','project-order','pinned-project-ids',
  'unified-sidebar-project-order-v1','unified-sidebar-pinned-order-v1']
const digest = x => crypto.createHash('sha256').update(JSON.stringify(x)).digest('hex')
const normalize = s => path.win32.normalize(s.replace(/^\\\\\?\\/,'')).replace(/\\$/,'').toLowerCase()
const token = id => 'codex:project:'+id
const object = v => v && typeof v==='object' && !Array.isArray(v)
function check(ok, message='Unsupported desktop settings') {
  if (!ok) throw Error(message)
}
function read(db, home) {
  check(db && db.prepare('SELECT type,name FROM sqlite_master').all().every(
    r=>r.type==='table' && r.name==='settings'))
  const columns = db.prepare('PRAGMA table_info(settings)').all()
  check(columns.map(c=>[c.name,c.type.toUpperCase(),c.pk].join(':')).join()===
    'scope:TEXT:1,key:TEXT:2,value:TEXT:0')
  const owners = db.prepare("SELECT DISTINCT scope FROM settings WHERE scope LIKE 'electron-owner-atoms:%'").all()
    .map(x=>x.scope).filter(s=>s!=='electron-owner-atoms:signed-out')
  check(owners.length===1 && /^electron-owner-atoms:[a-f0-9]{64}$/i.test(owners[0]),'Unclear desktop account')
  const owner = owners[0]
  const scopes = keys.map((_,i)=>i<5?'global':owner)
  const get = db.prepare('SELECT value FROM settings WHERE scope=? AND key=?')
  const raw = keys.map((k,i)=>get.get(scopes[i],k)?.value)
  const values = raw.map((s,i)=>i===4 && s===undefined ? [] : JSON.parse(s))
  const [projects,hosts,assignments,order,pins,sidebar,pinned] = values
  check(values.slice(0,3).every(object) && values.slice(3).every(
    v=>Array.isArray(v) && v.every(s=>typeof s==='string')))
  check(Object.entries(projects).every(([id,p])=>p?.id===id && typeof p.name==='string' &&
    Array.isArray(p.rootPaths) && p.rootPaths.every(r=>typeof r==='string')))
  const locals = Object.keys(hosts).filter(k=>k.startsWith('local:'))
  check(locals.length===1 && (!home || normalize(locals[0].slice(6))===normalize(home)), 'Desktop home mismatch')
  const links = hosts[locals[0]]
  check(object(links))
  return {owner,scopes,raw,values,projects,links,assignments,order,pins,sidebar,pinned,
    stamp:digest([owner,raw])}
}
function inspect(db, home) {
  try { return read(db,home) } catch { return null }
}
function unique(list, name, root) {
  const matches = list.filter(p=>p.name.toLowerCase()===name.toLowerCase() ||
    p.rootPaths.some(r=>normalize(r)===normalize(root)))
  const p = matches[0]
  check(!p || (matches.length===1 && p.name===name && p.rootPaths.length===1 &&
    normalize(p.rootPaths[0])===normalize(root) && !p.chatGptBacking),'Conflicting desktop project')
  return p
}
function plan(vm, host, source, dest, row) {
  const a=vm.desktop, b=host.desktop
  if (!source || source.link || row.parent) return
  try {
    check(a && b && a.owner===b.owner,'Missing, incompatible or ambiguous desktop account settings')
    check(source.roots.length===1 && (!dest || dest.roots.length===1),'Multiple project roots')
    const from=unique(Object.values(a.projects),source.name,source.roots[0])
    check(from && source.legacy===from.id && a.links[from.id]===source.id &&
      a.order.includes(from.id) && a.sidebar.includes(token(from.id)), 'Source registration unavailable')
    const local=unique(Object.values(b.projects),row.name,row.root)
    check(!dest?.legacy || dest.legacy===local?.id,'Different local ID')
    check(!dest || !Object.entries(b.links).some(([id,v])=>v===dest.id && id!==local?.id),'Different desktop mapping')
    if (local) {
      check(dest && b.links[local.id]===dest.id && b.order.includes(local.id) &&
        b.sidebar.includes(token(local.id)), 'Existing hidden or mismatched project')
      if (Object.hasOwn(b.assignments,row.id)) return
    }
    check(!Object.hasOwn(b.assignments,row.id),'Existing desktop assignment')
    row.register=!local
    row.desktopId=local?.id
    row.pin=!local && a.pins.includes(from.id) && a.pinned.includes(token(from.id))
    row.sidebarStamp=b.stamp
  } catch (e) { row.sidebarWarning=e.message }
}
function verifyIndex(home,rows,work) {
  // Even read-only SQLite opens can create shared-memory sidecars.
  const file=path.join(work,'sidebar-index.sqlite')
  for (const suffix of ['','-wal']) {
    const src=path.join(home,'state_5.sqlite'+suffix)
    if (!suffix || fs.existsSync(src)) fs.copyFileSync(src,file+suffix,fs.constants.COPYFILE_EXCL)
  }
  const db = new DatabaseSync(file,{readOnly:true})
  try {
    db.exec('PRAGMA trusted_schema=OFF; BEGIN')
    const projects=db.prepare('SELECT id,name,path FROM projects JOIN project_roots ON project_id=id').all()
    const chat=db.prepare("SELECT cwd,project_id FROM threads WHERE id=? AND archived=0 AND attached_thread_parent_id IS NULL AND thread_source='user'")
    for (const row of rows) {
      if (row.sideTab) {
        const side=db.prepare("SELECT attached_thread_parent_id AS parent,cwd FROM threads WHERE id=? AND archived=0 AND thread_source='user'").get(row.id)
        check(side && row.parent && side.parent===row.parent && chat.get(row.parent) &&
          normalize(side.cwd)===normalize(row.root),'Side relationship changed')
        continue
      }
      const t=chat.get(row.id)
      check(t && row.project && t.project_id===row.project && normalize(t.cwd)===normalize(row.root),'Chat mapping changed')
      const matches=projects.filter(p=>p.id===row.project || p.name.toLowerCase()===row.name.toLowerCase() ||
        normalize(p.path)===normalize(row.root))
      check(matches.length===1 && matches[0].id===row.project && matches[0].name===row.name &&
        normalize(matches[0].path)===normalize(row.root),'Ambiguous native project')
      for (let dir=row.root; dir!==path.dirname(dir); dir=path.dirname(dir))
        check(fs.lstatSync(dir).isDirectory(),'Missing or linked project directory')
    }
  } finally { db.close() }
}
function update(state,rows) {
  const created=new Map()
  for (const row of rows) {
    check(row.sidebarStamp===state.stamp && !row.parent && !Object.hasOwn(state.assignments,row.id),'Stale sidebar plan')
    let id=row.desktopId
    if (row.register) {
      id=created.get(row.project)
      if (!id) {
        check(!unique(Object.values(state.projects),row.name,row.root) &&
          !Object.values(state.links).includes(row.project),'Existing project')
        id=crypto.randomUUID()
        created.set(row.project,id)
        const now=Date.now()
        state.projects[id]={id,name:row.name,rootPaths:[row.root],createdAt:now,updatedAt:now}
        state.links[id]=row.project
        state.order.push(id)
        state.sidebar.push(token(id))
        if (row.pin) {
          state.pins.push(id)
          state.pinned.push(token(id))
        }
      }
    }
    check(id && state.links[id]===row.project && unique(Object.values(state.projects),row.name,row.root)?.id===id)
    state.assignments[row.id]={projectKind:'local',projectId:id}
  }
}
const snapshot = db => digest(db.prepare('SELECT scope,key,value FROM settings ORDER BY scope,key').all())
function apply(home, rows, work) {
  if (!rows.length) return
  for (const name of ['.codex-global-state.sqlite','state_5.sqlite']) {
    for (const ext of ['','-wal','-shm','-journal']) {
      const f=path.join(home,name+ext)
      if (ext && !fs.existsSync(f)) continue
      const stat=fs.lstatSync(f)
      check(stat.isFile() && stat.nlink===1,'Unexpected database link')
    }
  }
  check(fs.lstatSync(home).isDirectory())
  verifyIndex(home,rows,work)
  const db=new DatabaseSync(path.join(home,'.codex-global-state.sqlite'))
  try {
    db.exec('PRAGMA trusted_schema=OFF')
    const state=read(db,home)
    const before=state.values.map(v=>JSON.stringify(v))
    update(state,rows.filter(r=>!r.sideTab))
    const tabs=new Map()
    for (const row of rows.filter(r=>r.sideTab)) {
      check(row.sidebarStamp===state.stamp,'Side tab plan changed')
      const key='thread-tab-routes-v1:'+row.parent
      const tabId='sidechat:'+row.id
      const title=String(row.title).slice(0,180)
      if (!tabs.has(key)) tabs.set(key,{routes:[],topology:{focusArea:'main',layoutMode:'split',
        right:{activeTabId:tabId,open:true,tabIds:[]},rightPanelFullWidth:false,tabsHidden:false,tabTitles:{}},version:1})
      const tab=tabs.get(key)
      tab.routes.push({kind:'local-side-chat',params:{attached:true,conversationId:row.id,
        sourceConversationId:row.parent,hostId:'local',title},payloadVersion:1,tabId})
      tab.topology.right.tabIds.push(tabId)
      tab.topology.tabTitles[tabId]=title
    }
    const original=snapshot(db)
    const file=path.join(fs.mkdtempSync(path.join(home,'sidebar-recovery-')),'desktop.sqlite')
    db.prepare('VACUUM INTO ?').run(file)
    const backup=new DatabaseSync(file,{readOnly:true})
    try {
      check(backup.prepare('PRAGMA integrity_check').get().integrity_check==='ok' &&
        snapshot(backup)===original,'Desktop recovery copy did not verify')
    } finally { backup.close() }
    console.log('Verified desktop recovery copy: '+file)
    db.exec('BEGIN IMMEDIATE')
    try {
      check(read(db,home).stamp===state.stamp && snapshot(db)===original,'Desktop changed during repair')
      const write=db.prepare('INSERT INTO settings(scope,key,value) VALUES(?,?,?) ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value')
      for (const [key,tab] of tabs) {
        const value=JSON.stringify(tab)
        db.prepare("INSERT INTO settings(scope,key,value) VALUES('atom',?,?)").run(key,value)
        check(db.prepare("SELECT value FROM settings WHERE scope='atom' AND key=?").get(key)?.value===value,
          'Side tab verification failed')
      }
      const expected=state.values.map(v=>JSON.stringify(v))
      for (const [i,key] of keys.entries()) {
        if (before[i]!==expected[i]) write.run(state.scopes[i],key,expected[i])
      }
      check(digest(read(db,home).values)===digest(state.values) &&
        db.prepare('PRAGMA integrity_check').get().integrity_check==='ok','Sidebar verification failed')
      db.exec('COMMIT')
    } catch (e) { db.exec('ROLLBACK'); throw e }
  } finally { db.close() }
}
module.exports={inspect,plan}
if (require.main===module) {
  const [, ,home,file]=process.argv
  apply(home,JSON.parse(fs.readFileSync(file,'utf8')),path.dirname(file))
}
