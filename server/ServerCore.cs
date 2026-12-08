using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.ResponseCompression;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.Win32;

namespace SpatialPlayServer;

public sealed class ServerCore
{
    public const int ServerPort = 25251;
    public const string AppVersion = "2.2.0";
    private const string RunRegPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunAppName = "TikTokLANServer";

    public static readonly HashSet<string> SupportedExts = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mp4", ".mov", ".m4v", ".mkv", ".avi", ".wmv",
        ".flv", ".webm", ".ts", ".rmvb", ".mpg", ".mpeg", ".3gp"
    };

    public static readonly HashSet<string> NativeIosExts = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mp4", ".mov", ".m4v"
    };

    private sealed record VideoMeta(double Duration, string Codec, string PixFmt);

    private readonly object _stateLock = new();
    private readonly object _scanLock = new();
    private readonly object _metaLock = new();
    private readonly object _segLock = new();
    private readonly Dictionary<string, VideoMeta> _metaCache = new();
    private readonly Dictionary<string, byte[]> _segCache = new();
    private readonly Dictionary<string, Task<byte[]>> _segInFlight = new();
    private readonly SemaphoreSlim _hlsEncodeSem = new(3, 3);
    private readonly Queue<string> _segOrder = new();
    private long _segCacheSize;
    private const long MaxSegCacheBytes = 128L * 1024 * 1024;

    private string? _hwEncoder;
    private readonly object _hwLock = new();

    public string ExePath { get; }
    public string ExeDir { get; }
    public string StateFile { get; }
    public bool HasFfmpeg { get; private set; }
    public bool HasRclone { get; private set; }

    private List<string> _rootDirs = new();
    private Dictionary<string, bool> _watchedMap = new();
    private Dictionary<string, bool> _completedCollections = new();
    private Dictionary<string, bool> _favoriteMap = new();
    private Dictionary<string, double> _progressMap = new();
    private Dictionary<string, CollectionProgressEntry> _collectionProgressMap = new();
    private List<HistoryEntry> _history = new();
    private readonly SemaphoreSlim _thumbSem = new(2, 2);
    private readonly Dictionary<string, Task> _thumbInFlight = new();
    private readonly object _thumbLock = new();
    private string ThumbsDir => System.IO.Path.Combine(ExeDir, "thumbs");
    private List<RcloneConfig> _rcloneConfigs = new();
    private List<RcloneSource> _rcloneSources = new();
    private bool _rcloneAutoUpdate = true;
    private string _rcloneUpdateProxy = "http://127.0.0.1:7890";
    private long _lastRcloneCheck;
    private long _lastFfmpegCheck;
    private bool _darkTheme;

    private List<VideoItem> _localVideos = new();
    private bool _hasScannedLocalOnce;
    private string _lastLocalFingerprint = "";
    private List<VideoItem> _videos = new();
    private Dictionary<string, VideoItem> _videoById = new();
    private Dictionary<string, SubtitleItem> _subtitleById = new();

    public RcloneManager Rclone { get; }
    public FfmpegManager Ffmpeg { get; }
    private WebApplication? _webApp;
    private readonly CancellationTokenSource _cts = new();

    public event Action? StateUpdated;

    public ServerCore()
    {
        ExePath = Environment.ProcessPath ?? System.IO.Path.GetFullPath("TikTokLAN.exe");
        ExeDir = System.IO.Path.GetDirectoryName(ExePath) ?? AppContext.BaseDirectory;
        StateFile = System.IO.Path.Combine(ExeDir, "watched_state.json");

        Rclone = new RcloneManager(this);
        Rclone.StatusChanged += () => StateUpdated?.Invoke();
        Ffmpeg = new FfmpegManager(this);
        Ffmpeg.StatusChanged += () => StateUpdated?.Invoke();

        HasFfmpeg = Ffmpeg.CheckAvailability().Found;
        HasRclone = Rclone.CheckDefaultRclone().Found;

        LoadState();
        if (_rootDirs.Count == 0 && _rcloneSources.Count == 0)
        {
            _rootDirs.Add(ExeDir);
            SaveState();
        }
        Rclone.LoadDiskIndexCache();
        ScanLocalVideos(forceRebuild: true);
    }

    public static string MakeId(string input)
    {
        var clean = input.Replace('/', '\\').TrimEnd('\\').ToLowerInvariant();
        if (input.StartsWith("rclone://", StringComparison.OrdinalIgnoreCase))
            clean = input.ToLowerInvariant();
        var hash = SHA1.HashData(Encoding.UTF8.GetBytes(clean));
        return Convert.ToHexString(hash[..10]).ToLowerInvariant();
    }

    public static string MakeShortId(string seed)
    {
        var hash = SHA1.HashData(Encoding.UTF8.GetBytes(seed));
        return Convert.ToHexString(hash[..6]).ToLowerInvariant();
    }

    public static string DetectContentType(string ext) => ext.ToLowerInvariant() switch
    {
        ".mp4" or ".m4v" => "video/mp4",
        ".mov" => "video/quicktime",
        ".mkv" => "video/x-matroska",
        ".webm" => "video/webm",
        ".ts" => "video/mp2t",
        ".flv" => "video/x-flv",
        ".avi" => "video/x-msvideo",
        _ => "application/octet-stream"
    };

    private bool CheckFfmpeg()
    {
        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
        var dirs = new[] { ExeDir }.Concat(pathEnv.Split(System.IO.Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries));
        bool hasFf = false, hasProbe = false;
        foreach (var d in dirs)
        {
            try
            {
                if (!hasFf && File.Exists(System.IO.Path.Combine(d.Trim(), "ffmpeg.exe"))) hasFf = true;
                if (!hasProbe && File.Exists(System.IO.Path.Combine(d.Trim(), "ffprobe.exe"))) hasProbe = true;
                if (hasFf && hasProbe) return true;
            }
            catch { }
        }
        return false;
    }

    public void StartBackgroundServices()
    {
        StartKestrelServer();
        LanDiscovery.Start(ServerPort, AppVersion, _cts.Token);
        Rclone.StartAutoUpdateLoop(_cts.Token);
        Ffmpeg.StartAutoUpdateLoop(_cts.Token);

        _ = Task.Run(async () =>
        {
            if (_rcloneSources.Count > 0)
            {
                _ = Rclone.PrewarmEnabledServersAsync();
                await Rclone.ScanSourcesAsync();
            }
        }, _cts.Token);

        // Local 10-second scanner (fingerprint-guarded: 0 lock & 0 rebuild when local files haven't changed!)
        _ = Task.Run(async () =>
        {
            while (!_cts.IsCancellationRequested)
            {
                try { await Task.Delay(10000, _cts.Token); } catch { break; }
                ScanLocalVideos(forceRebuild: false);
            }
        }, _cts.Token);

        // Cloud 15-minute gentle refresh
        _ = Task.Run(async () =>
        {
            while (!_cts.IsCancellationRequested)
            {
                try { await Task.Delay(TimeSpan.FromMinutes(15), _cts.Token); } catch { break; }
                bool hasCloud;
                lock (_stateLock) { hasCloud = _rcloneSources.Count > 0; }
                if (hasCloud) await Rclone.ScanSourcesAsync();
            }
        }, _cts.Token);
    }

    public void Shutdown()
    {
        _cts.Cancel();
        Rclone.StopAllServers();
        try { _webApp?.StopAsync(CancellationToken.None).GetAwaiter().GetResult(); } catch { }
    }

    // =========================================================================
    // State Accessors & Persistence (100% compatible with watched_state.json)
    // =========================================================================

    public bool IsDarkTheme
    {
        get { lock (_stateLock) return _darkTheme; }
        set
        {
            lock (_stateLock)
            {
                _darkTheme = value;
                SaveStateLocked();
            }
        }
    }

    public (bool AutoUpdate, string UpdateProxy, long LastCheck) GetUpdaterSettings()
    {
        lock (_stateLock) return (_rcloneAutoUpdate, _rcloneUpdateProxy, _lastRcloneCheck);
    }

    public void UpdateRcloneUpdaterSettings(bool autoUpdate, string proxy)
    {
        lock (_stateLock)
        {
            _rcloneAutoUpdate = autoUpdate;
            _rcloneUpdateProxy = (proxy ?? "").Trim();
            SaveStateLocked();
        }
        StateUpdated?.Invoke();
    }

    public void SetLastRcloneCheck(long unixTs)
    {
        lock (_stateLock)
        {
            _lastRcloneCheck = unixTs;
            SaveStateLocked();
        }
    }

    public long GetLastFfmpegCheck()
    {
        lock (_stateLock) return _lastFfmpegCheck;
    }

    public void SetLastFfmpegCheck(long unixTs)
    {
        lock (_stateLock)
        {
            _lastFfmpegCheck = unixTs;
            SaveStateLocked();
        }
    }

    public void RefreshFfmpegAvailability()
    {
        lock (_hwLock) _hwEncoder = null;
        lock (_stateLock)
        {
            HasFfmpeg = Ffmpeg.CheckAvailability().Found;
            _lastFfmpegCheck = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            SaveStateLocked();
        }
        StateUpdated?.Invoke();
    }

    public void MarkRcloneAvailable()
    {
        lock (_stateLock)
        {
            HasRclone = true;
            _lastRcloneCheck = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            SaveStateLocked();
        }
        StateUpdated?.Invoke();
    }

    public (List<string> RootDirs, List<RcloneConfig> Configs, List<RcloneSource> Sources, int Total, int Local, int Cloud, int Watched) GetDashboardSnapshot()
    {
        lock (_stateLock)
        {
            int total = _videos.Count;
            int local = _localVideos.Count;
            int watched = _videos.Count(v => v.Watched);
            return (
                new List<string>(_rootDirs),
                new List<RcloneConfig>(_rcloneConfigs),
                new List<RcloneSource>(_rcloneSources),
                total,
                local,
                total - local,
                watched
            );
        }
    }

    public (List<RcloneConfig> Configs, List<RcloneSource> Sources) GetRcloneSnapshot()
    {
        lock (_stateLock)
        {
            return (new List<RcloneConfig>(_rcloneConfigs), new List<RcloneSource>(_rcloneSources));
        }
    }

    public RcloneConfig? GetRcloneConfigById(string id)
    {
        lock (_stateLock) return _rcloneConfigs.FirstOrDefault(c => c.Id == id);
    }

    public (bool Ok, string Error) AddLocalDir(string dir)
    {
        var clean = System.IO.Path.GetFullPath(dir.Trim()).TrimEnd('\\');
        if (clean.EndsWith(':')) clean += "\\";
        if (!Directory.Exists(clean)) return (false, "文件夹路径不存在或无法访问");
        lock (_stateLock)
        {
            if (!_rootDirs.Any(d => d.Equals(clean, StringComparison.OrdinalIgnoreCase)))
            {
                _rootDirs.Add(clean);
                SaveStateLocked();
            }
        }
        ScanLocalVideos();
        return (true, "");
    }

    public void RemoveLocalDir(string dir)
    {
        lock (_stateLock)
        {
            _rootDirs.RemoveAll(d => d.Equals(dir, StringComparison.OrdinalIgnoreCase));
            SaveStateLocked();
        }
        ScanLocalVideos();
    }

    public (bool Ok, RcloneConfig? Saved, string Error) SaveRcloneConfig(string? editId, string name, string configPath, string rcloneExe, string proxy)
    {
        var cleanConf = (configPath ?? "").Trim();
        if (string.IsNullOrEmpty(cleanConf) || !File.Exists(cleanConf))
            return (false, null, "rclone.conf 配置文件路径不存在或无法读取");

        if (Rclone.ResolveRcloneExe(rcloneExe) == null)
            return (false, null, "未找到 rclone.exe，请先在「系统与更新」中点击自动下载");

        var finalName = string.IsNullOrWhiteSpace(name)
            ? System.IO.Path.GetFileNameWithoutExtension(cleanConf)
            : name.Trim();

        RcloneConfig saved;
        lock (_stateLock)
        {
            var existing = string.IsNullOrWhiteSpace(editId) ? null : _rcloneConfigs.FirstOrDefault(c => c.Id == editId);
            if (existing != null)
            {
                existing.Name = finalName;
                existing.ConfigPath = cleanConf;
                existing.RcloneExe = (rcloneExe ?? "").Trim();
                existing.Proxy = (proxy ?? "").Trim();
                existing.Enabled = true;
                saved = existing;
            }
            else
            {
                saved = new RcloneConfig
                {
                    Id = MakeShortId($"{cleanConf}|{DateTime.UtcNow.Ticks}"),
                    Name = finalName,
                    ConfigPath = cleanConf,
                    RcloneExe = (rcloneExe ?? "").Trim(),
                    Proxy = (proxy ?? "").Trim(),
                    Enabled = true
                };
                _rcloneConfigs.Add(saved);
            }
            SaveStateLocked();
        }

        Rclone.StopServersForConfig(saved.Id);
        _ = Rclone.ScanSourcesAsync();
        StateUpdated?.Invoke();
        return (true, saved, "");
    }

    public void DeleteRcloneConfig(string id)
    {
        lock (_stateLock)
        {
            _rcloneConfigs.RemoveAll(c => c.Id == id);
            _rcloneSources.RemoveAll(s => s.ConfigId == id);
            SaveStateLocked();
        }
        Rclone.StopServersForConfig(id);
        _ = Rclone.ScanSourcesAsync();
        StateUpdated?.Invoke();
    }

    public (bool Ok, string Error) AddRcloneSource(string configId, string remote, string remotePath, string label)
    {
        var cfg = GetRcloneConfigById(configId);
        if (cfg == null) return (false, "rclone 配置不存在");
        var r = remote.Trim().TrimEnd(':');
        var p = (remotePath ?? "").Trim().Replace('\\', '/').Trim('/');
        if (string.IsNullOrEmpty(r)) return (false, "未指定 remote 节点");

        var finalLabel = string.IsNullOrWhiteSpace(label)
            ? (string.IsNullOrEmpty(p) ? $"{cfg.Name} · {r}" : $"{cfg.Name} · {p.Split('/').Last()}")
            : label.Trim();

        lock (_stateLock)
        {
            bool dup = _rcloneSources.Any(s =>
                s.ConfigId == configId &&
                s.Remote.Equals(r, StringComparison.OrdinalIgnoreCase) &&
                s.RemotePath.Equals(p, StringComparison.OrdinalIgnoreCase));
            if (!dup)
            {
                _rcloneSources.Add(new RcloneSource
                {
                    Id = MakeShortId($"{configId}|{r}|{p}|{DateTime.UtcNow.Ticks}"),
                    ConfigId = configId,
                    Remote = r,
                    RemotePath = p,
                    Label = finalLabel,
                    Enabled = true
                });
                SaveStateLocked();
            }
        }
        _ = Rclone.ScanSourcesAsync();
        StateUpdated?.Invoke();
        return (true, "");
    }

    public void RemoveRcloneSource(string id)
    {
        lock (_stateLock)
        {
            _rcloneSources.RemoveAll(s => s.Id == id);
            SaveStateLocked();
        }
        _ = Rclone.ScanSourcesAsync();
        StateUpdated?.Invoke();
    }

    private void LoadState()
    {
        lock (_stateLock)
        {
            if (!File.Exists(StateFile)) return;
            try
            {
                var json = File.ReadAllText(StateFile, Encoding.UTF8);
                var saved = JsonSerializer.Deserialize<PersistedState>(json);
                if (saved == null) return;

                if (saved.Watched != null) _watchedMap = saved.Watched;
                if (saved.CompletedCollections != null) _completedCollections = saved.CompletedCollections;
                if (saved.Favorites != null) _favoriteMap = saved.Favorites;
                if (saved.Progress != null) _progressMap = saved.Progress;
                if (saved.CollectionProgress != null) _collectionProgressMap = saved.CollectionProgress;
                if (saved.History != null) _history = saved.History;
                if (saved.RcloneConfigs != null) _rcloneConfigs = saved.RcloneConfigs;
                if (saved.RcloneSources != null) _rcloneSources = saved.RcloneSources;
                if (saved.RcloneAutoUpdate.HasValue) _rcloneAutoUpdate = saved.RcloneAutoUpdate.Value;
                if (saved.RcloneUpdateProxy != null) _rcloneUpdateProxy = saved.RcloneUpdateProxy;
                _lastRcloneCheck = saved.LastRcloneCheck;
                _lastFfmpegCheck = saved.LastFfmpegCheck;
                if (saved.DarkTheme.HasValue) _darkTheme = saved.DarkTheme.Value;

                var dirs = new List<string>();
                if (saved.RootDirs != null)
                {
                    foreach (var d in saved.RootDirs)
                    {
                        var clean = (d ?? "").Trim();
                        if (!string.IsNullOrEmpty(clean) && Directory.Exists(clean) &&
                            !dirs.Any(x => x.Equals(clean, StringComparison.OrdinalIgnoreCase)))
                        {
                            dirs.Add(clean);
                        }
                    }
                }
                if (dirs.Count == 0 && !string.IsNullOrWhiteSpace(saved.RootDir) && Directory.Exists(saved.RootDir))
                {
                    dirs.Add(saved.RootDir.Trim());
                }
                if (dirs.Count > 0) _rootDirs = dirs;
            }
            catch { }
        }
    }

    private void SaveStateLocked()
    {
        try
        {
            var payload = new PersistedState
            {
                RootDirs = _rootDirs,
                Watched = _watchedMap,
                CompletedCollections = _completedCollections,
                Favorites = _favoriteMap,
                Progress = _progressMap,
                CollectionProgress = _collectionProgressMap,
                History = _history,
                RcloneConfigs = _rcloneConfigs,
                RcloneSources = _rcloneSources,
                RcloneAutoUpdate = _rcloneAutoUpdate,
                RcloneUpdateProxy = _rcloneUpdateProxy,
                LastRcloneCheck = _lastRcloneCheck,
                LastFfmpegCheck = _lastFfmpegCheck,
                DarkTheme = _darkTheme
            };
            var json = JsonSerializer.Serialize(payload, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(StateFile, json, Encoding.UTF8);
        }
        catch { }
    }

    private void SaveState()
    {
        lock (_stateLock) SaveStateLocked();
    }

    // =========================================================================
    // Registry AutoStart
    // =========================================================================

    public bool IsAutoStartEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunRegPath, false);
            var val = key?.GetValue(RunAppName) as string;
            return !string.IsNullOrWhiteSpace(val);
        }
        catch { return false; }
    }

    public void SetAutoStart(bool enable)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunRegPath, true);
            if (key == null) return;
            if (enable) key.SetValue(RunAppName, $"\"{ExePath}\"");
            else key.DeleteValue(RunAppName, false);
        }
        catch { }
    }

    // =========================================================================
    // Local Video Scanner & Unified Merge
    // =========================================================================

    public void ScanLocalVideos(bool forceRebuild = false)
    {
        lock (_scanLock)
        {
            List<string> dirs;
            lock (_stateLock) dirs = new List<string>(_rootDirs);

            var list = new List<VideoItem>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            foreach (var rootDir in dirs)
            {
                if (!Directory.Exists(rootDir)) continue;
                var folderBase = new DirectoryInfo(rootDir).Name;
                WalkDirectorySafe(rootDir, rootDir, folderBase, seen, list);
            }

            // Compute fast order-independent fingerprint so unchanged local dirs NEVER trigger a 17,000-item full lock rebuild!
            long totalSize = 0;
            ulong xorHash = 0;
            foreach (var v in list)
            {
                totalSize += v.Size;
                ulong h = (ulong)StringComparer.Ordinal.GetHashCode(v.Id)
                    ^ ((ulong)v.ModTime * 1099511628211UL)
                    ^ ((ulong)v.Size * 14695981039346656037UL)
                    ^ ((ulong)v.Subtitles.Count << 32);
                xorHash ^= h;
            }
            var fp = $"{list.Count}:{totalSize}:{xorHash:x16}";
            if (!forceRebuild && _hasScannedLocalOnce && fp == _lastLocalFingerprint)
            {
                return;
            }
            _hasScannedLocalOnce = true;
            _lastLocalFingerprint = fp;

            lock (_stateLock) _localVideos = list;
            RebuildMergedVideos();
        }
    }

    private void WalkDirectorySafe(string rootDir, string curDir, string folderBase, HashSet<string> seen, List<VideoItem> list)
    {
        try
        {
            var videoFiles = new List<(string Path, string Ext)>();
            var subFiles = new List<(string Path, string Name, string Ext)>();

            foreach (var file in Directory.EnumerateFiles(curDir))
            {
                var ext = System.IO.Path.GetExtension(file).ToLowerInvariant();
                if (SupportedExts.Contains(ext))
                {
                    if (seen.Add(file)) videoFiles.Add((file, ext));
                }
                else if (CollectionHelper.SubtitleExts.Contains(ext))
                {
                    subFiles.Add((file, System.IO.Path.GetFileName(file), ext));
                }
            }

            foreach (var (file, ext) in videoFiles)
            {
                FileInfo fi;
                try { fi = new FileInfo(file); } catch { continue; }
                if (!fi.Exists || fi.Length == 0) continue;

                var rel = System.IO.Path.GetRelativePath(rootDir, file).Replace('\\', '/');
                var id = MakeId(file);
                double oldDur = 0;
                lock (_stateLock)
                {
                    if (_videoById.TryGetValue(id, out var existing)) oldDur = existing.Duration;
                }

                var item = new VideoItem
                {
                    Id = id,
                    Name = fi.Name,
                    RelPath = rel,
                    Folder = folderBase,
                    FullPath = file,
                    RootDir = rootDir,
                    SourceType = "local",
                    SourceLabel = "本地",
                    Ext = ext,
                    Size = fi.Length,
                    ModTime = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeSeconds(),
                    NeedsHls = !NativeIosExts.Contains(ext),
                    Duration = oldDur
                };

                CollectionHelper.AssignCollectionMetadata(item, rootDir, rel);

                foreach (var sf in subFiles)
                {
                    if (!CollectionHelper.IsSubtitleMatch(fi.Name, sf.Name)) continue;
                    var subId = MakeId($"sub://{sf.Path}");
                    item.Subtitles.Add(new SubtitleItem
                    {
                        Id = subId,
                        Name = sf.Name,
                        Label = CollectionHelper.BuildSubtitleLabel(fi.Name, sf.Name),
                        Ext = sf.Ext,
                        Url = $"/api/subtitle/{subId}",
                        FullPath = sf.Path,
                        SourceType = "local"
                    });
                }
                if (item.Subtitles.Count > 1)
                    item.Subtitles.Sort((a, b) => NaturalStringComparer.Instance.Compare(a.Name, b.Name));

                list.Add(item);
            }

            foreach (var sub in Directory.EnumerateDirectories(curDir))
            {
                var name = System.IO.Path.GetFileName(sub);
                if (name.StartsWith('.') || name.Equals("$RECYCLE.BIN", StringComparison.OrdinalIgnoreCase) ||
                    name.Equals("System Volume Information", StringComparison.OrdinalIgnoreCase))
                    continue;
                WalkDirectorySafe(rootDir, sub, folderBase, seen, list);
            }
        }
        catch { }
    }

    public void RebuildMergedVideos()
    {
        var (_, _, _, cloud) = Rclone.GetCloudSnapshot();
        lock (_stateLock)
        {
            var merged = new List<VideoItem>(_localVideos.Count + cloud.Count);
            var byId = new Dictionary<string, VideoItem>(_localVideos.Count + cloud.Count);
            var subById = new Dictionary<string, SubtitleItem>();

            foreach (var v in _localVideos)
            {
                v.Watched = _watchedMap.TryGetValue(v.Id, out var w) && w;
                v.Favorite = _favoriteMap.TryGetValue(v.Id, out var f) && f;
                v.Progress = _progressMap.TryGetValue(v.Id, out var p) ? p : 0;
                merged.Add(v);
                byId[v.Id] = v;
            }
            foreach (var v in cloud)
            {
                if (byId.ContainsKey(v.Id)) continue;
                v.Watched = _watchedMap.TryGetValue(v.Id, out var w) && w;
                v.Favorite = _favoriteMap.TryGetValue(v.Id, out var f) && f;
                v.Progress = _progressMap.TryGetValue(v.Id, out var p) ? p : 0;
                if (_videoById.TryGetValue(v.Id, out var oldV) && v.Duration <= 0) v.Duration = oldV.Duration;
                merged.Add(v);
                byId[v.Id] = v;
            }

            CollectionHelper.ComputeCollectionOrdering(merged);

            bool cloudReady = !Rclone.IsScanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled));
            bool stateDirty = false;

            // Propagate collection-level favorite & ALL-OR-NOTHING watched consistency
            var favCollections = new HashSet<string>(
                merged.Where(v => !string.IsNullOrEmpty(v.CollectionId) && v.Favorite).Select(v => v.CollectionId));

            var colGroups = merged
                .Where(v => !string.IsNullOrEmpty(v.CollectionId))
                .GroupBy(v => v.CollectionId)
                .ToList();

            foreach (var grp in colGroups)
            {
                var cid = grp.Key;
                bool isFav = favCollections.Contains(cid);
                bool allWatched = grp.All(x => x.Watched);
                bool isCloudCol = grp.Any(x => x.SourceType == "rclone");
                bool sourceReady = !isCloudCol || cloudReady;

                if (sourceReady)
                {
                    if (allWatched)
                    {
                        if (!_completedCollections.ContainsKey(cid))
                        {
                            _completedCollections[cid] = true;
                            stateDirty = true;
                        }
                    }
                    else if (_completedCollections.ContainsKey(cid))
                    {
                        // Previously completed collection received genuinely NEW unwatched episode(s)!
                        // CollectionWatched automatically becomes false (removed from Cleanup, re-enters unwatched random shuffle)
                        // and collection resume jumps directly to the first new episode!
                        _completedCollections.Remove(cid);
                        var firstNew = grp
                            .Where(x => !x.Watched)
                            .OrderBy(x => x.SeasonOrder)
                            .ThenBy(x => x.EpisodeIndex)
                            .FirstOrDefault();
                        if (firstNew != null)
                        {
                            _collectionProgressMap[cid] = new CollectionProgressEntry
                            {
                                VideoId = firstNew.Id,
                                Position = 0,
                                UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                            };
                        }
                        stateDirty = true;
                    }
                }

                foreach (var v in grp)
                {
                    if (isFav) v.Favorite = true;
                    v.CollectionWatched = allWatched;
                }
            }

            foreach (var v in merged)
            {
                if (string.IsNullOrEmpty(v.CollectionId))
                    v.CollectionWatched = v.Watched;
                foreach (var s in v.Subtitles)
                    subById[s.Id] = s;
            }

            if (stateDirty) SaveStateLocked();

            merged.Sort((a, b) => b.ModTime.CompareTo(a.ModTime));
            _videos = merged;
            _videoById = byId;
            _subtitleById = subById;
        }
        StateUpdated?.Invoke();
    }

    // =========================================================================
    // Kestrel HTTP Server (Port 25251, Zero Admin Required, HTTP 206 + HLS)
    // =========================================================================

    private static byte[]? ReadEmbeddedResource(string suffix)
    {
        var asm = Assembly.GetExecutingAssembly();
        var name = asm.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));
        if (name == null) return null;
        using var s = asm.GetManifestResourceStream(name);
        if (s == null) return null;
        using var ms = new MemoryStream();
        s.CopyTo(ms);
        return ms.ToArray();
    }

    private void StartKestrelServer()
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.UseUrls($"http://0.0.0.0:{ServerPort}");
        builder.Services.AddResponseCompression(opts =>
        {
            opts.EnableForHttps = true;
            opts.Providers.Add<BrotliCompressionProvider>();
            opts.Providers.Add<GzipCompressionProvider>();
            opts.MimeTypes = ResponseCompressionDefaults.MimeTypes.Concat(["application/json", "text/html"]);
        });
        builder.Services.Configure<GzipCompressionProviderOptions>(opts => opts.Level = CompressionLevel.Fastest);
        builder.Services.Configure<BrotliCompressionProviderOptions>(opts => opts.Level = CompressionLevel.Fastest);

        var app = builder.Build();
        app.UseResponseCompression();

        // CORS middleware
        app.Use(async (ctx, next) =>
        {
            ctx.Response.Headers["Access-Control-Allow-Origin"] = "*";
            ctx.Response.Headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS";
            ctx.Response.Headers["Access-Control-Allow-Headers"] = "Content-Type, Range";
            if (HttpMethods.IsOptions(ctx.Request.Method))
            {
                ctx.Response.StatusCode = 200;
                return;
            }
            await next();
        });

        app.MapGet("/", async ctx =>
        {
            var data = ReadEmbeddedResource("index.html");
            if (data == null) { ctx.Response.StatusCode = 500; return; }
            ctx.Response.ContentType = "text/html; charset=utf-8";
            ctx.Response.Headers["Cache-Control"] = "no-cache";
            await ctx.Response.Body.WriteAsync(data);
        });

        app.MapGet("/manifest.json", async ctx =>
        {
            ctx.Response.ContentType = "application/manifest+json; charset=utf-8";
            await ctx.Response.WriteAsync("""
            {
              "name": "SpatialPlay · iOS 27",
              "short_name": "SpatialPlay",
              "start_url": "/",
              "display": "standalone",
              "background_color": "#000000",
              "theme_color": "#000000",
              "orientation": "any",
              "icons": [
                { "src": "/icon.png", "sizes": "192x192", "type": "image/png" },
                { "src": "/icon.png", "sizes": "512x512", "type": "image/png" }
              ]
            }
            """);
        });

        app.MapGet("/sw.js", async ctx =>
        {
            ctx.Response.ContentType = "application/javascript; charset=utf-8";
            await ctx.Response.WriteAsync("self.addEventListener('install',e=>self.skipWaiting());self.addEventListener('activate',e=>e.waitUntil(self.clients.claim()));self.addEventListener('fetch',e=>{});");
        });

        app.MapGet("/icon.png", async ctx =>
        {
            var data = ReadEmbeddedResource("icon.png");
            if (data != null)
            {
                ctx.Response.ContentType = "image/png";
                ctx.Response.Headers["Cache-Control"] = "public, max-age=86400";
                await ctx.Response.Body.WriteAsync(data);
                return;
            }
            ctx.Response.StatusCode = 404;
        });

        app.MapGet("/api/info", () =>
        {
            var snap = GetDashboardSnapshot();
            var (scanning, _, _, _) = Rclone.GetCloudSnapshot();
            bool cloudReady;
            lock (_stateLock) cloudReady = !scanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled));
            return Results.Json(new
            {
                name = Environment.MachineName,
                app = "TikTokLAN",
                version = AppVersion,
                ip = LanDiscovery.GetPrimaryLanIp(),
                port = ServerPort,
                totalVideos = snap.Total,
                localVideos = snap.Local,
                cloudVideos = snap.Cloud,
                hasFfmpeg = HasFfmpeg,
                hasRclone = HasRclone,
                cloudScanning = scanning,
                cloudReady,
                rcloneConfigs = snap.Configs.Count,
                rcloneSources = snap.Sources.Count
            });
        });

        app.MapGet("/api/videos", (HttpContext ctx) =>
        {
            if (ctx.Request.Query["quick"] != "1") ScanLocalVideos();
            var (scanning, _, _, _) = Rclone.GetCloudSnapshot();
            ctx.Response.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0";
            lock (_stateLock)
            {
                return Results.Json(new
                {
                    rootDirs = _rootDirs,
                    hasFfmpeg = HasFfmpeg,
                    hasRclone = HasRclone,
                    cloudScanning = scanning,
                    cloudReady = !scanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled)),
                    rcloneConfigs = _rcloneConfigs,
                    rcloneSources = _rcloneSources,
                    collectionProgress = _collectionProgressMap,
                    videos = _videos
                });
            }
        });

        app.MapPost("/api/progress", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var root = doc.RootElement;
            var id = root.TryGetProperty("id", out var idEl) ? (idEl.GetString() ?? "") : "";
            double pos = root.TryGetProperty("position", out var pEl) && pEl.TryGetDouble(out var pv) ? pv : 0;
            double dur = root.TryGetProperty("duration", out var dEl) && dEl.TryGetDouble(out var dv) ? dv : 0;
            double watchSec = root.TryGetProperty("watchSeconds", out var wEl) && wEl.TryGetDouble(out var wv) ? wv : 999;
            bool clear = root.TryGetProperty("clear", out var cEl) && cEl.ValueKind == JsonValueKind.True;

            if (string.IsNullOrEmpty(id)) return Results.BadRequest();

            bool saved = false;
            lock (_stateLock)
            {
                _videoById.TryGetValue(id, out var v);
                if (dur <= 0 && v != null && v.Duration > 0) dur = v.Duration;

                // Ignore very short videos (< 60s) unless explicitly clearing
                if (!clear && dur > 0 && dur < 60.0)
                {
                    return Results.Json(new { ok = true, saved = false, reason = "too_short" });
                }

                bool finished = !clear && dur > 0 && (pos >= dur - 10.0 || (pos / dur) >= 0.95);
                if (clear || finished)
                {
                    _progressMap.Remove(id);
                    if (v != null)
                    {
                        v.Progress = 0;
                        if (!string.IsNullOrEmpty(v.CollectionId))
                        {
                            if (finished)
                            {
                                // Advance collection resume point to the next episode if one exists; otherwise reset collection
                                var nextEp = _videos.FirstOrDefault(x =>
                                    x.CollectionId == v.CollectionId && x.EpisodeIndex == v.EpisodeIndex + 1);
                                if (nextEp != null)
                                {
                                    _collectionProgressMap[v.CollectionId] = new CollectionProgressEntry
                                    {
                                        VideoId = nextEp.Id,
                                        Position = 0,
                                        UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                                    };
                                }
                                else
                                {
                                    _collectionProgressMap.Remove(v.CollectionId);
                                }
                            }
                            else if (_collectionProgressMap.TryGetValue(v.CollectionId, out var cp) && cp.VideoId == id)
                            {
                                _collectionProgressMap.Remove(v.CollectionId);
                            }
                        }
                    }
                    SaveStateLocked();
                    return Results.Json(new { ok = true, saved = false, cleared = true });
                }

                // Ignore quick swipes (watched < 5s and still near start < 10s)
                if (watchSec < 5.0 && pos < 10.0)
                {
                    return Results.Json(new { ok = true, saved = false, reason = "quick_swipe" });
                }

                if (pos >= 5.0)
                {
                    double cleanPos = Math.Round(pos, 1);
                    _progressMap[id] = cleanPos;
                    if (v != null)
                    {
                        v.Progress = cleanPos;
                        if (!string.IsNullOrEmpty(v.CollectionId))
                        {
                            _collectionProgressMap[v.CollectionId] = new CollectionProgressEntry
                            {
                                VideoId = v.Id,
                                Position = cleanPos,
                                UpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                            };
                        }
                        RecordHistoryLocked(v, cleanPos, dur);
                    }
                    SaveStateLocked();
                    saved = true;
                }
            }
            return Results.Json(new { ok = true, saved });
        });

        // Playback History APIs (Collection-grouped, safe cloud-loading vs deleted status, real frame thumbnails)
        app.MapGet("/api/history", () =>
        {
            var (scanning, _, _, _) = Rclone.GetCloudSnapshot();
            lock (_stateLock)
            {
                bool cloudReady = !scanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled));
                var existingCols = new Dictionary<string, List<VideoItem>>();
                foreach (var v in _videos)
                {
                    if (!string.IsNullOrEmpty(v.CollectionId))
                    {
                        if (!existingCols.TryGetValue(v.CollectionId, out var list))
                        {
                            list = new List<VideoItem>();
                            existingCols[v.CollectionId] = list;
                        }
                        list.Add(v);
                    }
                }

                var result = new List<HistoryEntry>(_history.Count);
                foreach (var h in _history)
                {
                    string status;
                    double livePos = h.Position;
                    double liveDur = h.Duration;
                    string liveVideoId = h.VideoId;
                    string liveVideoName = h.VideoName;
                    int liveEpIdx = h.EpisodeIndex;
                    int liveColCnt = h.CollectionCount;

                    if (h.ExplicitlyDeleted)
                    {
                        status = "deleted";
                    }
                    else if (_videoById.TryGetValue(h.VideoId, out var liveV))
                    {
                        status = "available";
                        livePos = _progressMap.TryGetValue(liveV.Id, out var p) ? p : h.Position;
                        if (liveV.Duration > 0) liveDur = liveV.Duration;
                        liveEpIdx = liveV.EpisodeIndex;
                        liveColCnt = liveV.CollectionCount;
                    }
                    else if (h.IsCollection && !string.IsNullOrEmpty(h.CollectionId) && existingCols.TryGetValue(h.CollectionId, out var colEps) && colEps.Count > 0)
                    {
                        status = "available";
                        var pick = colEps.OrderBy(x => x.SeasonOrder).ThenBy(x => x.EpisodeIndex).First();
                        liveVideoId = pick.Id;
                        liveVideoName = pick.Name;
                        liveEpIdx = pick.EpisodeIndex;
                        liveColCnt = pick.CollectionCount;
                        livePos = _progressMap.TryGetValue(pick.Id, out var p) ? p : 0;
                    }
                    else
                    {
                        // Not currently in video index: NEVER mark cloud videos deleted while cloud scan is incomplete!
                        if (h.SourceType == "rclone" && !cloudReady)
                            status = "loading";
                        else
                            status = "deleted";
                    }

                    result.Add(new HistoryEntry
                    {
                        Key = h.Key,
                        IsCollection = h.IsCollection,
                        VideoId = liveVideoId,
                        VideoName = liveVideoName,
                        CollectionId = h.CollectionId,
                        CollectionName = h.CollectionName,
                        CollectionType = h.CollectionType,
                        SeasonLabel = h.SeasonLabel,
                        EpisodeIndex = liveEpIdx,
                        CollectionCount = liveColCnt,
                        SourceType = h.SourceType,
                        Folder = h.Folder,
                        Position = livePos,
                        Duration = liveDur,
                        PlayedAt = h.PlayedAt,
                        ExplicitlyDeleted = h.ExplicitlyDeleted,
                        Status = status,
                        ThumbUrl = $"/api/thumb/{liveVideoId}"
                    });
                }

                return Results.Json(new
                {
                    ok = true,
                    cloudReady,
                    cloudScanning = scanning,
                    history = result
                });
            }
        });

        app.MapPost("/api/history", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var root = doc.RootElement;
            var id = root.TryGetProperty("id", out var idEl) ? (idEl.GetString() ?? "") : "";
            double pos = root.TryGetProperty("position", out var pEl) && pEl.TryGetDouble(out var pv) ? pv : -1;
            double dur = root.TryGetProperty("duration", out var dEl) && dEl.TryGetDouble(out var dv) ? dv : 0;
            if (string.IsNullOrEmpty(id)) return Results.BadRequest();

            VideoItem? target;
            lock (_stateLock)
            {
                if (!_videoById.TryGetValue(id, out target)) return Results.Json(new { ok = false });
                double finalPos = pos >= 0 ? pos : (_progressMap.TryGetValue(id, out var savedP) ? savedP : 0);
                double finalDur = dur > 0 ? dur : target.Duration;
                RecordHistoryLocked(target, finalPos, finalDur);
                SaveStateLocked();
            }
            _ = Task.Run(() => EnsureThumbnailAsync(target, CancellationToken.None));
            return Results.Json(new { ok = true });
        });

        app.MapPost("/api/history/clear", async (HttpContext ctx) =>
        {
            string? key = null;
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
                if (doc.RootElement.TryGetProperty("key", out var kEl)) key = kEl.GetString();
            }
            catch { }

            lock (_stateLock)
            {
                if (!string.IsNullOrWhiteSpace(key))
                    _history.RemoveAll(h => h.Key == key);
                else
                    _history.Clear();
                SaveStateLocked();
            }
            return Results.Json(new { ok = true });
        });

        // Video Frame Thumbnail Endpoint (Disk-cached in thumbs/<id>.jpg via FFmpeg)
        app.MapGet("/api/thumb/{id}", async (HttpContext ctx, string id) =>
        {
            var safeId = System.IO.Path.GetFileName(id);
            if (string.IsNullOrWhiteSpace(safeId)) { ctx.Response.StatusCode = 400; return; }
            var thumbPath = System.IO.Path.Combine(ThumbsDir, safeId + ".jpg");

            if (!File.Exists(thumbPath))
            {
                VideoItem? v;
                lock (_stateLock) _videoById.TryGetValue(safeId, out v);
                if (v != null)
                {
                    await EnsureThumbnailAsync(v, ctx.RequestAborted);
                }
            }

            if (!File.Exists(thumbPath)) { ctx.Response.StatusCode = 404; return; }
            ctx.Response.Headers["Cache-Control"] = "public, max-age=604800";
            await Results.File(thumbPath, "image/jpeg").ExecuteAsync(ctx);
        });

        app.MapPost("/api/watched", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var root = doc.RootElement;
            var id = root.GetProperty("id").GetString() ?? "";
            var watched = root.GetProperty("watched").GetBoolean();
            bool applyCollection = root.TryGetProperty("applyCollection", out var acEl) && acEl.ValueKind == JsonValueKind.True;

            var affected = new List<string>();
            lock (_stateLock)
            {
                if (_videoById.TryGetValue(id, out var target) && applyCollection && !string.IsNullOrEmpty(target.CollectionId))
                {
                    var colItems = _videos.Where(x => x.CollectionId == target.CollectionId).ToList();
                    foreach (var v in colItems)
                    {
                        if (watched) _watchedMap[v.Id] = true; else _watchedMap.Remove(v.Id);
                        v.Watched = watched;
                        v.CollectionWatched = watched;
                        affected.Add(v.Id);
                    }
                    if (watched) _completedCollections[target.CollectionId] = true;
                    else _completedCollections.Remove(target.CollectionId);
                }
                else
                {
                    if (watched) _watchedMap[id] = true; else _watchedMap.Remove(id);
                    if (_videoById.TryGetValue(id, out var v))
                    {
                        v.Watched = watched;
                        if (!string.IsNullOrEmpty(v.CollectionId))
                        {
                            var colItems = _videos.Where(x => x.CollectionId == v.CollectionId).ToList();
                            bool allW = colItems.All(x => x.Watched);
                            foreach (var ep in colItems) ep.CollectionWatched = allW;
                            if (allW) _completedCollections[v.CollectionId] = true;
                            else _completedCollections.Remove(v.CollectionId);
                        }
                        else
                        {
                            v.CollectionWatched = watched;
                        }
                    }
                    affected.Add(id);
                }
                SaveStateLocked();
            }
            StateUpdated?.Invoke();
            return Results.Json(new { ok = true, affectedIds = affected });
        });

        app.MapPost("/api/favorite", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var id = doc.RootElement.GetProperty("id").GetString() ?? "";
            var fav = doc.RootElement.GetProperty("favorite").GetBoolean();

            var affected = new List<string>();
            lock (_stateLock)
            {
                if (_videoById.TryGetValue(id, out var target) && !string.IsNullOrEmpty(target.CollectionId))
                {
                    foreach (var v in _videos.Where(x => x.CollectionId == target.CollectionId))
                    {
                        if (fav) _favoriteMap[v.Id] = true; else _favoriteMap.Remove(v.Id);
                        v.Favorite = fav;
                        affected.Add(v.Id);
                    }
                }
                else
                {
                    if (fav) _favoriteMap[id] = true; else _favoriteMap.Remove(id);
                    if (_videoById.TryGetValue(id, out var v)) v.Favorite = fav;
                    affected.Add(id);
                }
                SaveStateLocked();
            }
            StateUpdated?.Invoke();
            return Results.Json(new { ok = true, affectedIds = affected });
        });

        app.MapPost("/api/delete-one", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var id = doc.RootElement.GetProperty("id").GetString() ?? "";
            List<VideoItem> targets;
            lock (_stateLock)
            {
                if (!_videoById.TryGetValue(id, out var target)) return Results.NotFound();
                targets = !string.IsNullOrEmpty(target.CollectionId)
                    ? _videos.Where(x => x.CollectionId == target.CollectionId).ToList()
                    : [target];
            }

            var deletedIds = new List<string>();
            var failed = new List<string>();
            var localDirsByRoot = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
            VideoItem? cloudColSample = null;
            bool isCollection = targets.Count > 0 && !string.IsNullOrEmpty(targets[0].CollectionId);

            foreach (var item in targets)
            {
                var (ok, err) = await DeleteVideoItemAsync(item);
                if (ok)
                {
                    deletedIds.Add(item.Id);
                    if (item.SourceType == "local" && isCollection && !string.IsNullOrEmpty(item.RootDir))
                    {
                        var dir = System.IO.Path.GetDirectoryName(item.FullPath);
                        if (!string.IsNullOrEmpty(dir))
                        {
                            if (!localDirsByRoot.TryGetValue(item.RootDir, out var set))
                            {
                                set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                                localDirsByRoot[item.RootDir] = set;
                            }
                            set.Add(dir);
                        }
                    }
                    else if (item.SourceType == "rclone" && isCollection && cloudColSample == null)
                    {
                        cloudColSample = item;
                    }
                }
                else
                {
                    failed.Add($"{item.Name} ({err})");
                }
            }

            if (failed.Count == 0 && isCollection)
            {
                foreach (var kv in localDirsByRoot)
                {
                    var colRoot = !string.IsNullOrEmpty(targets[0].CollectionDirRel)
                        ? System.IO.Path.Combine(kv.Key, targets[0].CollectionDirRel.Replace('/', System.IO.Path.DirectorySeparatorChar))
                        : null;
                    CollectionHelper.CleanupEmptyLocalDirectories(kv.Value, kv.Key, colRoot);
                }
                if (cloudColSample != null)
                    await Rclone.CleanupEmptyCloudDirsAsync(cloudColSample);
            }

            lock (_stateLock)
            {
                var delSet = new HashSet<string>(deletedIds);
                foreach (var did in deletedIds)
                {
                    _watchedMap.Remove(did);
                    _favoriteMap.Remove(did);
                    _progressMap.Remove(did);
                }
                if (isCollection && targets.Count > 0 && !string.IsNullOrEmpty(targets[0].CollectionId))
                {
                    var cid = targets[0].CollectionId;
                    _collectionProgressMap.Remove(cid);
                    _completedCollections.Remove(cid);
                    foreach (var h in _history.Where(x => x.CollectionId == cid)) h.ExplicitlyDeleted = true;
                }
                foreach (var h in _history.Where(x => delSet.Contains(x.VideoId))) h.ExplicitlyDeleted = true;
                foreach (var k in _collectionProgressMap.Where(kv => delSet.Contains(kv.Value.VideoId)).Select(kv => kv.Key).ToList())
                    _collectionProgressMap.Remove(k);
                SaveStateLocked();
            }
            ScanLocalVideos(forceRebuild: true);

            if (deletedIds.Count == 0 && failed.Count > 0)
                return Results.Json(new { ok = false, error = string.Join("; ", failed), deletedIds, deletedCount = 0 });

            return Results.Json(new { ok = true, deletedIds, deletedCount = deletedIds.Count, failedFiles = failed });
        });

        app.MapPost("/api/delete-watched", async () =>
        {
            List<VideoItem> targets;
            lock (_stateLock)
            {
                bool cloudReady = !Rclone.IsScanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled));
                // ALL-OR-NOTHING Collection Rule:
                // A collection is eligible for cleanup ONLY when EVERY SINGLE episode is marked Watched
                // AND NO episode is Favorited (and cloud scan is complete for cloud collections)!
                var fullyWatchedColIds = new HashSet<string>();
                foreach (var grp in _videos.Where(v => !string.IsNullOrEmpty(v.CollectionId)).GroupBy(v => v.CollectionId))
                {
                    bool isCloudCol = grp.Any(x => x.SourceType == "rclone");
                    if (isCloudCol && !cloudReady) continue;
                    if (grp.All(x => x.Watched) && grp.All(x => !x.Favorite))
                    {
                        fullyWatchedColIds.Add(grp.Key);
                    }
                }

                targets = _videos.Where(v =>
                    (string.IsNullOrEmpty(v.CollectionId) && v.Watched && !v.Favorite) ||
                    (!string.IsNullOrEmpty(v.CollectionId) && fullyWatchedColIds.Contains(v.CollectionId))
                ).ToList();
            }

            int deleted = 0;
            long freed = 0;
            var deletedIds = new List<string>();
            var failed = new List<string>();
            var failedCols = new HashSet<string>();
            var localColDirs = new Dictionary<string, (string RootDir, string ColDirRel, HashSet<string> Dirs)>();
            var cloudColSamples = new Dictionary<string, VideoItem>();

            foreach (var v in targets)
            {
                var (ok, err) = await DeleteVideoItemAsync(v);
                if (ok)
                {
                    deleted++;
                    freed += v.Size;
                    deletedIds.Add(v.Id);
                    lock (_stateLock)
                    {
                        _watchedMap.Remove(v.Id);
                        _favoriteMap.Remove(v.Id);
                        _progressMap.Remove(v.Id);
                        foreach (var h in _history.Where(x => x.VideoId == v.Id || (!string.IsNullOrEmpty(v.CollectionId) && x.CollectionId == v.CollectionId)))
                            h.ExplicitlyDeleted = true;
                        if (!string.IsNullOrEmpty(v.CollectionId))
                        {
                            _completedCollections.Remove(v.CollectionId);
                            if (_collectionProgressMap.TryGetValue(v.CollectionId, out var cp) && cp.VideoId == v.Id)
                                _collectionProgressMap.Remove(v.CollectionId);
                        }
                    }

                    if (!string.IsNullOrEmpty(v.CollectionId))
                    {
                        if (v.SourceType == "local" && !string.IsNullOrEmpty(v.RootDir))
                        {
                            var dir = System.IO.Path.GetDirectoryName(v.FullPath);
                            if (!string.IsNullOrEmpty(dir))
                            {
                                if (!localColDirs.TryGetValue(v.CollectionId, out var entry))
                                {
                                    entry = (v.RootDir, v.CollectionDirRel, new HashSet<string>(StringComparer.OrdinalIgnoreCase));
                                    localColDirs[v.CollectionId] = entry;
                                }
                                entry.Dirs.Add(dir);
                            }
                        }
                        else if (v.SourceType == "rclone" && !cloudColSamples.ContainsKey(v.CollectionId))
                        {
                            cloudColSamples[v.CollectionId] = v;
                        }
                    }
                }
                else
                {
                    failed.Add($"{v.Name} ({err})");
                    if (!string.IsNullOrEmpty(v.CollectionId)) failedCols.Add(v.CollectionId);
                }
            }

            foreach (var kv in localColDirs)
            {
                if (!failedCols.Contains(kv.Key))
                {
                    var colRoot = !string.IsNullOrEmpty(kv.Value.ColDirRel)
                        ? System.IO.Path.Combine(kv.Value.RootDir, kv.Value.ColDirRel.Replace('/', System.IO.Path.DirectorySeparatorChar))
                        : null;
                    CollectionHelper.CleanupEmptyLocalDirectories(kv.Value.Dirs, kv.Value.RootDir, colRoot);
                }
            }
            foreach (var kv in cloudColSamples)
            {
                if (!failedCols.Contains(kv.Key))
                    await Rclone.CleanupEmptyCloudDirsAsync(kv.Value);
            }

            SaveState();
            ScanLocalVideos(forceRebuild: true);
            return Results.Json(new { ok = true, deletedCount = deleted, deletedIds, freedBytes = freed, failedFiles = failed });
        });

        app.MapGet("/api/rescan", async (HttpContext ctx) =>
        {
            ScanLocalVideos(forceRebuild: true);
            if (ctx.Request.Query["cloud"] != "0") await Rclone.ScanSourcesAsync(forceRefresh: true);
            var (scanning, _, _, _) = Rclone.GetCloudSnapshot();
            lock (_stateLock)
            {
                return Results.Json(new
                {
                    rootDirs = _rootDirs,
                    hasFfmpeg = HasFfmpeg,
                    hasRclone = HasRclone,
                    cloudScanning = scanning,
                    cloudReady = !scanning && (Rclone.HasSuccessfulScan || _rcloneSources.All(s => !s.Enabled)),
                    rcloneConfigs = _rcloneConfigs,
                    rcloneSources = _rcloneSources,
                    collectionProgress = _collectionProgressMap,
                    videos = _videos
                });
            }
        });

        app.MapPost("/api/dirs", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var action = doc.RootElement.GetProperty("action").GetString() ?? "";
            var dir = doc.RootElement.GetProperty("dir").GetString() ?? "";
            if (action == "add")
            {
                var (ok, err) = AddLocalDir(dir);
                if (!ok) return Results.Json(new { ok = false, error = err });
            }
            else if (action == "remove")
            {
                RemoveLocalDir(dir);
            }
            lock (_stateLock) return Results.Json(new { ok = true, rootDirs = _rootDirs });
        });

        // Rclone REST APIs (used by iOS App & PWA)
        app.MapGet("/api/rclone/detect", () =>
        {
            var (ok, exePath) = Rclone.CheckDefaultRclone();
            return Results.Json(new { hasRclone = ok, defaultExe = exePath, detectedConfs = Rclone.DetectLocalConfFiles() });
        });

        app.MapGet("/api/rclone/configs", () =>
        {
            var (cfgs, srcs) = GetRcloneSnapshot();
            var (scanning, lastErr, cloudCnt, _) = Rclone.GetCloudSnapshot();
            return Results.Json(new { configs = cfgs, sources = srcs, scanning, lastError = lastErr, cloudCount = cloudCnt });
        });

        app.MapPost("/api/rclone/configs", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var root = doc.RootElement;
            var action = root.GetProperty("action").GetString() ?? "";
            if (action is "add" or "update")
            {
                var id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
                var name = root.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "";
                var conf = root.TryGetProperty("configPath", out var cEl) ? cEl.GetString() ?? "" : "";
                var exe = root.TryGetProperty("rcloneExe", out var eEl) ? eEl.GetString() ?? "" : "";
                var proxy = root.TryGetProperty("proxy", out var pEl) ? pEl.GetString() ?? "" : "";
                var (ok, saved, err) = SaveRcloneConfig(action == "update" ? id : null, name, conf, exe, proxy);
                if (!ok) return Results.Json(new { ok = false, error = err });
                var (cfgs, _) = GetRcloneSnapshot();
                return Results.Json(new { ok = true, config = saved, configs = cfgs });
            }
            if (action == "delete")
            {
                var id = root.GetProperty("id").GetString() ?? "";
                DeleteRcloneConfig(id);
                var (cfgs, srcs) = GetRcloneSnapshot();
                return Results.Json(new { ok = true, configs = cfgs, sources = srcs });
            }
            return Results.BadRequest();
        });

        app.MapGet("/api/rclone/remotes", async (HttpContext ctx) =>
        {
            var cfgId = ctx.Request.Query["configId"].ToString();
            var cfg = GetRcloneConfigById(cfgId);
            if (cfg == null) return Results.Json(new { ok = false, error = "配置不存在" });
            var (ok, remotes, err) = await Rclone.ParseRemotesAsync(cfg);
            return Results.Json(new { ok, remotes, error = err });
        });

        // Strictly LAN/loopback-only credential export for iOS Direct Cloud Mode one-tap import
        app.MapGet("/api/rclone/export-direct", async (HttpContext ctx) =>
        {
            if (ctx.Request.Headers.ContainsKey("X-Forwarded-For") || !IsPrivateOrLoopbackIP(ctx.Connection.RemoteIpAddress))
            {
                ctx.Response.StatusCode = 403;
                return Results.Json(new { ok = false, error = "仅允许局域网设备访问凭证导出接口" });
            }
            var (ok, accounts, err) = await Rclone.ExportDirectAccountsAsync(ctx.RequestAborted);
            return Results.Json(new { ok, accounts, error = err });
        });

        app.MapGet("/api/rclone/browse", async (HttpContext ctx) =>
        {
            var cfgId = ctx.Request.Query["configId"].ToString();
            var remote = ctx.Request.Query["remote"].ToString();
            var subPath = ctx.Request.Query["path"].ToString();
            var cfg = GetRcloneConfigById(cfgId);
            if (cfg == null) return Results.Json(new { ok = false, error = "配置不存在" });
            var (ok, entries, err) = await Rclone.BrowseDirAsync(cfg, remote, subPath, ctx.RequestAborted);
            return Results.Json(new { ok, path = subPath.Trim('/'), entries, error = err });
        });

        app.MapPost("/api/rclone/sources", async (HttpContext ctx) =>
        {
            using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
            var root = doc.RootElement;
            var action = root.GetProperty("action").GetString() ?? "";
            if (action == "add")
            {
                var cfgId = root.GetProperty("configId").GetString() ?? "";
                var remote = root.GetProperty("remote").GetString() ?? "";
                var rPath = root.TryGetProperty("remotePath", out var rp) ? rp.GetString() ?? "" : "";
                var label = root.TryGetProperty("label", out var lb) ? lb.GetString() ?? "" : "";
                var (ok, err) = AddRcloneSource(cfgId, remote, rPath, label);
                var (_, srcs) = GetRcloneSnapshot();
                return Results.Json(new { ok, error = err, sources = srcs });
            }
            if (action == "remove")
            {
                var id = root.GetProperty("id").GetString() ?? "";
                RemoveRcloneSource(id);
                var (_, srcs) = GetRcloneSnapshot();
                return Results.Json(new { ok = true, sources = srcs });
            }
            return Results.BadRequest();
        });

        app.MapPost("/api/rclone/rescan", async () =>
        {
            var err = await Rclone.ScanSourcesAsync(forceRefresh: true);
            if (err != null) return Results.Json(new { ok = false, error = err });
            return Results.Json(new { ok = true });
        });

        app.MapGet("/api/rclone/updater", () => Results.Json(Rclone.GetUpdaterStatus()));
        app.MapGet("/api/ffmpeg/updater", () => Results.Json(Ffmpeg.GetUpdaterStatus()));
        app.MapGet("/api/tools/updater", () => Results.Json(new
        {
            rclone = Rclone.GetUpdaterStatus(),
            ffmpeg = Ffmpeg.GetUpdaterStatus()
        }));

        app.MapGet("/api/stats/speed", () => Results.Json(new { bytesPerSec = Rclone.GetCurrentBytesPerSecond() }));

        app.MapPost("/api/prefetch/{id}", (string id) =>
        {
            VideoItem? v;
            lock (_stateLock) _videoById.TryGetValue(id, out v);
            if (v != null && v.SourceType == "rclone")
            {
                _ = Task.Run(async () =>
                {
                    using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                    await Rclone.PrefetchVideoHeaderAndTailAsync(v, cts.Token);
                });
            }
            return Results.Json(new { ok = true });
        });

        // External Subtitle Serving (Local + Rclone Cloud Proxy)
        app.MapGet("/api/subtitle/{id}", async (HttpContext ctx, string id) =>
        {
            SubtitleItem? sub;
            lock (_stateLock) _subtitleById.TryGetValue(id, out sub);
            if (sub == null) { ctx.Response.StatusCode = 404; return; }

            if (sub.SourceType == "rclone")
            {
                await Rclone.ProxySubtitleAsync(ctx, sub);
                return;
            }

            if (!File.Exists(sub.FullPath)) { ctx.Response.StatusCode = 404; return; }
            var ct = sub.Ext.Equals(".vtt", StringComparison.OrdinalIgnoreCase)
                ? "text/vtt; charset=utf-8"
                : "text/plain; charset=utf-8";
            ctx.Response.Headers["Cache-Control"] = "public, max-age=3600";
            await Results.File(sub.FullPath, ct).ExecuteAsync(ctx);
        });

        // HTTP 206 Range Video Streaming (Local + Rclone VFS Proxy)
        app.MapMethods("/api/stream/{id}", ["GET", "HEAD"], async (HttpContext ctx, string id) =>
        {
            VideoItem? v;
            lock (_stateLock) _videoById.TryGetValue(id, out v);
            if (v == null) { ctx.Response.StatusCode = 404; return; }

            if (v.SourceType == "rclone")
            {
                await Rclone.ProxyStreamAsync(ctx, v);
                return;
            }

            if (!File.Exists(v.FullPath)) { ctx.Response.StatusCode = 404; return; }
            ctx.Response.Headers["Cache-Control"] = "no-store";
            await Results.File(v.FullPath, DetectContentType(v.Ext), enableRangeProcessing: true).ExecuteAsync(ctx);
        });

        // FFmpeg VOD HLS Streaming (NVENC/QSV/AMF + 64MB RAM Cache)
        app.MapGet("/api/hls/{id}/{fileReq}", async (HttpContext ctx, string id, string fileReq) =>
        {
            await HandleHlsAsync(ctx, id, fileReq);
        });

        _webApp = app;
        _ = Task.Run(async () =>
        {
            try { await app.RunAsync(); } catch { }
        });
    }

    private async Task<(bool Ok, string Error)> DeleteVideoItemAsync(VideoItem v)
    {
        if (v.SourceType == "rclone")
            return await Rclone.DeleteVideoAsync(v);

        for (int i = 0; i < 6; i++)
        {
            try
            {
                if (File.Exists(v.FullPath)) File.Delete(v.FullPath);
                foreach (var sub in v.Subtitles)
                {
                    try
                    {
                        if (!string.IsNullOrEmpty(sub.FullPath) && File.Exists(sub.FullPath))
                            File.Delete(sub.FullPath);
                    }
                    catch { }
                }
                return (true, "");
            }
            catch (Exception ex)
            {
                if (i == 5) return (false, ex.Message);
                await Task.Delay(120);
            }
        }
        return (false, "删除失败");
    }

    // =========================================================================
    // FFmpeg Hardware-Accelerated VOD HLS Engine
    // =========================================================================

    private string GetBestEncoder()
    {
        lock (_hwLock)
        {
            if (_hwEncoder != null) return _hwEncoder;
            var ffExe = Ffmpeg.ResolveFfmpegExe() ?? "ffmpeg";
            foreach (var enc in new[] { "h264_nvenc", "h264_qsv", "h264_amf" })
            {
                try
                {
                    var psi = new ProcessStartInfo(ffExe, $"-hide_banner -loglevel error -f lavfi -i color=c=black:s=256x256:d=0.1 -vframes 1 -c:v {enc} -f null -")
                    {
                        UseShellExecute = false,
                        CreateNoWindow = true
                    };
                    using var p = Process.Start(psi);
                    if (p != null && p.WaitForExit(4000) && p.ExitCode == 0)
                    {
                        _hwEncoder = enc;
                        return enc;
                    }
                }
                catch { }
            }
            _hwEncoder = "libx264";
            return _hwEncoder;
        }
    }

    private async Task<VideoMeta> ProbeMetaAsync(VideoItem v)
    {
        lock (_metaLock)
        {
            if (_metaCache.TryGetValue(v.Id, out var cached) && cached.Duration > 0)
                return cached;
        }

        string inputSpec = v.FullPath;
        if (v.SourceType == "rclone")
        {
            var (u, _) = await Rclone.GetInternalUrlAsync(v);
            if (u == null) return new VideoMeta(60.0, "", "");
            inputSpec = u;
        }

        var meta = new VideoMeta(60.0, "", "");
        try
        {
            var probeExe = Ffmpeg.ResolveFfprobeExe() ?? "ffprobe";
            var psi = new ProcessStartInfo
            {
                FileName = probeExe,
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            foreach (var a in new[] { "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name,pix_fmt", "-show_entries", "format=duration", "-of", "json", inputSpec })
                psi.ArgumentList.Add(a);

            using var p = Process.Start(psi);
            if (p != null)
            {
                var outStr = await p.StandardOutput.ReadToEndAsync();
                await p.WaitForExitAsync();
                using var doc = JsonDocument.Parse(outStr);
                double dur = 60.0;
                if (doc.RootElement.TryGetProperty("format", out var fmt) &&
                    fmt.TryGetProperty("duration", out var dEl) &&
                    double.TryParse(dEl.GetString(), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var parsedDur) &&
                    parsedDur > 0)
                {
                    dur = parsedDur;
                }
                string codec = "", pix = "";
                if (doc.RootElement.TryGetProperty("streams", out var streams) && streams.GetArrayLength() > 0)
                {
                    var s0 = streams[0];
                    if (s0.TryGetProperty("codec_name", out var cEl)) codec = (cEl.GetString() ?? "").ToLowerInvariant();
                    if (s0.TryGetProperty("pix_fmt", out var pEl)) pix = (pEl.GetString() ?? "").ToLowerInvariant();
                }
                meta = new VideoMeta(dur, codec, pix);
            }
        }
        catch { }

        lock (_metaLock) _metaCache[v.Id] = meta;
        lock (_stateLock) v.Duration = meta.Duration;
        return meta;
    }

    private void RecordHistoryLocked(VideoItem v, double pos, double dur)
    {
        bool isCol = !string.IsNullOrEmpty(v.CollectionId);
        string key = isCol ? $"col:{v.CollectionId}" : $"vid:{v.Id}";
        long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();

        var existing = _history.FirstOrDefault(x => x.Key == key);
        double finalDur = dur > 0 ? dur : (v.Duration > 0 ? v.Duration : (existing?.Duration ?? 0));
        double finalPos = pos >= 0 ? pos : (existing?.Position ?? 0);

        _history.RemoveAll(x => x.Key == key);
        _history.Insert(0, new HistoryEntry
        {
            Key = key,
            IsCollection = isCol,
            VideoId = v.Id,
            VideoName = v.Name,
            CollectionId = v.CollectionId,
            CollectionName = v.CollectionName,
            CollectionType = v.CollectionType,
            SeasonLabel = v.SeasonLabel,
            EpisodeIndex = v.EpisodeIndex,
            CollectionCount = v.CollectionCount,
            SourceType = v.SourceType,
            Folder = v.Folder,
            Position = Math.Round(finalPos, 1),
            Duration = Math.Round(finalDur, 1),
            PlayedAt = now,
            ExplicitlyDeleted = false,
            Status = "available",
            ThumbUrl = $"/api/thumb/{v.Id}"
        });

        if (_history.Count > 200)
            _history.RemoveRange(200, _history.Count - 200);
    }

    private Task EnsureThumbnailAsync(VideoItem v, CancellationToken ct)
    {
        if (!HasFfmpeg) return Task.CompletedTask;
        Directory.CreateDirectory(ThumbsDir);
        var outPath = System.IO.Path.Combine(ThumbsDir, v.Id + ".jpg");
        if (File.Exists(outPath)) return Task.CompletedTask;

        Task task;
        lock (_thumbLock)
        {
            if (_thumbInFlight.TryGetValue(v.Id, out var existing))
            {
                task = existing;
            }
            else
            {
                task = GenerateThumbnailCoreAsync(v, outPath);
                _thumbInFlight[v.Id] = task;
            }
        }
        return ct.CanBeCanceled ? task.WaitAsync(ct) : task;
    }

    private async Task GenerateThumbnailCoreAsync(VideoItem v, string outPath)
    {
        try
        {
            await _thumbSem.WaitAsync();
            try
            {
                if (File.Exists(outPath)) return;

                string inputSpec = v.FullPath;
                if (v.SourceType == "rclone")
                {
                    var (u, _) = await Rclone.GetInternalUrlAsync(v);
                    if (u == null) return;
                    inputSpec = u;
                }
                else if (!File.Exists(v.FullPath))
                {
                    return;
                }

                var ffExe = Ffmpeg.ResolveFfmpegExe() ?? "ffmpeg";
                double seekSec = v.Duration > 15 ? Math.Min(8.0, v.Duration * 0.12) : 1.0;
                var tmpPath = outPath + ".tmp.jpg";

                bool extracted = await RunFfmpegThumbAsync(ffExe, inputSpec, seekSec, tmpPath, CancellationToken.None);
                if (!extracted && seekSec > 0)
                {
                    extracted = await RunFfmpegThumbAsync(ffExe, inputSpec, 0.0, tmpPath, CancellationToken.None);
                }

                if (extracted && File.Exists(tmpPath) && new FileInfo(tmpPath).Length > 0)
                {
                    File.Move(tmpPath, outPath, overwrite: true);
                }
                else
                {
                    try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch { }
                }
            }
            finally
            {
                _thumbSem.Release();
            }
        }
        catch { }
        finally
        {
            lock (_thumbLock) _thumbInFlight.Remove(v.Id);
        }
    }

    private static async Task<bool> RunFfmpegThumbAsync(string ffExe, string inputSpec, double seekSec, string outPath, CancellationToken ct)
    {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        var psi = new ProcessStartInfo(ffExe)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardError = true
        };
        psi.ArgumentList.Add("-hide_banner");
        psi.ArgumentList.Add("-loglevel");
        psi.ArgumentList.Add("error");
        if (seekSec > 0.1)
        {
            psi.ArgumentList.Add("-ss");
            psi.ArgumentList.Add(seekSec.ToString("F2", inv));
        }
        psi.ArgumentList.Add("-i");
        psi.ArgumentList.Add(inputSpec);
        psi.ArgumentList.Add("-frames:v");
        psi.ArgumentList.Add("1");
        psi.ArgumentList.Add("-vf");
        psi.ArgumentList.Add("scale=min(480\\,iw):-2");
        psi.ArgumentList.Add("-q:v");
        psi.ArgumentList.Add("5");
        psi.ArgumentList.Add("-y");
        psi.ArgumentList.Add(outPath);

        try
        {
            using var p = Process.Start(psi);
            if (p == null) return false;
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(15));
            await p.WaitForExitAsync(timeoutCts.Token);
            return p.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    private async Task HandleHlsAsync(HttpContext ctx, string id, string fileReq)
    {
        VideoItem? v;
        lock (_stateLock) _videoById.TryGetValue(id, out v);
        if (v == null) { ctx.Response.StatusCode = 404; return; }
        if (!HasFfmpeg) { ctx.Response.StatusCode = 503; await ctx.Response.WriteAsync("FFmpeg not found"); return; }

        const double segLen = 6.0;
        var mode = ctx.Request.Query["mode"].ToString();
        var quality = ctx.Request.Query["q"].ToString().ToLowerInvariant();
        if (quality != "720p" && quality != "high") quality = "1080p";

        if (fileReq == "index.m3u8")
        {
            var meta = await ProbeMetaAsync(v);
            var qParts = new List<string>();
            if (!string.IsNullOrEmpty(mode)) qParts.Add("mode=" + mode);
            if (quality != "1080p") qParts.Add("q=" + quality);
            var q = qParts.Count > 0 ? "?" + string.Join("&", qParts) : "";

            var sb = new StringBuilder();
            sb.AppendLine("#EXTM3U");
            sb.AppendLine("#EXT-X-VERSION:3");
            sb.AppendLine("#EXT-X-TARGETDURATION:6");
            sb.AppendLine("#EXT-X-MEDIA-SEQUENCE:0");
            sb.AppendLine("#EXT-X-PLAYLIST-TYPE:VOD");
            int idx = 0;
            for (double t = 0; t < meta.Duration; t += segLen)
            {
                double cur = Math.Min(segLen, meta.Duration - t);
                sb.AppendLine($"#EXTINF:{cur.ToString("F3", System.Globalization.CultureInfo.InvariantCulture)},");
                sb.AppendLine($"/api/hls/{id}/seg_{idx}.ts{q}");
                idx++;
            }
            sb.AppendLine("#EXT-X-ENDLIST");

            // Pre-encode seg_0 and seg_1 immediately into RAM while the client parses the playlist
            ScheduleHlsPrefetch(v, 0, idx, segLen, mode, quality);

            ctx.Response.ContentType = "application/vnd.apple.mpegurl";
            ctx.Response.Headers["Cache-Control"] = "no-cache";
            await ctx.Response.WriteAsync(sb.ToString());
            return;
        }

        if (fileReq.StartsWith("seg_") && fileReq.EndsWith(".ts") && int.TryParse(fileReq[4..^3], out int segIdx) && segIdx >= 0)
        {
            ctx.Response.ContentType = "video/MP2T";
            ctx.Response.Headers["Cache-Control"] = "public, max-age=3600";

            var meta = await ProbeMetaAsync(v);
            int totalSegs = Math.Max(1, (int)Math.Ceiling(meta.Duration / segLen));

            // Kick off 2-segment RAM lookahead immediately so next segments serve at full line speed (0ms wait!)
            ScheduleHlsPrefetch(v, segIdx + 1, totalSegs, segLen, mode, quality);

            var data = await GetOrBuildHlsSegmentAsync(v, segIdx, segLen, mode, quality, ctx.RequestAborted);
            if (data.Length > 0)
            {
                await ctx.Response.Body.WriteAsync(data, ctx.RequestAborted);
            }
            return;
        }

        ctx.Response.StatusCode = 404;
    }

    private void ScheduleHlsPrefetch(VideoItem v, int startIdx, int totalSegs, double segLen, string mode, string quality)
    {
        for (int offset = 0; offset < 2; offset++)
        {
            int nextIdx = startIdx + offset;
            if (nextIdx >= totalSegs) break;
            var key = $"{v.Id}_{nextIdx}_{mode}_{quality}";
            lock (_segLock)
            {
                if (_segCache.ContainsKey(key) || _segInFlight.ContainsKey(key)) continue;
            }
            _ = Task.Run(() => GetOrBuildHlsSegmentAsync(v, nextIdx, segLen, mode, quality, CancellationToken.None));
        }
    }

    private Task<byte[]> GetOrBuildHlsSegmentAsync(VideoItem v, int segIdx, double segLen, string mode, string quality, CancellationToken ct)
    {
        var cacheKey = $"{v.Id}_{segIdx}_{mode}_{quality}";
        Task<byte[]> task;
        lock (_segLock)
        {
            if (_segCache.TryGetValue(cacheKey, out var cached))
                return Task.FromResult(cached);

            if (_segInFlight.TryGetValue(cacheKey, out var existing))
            {
                task = existing;
            }
            else
            {
                task = BuildAndCacheHlsSegmentCoreAsync(v, segIdx, segLen, mode, quality, cacheKey);
                _segInFlight[cacheKey] = task;
            }
        }
        return ct.CanBeCanceled ? task.WaitAsync(ct) : task;
    }

    private async Task<byte[]> BuildAndCacheHlsSegmentCoreAsync(VideoItem v, int segIdx, double segLen, string mode, string quality, string cacheKey)
    {
        try
        {
            await _hlsEncodeSem.WaitAsync();
            try
            {
                lock (_segLock)
                {
                    if (_segCache.TryGetValue(cacheKey, out var cached)) return cached;
                }

                string inputSpec = v.FullPath;
                if (v.SourceType == "rclone")
                {
                    var (u, _) = await Rclone.GetInternalUrlAsync(v);
                    if (u == null) return [];
                    inputSpec = u;
                }

                var meta = await ProbeMetaAsync(v);
                var enc = GetBestEncoder();
                bool canCopy = mode != "transcode" && enc == "libx264" && meta.Codec == "h264" && (meta.PixFmt == "yuv420p" || string.IsNullOrEmpty(meta.PixFmt));

                var data = await RunFfmpegSegmentAsync(inputSpec, segIdx * segLen, segLen, enc, canCopy, quality, CancellationToken.None);
                if (data.Length == 0 && (enc != "libx264" || canCopy))
                {
                    data = await RunFfmpegSegmentAsync(inputSpec, segIdx * segLen, segLen, "libx264", false, quality, CancellationToken.None);
                }
                if (data.Length > 0)
                {
                    PutSegCache(cacheKey, data);
                }
                return data;
            }
            finally
            {
                _hlsEncodeSem.Release();
            }
        }
        catch
        {
            return [];
        }
        finally
        {
            lock (_segLock) _segInFlight.Remove(cacheKey);
        }
    }

    private void PutSegCache(string key, byte[] data)
    {
        if (data.Length == 0 || data.Length > MaxSegCacheBytes / 2) return;
        lock (_segLock)
        {
            if (_segCache.ContainsKey(key)) return;
            while (_segCacheSize + data.Length > MaxSegCacheBytes && _segOrder.Count > 0)
            {
                var old = _segOrder.Dequeue();
                if (_segCache.Remove(old, out var oldBytes)) _segCacheSize -= oldBytes.Length;
            }
            _segCache[key] = data;
            _segOrder.Enqueue(key);
            _segCacheSize += data.Length;
        }
    }

    private async Task<byte[]> RunFfmpegSegmentAsync(string inputSpec, double start, double len, string encoder, bool copyVideo, string quality, CancellationToken ct)
    {
        var inv = System.Globalization.CultureInfo.InvariantCulture;
        var (maxH, bv, maxRate, bufSize, cq, ab) = quality switch
        {
            "720p" => (720, "2M", "2800k", "4M", "27", "96k"),
            "high" => (1080, "8M", "10M", "14M", "21", "160k"),
            _ => (1080, "4M", "5500k", "8M", "24", "128k") // default 1080p smooth (ideal for 50Mbps home FRP upload)
        };

        var args = new List<string>
        {
            "-hide_banner", "-loglevel", "error",
            "-ss", start.ToString("F3", inv),
            "-i", inputSpec,
            "-t", len.ToString("F3", inv),
            "-output_ts_offset", start.ToString("F3", inv)
        };

        if (copyVideo)
        {
            args.AddRange(["-c:v", "copy", "-bsf:v", "h264_mp4toannexb", "-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", ab, "-f", "mpegts", "pipe:1"]);
        }
        else if (encoder == "h264_nvenc")
        {
            args.AddRange(["-vf", $"scale=-2:'min({maxH},ih)',format=nv12", "-c:v", "h264_nvenc", "-preset", "fast", "-cq", cq, "-b:v", bv, "-maxrate", maxRate, "-bufsize", bufSize, "-g", "30", "-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", ab, "-f", "mpegts", "pipe:1"]);
        }
        else if (encoder == "h264_qsv")
        {
            args.AddRange(["-vf", $"scale=-2:'min({maxH},ih)',format=nv12", "-c:v", "h264_qsv", "-preset", "veryfast", "-global_quality", cq, "-b:v", bv, "-maxrate", maxRate, "-g", "30", "-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", ab, "-f", "mpegts", "pipe:1"]);
        }
        else if (encoder == "h264_amf")
        {
            args.AddRange(["-vf", $"scale=-2:'min({maxH},ih)',format=nv12", "-c:v", "h264_amf", "-quality", "speed", "-b:v", bv, "-maxrate", maxRate, "-g", "30", "-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", ab, "-f", "mpegts", "pipe:1"]);
        }
        else
        {
            args.AddRange(["-vf", $"scale=-2:'min({maxH},ih)',format=yuv420p", "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-crf", cq, "-maxrate", maxRate, "-bufsize", bufSize, "-g", "30", "-sc_threshold", "0", "-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", ab, "-f", "mpegts", "pipe:1"]);
        }

        var ffExe = Ffmpeg.ResolveFfmpegExe() ?? "ffmpeg";
        var psi = new ProcessStartInfo(ffExe)
        {
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true
        };
        foreach (var a in args) psi.ArgumentList.Add(a);

        try
        {
            using var p = Process.Start(psi);
            if (p == null) return [];
            using var ms = new MemoryStream();
            await p.StandardOutput.BaseStream.CopyToAsync(ms, ct);
            await p.WaitForExitAsync(ct);
            return p.ExitCode == 0 ? ms.ToArray() : [];
        }
        catch
        {
            return [];
        }
    }

    private static bool IsPrivateOrLoopbackIP(System.Net.IPAddress? ip)
    {
        if (ip == null) return false;
        if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
        if (System.Net.IPAddress.IsLoopback(ip)) return true;

        var bytes = ip.GetAddressBytes();
        if (ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork && bytes.Length == 4)
        {
            if (bytes[0] == 10) return true;
            if (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) return true;
            if (bytes[0] == 192 && bytes[1] == 168) return true;
            if (bytes[0] == 169 && bytes[1] == 254) return true;
            return false;
        }
        if (ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetworkV6 && bytes.Length == 16)
        {
            // Link-local fe80::/10 or Unique Local fc00::/7
            if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return true;
            if ((bytes[0] & 0xfe) == 0xfc) return true;
        }
        return false;
    }
}
