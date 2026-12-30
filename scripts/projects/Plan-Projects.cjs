// Inspect disposable database copies only. The desktop and app server use different IDs.
'use strict'
const sidebar = require('./Sidebar-Projects.cjs')
const fs = require('node:fs')
const path = require('node:path')
const { DatabaseSync } = require('node:sqlite')
const [source, target, work, documents, phase] = process.argv.slice(2)
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i
const clean = s => path.win32.normalize(s.replace(/^\\\\\?\\/, '')).replace(/\\$/, '')
const eq = (a,b) => Boolean(a && b && clean(a).toLowerCase() === clean(b).toLowerCase())
const leaf = s => /^([A-Z]:\\Users\\[^\\]+\\Documents\\ChatGPT\\)([^\\/:*?"<>|\x00-\x1f]+)$/i.exec(clean(s))?.[2]
function snapshot(root, label, name) {
  const from = path.join(root, name)
  const to = path.join(work, label + name)
  for (const ext of ['', '-wal']) {
    if (ext && !fs.existsSync(from + ext)) continue
    if (!fs.lstatSync(from + ext).isFile()) throw Error('Expected a regular database file')
    fs.copyFileSync(from + ext, to + ext, fs.constants.COPYFILE_EXCL)
  }
  const db = new DatabaseSync(to, {readOnly:true})
  db.exec('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON')
  if (db.prepare('PRAGMA quick_check').get().quick_check !== 'ok') throw Error('Inconsistent snapshot. Close Codex and retry.')
  return db
}
function catalog(root, label) {
  if (label === 'target-' && phase === 'preview' && !fs.existsSync(path.join(root,'state_5.sqlite'))) {
    if (fs.existsSync(path.join(root,'.codex-global-state.sqlite'))) throw Error('Incomplete target catalog')
    return {projects:[], chats:new Map()}
  }
  const state = snapshot(root, label, 'state_5.sqlite')
  const prefs = fs.existsSync(path.join(root,'.codex-global-state.sqlite'))
    ? snapshot(root, label, '.codex-global-state.sqlite') : null
  try {
    function setting(key) {
      if (!prefs) return {}
      const rows = prefs.prepare('SELECT value FROM settings WHERE key=?').all(key)
      if (rows.length > 1) throw Error('Multiple desktop scopes for '+key)
      return rows.length ? JSON.parse(rows[0].value) : {}
    }
    const local = setting('local-projects')
    const assignments = setting('thread-project-assignments')
    const projects = state.prepare('SELECT id,name,metadata FROM projects').all()
    const roots = state.prepare('SELECT path FROM project_roots WHERE project_id=? ORDER BY position')
    for (const p of projects) {
      p.legacy = JSON.parse(p.metadata || '{}')['codex.localProjectId']
      p.roots = roots.all(p.id).map(r=>clean(r.path))
      const matches = Object.values(local).filter(l=>l.name === p.name && eq(l.rootPaths?.[0],p.roots[0]))
      if (!p.legacy && matches.length === 1) p.legacy = matches[0].id
      p.link = local[p.legacy]?.chatGptBacking?.projectId
    }
    const chats = new Map()
    // Older desktop conversations have a NULL thread_source. Only include
    // recognized interactive sources, never arbitrary subagent rows.
    const legacy = state.prepare('PRAGMA table_info(threads)').all().some(c=>c.name==='source')
      ? " OR (thread_source IS NULL AND source IN ('vscode','cli'))" : ''
    const routes = new Map(prefs ? prefs.prepare("SELECT key,value FROM settings WHERE scope='atom' AND key LIKE 'thread-tab-routes-v1:%'").all().map(r=>[r.key,r.value]) : [])
    for (const t of state.prepare("SELECT id,name,cwd,project_id,attached_thread_parent_id parent,archived FROM threads WHERE thread_source='user'"+legacy).all()) {
      if (!uuid.test(t.id)) continue
      const a = assignments[t.id]
      const matches = projects.filter(p=>(!t.project_id || t.project_id===p.id) &&
        (!a || (a.projectKind==='local' && a.projectId===p.legacy)))
      t.assigned = Boolean(t.project_id || a)
      if (t.assigned && matches.length===1) t.project = matches[0]
      chats.set(t.id,t)
    }
    return {projects,chats,routes,desktop:sidebar.inspect(prefs,label==='target-' ? root : null)}
  } finally { state.close(); prefs?.close() }
}
function safeFolder(folder) {
  if (!folder || !/^[a-z]:\\/i.test(folder)) return false
  for (let dir=folder; dir!==path.dirname(dir); dir=path.dirname(dir)) {
    if (!fs.existsSync(dir) || !fs.lstatSync(dir).isDirectory()) return false
  }
  return true
}
const vm = catalog(source,'source-')
const host = catalog(target,'target-')
// Preview the incoming IDs before the merge writes them. The second pass must
// find the verified IDs in the real index, including any new branch IDs.
const incoming = new Map()
if (phase) {
  const selected = JSON.parse(fs.readFileSync(path.join(work,'incoming.json'),'utf8'))
  for (const {id,original} of selected) {
    if (!uuid.test(id) || !uuid.test(original)) throw Error('Invalid incoming ID')
    const t = vm.chats.get(original)
    if (!t) continue
    incoming.set(id, {...t,id})
    if (phase==='preview' && !host.chats.has(id)) {
      host.chats.set(id,{id,cwd:t.cwd,parent:t.parent,archived:t.archived,project_id:null})
    }
  }
}
const rows = []
const candidates = new Map(vm.chats)
for (const [id,t] of incoming) candidates.set(id,t)
for (const t of candidates.values()) {
  const cur = host.chats.get(t.id)
  if (!cur) continue
  const row = {id:t.id, title: String(cur.name || t.name || t.id).replace(/[\x00-\x1f\x7f]/g,' '),
    parent:t.parent, old:cur.cwd, currentProject:cur.project_id, status:'Skip'}
  rows.push(row)
  const skip = reason => {row.reason = reason}
  if (cur.archived || t.archived || cur.parent!==t.parent) { skip('Archived or parent mismatch'); continue }
  const owner = t.parent && !t.assigned ? vm.chats.get(t.parent) : t
  const project = owner?.project
  if (owner?.assigned && !project) { skip('Conflicting source assignments'); continue }
  if (cur.assigned && !cur.project) { skip('Unresolved host assignment'); continue }
  // Standalone workspaces are not project registrations. Recreate only
  // the conventional empty dated folder, never any incoming project files.
  const workspace = /^[a-z]:\\Users\\[^\\]+\\Documents\\Codex\\(\d{4}-\d\d-\d\d)\\([a-z0-9_-]{1,100})$/i.exec(clean(t.cwd))
  const claude = /^[a-z]:\\Users\\[^\\]+\\Documents\\Claude\\([^\\/:*?"<>|\x00-\x1f]+)$/i.exec(clean(t.cwd))
  if (!project && !cur.assigned && !t.parent && (workspace || claude)) {
    const parts=workspace ? ['Codex',workspace[1],workspace[2]] : ['Claude',claude[1]]
    if (parts.some(p=>/[. ]$/.test(p) || /^(aux|prn|con|nul|com\d|lpt\d)(\.|$)/i.test(p))) {
      skip('Invalid workspace component'); continue
    }
    const target=path.join(documents,...parts)
    if (!eq(cur.cwd,t.cwd) && !eq(cur.cwd,target)) { skip('Keep changed workspace'); continue }
    if (eq(cur.cwd,target) && safeFolder(target)) { row.status='Keep';continue }
    if (!safeFolder(documents) || (claude && !safeFolder(target)) ||
        parts.some((_,i)=>{const stat=fs.lstatSync(path.join(documents,...parts.slice(0,i+1)),{throwIfNoEntry:false});return stat && !stat.isDirectory()})) {
      skip('Missing or linked workspace');continue
    }
    Object.assign(row,{status:'Repair',name:parts[0]+' workspace',root:target,move:true,
      createWorkspace:!fs.existsSync(target),assign:false,create:false})
    continue
  }
  const name = project?.name
  const base = leaf(project?.roots[0] || t.cwd)
  if (!base || /[. ]$/.test(base) || !leaf(t.cwd)) { skip('Outside supported Documents/ChatGPT folders'); continue }
  const folder = path.join(documents,'ChatGPT',base)
  const matches = host.projects.filter(p=>project?.link ? p.link === project.link :
    eq(p.roots[0],folder) && (!project || p.name===name))
  if (matches.length>1) { skip('Ambiguous project'); continue }
  const dest = matches[0]
  if (cur.project && dest?.id!==cur.project.id) { skip('Keep different host assignment'); continue }
  if (!dest && (!project || project.link || host.projects.some(p=>p.name===name || p.roots.some(r=>eq(r,folder))))) {
    skip('No unique host match'); continue
  }
  if (!dest && (!name || /[\x00-\x1f]/.test(name))) { skip('Invalid project name'); continue }
  const mapped = dest?.roots[0] || folder
  if (!eq(mapped,folder) || !safeFolder(mapped)) { skip('Missing, linked or unexpected target directory'); continue }
  if (!eq(cur.cwd,t.cwd) && !eq(cur.cwd,mapped)) { skip('Keep changed host directory'); continue }
  if (t.parent && (!host.chats.has(t.parent) || !eq(t.cwd,owner?.cwd))) { skip('Check side chat separately'); continue }
  if (t.parent && host.chats.get(t.parent)?.assigned && host.chats.get(t.parent)?.project?.id!==dest?.id) {
    skip('Parent project differs'); continue
  }
  row.name = dest?.name || name
  row.root = mapped
  row.project = dest?.id
  row.create = !dest
  row.assign = Boolean(project && !t.parent && !cur.assigned)
  row.move = !eq(cur.cwd,mapped)
  sidebar.plan(vm,host,project,dest,row)
  if (phase && incoming.has(t.id) && incoming.has(t.parent) && vm.desktop && host.desktop &&
      vm.desktop.owner===host.desktop.owner && !host.routes.has('thread-tab-routes-v1:'+t.parent)) {
    const raw=vm.routes.get('thread-tab-routes-v1:'+t.parent)
    if (raw) {
      try {
        const tab=JSON.parse(raw)
        const route=tab.routes.find(r=>r.kind==='local-side-chat' && r.params?.attached===true &&
          r.params.hostId==='local' && r.params.conversationId===t.id &&
          r.params.sourceConversationId===t.parent && r.tabId==='sidechat:'+t.id)
        if (tab.version===1 && route && tab.topology?.right?.open && tab.topology.right.tabIds.includes(route.tabId)) {
          row.sideTab=true
          row.sidebarStamp=host.desktop.stamp
        }
      } catch { row.sidebarWarning='Unsupported side tab layout' }
    }
  }
  row.status = row.assign || row.move || row.sidebarStamp ? 'Repair' : 'Keep'
}
for (const row of rows.filter(r=>r.parent && r.status==='Repair')) {
  const parent = rows.find(p=>p.id===row.parent)
  if (!parent || (phase && !incoming.has(parent.id) && parent.status==='Repair') || parent.status==='Skip' || !eq(row.root,parent.root)) {
    row.status='Skip'; row.reason='Parent needs review'
  }
}
// Windows PowerShell 5.1 may decode native output with a legacy code page.
process.stdout.write(JSON.stringify(phase ? rows.filter(r=>incoming.has(r.id)) : rows).replace(/[^\x00-\x7f]/g, c=>'\\u'+c.charCodeAt(0).toString(16).padStart(4,'0')))
