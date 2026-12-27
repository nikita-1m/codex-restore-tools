using System;
using System.IO;
using System.IO.Compression;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text;

namespace CodexBackup {
public sealed class DirectZip {
    sealed class Item {
        public string Path;
        public FileAttributes Attributes;
        public DateTime Modified;
        public long Size;
        public bool Directory { get { return (Attributes & FileAttributes.Directory) != 0; } }
    }
    readonly Dictionary<string,string> roots;
    readonly Dictionary<string,Item> items;
    public long Files { get; private set; }
    public long Bytes { get; private set; }

    public DirectZip(Dictionary<string,string> sources) {
        roots = sources;
        items = Scan();
        foreach (var pair in items) {
            if (!pair.Value.Directory && pair.Key.Contains("\\")) {
                Files++;
                Bytes += pair.Value.Size;
            }
        }
    }

    Dictionary<string,Item> Scan() {
        var result = new Dictionary<string,Item>(StringComparer.Ordinal);
        foreach (var source in roots) {
            string path = source.Value.TrimEnd('\\');
            string root = path.StartsWith(@"\\") ? @"\\?\UNC\" + path.Substring(2) : @"\\?\" + path;
            // An empty prefix holds generated metadata or a folder backup being converted.
            var dirs = new Stack<string>();
            dirs.Push(root);
            if (source.Key.Length > 0) {
                int cut = source.Key.IndexOf('\\');
                if (cut > 0) {
                    string parent = source.Key.Substring(0, cut);
                    if (!result.ContainsKey(parent))
                        result.Add(parent, new Item { Attributes = FileAttributes.Directory });
                }
                result.Add(source.Key, Inspect(root));
            }
            while (dirs.Count > 0) {
                foreach (string file in Directory.EnumerateFileSystemEntries(dirs.Pop())) {
                    string relative = file.Substring(root.Length + 1);
                    string name = source.Key.Length == 0 ? relative : source.Key + "\\" + relative;
                    if (name == "VERIFIED.txt" || name == "SHA256.txt") continue;
                    if (source.Key == "Codex-home" && relative.StartsWith(".chat-merge-staging-", StringComparison.OrdinalIgnoreCase)
                        && System.Text.RegularExpressions.Regex.IsMatch(relative, @"(?i)^\.chat-merge-staging-[a-f0-9]{32}$")
                        && Directory.Exists(file)) continue;
                    var item = Inspect(file);
                    result.Add(name, item);
                    if (item.Directory) dirs.Push(file);
                }
            }
        }
        return result;
    }

    static Item Inspect(string path) {
        var item = new Item { Path = path, Attributes = File.GetAttributes(path) };
        if ((item.Attributes & FileAttributes.ReparsePoint) != 0)
            throw new IOException("Cannot back up a linked file or directory: " + path);
        item.Modified = File.GetLastWriteTimeUtc(path);
        if (!item.Directory) item.Size = new FileInfo(path).Length;
        return item;
    }

    public void CheckSources() { Unchanged(items, Scan()); }

    static void Unchanged(Dictionary<string,Item> before, Dictionary<string,Item> after) {
        if (before.Count != after.Count) throw new IOException("Source count changed");
        foreach (var pair in before) {
            Item current;
            if (!after.TryGetValue(pair.Key, out current) ||
                pair.Value.Modified != current.Modified || pair.Value.Size != current.Size ||
                pair.Value.Attributes != current.Attributes)
                throw new IOException("Source changed: " + pair.Key);
        }
    }
    static string Hex(byte[] hash) { return BitConverter.ToString(hash).Replace("-", ""); }
    public void Build(string destination, Action<string> progress) {
        var timer = System.Diagnostics.Stopwatch.StartNew();
        var lines = new List<string>();
        var buffer = new byte[131072];
        using (var hash = SHA256.Create())
        using (var zip = ZipFile.Open(destination, ZipArchiveMode.Create)) {
            foreach (var pair in items) {
                string name = pair.Key;
                Item item = pair.Value;
                var entry = zip.CreateEntry(name.Replace('\\','/') + (item.Directory ? "/" : ""), CompressionLevel.Fastest);
                entry.ExternalAttributes = (int)item.Attributes;
                var local = item.Path == null ? DateTime.Now : item.Modified.ToLocalTime();
                if (local.Year >= 1980 && local.Year <= 2107) entry.LastWriteTime = local;
                if (item.Directory) { lines.Add("DIR  " + name); continue; }
                hash.Initialize();
                using (var input = File.OpenRead(item.Path))
                using (var output = entry.Open()) {
                    int n;
                    while ((n = input.Read(buffer, 0, buffer.Length)) != 0) {
                        hash.TransformBlock(buffer, 0, n, null, 0);
                        output.Write(buffer, 0, n);
                        if (timer.ElapsedMilliseconds >= 1000) { progress(""); timer.Restart(); }
                    }
                    if (input.Position != item.Size) throw new IOException("Length changed: " + name);
                }
                hash.TransformFinalBlock(buffer, 0, 0);
                lines.Add(Hex(hash.Hash) + "  " + name);
            }
            using (var writer = new StreamWriter(zip.CreateEntry("SHA256.txt").Open(), Encoding.UTF8))
                foreach (string line in lines) writer.WriteLine(line);
        }
        CheckSources();
        progress("Verify");
        using (var archive = ZipFile.OpenRead(destination))
        using (var hash = SHA256.Create()) {
            if (archive.Entries.Count != lines.Count + 1) throw new IOException("Entry count mismatch");
            using (var reader = new StreamReader(archive.GetEntry("SHA256.txt").Open())) {
                for (int i = 0; i < lines.Count; i++) {
                    if (timer.ElapsedMilliseconds >= 1000) { progress(""); timer.Restart(); }
                    var entry = archive.Entries[i];
                    string name = entry.FullName.Replace('/', '\\');
                    string actual;
                    if (name.EndsWith("\\")) actual = "DIR  " + name.TrimEnd('\\');
                    else using (var stream = entry.Open()) actual = Hex(hash.ComputeHash(stream)) + "  " + name;
                    if (lines[i] != actual || reader.ReadLine() != actual)
                        throw new IOException("Entry mismatch: " + name);
                }
                if (!reader.EndOfStream) throw new IOException("Unexpected manifest data");
            }
        }
    }
}
}
