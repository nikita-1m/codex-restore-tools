using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Web.Script.Serialization;

namespace CodexRestore {
    // Windows 10/11 ships WinSQLite3. Only open disposable snapshots or staged copies.
    sealed class Catalog : IDisposable {
        const string Lib = "winsqlite3.dll";
        const CallingConvention Call = CallingConvention.StdCall;
        [DllImport(Lib, CallingConvention=Call, CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern int sqlite3_open16(string path, out IntPtr db);
        [DllImport(Lib, CallingConvention=Call, CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern int sqlite3_prepare16_v2(IntPtr db, string sql, int size, out IntPtr stmt, IntPtr tail);
        [DllImport(Lib, CallingConvention=Call, CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern int sqlite3_bind_text16(IntPtr stmt, int index, string value, int bytes, IntPtr destructor);
        [DllImport(Lib, CallingConvention=Call)] static extern int sqlite3_step(IntPtr stmt);
        [DllImport(Lib, CallingConvention=Call)] static extern int sqlite3_column_count(IntPtr stmt);
        [DllImport(Lib, CallingConvention=Call)] static extern IntPtr sqlite3_column_text16(IntPtr stmt, int column);
        [DllImport(Lib, CallingConvention=Call)] static extern IntPtr sqlite3_errmsg16(IntPtr db);
        [DllImport(Lib, CallingConvention=Call)] static extern int sqlite3_finalize(IntPtr stmt);
        [DllImport(Lib, CallingConvention=Call)] static extern int sqlite3_close(IntPtr db);
        IntPtr db;
        void Check(int result) {
            if (result != 0) throw new IOException("Restore database: " + Marshal.PtrToStringUni(sqlite3_errmsg16(db)));
        }
        internal Catalog(string path) {
            try {
                Check(sqlite3_open16(path, out db));
                Query("PRAGMA trusted_schema=OFF");
                Query("BEGIN IMMEDIATE");
                Validate();
            } catch { Dispose(); throw; }
        }
        internal List<string[]> Query(string sql, params string[] fields) {
            IntPtr stmt;
            Check(sqlite3_prepare16_v2(db, sql, -1, out stmt, IntPtr.Zero));
            try {
                for (int i=0; i<fields.Length; i++)
                    Check(sqlite3_bind_text16(stmt, i+1, fields[i], -1, new IntPtr(-1)));
                var rows = new List<string[]>();
                int status;
                while ((status = sqlite3_step(stmt)) == 100) {
                    var row = new string[sqlite3_column_count(stmt)];
                    for (int i=0; i<row.Length; i++) row[i] = Marshal.PtrToStringUni(sqlite3_column_text16(stmt,i));
                    rows.Add(row);
                }
                if (status != 101) Check(status);
                return rows;
            } finally { sqlite3_finalize(stmt); }
        }
        internal bool Has(string name) {
            return Query("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",name).Count != 0;
        }
        internal void Update(string sql, params string[] args) {
            Query(sql,args);
            if (Query("SELECT changes()")[0][0] != "1") throw new IOException("Expected one restored record to change.");
        }
        void Validate() {
            if (Query("PRAGMA quick_check")[0][0] != "ok") throw new IOException("Database integrity check failed.");
        }
        internal void Finish(bool apply) {
            Validate();
            Query(apply ? "COMMIT" : "ROLLBACK");
            if (apply && Query("PRAGMA wal_checkpoint(TRUNCATE)")[0][0] != "0")
                throw new IOException("Could not checkpoint the restored database.");
        }
        public void Dispose() {
            if (db != IntPtr.Zero) { sqlite3_close(db); db = IntPtr.Zero; }
        }
    }

    public sealed class Migration {
        const string Extended = @"\\?\";
        const StringComparison Ignore = StringComparison.OrdinalIgnoreCase;
        sealed class Mapping { public string From, To, Physical; }
        readonly List<Mapping> mappings = new List<Mapping>();
        Mapping home;
        public int Chats, Directories, Projects, Sidebar;
        public readonly HashSet<string> Missing = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        static string Clean(string value) {
            if (String.IsNullOrEmpty(value)) return "";
            value = value.Replace('/','\\').TrimEnd('\\');
            return value.StartsWith(Extended, Ignore) ? value.Substring(4) : value;
        }
        static bool Under(string path, string root) {
            return path.Equals(root, Ignore) || path.StartsWith(root + "\\", Ignore);
        }
        static string Style(string old, string path) {
            return old.StartsWith(Extended, Ignore) ? Extended + path : path;
        }
        static bool Local(string path) {
            if (path.Length < 3 || !Char.IsLetter(path[0]) || path[1] != ':' || path[2] != '\\') return false;
            foreach (var part in path.Substring(3).Split('\\'))
                if (part.Length == 0 || part.EndsWith(".") || part.EndsWith(" ") || part.Contains(":")) return false;
            return true;
        }
        public void Add(string source, string target, string physical, bool codexHome) {
            var item = new Mapping { From=Clean(source), To=Clean(target), Physical=physical.TrimEnd('\\') };
            if (!Local(item.From) || !Local(item.To)) return;
            mappings.Add(item);
            if (codexHome) home = item;
        }
        string Rollout(string path) {
            string old = Clean(path);
            if (!Under(old,home.From) || home.From.Equals(home.To,Ignore)) return path;
            string suffix = old.Substring(home.From.Length);
            if (!Local(old) || !(suffix.StartsWith(@"\sessions\",Ignore) || suffix.StartsWith(@"\archived_sessions\",Ignore))
                || !(suffix.EndsWith(".jsonl",Ignore) || suffix.EndsWith(".jsonl.zst",Ignore)))
                throw new IOException("Unexpected chat file path: " + old);
            // Codex also stores logical .jsonl paths for compressed .jsonl.zst rollouts.
            string file = home.Physical + suffix;
            if (!File.Exists(file) && !(suffix.EndsWith(".jsonl",Ignore) && File.Exists(file + ".zst")))
                throw new IOException("Missing chat file in the backup: " + suffix);
            return Style(path,home.To + suffix);
        }
        string Folder(string path) {
            string old = Clean(path);
            if (!Local(old)) return path;
            foreach (var map in mappings) {
                if (!Under(old,map.From)) continue;
                string suffix = old.Substring(map.From.Length);
                if (map.From.Equals(map.To,Ignore)) return path;
                if (Directory.Exists(map.Physical + suffix)) return Style(path,map.To + suffix);
                Missing.Add(old);
                return path;
            }
            // Only infer a profile for a conventional .codex home, never for a custom drive.
            if (home.From.EndsWith(@"\.codex",Ignore) && home.To.EndsWith(@"\.codex",Ignore)) {
                string profile = Path.GetDirectoryName(home.From);
                string targetProfile = Path.GetDirectoryName(home.To);
                if (profile.Length > 3 && targetProfile.Length > 3 &&
                    profile.Substring(2).StartsWith(@"\Users\",Ignore) &&
                    targetProfile.Substring(2).StartsWith(@"\Users\",Ignore) && Under(old,profile)) {
                    string candidate = targetProfile + old.Substring(profile.Length);
                    if (Directory.Exists(candidate)) return Style(path,candidate);
                    Missing.Add(old);
                }
            }
            return path;
        }


        bool MoveField(Dictionary<string,object> obj, string key) {
            if (obj == null || !obj.ContainsKey(key)) return false;
            string text = obj[key] as string;
            if (text != null) {
                string next = Folder(text);
                if (text == next) return false;
                obj[key] = next;
                return true;
            }
            var paths = obj[key] as object[];
            if (paths == null) return false;
            bool changed = false;
            for (int i=0; i<paths.Length; i++) {
                string old = paths[i] as string;
                if (old == null) continue;
                string next = Folder(old);
                if (old != next) { paths[i] = next; changed = true; }
            }
            return changed;
        }

        // Only update location fields. Keep IDs, assignments, history and permission settings intact.
        void Desktop(string file, bool apply) {
            if (!File.Exists(file)) return;
            const string hosts = "app-server-project-id-by-legacy-project-id-by-host";
            var json = new JavaScriptSerializer { MaxJsonLength = 16777216 };
            using (var db = new Catalog(file)) {
                foreach (var row in db.Query("SELECT scope,key,value FROM settings WHERE " +
                    "(scope='global' AND key IN ('local-projects',?)) OR key LIKE 'thread-workspace-state-v1:%' " +
                    "OR key LIKE 'electron-owner-value:thread-workspace-root-hints:%' " +
                    "OR key LIKE 'electron-owner-value:thread-projectless-output-directories:%'", hosts)) {
                    var obj = json.DeserializeObject(row[2]) as Dictionary<string,object>;
                    if (obj == null) continue;
                    bool changed = false;
                    if (row[1] == hosts) {
                        foreach (string key in new List<string>(obj.Keys)) {
                            if (!key.StartsWith("local:",Ignore) || !Clean(key.Substring(6)).Equals(home.From,Ignore)
                                || home.From.Equals(home.To,Ignore)) continue;
                            string next = "local:" + home.To;
                            if (obj.ContainsKey(next)) throw new IOException("Conflicting desktop project registrations.");
                            obj.Add(next,obj[key]);
                            obj.Remove(key);
                            changed = true;
                        }
                    } else if (row[1] == "local-projects") {
                        foreach (var project in obj.Values)
                            changed |= MoveField(project as Dictionary<string,object>,"rootPaths");
                    } else if (row[1].StartsWith("thread-workspace-state-v1:")) {
                        foreach (string field in new string[] {"applied","pending"}) {
                            if (!obj.ContainsKey(field)) continue;
                            var workspace = obj[field] as Dictionary<string,object>;
                            changed |= MoveField(workspace,"cwd");
                            changed |= MoveField(workspace,"projectSources");
                        }
                    } else {
                        foreach (string key in new List<string>(obj.Keys)) changed |= MoveField(obj,key);
                    }
                    if (!changed) continue;
                    db.Update("UPDATE settings SET value=? WHERE scope=? AND key=?",json.Serialize(obj),row[0],row[1]);
                    Sidebar++;
                }
                db.Finish(apply);
            }
        }


        public void Run(string databaseFolder, bool apply) {
            if (home == null) throw new IOException("Cannot determine the source Codex home.");
            mappings.Sort((a,b)=>b.From.Length.CompareTo(a.From.Length));
            string state = Path.Combine(databaseFolder,"state_5.sqlite");
            using (var db = new Catalog(state)) {
                foreach (var row in db.Query("SELECT id,rollout_path,cwd FROM threads")) {
                    string file = Rollout(row[1]);
                    if (file != row[1]) {
                        db.Update("UPDATE threads SET rollout_path=? WHERE id=?", file,row[0]);
                        Chats++;
                    }
                    string cwd = Folder(row[2]);
                    if (cwd != row[2]) {
                        db.Update("UPDATE threads SET cwd=? WHERE id=?",cwd,row[0]);
                        Directories++;
                    }
                }
                if (db.Has("project_roots")) {
                    foreach (var row in db.Query("SELECT project_id,position,path FROM project_roots")) {
                        string root = Folder(row[2]);
                        if (root == row[2]) continue;
                        db.Update("UPDATE project_roots SET path=? WHERE project_id=? AND position=?",root,row[0],row[1]);
                        Projects++;
                    }
                }
                db.Finish(apply);
            }
            Desktop(Path.Combine(databaseFolder,".codex-global-state.sqlite"),apply);
        }
    }
}
