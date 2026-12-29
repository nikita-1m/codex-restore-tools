using System;
using System.IO;
using System.IO.Compression;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CodexBackup {
public sealed class DirectZip {
    // Directory.CreateDirectory silently accepts a competing backup's existing folder.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateDirectoryW(string path, IntPtr securityAttributes);

    public static void ReserveDestination(string path) {
        if (!CreateDirectoryW(path, IntPtr.Zero))
            throw new IOException("Could not reserve backup folder " + path,
                new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()));
    }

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

    readonly HashSet<string> skipped = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    readonly Action<string> onSkip;

    public DirectZip(Dictionary<string,string> sources) : this(sources, null) { }
    public DirectZip(Dictionary<string,string> sources, Action<string> onSkip) {
        this.onSkip = onSkip;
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
                    var item = Inspect(file, source.Key.Length > 0);
                    if (item == null) continue;
                    result.Add(name, item);
                    if (item.Directory) dirs.Push(file);
                }
            }
        }
        return result;
    }

    // Open the link itself. Directory symlinks and volume mounts also have ReparsePoint set.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, FileShare share,
        IntPtr security, FileMode mode, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input,
        int inputSize, [Out] byte[] data, int size, out int returned, IntPtr overlapped);

    static bool IsJunction(string path) {
        const uint openReparsePoint = 0x00200000, backupSemantics = 0x02000000;
        const uint getReparsePoint = 0x000900A8, mountPoint = 0xA0000003;
        using (var handle = CreateFileW(path, 0, FileShare.ReadWrite | FileShare.Delete,
                IntPtr.Zero, FileMode.Open, openReparsePoint | backupSemantics, IntPtr.Zero)) {
            byte[] data = new byte[16384];
            int count;
            if (handle.IsInvalid || !DeviceIoControl(handle, getReparsePoint, IntPtr.Zero, 0,
                    data, data.Length, out count, IntPtr.Zero))
                throw new IOException("Could not identify the directory link: " + path);
            if (count < 16 || BitConverter.ToUInt32(data, 0) != mountPoint) return false;
            // A junction has a drive-rooted substitute name. Volume mounts use a volume GUID.
            int offset = 16 + BitConverter.ToUInt16(data, 8);
            int length = BitConverter.ToUInt16(data, 10);
            if (offset + length > count || length % 2 != 0) return false;
            string target = Encoding.Unicode.GetString(data, offset, length);
            return target.StartsWith(@"\??\", StringComparison.Ordinal) && target.Length >= 7 &&
                Char.IsLetter(target[4]) && target[5] == ':' && target[6] == '\\';
        }
    }

    Item Inspect(string path, bool allowJunction = false) {
        var item = new Item { Path = path, Attributes = File.GetAttributes(path) };
        if ((item.Attributes & FileAttributes.ReparsePoint) != 0) {
            if (allowJunction && item.Directory && IsJunction(path)) {
                if (skipped.Add(path) && onSkip != null) onSkip(path);
                return null;
            }
            throw new IOException("Cannot back up a linked file or directory: " + path);
        }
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
