using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Http;

namespace SpatialPlayServer;

public sealed class RcloneManager
{
    private sealed class ServeInstance
    {
        public string Key { get; init; } = "";
        public string ConfigId { get; init; } = "";
        public string Remote { get; init; } = "";
        public string RcloneExe { get; init; } = "";
        public string ConfigPath { get; init; } = "";
        public string Proxy { get; init; } = "";
        public int Port { get; init; }
        public Process Process { get; init; } = null!;
    }

    private sealed class RcloneLsJsonItem
    {
        public string Path { get; set; } = "";
        public string Name { get; set; } = "";
        public long Size { get; set; }
        public string ModTime { get; set; } = "";
        public bool IsDir { get; set; }
    }

    private sealed class OpenListEndpoint
    {
        public string BaseOrigin { get; init; } = "";   // e.g. http://localhost:5244
        public string MountPrefix { get; init; } = "";  // e.g. "" or "subdir" (path after /dav)
        public string Username { get; init; } = "";
        public string Password { get; init; } = "";
        public string Token { get; set; } = "";
        public DateTime TokenExpiresAtUtc { get; set; } = DateTime.MinValue;
        public SemaphoreSlim AuthLock { get; } = new(1, 1);
    }

    private sealed class CloudCacheSubtitleDto
    {
        public string Id { get; set; } = "";
        public string Name { get; set; } = "";
        public string Label { get; set; } = "";
        public string Ext { get; set; } = "";
        public string Url { get; set; } = "";
        public string? RcloneCfgId { get; set; }
        public string? RcloneRemote { get; set; }
        public string? RclonePath { get; set; }
    }

    private sealed class CloudCacheVideoDto
    {
        public string Id { get; set; } = "";
        public string Name { get; set; } = "";
        public string RelPath { get; set; } = "";
        public string Folder { get; set; } = "";
        public string SourceLabel { get; set; } = "";
        public string? RcloneCfgId { get; set; }
        public string? RcloneRemote { get; set; }
        public string? RclonePath { get; set; }
        public string? RcloneBasePath { get; set; }
        public string Ext { get; set; } = "";
        public long Size { get; set; }
        public long ModTime { get; set; }
        public bool NeedsHls { get; set; }
        public string CollectionId { get; set; } = "";
        public string CollectionName { get; set; } = "";
        public string CollectionType { get; set; } = "";
        public string SeasonLabel { get; set; } = "";
        public int SeasonOrder { get; set; }
        public string CollectionDirRel { get; set; } = "";
        public List<CloudCacheSubtitleDto> Subtitles { get; set; } = new();
    }

    private sealed class CloudIndexCacheSnapshot
    {
        public long SavedAt { get; set; }
        public List<CloudCacheVideoDto> Videos { get; set; } = new();
    }

    private readonly ServerCore _core;
    private readonly object _serveLock = new();
    private readonly object _scanLock = new();
    private readonly object _updaterLock = new();
    private readonly SemaphoreSlim _scanGate = new(1, 1);
    private readonly Dictionary<string, ServeInstance> _servers = new();
    private readonly Dictionary<string, OpenListEndpoint?> _openListCache = new(StringComparer.OrdinalIgnoreCase);
    private readonly object _openListCacheLock = new();
    private readonly HttpClient _loopbackClient;

    private string CloudCachePath => System.IO.Path.Combine(_core.ExeDir, "cloud_index_cache.json");

    private List<VideoItem> _cloudVideos = new();
    private bool _scanning;
    private bool _hasSuccessfulScan;
    private string _lastScanError = "";

    private bool _updaterBusy;
    private string _updaterStage = "";
    private int _updaterProgress;
    private string _latestVersion = "";
    private string _updaterError = "";

    // Rolling 1-second bandwidth meter (bytes transferred per second)
    private readonly object _speedLock = new();
    private readonly Queue<(long TickMs, int Bytes)> _speedSamples = new();
    private long _speedWindowBytes;

    public event Action? StatusChanged;

    public void RecordTransferBytes(int count)
    {
        if (count <= 0) return;
        long now = Environment.TickCount64;
        lock (_speedLock)
        {
            _speedSamples.Enqueue((now, count));
            _speedWindowBytes += count;
            while (_speedSamples.Count > 0 && now - _speedSamples.Peek().TickMs > 1200)
            {
                _speedWindowBytes -= _speedSamples.Dequeue().Bytes;
            }
        }
    }

    public long GetCurrentBytesPerSecond()
    {
        long now = Environment.TickCount64;
        lock (_speedLock)
        {
            while (_speedSamples.Count > 0 && now - _speedSamples.Peek().TickMs > 1200)
            {
                _speedWindowBytes -= _speedSamples.Dequeue().Bytes;
            }
            return (long)(_speedWindowBytes / 1.2);
        }
    }

    public RcloneManager(ServerCore core)
    {
        _core = core;
        var handler = new SocketsHttpHandler
        {
            UseProxy = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            MaxConnectionsPerServer = 32
        };
        _loopbackClient = new HttpClient(handler)
        {
            Timeout = Timeout.InfiniteTimeSpan
        };
    }

    public string ManagedRclonePath => System.IO.Path.Combine(_core.ExeDir, "bin", "rclone.exe");

    public bool IsScanning { get { lock (_scanLock) return _scanning; } }
    public bool HasSuccessfulScan { get { lock (_scanLock) return _hasSuccessfulScan; } }

    public (bool Scanning, string LastError, int CloudCount, List<VideoItem> Snapshot) GetCloudSnapshot()
    {
        lock (_scanLock)
        {
            return (_scanning, _lastScanError, _cloudVideos.Count, new List<VideoItem>(_cloudVideos));
        }
    }

    public string? ResolveRcloneExe(string? customExe)
    {
        var custom = (customExe ?? "").Trim();
        if (!string.IsNullOrEmpty(custom))
        {
            if (File.Exists(custom)) return custom;
            var found = FindInPath(custom);
            if (found != null) return found;
            return null;
        }
        if (File.Exists(ManagedRclonePath)) return ManagedRclonePath;
        var localExe = System.IO.Path.Combine(_core.ExeDir, "rclone.exe");
        if (File.Exists(localExe)) return localExe;
        return FindInPath("rclone.exe") ?? FindInPath("rclone");
    }

    public (bool Found, string Path) CheckDefaultRclone()
    {
        var p = ResolveRcloneExe(null);
        return (p != null, p ?? "");
    }

    private static string? FindInPath(string fileName)
    {
        var env = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in env.Split(System.IO.Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                var p = System.IO.Path.Combine(dir.Trim(), fileName);
                if (File.Exists(p)) return p;
                if (!fileName.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                {
                    var p2 = p + ".exe";
                    if (File.Exists(p2)) return p2;
                }
            }
            catch { }
        }
        return null;
    }

    private static void ConfigureRcloneProxyEnv(ProcessStartInfo psi, string? proxy)
    {
        foreach (var k in new[] { "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy" })
        {
            psi.Environment.Remove(k);
        }
        var p = (proxy ?? "").Trim();
        if (!string.IsNullOrEmpty(p))
        {
            psi.Environment["HTTP_PROXY"] = p;
            psi.Environment["HTTPS_PROXY"] = p;
            psi.Environment["ALL_PROXY"] = p;
            psi.Environment["http_proxy"] = p;
            psi.Environment["https_proxy"] = p;
            psi.Environment["all_proxy"] = p;
            psi.Environment["NO_PROXY"] = "127.0.0.1,localhost";
            psi.Environment["no_proxy"] = "127.0.0.1,localhost";
        }
    }

    private async Task<(bool Ok, string Output, string Error)> RunRcloneAsync(RcloneConfig cfg, IEnumerable<string> args, int timeoutSeconds = 30, CancellationToken ct = default)
    {
        var exe = ResolveRcloneExe(cfg.RcloneExe);
        if (exe == null)
            return (false, "", "未找到 rclone.exe，请在「系统与更新」中点击自动下载");
        if (string.IsNullOrWhiteSpace(cfg.ConfigPath) || !File.Exists(cfg.ConfigPath))
            return (false, "", "rclone 配置文件路径不存在");

        var psi = new ProcessStartInfo
        {
            FileName = exe,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        psi.ArgumentList.Add("--config");
        psi.ArgumentList.Add(cfg.ConfigPath);
        foreach (var a in args) psi.ArgumentList.Add(a);
        ConfigureRcloneProxyEnv(psi, cfg.Proxy);

        using var proc = Process.Start(psi);
        if (proc == null) return (false, "", "启动 rclone 进程失败");

        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        var outTask = proc.StandardOutput.ReadToEndAsync(cts.Token);
        var errTask = proc.StandardError.ReadToEndAsync(cts.Token);

        try
        {
            await proc.WaitForExitAsync(cts.Token);
        }
        catch (OperationCanceledException)
        {
            try { proc.Kill(true); } catch { }
            return (false, "", "rclone 执行超时，请检查代理或网络连接");
        }

        var stdout = await outTask;
        var stderr = await errTask;
        if (proc.ExitCode != 0)
        {
            var msg = string.IsNullOrWhiteSpace(stderr) ? stdout : stderr;
            msg = msg.Trim();
            if (msg.Length > 260) msg = msg[..260] + "...";
            return (false, stdout, string.IsNullOrEmpty(msg) ? $"rclone 退出码 {proc.ExitCode}" : msg);
        }
        return (true, stdout, "");
    }

    public async Task<(bool Ok, List<RcloneRemoteInfo> Remotes, string Error)> ParseRemotesAsync(RcloneConfig cfg)
    {
        var list = new List<RcloneRemoteInfo>();
        try
        {
            if (File.Exists(cfg.ConfigPath))
            {
                RcloneRemoteInfo? cur = null;
                foreach (var rawLine in await File.ReadAllLinesAsync(cfg.ConfigPath))
                {
                    var line = rawLine.Trim();
                    if (string.IsNullOrEmpty(line) || line.StartsWith('#') || line.StartsWith(';')) continue;
                    if (line.StartsWith('[') && line.EndsWith(']'))
                    {
                        var name = line[1..^1].Trim();
                        if (!string.IsNullOrEmpty(name))
                        {
                            cur = new RcloneRemoteInfo { Name = name };
                            list.Add(cur);
                        }
                        continue;
                    }
                    if (cur != null && string.IsNullOrEmpty(cur.Type))
                    {
                        var idx = line.IndexOf('=');
                        if (idx > 0 && line[..idx].Trim().Equals("type", StringComparison.OrdinalIgnoreCase))
                        {
                            cur.Type = line[(idx + 1)..].Trim();
                        }
                    }
                }
            }
        }
        catch { }

        if (list.Count > 0) return (true, list, "");

        var (ok, output, err) = await RunRcloneAsync(cfg, ["listremotes"], 12);
        if (!ok) return (false, list, err);
        foreach (var line in output.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            var name = line.Trim().TrimEnd(':');
            if (!string.IsNullOrEmpty(name))
                list.Add(new RcloneRemoteInfo { Name = name });
        }
        return (true, list, "");
    }

    private async Task<string> RevealRclonePasswordAsync(string? customExe, string obscured, CancellationToken ct)
    {
        var raw = (obscured ?? "").Trim();
        if (string.IsNullOrEmpty(raw)) return "";
        var exe = ResolveRcloneExe(customExe);
        if (exe == null) return raw;
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exe,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            psi.ArgumentList.Add("reveal");
            psi.ArgumentList.Add(raw);
            using var proc = Process.Start(psi);
            if (proc == null) return raw;
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(5));
            var outTask = proc.StandardOutput.ReadToEndAsync(cts.Token);
            await proc.WaitForExitAsync(cts.Token);
            var revealed = (await outTask).TrimEnd('\r', '\n');
            if (proc.ExitCode == 0 && !string.IsNullOrEmpty(revealed))
                return revealed;
        }
        catch { }
        return raw;
    }

    /// <summary>
    /// Extracts Google Drive OAuth2 and WebDAV credentials from local rclone.conf files
    /// so the iOS app can import them over LAN with one tap for external Direct Cloud Mode.
    /// </summary>
    public async Task<(bool Ok, List<DirectExportAccount> Accounts, string Error)> ExportDirectAccountsAsync(CancellationToken ct = default)
    {
        var accounts = new List<DirectExportAccount>();
        var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        var (cfgs, _) = _core.GetRcloneSnapshot();
        var confFiles = new List<(string ConfPath, string? Exe)>();
        var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (var cfg in cfgs.Where(c => c.Enabled && !string.IsNullOrWhiteSpace(c.ConfigPath)))
        {
            if (File.Exists(cfg.ConfigPath) && seenPaths.Add(cfg.ConfigPath))
                confFiles.Add((cfg.ConfigPath, cfg.RcloneExe));
        }
        if (confFiles.Count == 0)
        {
            foreach (var p in DetectLocalConfFiles())
            {
                if (File.Exists(p) && seenPaths.Add(p))
                    confFiles.Add((p, null));
            }
        }
        if (confFiles.Count == 0)
            return (false, accounts, "电脑端尚未配置或未检测到 rclone.conf 文件");

        foreach (var (confPath, customExe) in confFiles)
        {
            try
            {
                var sections = new List<(string Name, Dictionary<string, string> Kv)>();
                Dictionary<string, string>? current = null;
                foreach (var rawLine in await File.ReadAllLinesAsync(confPath, ct))
                {
                    var line = rawLine.Trim();
                    if (string.IsNullOrEmpty(line) || line.StartsWith('#') || line.StartsWith(';')) continue;
                    if (line.StartsWith('[') && line.EndsWith(']'))
                    {
                        var secName = line[1..^1].Trim();
                        if (!string.IsNullOrEmpty(secName))
                        {
                            current = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                            sections.Add((secName, current));
                        }
                        continue;
                    }
                    if (current != null)
                    {
                        var eq = line.IndexOf('=');
                        if (eq > 0)
                        {
                            var k = line[..eq].Trim();
                            var v = line[(eq + 1)..].Trim();
                            current[k] = v;
                        }
                    }
                }

                foreach (var (secName, kv) in sections)
                {
                    kv.TryGetValue("type", out var type);
                    type = (type ?? "").Trim().ToLowerInvariant();
                    if (type == "drive")
                    {
                        kv.TryGetValue("client_id", out var clientId);
                        kv.TryGetValue("client_secret", out var clientSecret);
                        kv.TryGetValue("token", out var tokenJson);
                        kv.TryGetValue("root_folder_id", out var rootFolderId);
                        kv.TryGetValue("team_drive", out var teamDrive);

                        var refreshToken = "";
                        if (!string.IsNullOrWhiteSpace(tokenJson))
                        {
                            try
                            {
                                using var doc = JsonDocument.Parse(tokenJson);
                                if (doc.RootElement.TryGetProperty("refresh_token", out var rt))
                                    refreshToken = rt.GetString() ?? "";
                            }
                            catch { }
                        }
                        if (string.IsNullOrWhiteSpace(refreshToken)) continue;

                        var dedup = $"gdrive|{secName}|{clientId}|{refreshToken}";
                        if (!seenKeys.Add(dedup)) continue;

                        accounts.Add(new DirectExportAccount
                        {
                            Name = secName,
                            Kind = "googleDrive",
                            ClientId = (clientId ?? "").Trim(),
                            ClientSecret = (clientSecret ?? "").Trim(),
                            RefreshToken = refreshToken.Trim(),
                            RootFolderId = (rootFolderId ?? "").Trim(),
                            TeamDrive = (teamDrive ?? "").Trim()
                        });
                    }
                    else if (type == "webdav")
                    {
                        kv.TryGetValue("url", out var url);
                        kv.TryGetValue("user", out var user);
                        kv.TryGetValue("pass", out var obscuredPass);
                        url = (url ?? "").Trim();
                        if (string.IsNullOrWhiteSpace(url)) continue;

                        var plainPass = await RevealRclonePasswordAsync(customExe, obscuredPass ?? "", ct);
                        var dedup = $"webdav|{secName}|{url}|{user}";
                        if (!seenKeys.Add(dedup)) continue;

                        accounts.Add(new DirectExportAccount
                        {
                            Name = secName,
                            Kind = "webdav",
                            WebdavURL = url,
                            Username = (user ?? "").Trim(),
                            Password = plainPass
                        });
                    }
                }
            }
            catch { }
        }

        if (accounts.Count == 0)
            return (false, accounts, "rclone.conf 中未找到可导出的 Google Drive 或 WebDAV 节点");

        return (true, accounts, "");
    }

    // =========================================================================
    // Startup Disk Index Cache (0.1s Instant Startup for ~17,000+ Cloud Videos)
    // =========================================================================

    public void LoadDiskIndexCache()
    {
        try
        {
            if (!File.Exists(CloudCachePath)) return;
            var json = File.ReadAllText(CloudCachePath);
            var snap = JsonSerializer.Deserialize<CloudIndexCacheSnapshot>(json);
            if (snap?.Videos == null || snap.Videos.Count == 0) return;

            var (cfgs, srcs) = _core.GetRcloneSnapshot();
            var enabledCfgIds = cfgs.Where(c => c.Enabled).Select(c => c.Id).ToHashSet(StringComparer.OrdinalIgnoreCase);
            var enabledKeys = srcs
                .Where(s => s.Enabled && enabledCfgIds.Contains(s.ConfigId))
                .Select(s => $"{s.ConfigId}|{s.Remote}")
                .ToHashSet(StringComparer.OrdinalIgnoreCase);

            var restored = new List<VideoItem>(snap.Videos.Count);
            foreach (var d in snap.Videos)
            {
                if (!enabledKeys.Contains($"{d.RcloneCfgId}|{d.RcloneRemote}")) continue;
                var v = new VideoItem
                {
                    Id = d.Id,
                    Name = d.Name,
                    RelPath = d.RelPath,
                    Folder = d.Folder,
                    SourceType = "rclone",
                    SourceLabel = d.SourceLabel,
                    RcloneCfgId = d.RcloneCfgId,
                    RcloneRemote = d.RcloneRemote,
                    RclonePath = d.RclonePath,
                    RcloneBasePath = d.RcloneBasePath,
                    Ext = d.Ext,
                    Size = d.Size,
                    ModTime = d.ModTime,
                    NeedsHls = d.NeedsHls,
                    CollectionId = d.CollectionId,
                    CollectionName = d.CollectionName,
                    CollectionType = d.CollectionType,
                    SeasonLabel = d.SeasonLabel,
                    SeasonOrder = d.SeasonOrder,
                    CollectionDirRel = d.CollectionDirRel
                };
                foreach (var s in d.Subtitles)
                {
                    v.Subtitles.Add(new SubtitleItem
                    {
                        Id = s.Id,
                        Name = s.Name,
                        Label = s.Label,
                        Ext = s.Ext,
                        Url = s.Url,
                        SourceType = "rclone",
                        RcloneCfgId = s.RcloneCfgId,
                        RcloneRemote = s.RcloneRemote,
                        RclonePath = s.RclonePath
                    });
                }
                restored.Add(v);
            }

            if (restored.Count > 0)
            {
                lock (_scanLock)
                {
                    _cloudVideos = restored;
                    _hasSuccessfulScan = true;
                }
            }
        }
        catch { }
    }

    private void SaveDiskIndexCache(List<VideoItem> videos)
    {
        try
        {
            var snap = new CloudIndexCacheSnapshot
            {
                SavedAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                Videos = videos.Select(v => new CloudCacheVideoDto
                {
                    Id = v.Id,
                    Name = v.Name,
                    RelPath = v.RelPath,
                    Folder = v.Folder,
                    SourceLabel = v.SourceLabel,
                    RcloneCfgId = v.RcloneCfgId,
                    RcloneRemote = v.RcloneRemote,
                    RclonePath = v.RclonePath,
                    RcloneBasePath = v.RcloneBasePath,
                    Ext = v.Ext,
                    Size = v.Size,
                    ModTime = v.ModTime,
                    NeedsHls = v.NeedsHls,
                    CollectionId = v.CollectionId,
                    CollectionName = v.CollectionName,
                    CollectionType = v.CollectionType,
                    SeasonLabel = v.SeasonLabel,
                    SeasonOrder = v.SeasonOrder,
                    CollectionDirRel = v.CollectionDirRel,
                    Subtitles = v.Subtitles.Select(s => new CloudCacheSubtitleDto
                    {
                        Id = s.Id,
                        Name = s.Name,
                        Label = s.Label,
                        Ext = s.Ext,
                        Url = s.Url,
                        RcloneCfgId = s.RcloneCfgId,
                        RcloneRemote = s.RcloneRemote,
                        RclonePath = s.RclonePath
                    }).ToList()
                }).ToList()
            };
            var tmp = CloudCachePath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(snap));
            File.Move(tmp, CloudCachePath, overwrite: true);
        }
        catch { }
    }

    // =========================================================================
    // OpenList / AList Native API Auto-Detection & Fast HTTP Engine
    // (Bypasses 85+ sequential rclone.exe WebDAV PROPFIND spawns & WebDAV quirks!)
    // =========================================================================

    private static string CombineOpenListPath(string prefix, string subPath)
    {
        var a = (prefix ?? "").Replace('\\', '/').Trim('/');
        var b = (subPath ?? "").Replace('\\', '/').Trim('/');
        if (string.IsNullOrEmpty(a) && string.IsNullOrEmpty(b)) return "/";
        if (string.IsNullOrEmpty(a)) return "/" + b;
        if (string.IsNullOrEmpty(b)) return "/" + a;
        return "/" + a + "/" + b;
    }

    private async Task<OpenListEndpoint?> TryResolveOpenListEndpointAsync(RcloneConfig cfg, string remote, CancellationToken ct)
    {
        var remoteClean = (remote ?? "").Trim().TrimEnd(':');
        if (string.IsNullOrEmpty(remoteClean) || string.IsNullOrWhiteSpace(cfg.ConfigPath) || !File.Exists(cfg.ConfigPath))
            return null;

        var cacheKey = $"{cfg.Id}|{cfg.ConfigPath}|{remoteClean}";
        lock (_openListCacheLock)
        {
            if (_openListCache.TryGetValue(cacheKey, out var cached))
            {
                // Return cached endpoint (null means verified NOT OpenList)
                return cached;
            }
        }

        try
        {
            var kv = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            bool inTarget = false;
            foreach (var rawLine in await File.ReadAllLinesAsync(cfg.ConfigPath, ct))
            {
                var line = rawLine.Trim();
                if (string.IsNullOrEmpty(line) || line.StartsWith('#') || line.StartsWith(';')) continue;
                if (line.StartsWith('[') && line.EndsWith(']'))
                {
                    var sec = line[1..^1].Trim();
                    inTarget = sec.Equals(remoteClean, StringComparison.OrdinalIgnoreCase);
                    continue;
                }
                if (inTarget)
                {
                    var eq = line.IndexOf('=');
                    if (eq > 0) kv[line[..eq].Trim()] = line[(eq + 1)..].Trim();
                }
            }

            if (!kv.TryGetValue("type", out var type) || !type.Equals("webdav", StringComparison.OrdinalIgnoreCase))
            {
                lock (_openListCacheLock) _openListCache[cacheKey] = null;
                return null;
            }
            if (!kv.TryGetValue("url", out var rawUrl) || string.IsNullOrWhiteSpace(rawUrl))
            {
                lock (_openListCacheLock) _openListCache[cacheKey] = null;
                return null;
            }

            // Detect standard OpenList / AList WebDAV URLs containing "/dav"
            var davIdx = rawUrl.IndexOf("/dav", StringComparison.OrdinalIgnoreCase);
            if (davIdx <= 0)
            {
                lock (_openListCacheLock) _openListCache[cacheKey] = null;
                return null;
            }
            var afterDav = rawUrl[(davIdx + 4)..];
            if (afterDav.Length > 0 && afterDav[0] != '/')
            {
                lock (_openListCacheLock) _openListCache[cacheKey] = null;
                return null;
            }

            var baseOrigin = rawUrl[..davIdx].TrimEnd('/');
            var mountPrefix = Uri.UnescapeDataString(afterDav.Trim('/'));
            kv.TryGetValue("user", out var user);
            kv.TryGetValue("pass", out var obscuredPass);
            var plainPass = await RevealRclonePasswordAsync(cfg.RcloneExe, obscuredPass ?? "", ct);

            var ep = new OpenListEndpoint
            {
                BaseOrigin = baseOrigin,
                MountPrefix = mountPrefix,
                Username = (user ?? "").Trim(),
                Password = plainPass
            };

            // Verify this endpoint is genuinely OpenList/AList by logging in once
            var loggedIn = await EnsureOpenListTokenAsync(ep, forceLogin: true, ct);
            if (!loggedIn)
            {
                lock (_openListCacheLock) _openListCache[cacheKey] = null;
                return null;
            }

            lock (_openListCacheLock) _openListCache[cacheKey] = ep;
            return ep;
        }
        catch
        {
            return null;
        }
    }

    private async Task<bool> EnsureOpenListTokenAsync(OpenListEndpoint ep, bool forceLogin, CancellationToken ct)
    {
        if (!forceLogin && !string.IsNullOrEmpty(ep.Token) && ep.TokenExpiresAtUtc > DateTime.UtcNow.AddMinutes(5))
            return true;

        await ep.AuthLock.WaitAsync(ct);
        try
        {
            if (!forceLogin && !string.IsNullOrEmpty(ep.Token) && ep.TokenExpiresAtUtc > DateTime.UtcNow.AddMinutes(5))
                return true;

            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(6));

            var payload = JsonSerializer.Serialize(new { username = ep.Username, password = ep.Password });
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{ep.BaseOrigin}/api/auth/login")
            {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
            using var resp = await _loopbackClient.SendAsync(req, cts.Token);
            if (!resp.IsSuccessStatusCode) return false;

            var body = await resp.Content.ReadAsStringAsync(cts.Token);
            using var doc = JsonDocument.Parse(body);
            if (!doc.RootElement.TryGetProperty("code", out var codeEl) || codeEl.GetInt32() != 200)
                return false;
            if (!doc.RootElement.TryGetProperty("data", out var dataEl) ||
                !dataEl.TryGetProperty("token", out var tokEl))
                return false;

            var tok = tokEl.GetString() ?? "";
            if (string.IsNullOrEmpty(tok)) return false;

            ep.Token = tok;
            ep.TokenExpiresAtUtc = DateTime.UtcNow.AddHours(12);
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            ep.AuthLock.Release();
        }
    }

    private async Task<(bool Ok, List<(string Name, long Size, bool IsDir, string Modified)> Entries, string Error)> OpenListListDirAsync(
        OpenListEndpoint ep, string apiPath, bool refresh, CancellationToken ct)
    {
        for (int attempt = 0; attempt < 2; attempt++)
        {
            if (!await EnsureOpenListTokenAsync(ep, forceLogin: attempt > 0, ct))
                return (false, new(), "OpenList 登录失败");

            try
            {
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(TimeSpan.FromSeconds(refresh ? 30 : 15));

                var payload = JsonSerializer.Serialize(new
                {
                    path = apiPath,
                    password = "",
                    page = 1,
                    per_page = 0,
                    refresh
                });
                using var req = new HttpRequestMessage(HttpMethod.Post, $"{ep.BaseOrigin}/api/fs/list")
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json")
                };
                req.Headers.TryAddWithoutValidation("Authorization", ep.Token);

                using var resp = await _loopbackClient.SendAsync(req, cts.Token);
                var body = await resp.Content.ReadAsStringAsync(cts.Token);
                using var doc = JsonDocument.Parse(body);

                int code = doc.RootElement.TryGetProperty("code", out var cEl) ? cEl.GetInt32() : (int)resp.StatusCode;
                if (code == 401 && attempt == 0) continue; // Token expired -> re-login once
                if (code != 200)
                {
                    var msg = doc.RootElement.TryGetProperty("message", out var mEl) ? mEl.GetString() ?? "" : $"HTTP {code}";
                    return (false, new(), msg);
                }

                var list = new List<(string Name, long Size, bool IsDir, string Modified)>();
                if (doc.RootElement.TryGetProperty("data", out var dataEl) &&
                    dataEl.ValueKind == JsonValueKind.Object &&
                    dataEl.TryGetProperty("content", out var contentEl) &&
                    contentEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var el in contentEl.EnumerateArray())
                    {
                        var name = el.TryGetProperty("name", out var nEl) ? (nEl.GetString() ?? "") : "";
                        if (string.IsNullOrEmpty(name)) continue;
                        long sz = el.TryGetProperty("size", out var sEl) && sEl.TryGetInt64(out var sv) ? sv : 0;
                        bool isDir = el.TryGetProperty("is_dir", out var dEl) && dEl.ValueKind == JsonValueKind.True;
                        var mod = el.TryGetProperty("modified", out var modEl) ? (modEl.GetString() ?? "") : "";
                        list.Add((name, sz, isDir, mod));
                    }
                }
                return (true, list, "");
            }
            catch (Exception ex)
            {
                if (attempt == 1) return (false, new(), ex.Message);
            }
        }
        return (false, new(), "OpenList 目录请求失败");
    }

    private async Task<(bool Ok, List<RcloneLsJsonItem> Items, string Error)> ScanOpenListRecursiveAsync(
        OpenListEndpoint ep, string remotePath, bool forceRefresh, CancellationToken ct)
    {
        var items = new List<RcloneLsJsonItem>();
        var rootApiPath = CombineOpenListPath(ep.MountPrefix, remotePath);
        var queue = new Queue<(string ApiPath, string RelDir, int Depth)>();
        queue.Enqueue((rootApiPath, "", 0));

        int dirsVisited = 0;
        const int MaxDirs = 6000;
        const int MaxDepth = 12;

        while (queue.Count > 0 && dirsVisited < MaxDirs)
        {
            var (curApi, relDir, depth) = queue.Dequeue();
            dirsVisited++;

            var (ok, entries, err) = await OpenListListDirAsync(ep, curApi, forceRefresh, ct);
            if (!ok)
            {
                // Root failure fails this source; subfolder failure is logged/skipped safely
                if (dirsVisited == 1) return (false, items, err);
                continue;
            }

            foreach (var (name, size, isDir, modified) in entries)
            {
                var relPath = string.IsNullOrEmpty(relDir) ? name : $"{relDir}/{name}";
                if (isDir)
                {
                    if (depth < MaxDepth)
                    {
                        var nextApi = curApi == "/" ? "/" + name : curApi + "/" + name;
                        queue.Enqueue((nextApi, relPath, depth + 1));
                    }
                }
                else
                {
                    items.Add(new RcloneLsJsonItem
                    {
                        Name = name,
                        Path = relPath,
                        Size = size,
                        ModTime = modified,
                        IsDir = false
                    });
                }
            }
        }

        return (true, items, "");
    }

    private async Task<(bool Ok, string Error)> OpenListRemoveAsync(OpenListEndpoint ep, string parentApiDir, List<string> names, CancellationToken ct)
    {
        if (names.Count == 0) return (true, "");
        for (int attempt = 0; attempt < 2; attempt++)
        {
            if (!await EnsureOpenListTokenAsync(ep, forceLogin: attempt > 0, ct))
                return (false, "OpenList 登录失败");

            try
            {
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(TimeSpan.FromSeconds(20));

                var payload = JsonSerializer.Serialize(new { dir = parentApiDir, names });
                using var req = new HttpRequestMessage(HttpMethod.Post, $"{ep.BaseOrigin}/api/fs/remove")
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json")
                };
                req.Headers.TryAddWithoutValidation("Authorization", ep.Token);

                using var resp = await _loopbackClient.SendAsync(req, cts.Token);
                var body = await resp.Content.ReadAsStringAsync(cts.Token);
                using var doc = JsonDocument.Parse(body);
                int code = doc.RootElement.TryGetProperty("code", out var cEl) ? cEl.GetInt32() : (int)resp.StatusCode;
                if (code == 401 && attempt == 0) continue;
                if (code == 200) return (true, "");
                var msg = doc.RootElement.TryGetProperty("message", out var mEl) ? mEl.GetString() ?? "" : $"HTTP {code}";
                return (false, msg);
            }
            catch (Exception ex)
            {
                if (attempt == 1) return (false, ex.Message);
            }
        }
        return (false, "OpenList 删除请求失败");
    }

    private static string FormatTarget(string remote, string remotePath)
    {
        var r = remote.Trim().TrimEnd(':');
        var p = (remotePath ?? "").Trim().Replace('\\', '/').Trim('/');
        return string.IsNullOrEmpty(p) ? r + ":" : $"{r}:{p}";
    }

    public async Task<(bool Ok, List<RcloneBrowseEntry> Entries, string Error)> BrowseDirAsync(RcloneConfig cfg, string remote, string subPath, CancellationToken ct = default)
    {
        // Fast path: OpenList native HTTP API (instant < 20ms, zero rclone.exe process spawn!)
        var olEp = await TryResolveOpenListEndpointAsync(cfg, remote, ct);
        if (olEp != null)
        {
            var apiPath = CombineOpenListPath(olEp.MountPrefix, subPath);
            var (olOk, olEntries, _) = await OpenListListDirAsync(olEp, apiPath, refresh: false, ct);
            if (olOk)
            {
                var basePath = (subPath ?? "").Trim().Replace('\\', '/').Trim('/');
                var dirs = olEntries
                    .Where(x => x.IsDir)
                    .Select(x => new RcloneBrowseEntry
                    {
                        Name = x.Name,
                        Path = string.IsNullOrEmpty(basePath) ? x.Name : $"{basePath}/{x.Name}",
                        IsDir = true
                    })
                    .OrderBy(x => x.Name, StringComparer.OrdinalIgnoreCase)
                    .ToList();
                return (true, dirs, "");
            }
        }

        var target = FormatTarget(remote, subPath);
        var (ok, output, err) = await RunRcloneAsync(cfg, ["lsjson", "--dirs-only", "--no-modtime", "--no-mimetype", target], 25, ct);
        if (!ok) return (false, new List<RcloneBrowseEntry>(), err);

        try
        {
            var raw = JsonSerializer.Deserialize<List<RcloneLsJsonItem>>(output) ?? new();
            var basePath = (subPath ?? "").Trim().Replace('\\', '/').Trim('/');
            var entries = raw
                .Where(x => x.IsDir)
                .Select(x => new RcloneBrowseEntry
                {
                    Name = x.Name,
                    Path = string.IsNullOrEmpty(basePath) ? x.Name : $"{basePath}/{x.Name}",
                    IsDir = true
                })
                .OrderBy(x => x.Name, StringComparer.OrdinalIgnoreCase)
                .ToList();
            return (true, entries, "");
        }
        catch (Exception ex)
        {
            return (false, new List<RcloneBrowseEntry>(), "解析网盘目录失败: " + ex.Message);
        }
    }

    public async Task<string?> ScanSourcesAsync(bool forceRefresh = false)
    {
        if (!await _scanGate.WaitAsync(0))
        {
            // A scan is already running; wait for it instead of double-scanning 87 sources
            await _scanGate.WaitAsync();
            _scanGate.Release();
            return null;
        }

        try
        {
            lock (_scanLock) { _scanning = true; }
            StatusChanged?.Invoke();

            var (cfgs, srcs) = _core.GetRcloneSnapshot();
            var cfgMap = cfgs.Where(c => c.Enabled).ToDictionary(c => c.Id);
            var enabledSources = srcs.Where(s => s.Enabled && cfgMap.ContainsKey(s.ConfigId)).ToList();

            // Pre-resolve OpenList endpoints ONCE per unique (ConfigId, Remote) so 85+ sources share 1 single login token!
            var uniquePairs = enabledSources
                .Select(s => (s.ConfigId, Remote: (s.Remote ?? "").Trim().TrimEnd(':')))
                .Distinct()
                .ToList();
            var openListEndpoints = new Dictionary<string, OpenListEndpoint?>(StringComparer.OrdinalIgnoreCase);
            foreach (var (cid, rem) in uniquePairs)
            {
                openListEndpoints[$"{cid}|{rem}"] = await TryResolveOpenListEndpointAsync(cfgMap[cid], rem, CancellationToken.None);
            }

            // Bounded parallel scanning: 6 concurrent HTTP workers for local OpenList, 3 concurrent CLI workers for rclone remotes
            using var openListSem = new SemaphoreSlim(6, 6);
            using var rcloneSem = new SemaphoreSlim(3, 3);

            var scanTasks = enabledSources.Select(async src =>
            {
                var cfg = cfgMap[src.ConfigId];
                var rem = (src.Remote ?? "").Trim().TrimEnd(':');
                openListEndpoints.TryGetValue($"{src.ConfigId}|{rem}", out var olEp);

                List<RcloneLsJsonItem>? items = null;
                string? errMsg = null;

                if (olEp != null)
                {
                    await openListSem.WaitAsync();
                    try
                    {
                        var (olOk, olItems, olErr) = await ScanOpenListRecursiveAsync(olEp, src.RemotePath ?? "", forceRefresh, CancellationToken.None);
                        if (olOk)
                        {
                            items = olItems;
                        }
                        else
                        {
                            errMsg = olErr;
                        }
                    }
                    finally { openListSem.Release(); }
                }

                // Standard rclone path (non-OpenList remotes like Google Drive, or fallback if OpenList API errored)
                if (items == null)
                {
                    await rcloneSem.WaitAsync();
                    try
                    {
                        var target = FormatTarget(src.Remote ?? "", src.RemotePath ?? "");
                        var (ok, output, err) = await RunRcloneAsync(cfg, ["lsjson", "-R", "--files-only", "--fast-list", "--no-mimetype", target], 90);
                        if (!ok)
                        {
                            return (Source: src, Config: cfg, Items: (List<RcloneLsJsonItem>?)null, Error: $"{src.Label}: {err}");
                        }
                        items = JsonSerializer.Deserialize<List<RcloneLsJsonItem>>(output);
                        errMsg = null;
                    }
                    catch (Exception ex)
                    {
                        return (Source: src, Config: cfg, Items: (List<RcloneLsJsonItem>?)null, Error: $"{src.Label}: {ex.Message}");
                    }
                    finally { rcloneSem.Release(); }
                }

                return (Source: src, Config: cfg, Items: items, Error: errMsg);
            }).ToList();

            var results = await Task.WhenAll(scanTasks);

            var collected = new List<VideoItem>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            string firstErr = "";

            foreach (var (src, cfg, items, err) in results)
            {
                if (!string.IsNullOrEmpty(err) && string.IsNullOrEmpty(firstErr))
                    firstErr = err;
                if (items == null) continue;

                var basePath = (src.RemotePath ?? "").Trim().Replace('\\', '/').Trim('/');
                var folderLabel = string.IsNullOrWhiteSpace(src.Label)
                    ? (string.IsNullOrEmpty(basePath) ? src.Remote : $"{src.Remote}:{basePath.Split('/').Last()}")
                    : src.Label.Trim();
                var sourceLabel = string.IsNullOrWhiteSpace(cfg.Name) ? src.Remote : cfg.Name;
                var rootScopeKey = $"rclone://{cfg.Id}/{src.Remote}/{basePath}";

                // Group subtitle files by their relative parent directory for O(1) matching
                var subsByDir = new Dictionary<string, List<(RcloneLsJsonItem Item, string FullRemotePath)>>(StringComparer.OrdinalIgnoreCase);
                foreach (var it in items)
                {
                    if (it.IsDir) continue;
                    var ext = System.IO.Path.GetExtension(it.Name).ToLowerInvariant();
                    if (!CollectionHelper.SubtitleExts.Contains(ext)) continue;
                    var relPath = it.Path.Replace('\\', '/').TrimStart('/');
                    var fullRemotePath = string.IsNullOrEmpty(basePath) ? relPath : $"{basePath}/{relPath}";
                    var dirKey = relPath.Contains('/') ? relPath[..relPath.LastIndexOf('/')] : "";
                    if (!subsByDir.TryGetValue(dirKey, out var bucket))
                    {
                        bucket = new();
                        subsByDir[dirKey] = bucket;
                    }
                    bucket.Add((it, fullRemotePath));
                }

                foreach (var it in items)
                {
                    if (it.IsDir || it.Size <= 0) continue;
                    var ext = System.IO.Path.GetExtension(it.Name).ToLowerInvariant();
                    if (!ServerCore.SupportedExts.Contains(ext)) continue;

                    var relPath = it.Path.Replace('\\', '/').TrimStart('/');
                    var fullRemotePath = string.IsNullOrEmpty(basePath) ? relPath : $"{basePath}/{relPath}";
                    var dedupKey = $"{cfg.Id}|{src.Remote}|{fullRemotePath}";
                    if (!seen.Add(dedupKey)) continue;

                    var id = ServerCore.MakeId($"rclone://{cfg.Id}/{src.Remote}/{fullRemotePath}");
                    long modUnix = 0;
                    if (DateTimeOffset.TryParse(it.ModTime, out var dto)) modUnix = dto.ToUnixTimeSeconds();

                    var video = new VideoItem
                    {
                        Id = id,
                        Name = it.Name,
                        RelPath = relPath,
                        Folder = folderLabel ?? "",
                        SourceType = "rclone",
                        SourceLabel = sourceLabel ?? "",
                        RcloneCfgId = cfg.Id,
                        RcloneRemote = src.Remote,
                        RclonePath = fullRemotePath,
                        RcloneBasePath = basePath,
                        Ext = ext,
                        Size = it.Size,
                        ModTime = modUnix,
                        NeedsHls = !ServerCore.NativeIosExts.Contains(ext)
                    };

                    CollectionHelper.AssignCollectionMetadata(video, rootScopeKey, relPath);

                    // Match external subtitles in the exact same cloud folder
                    var dirKey = relPath.Contains('/') ? relPath[..relPath.LastIndexOf('/')] : "";
                    if (subsByDir.TryGetValue(dirKey, out var dirSubs))
                    {
                        foreach (var (subIt, subFullRemote) in dirSubs)
                        {
                            if (!CollectionHelper.IsSubtitleMatch(it.Name, subIt.Name)) continue;
                            var subId = ServerCore.MakeId($"rclone-sub://{cfg.Id}/{src.Remote}/{subFullRemote}");
                            video.Subtitles.Add(new SubtitleItem
                            {
                                Id = subId,
                                Name = subIt.Name,
                                Label = CollectionHelper.BuildSubtitleLabel(it.Name, subIt.Name),
                                Ext = System.IO.Path.GetExtension(subIt.Name).ToLowerInvariant(),
                                Url = $"/api/subtitle/{subId}",
                                SourceType = "rclone",
                                RcloneCfgId = cfg.Id,
                                RcloneRemote = src.Remote,
                                RclonePath = subFullRemote
                            });
                        }
                    }

                    collected.Add(video);
                }
            }

            bool shouldUpdate = string.IsNullOrEmpty(firstErr) || collected.Count > 0 || srcs.All(s => !s.Enabled);
            lock (_scanLock)
            {
                if (shouldUpdate)
                    _cloudVideos = collected;
                _lastScanError = firstErr;
                if (string.IsNullOrEmpty(firstErr))
                    _hasSuccessfulScan = true;
                _scanning = false;
            }

            if (shouldUpdate)
            {
                _ = Task.Run(() => SaveDiskIndexCache(collected));
            }

            _core.RebuildMergedVideos();
            StatusChanged?.Invoke();
            return string.IsNullOrEmpty(firstErr) ? null : firstErr;
        }
        finally
        {
            _scanGate.Release();
        }
    }

    public async Task<(bool Ok, string Error)> DeleteVideoAsync(VideoItem v)
    {
        var cfg = _core.GetRcloneConfigById(v.RcloneCfgId ?? "");
        if (cfg == null) return (false, "找不到对应的 rclone 配置");

        // Fast & reliable path: OpenList native /api/fs/remove (avoids WebDAV v4 cache/rollback quirks!)
        var olEp = await TryResolveOpenListEndpointAsync(cfg, v.RcloneRemote ?? "", CancellationToken.None);
        if (olEp != null && !string.IsNullOrEmpty(v.RclonePath))
        {
            var fullApi = CombineOpenListPath(olEp.MountPrefix, v.RclonePath);
            var slash = fullApi.LastIndexOf('/');
            var parentDir = slash > 0 ? fullApi[..slash] : "/";
            var fileName = slash >= 0 ? fullApi[(slash + 1)..] : fullApi;
            var namesToDelete = new List<string> { fileName };

            foreach (var sub in v.Subtitles)
            {
                if (sub.SourceType == "rclone" && !string.IsNullOrEmpty(sub.RclonePath))
                {
                    var subApi = CombineOpenListPath(olEp.MountPrefix, sub.RclonePath);
                    var subSlash = subApi.LastIndexOf('/');
                    var subParent = subSlash > 0 ? subApi[..subSlash] : "/";
                    var subName = subSlash >= 0 ? subApi[(subSlash + 1)..] : subApi;
                    if (subParent.Equals(parentDir, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(subName))
                    {
                        namesToDelete.Add(subName);
                    }
                }
            }

            var (olOk, _) = await OpenListRemoveAsync(olEp, parentDir, namesToDelete, CancellationToken.None);
            if (olOk)
            {
                List<VideoItem> snap;
                lock (_scanLock)
                {
                    _cloudVideos.RemoveAll(x => x.Id == v.Id);
                    snap = new List<VideoItem>(_cloudVideos);
                }
                _ = Task.Run(() => SaveDiskIndexCache(snap));
                return (true, "");
            }
        }

        var target = FormatTarget(v.RcloneRemote ?? "", v.RclonePath ?? "");
        var (ok, _, err) = await RunRcloneAsync(cfg, ["deletefile", target], 30);
        if (ok)
        {
            // Also delete matched external subtitle files on the cloud drive
            foreach (var sub in v.Subtitles)
            {
                if (sub.SourceType == "rclone" && !string.IsNullOrEmpty(sub.RclonePath))
                {
                    var subTarget = FormatTarget(sub.RcloneRemote ?? v.RcloneRemote ?? "", sub.RclonePath);
                    _ = await RunRcloneAsync(cfg, ["deletefile", subTarget], 15);
                }
            }
            List<VideoItem> snap;
            lock (_scanLock)
            {
                _cloudVideos.RemoveAll(x => x.Id == v.Id);
                snap = new List<VideoItem>(_cloudVideos);
            }
            _ = Task.Run(() => SaveDiskIndexCache(snap));
        }
        return (ok, err);
    }

    public async Task CleanupEmptyCloudDirsAsync(VideoItem sample)
    {
        if (sample.SourceType != "rclone" || string.IsNullOrEmpty(sample.CollectionDirRel)) return;
        var cfg = _core.GetRcloneConfigById(sample.RcloneCfgId ?? "");
        if (cfg == null) return;
        var basePath = (sample.RcloneBasePath ?? "").Trim('/');
        var colRel = sample.CollectionDirRel.Trim('/');
        var fullColDir = string.IsNullOrEmpty(basePath) ? colRel : $"{basePath}/{colRel}";
        if (string.IsNullOrEmpty(fullColDir)) return;

        // OpenList native empty-directory cleanup (climbs up to basePath without removing basePath)
        var olEp = await TryResolveOpenListEndpointAsync(cfg, sample.RcloneRemote ?? "", CancellationToken.None);
        if (olEp != null)
        {
            var baseApi = CombineOpenListPath(olEp.MountPrefix, basePath);
            var curApi = CombineOpenListPath(olEp.MountPrefix, fullColDir);
            while (!string.IsNullOrEmpty(curApi) && curApi != "/" && !curApi.Equals(baseApi, StringComparison.OrdinalIgnoreCase))
            {
                var (listOk, children, _) = await OpenListListDirAsync(olEp, curApi, refresh: true, CancellationToken.None);
                if (!listOk || children.Count > 0) break;
                var slash = curApi.LastIndexOf('/');
                var parentApi = slash > 0 ? curApi[..slash] : "/";
                var dirName = slash >= 0 ? curApi[(slash + 1)..] : "";
                if (string.IsNullOrEmpty(dirName)) break;
                var (rmOk, _) = await OpenListRemoveAsync(olEp, parentApi, new List<string> { dirName }, CancellationToken.None);
                if (!rmOk) break;
                curApi = parentApi;
            }
            return;
        }

        // Clean empty subdirectories inside the collection directory (safe: rmdirs never deletes non-empty dirs!)
        var target = FormatTarget(sample.RcloneRemote ?? "", fullColDir);
        _ = await RunRcloneAsync(cfg, ["rmdirs", target], 25);

        // Also clean empty single-child ancestor chain up to (never removing) basePath
        if (!string.IsNullOrEmpty(basePath))
        {
            var baseTarget = FormatTarget(sample.RcloneRemote ?? "", basePath);
            _ = await RunRcloneAsync(cfg, ["rmdirs", "--leave-root", baseTarget], 25);
        }
    }

    public async Task ProxySubtitleAsync(HttpContext ctx, SubtitleItem sub)
    {
        var dummy = new VideoItem
        {
            SourceType = "rclone",
            RcloneCfgId = sub.RcloneCfgId,
            RcloneRemote = sub.RcloneRemote,
            RclonePath = sub.RclonePath,
            Ext = sub.Ext
        };
        var (url, err) = await GetInternalUrlAsync(dummy);
        if (url == null)
        {
            ctx.Response.StatusCode = 502;
            await ctx.Response.WriteAsync(err);
            return;
        }
        using var resp = await _loopbackClient.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ctx.RequestAborted);
        ctx.Response.StatusCode = (int)resp.StatusCode;
        ctx.Response.ContentType = "text/plain; charset=utf-8";
        ctx.Response.Headers["Cache-Control"] = "public, max-age=3600";
        await using var stream = await resp.Content.ReadAsStreamAsync(ctx.RequestAborted);
        await stream.CopyToAsync(ctx.Response.Body, ctx.RequestAborted);
    }

    private static int FindFreeLoopbackPort()
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        int port = ((IPEndPoint)l.LocalEndpoint).Port;
        l.Stop();
        return port;
    }

    public async Task<(string? Url, string Error)> GetInternalUrlAsync(VideoItem v)
    {
        var cfg = _core.GetRcloneConfigById(v.RcloneCfgId ?? "");
        if (cfg == null) return (null, "找不到对应的 rclone 配置");
        var exe = ResolveRcloneExe(cfg.RcloneExe);
        if (exe == null) return (null, "未找到 rclone.exe");

        var remote = (v.RcloneRemote ?? "").Trim().TrimEnd(':');
        var key = $"{cfg.Id}|{remote}";
        ServeInstance? inst;

        lock (_serveLock)
        {
            if (_servers.TryGetValue(key, out inst))
            {
                bool alive = !inst.Process.HasExited;
                bool same = inst.Proxy == cfg.Proxy && inst.ConfigPath == cfg.ConfigPath && inst.RcloneExe == exe;
                if (alive && same)
                {
                    return ($"http://127.0.0.1:{inst.Port}/{EscapeUrlSegments(v.RclonePath ?? "")}", "");
                }
                try { inst.Process.Kill(true); } catch { }
                _servers.Remove(key);
            }

            int port = FindFreeLoopbackPort();
            var cacheDir = System.IO.Path.Combine(_core.ExeDir, "rclone_cache", cfg.Id);
            Directory.CreateDirectory(cacheDir);

            var psi = new ProcessStartInfo
            {
                FileName = exe,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var arg in new[]
            {
                "serve", "http", remote + ":",
                "--config", cfg.ConfigPath,
                "--addr", $"127.0.0.1:{port}",
                "--read-only",
                "--vfs-cache-mode", "full",
                "--vfs-fast-fingerprint",
                "--cache-dir", cacheDir,
                "--vfs-cache-max-size", "6G",
                "--vfs-cache-max-age", "24h",
                "--vfs-read-chunk-streams", "4",
                "--vfs-read-chunk-size", "2M",
                "--vfs-read-chunk-size-limit", "32M",
                "--vfs-read-ahead", "16M",
                "--vfs-read-wait", "5ms",
                "--buffer-size", "4M",
                "--dir-cache-time", "30m"
            })
            {
                psi.ArgumentList.Add(arg);
            }
            ConfigureRcloneProxyEnv(psi, cfg.Proxy);

            var proc = Process.Start(psi);
            if (proc == null) return (null, "启动 rclone serve 失败");

            // Drain stdout/stderr so buffers never block
            _ = Task.Run(async () => { try { await proc.StandardOutput.ReadToEndAsync(); } catch { } });
            _ = Task.Run(async () => { try { await proc.StandardError.ReadToEndAsync(); } catch { } });

            inst = new ServeInstance
            {
                Key = key,
                ConfigId = cfg.Id,
                Remote = remote,
                RcloneExe = exe,
                ConfigPath = cfg.ConfigPath,
                Proxy = cfg.Proxy,
                Port = port,
                Process = proc
            };
            _servers[key] = inst;
        }

        // Wait up to 10s for loopback port readiness
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (DateTime.UtcNow < deadline)
        {
            if (inst.Process.HasExited)
                return (null, "rclone serve 启动失败退出，请检查配置或代理");
            try
            {
                using var tcp = new TcpClient();
                await tcp.ConnectAsync(IPAddress.Loopback, inst.Port);
                return ($"http://127.0.0.1:{inst.Port}/{EscapeUrlSegments(v.RclonePath ?? "")}", "");
            }
            catch
            {
                await Task.Delay(120);
            }
        }
        return (null, "等待 rclone 流媒体服务超时");
    }

    private static string EscapeUrlSegments(string p)
    {
        var clean = p.Replace('\\', '/').TrimStart('/');
        return string.Join('/', clean.Split('/').Select(Uri.EscapeDataString));
    }

    public async Task ProxyStreamAsync(HttpContext ctx, VideoItem v)
    {
        var (url, err) = await GetInternalUrlAsync(v);
        if (url == null)
        {
            ctx.Response.StatusCode = 502;
            await ctx.Response.WriteAsync(err);
            return;
        }

        using var req = new HttpRequestMessage(new HttpMethod(ctx.Request.Method), url);
        foreach (var h in new[] { "Range", "If-Range", "If-Modified-Since", "If-None-Match" })
        {
            if (ctx.Request.Headers.TryGetValue(h, out var val) && !string.IsNullOrEmpty(val))
                req.Headers.TryAddWithoutValidation(h, val.ToString());
        }

        using var resp = await _loopbackClient.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ctx.RequestAborted);
        ctx.Response.StatusCode = (int)resp.StatusCode;
        ctx.Response.Headers["Accept-Ranges"] = "bytes";
        ctx.Response.Headers["Cache-Control"] = "no-store";
        ctx.Response.ContentType = ServerCore.DetectContentType(v.Ext);

        if (resp.Content.Headers.ContentLength.HasValue)
            ctx.Response.ContentLength = resp.Content.Headers.ContentLength.Value;
        if (resp.Content.Headers.ContentRange != null)
            ctx.Response.Headers["Content-Range"] = resp.Content.Headers.ContentRange.ToString();
        if (resp.Headers.ETag != null)
            ctx.Response.Headers["ETag"] = resp.Headers.ETag.ToString();

        if (!HttpMethods.IsHead(ctx.Request.Method))
        {
            await using var stream = await resp.Content.ReadAsStreamAsync(ctx.RequestAborted);
            var buf = new byte[65536];
            int n;
            try
            {
                while ((n = await stream.ReadAsync(buf, ctx.RequestAborted)) > 0)
                {
                    RecordTransferBytes(n);
                    await ctx.Response.Body.WriteAsync(buf.AsMemory(0, n), ctx.RequestAborted);
                }
            }
            catch (OperationCanceledException)
            {
                // Client cancelled old Range during seek — abort upstream cleanly without hanging
            }
        }
    }

    /// <summary>
    /// Pre-warms loopback `rclone serve http` for all enabled cloud sources at startup so first video has zero cold-start delay.
    /// </summary>
    public async Task PrewarmEnabledServersAsync()
    {
        var (cfgs, srcs) = _core.GetRcloneSnapshot();
        var enabledCfgIds = cfgs.Where(c => c.Enabled).Select(c => c.Id).ToHashSet();
        var pairs = srcs
            .Where(s => s.Enabled && enabledCfgIds.Contains(s.ConfigId))
            .Select(s => (s.ConfigId, s.Remote))
            .Distinct()
            .ToList();

        foreach (var (cfgId, remote) in pairs)
        {
            var dummy = new VideoItem { SourceType = "rclone", RcloneCfgId = cfgId, RcloneRemote = remote, RclonePath = "" };
            _ = await GetInternalUrlAsync(dummy);
        }
    }

    /// <summary>
    /// Warms up the first 2MB + trailing 512KB (MP4 moov / MKV cues) of a cloud video into local VFS cache
    /// so swiping to the next video starts instantaneously with zero metadata round-trip delay.
    /// </summary>
    public async Task PrefetchVideoHeaderAndTailAsync(VideoItem v, CancellationToken ct)
    {
        if (v.SourceType != "rclone" || v.Size <= 0) return;
        var (url, _) = await GetInternalUrlAsync(v);
        if (url == null) return;

        async Task FetchRange(long from, long to)
        {
            if (from > to || to < 0) return;
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(from, to);
                using var resp = await _loopbackClient.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
                if (!resp.IsSuccessStatusCode) return;
                await using var s = await resp.Content.ReadAsStreamAsync(ct);
                var buf = new byte[65536];
                int n;
                while ((n = await s.ReadAsync(buf, ct)) > 0)
                {
                    RecordTransferBytes(n);
                }
            }
            catch { }
        }

        long headEnd = Math.Min(v.Size - 1, (2L * 1024 * 1024) - 1);
        var headTask = FetchRange(0, headEnd);

        Task tailTask = Task.CompletedTask;
        if (v.Size > 3L * 1024 * 1024)
        {
            long tailStart = Math.Max(headEnd + 1, v.Size - (512L * 1024));
            tailTask = FetchRange(tailStart, v.Size - 1);
        }

        await Task.WhenAll(headTask, tailTask);
    }

    public void StopServersForConfig(string configId)
    {
        lock (_serveLock)
        {
            var keys = _servers.Where(kv => kv.Value.ConfigId == configId).Select(kv => kv.Key).ToList();
            foreach (var k in keys)
            {
                try { _servers[k].Process.Kill(true); } catch { }
                _servers.Remove(k);
            }
        }
    }

    public void StopAllServers()
    {
        lock (_serveLock)
        {
            foreach (var inst in _servers.Values)
            {
                try { inst.Process.Kill(true); } catch { }
            }
            _servers.Clear();
        }
    }

    public List<string> DetectLocalConfFiles()
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var res = new List<string>();

        void ScanDir(string? dir)
        {
            if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir)) return;
            try
            {
                foreach (var f in Directory.EnumerateFiles(dir, "*.conf"))
                {
                    if (seen.Add(f)) res.Add(f);
                }
            }
            catch { }
        }

        var (ok, exePath) = CheckDefaultRclone();
        if (ok) ScanDir(System.IO.Path.GetDirectoryName(exePath));
        ScanDir(_core.ExeDir);
        ScanDir(System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "rclone"));
        ScanDir(System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "rclone"));
        return res;
    }

    // =========================================================================
    // Auto-Downloader & 7-Day Periodic Updater for rclone.exe
    // =========================================================================

    public string GetInstalledVersion(string exePath)
    {
        if (string.IsNullOrWhiteSpace(exePath) || !File.Exists(exePath)) return "";
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exePath,
                Arguments = "version",
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var p = Process.Start(psi);
            if (p == null) return "";
            var line = p.StandardOutput.ReadLine() ?? "";
            p.WaitForExit(3000);
            var parts = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            return parts.Length >= 2 && parts[1].StartsWith('v') ? parts[1].Trim() : line.Trim();
        }
        catch { return ""; }
    }

    public RcloneUpdaterStatus GetUpdaterStatus()
    {
        var (ok, installedPath) = CheckDefaultRclone();
        var installedVer = ok ? GetInstalledVersion(installedPath) : "";
        var (autoUp, upProxy, lastCheck) = _core.GetUpdaterSettings();

        lock (_updaterLock)
        {
            bool hasUp = (!ok && !string.IsNullOrEmpty(_latestVersion)) ||
                         (ok && !string.IsNullOrEmpty(_latestVersion) && !string.IsNullOrEmpty(installedVer) &&
                          !string.Equals(_latestVersion, installedVer, StringComparison.OrdinalIgnoreCase));

            return new RcloneUpdaterStatus
            {
                InstalledPath = installedPath,
                ManagedPath = ManagedRclonePath,
                InstalledVersion = installedVer,
                LatestVersion = _latestVersion,
                HasUpdate = hasUp,
                Busy = _updaterBusy,
                Stage = _updaterStage,
                Progress = _updaterProgress,
                LastCheck = lastCheck,
                AutoUpdate = autoUp,
                UpdateProxy = upProxy,
                LastError = _updaterError
            };
        }
    }

    public void StartAutoUpdateLoop(CancellationToken ct)
    {
        _ = Task.Run(async () =>
        {
            try { await Task.Delay(3000, ct); } catch { return; }

            var (autoUp, _, lastCheck) = _core.GetUpdaterSettings();
            var age = DateTimeOffset.UtcNow - DateTimeOffset.FromUnixTimeSeconds(lastCheck);

            if (!File.Exists(ManagedRclonePath))
            {
                await CheckOrUpdateAsync(downloadIfNeeded: true, ct);
            }
            else if (autoUp && age > TimeSpan.FromDays(7))
            {
                await CheckOrUpdateAsync(downloadIfNeeded: true, ct);
            }

            while (!ct.IsCancellationRequested)
            {
                try { await Task.Delay(TimeSpan.FromHours(12), ct); } catch { break; }
                var (au, _, lc) = _core.GetUpdaterSettings();
                if (au && DateTimeOffset.UtcNow - DateTimeOffset.FromUnixTimeSeconds(lc) > TimeSpan.FromDays(7))
                {
                    await CheckOrUpdateAsync(downloadIfNeeded: true, ct);
                }
            }
        }, ct);
    }

    private static HttpClient CreateUpdaterClient(string proxyStr, TimeSpan timeout)
    {
        var handler = new SocketsHttpHandler { UseProxy = false };
        var p = (proxyStr ?? "").Trim();
        if (!string.IsNullOrEmpty(p) && Uri.TryCreate(p, UriKind.Absolute, out var uri))
        {
            handler.UseProxy = true;
            handler.Proxy = new WebProxy(uri);
        }
        var client = new HttpClient(handler) { Timeout = timeout };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("SpatialPlay-Updater/2.2");
        return client;
    }

    public async Task CheckOrUpdateAsync(bool downloadIfNeeded, CancellationToken ct = default)
    {
        lock (_updaterLock)
        {
            if (_updaterBusy) return;
            _updaterBusy = true;
            _updaterStage = "正在检查 GitHub 最新版本...";
            _updaterProgress = 5;
            _updaterError = "";
        }
        StatusChanged?.Invoke();

        try
        {
            var (_, upProxy, _) = _core.GetUpdaterSettings();
            using var apiClient = CreateUpdaterClient(upProxy, TimeSpan.FromSeconds(25));
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.github.com/repos/rclone/rclone/releases/latest");
            req.Headers.Accept.ParseAdd("application/vnd.github+json");

            using var resp = await apiClient.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode)
                throw new Exception($"GitHub API 返回 HTTP {(int)resp.StatusCode}");

            using var doc = await JsonDocument.ParseAsync(await resp.Content.ReadAsStreamAsync(ct), cancellationToken: ct);
            var tag = doc.RootElement.GetProperty("tag_name").GetString() ?? "";
            string dlUrl = "";
            foreach (var asset in doc.RootElement.GetProperty("assets").EnumerateArray())
            {
                var name = (asset.GetProperty("name").GetString() ?? "").ToLowerInvariant();
                if (name.EndsWith("-windows-amd64.zip"))
                {
                    dlUrl = asset.GetProperty("browser_download_url").GetString() ?? "";
                    break;
                }
            }
            if (string.IsNullOrEmpty(dlUrl))
                throw new Exception("未找到 windows-amd64 官方安装包");

            lock (_updaterLock)
            {
                _latestVersion = tag;
                _updaterProgress = 15;
            }
            _core.SetLastRcloneCheck(DateTimeOffset.UtcNow.ToUnixTimeSeconds());

            var (ok, curExe) = CheckDefaultRclone();
            var curVer = ok ? GetInstalledVersion(curExe) : "";
            bool upToDate = ok && string.Equals(curVer, tag, StringComparison.OrdinalIgnoreCase) && (File.Exists(ManagedRclonePath) || !downloadIfNeeded);

            if (!downloadIfNeeded || upToDate)
            {
                lock (_updaterLock)
                {
                    _updaterStage = upToDate ? $"已是最新版本 ({tag})" : $"发现新版本 {tag}（当前 {curVer}）";
                    _updaterProgress = 100;
                }
                return;
            }

            lock (_updaterLock)
            {
                _updaterStage = $"正在下载 rclone {tag} ...";
                _updaterProgress = 20;
            }
            StatusChanged?.Invoke();

            var binDir = System.IO.Path.GetDirectoryName(ManagedRclonePath)!;
            Directory.CreateDirectory(binDir);
            var tmpZip = System.IO.Path.Combine(binDir, "rclone_download.zip");

            using var dlClient = CreateUpdaterClient(upProxy, TimeSpan.FromMinutes(5));
            using (var dlResp = await dlClient.GetAsync(dlUrl, HttpCompletionOption.ResponseHeadersRead, ct))
            {
                dlResp.EnsureSuccessStatusCode();
                long total = dlResp.Content.Headers.ContentLength ?? -1;
                long written = 0;
                await using var netStream = await dlResp.Content.ReadAsStreamAsync(ct);
                await using var fs = File.Create(tmpZip);
                var buf = new byte[65536];
                int n;
                int lastReported = 20;
                while ((n = await netStream.ReadAsync(buf, ct)) > 0)
                {
                    await fs.WriteAsync(buf.AsMemory(0, n), ct);
                    written += n;
                    if (total > 0)
                    {
                        int pct = 20 + (int)(written * 65 / total);
                        if (pct != lastReported)
                        {
                            lastReported = pct;
                            lock (_updaterLock)
                            {
                                _updaterProgress = pct;
                                _updaterStage = $"正在下载 rclone {tag} ({written * 100 / total}%)...";
                            }
                            StatusChanged?.Invoke();
                        }
                    }
                }
            }

            lock (_updaterLock)
            {
                _updaterStage = "正在解压并安装 rclone.exe ...";
                _updaterProgress = 88;
            }
            StatusChanged?.Invoke();

            var tmpExe = ManagedRclonePath + ".new";
            using (var zip = ZipFile.OpenRead(tmpZip))
            {
                var entry = zip.Entries.FirstOrDefault(e => e.Name.Equals("rclone.exe", StringComparison.OrdinalIgnoreCase))
                            ?? throw new Exception("压缩包中未找到 rclone.exe");
                entry.ExtractToFile(tmpExe, overwrite: true);
            }
            try { File.Delete(tmpZip); } catch { }

            StopAllServers();
            await Task.Delay(250, ct);

            var bakExe = ManagedRclonePath + ".bak";
            try { File.Delete(bakExe); } catch { }
            if (File.Exists(ManagedRclonePath)) File.Move(ManagedRclonePath, bakExe, true);
            File.Move(tmpExe, ManagedRclonePath, true);
            try { File.Delete(bakExe); } catch { }

            _core.MarkRcloneAvailable();
            lock (_updaterLock)
            {
                _updaterStage = $"已更新至 rclone {tag}";
                _updaterProgress = 100;
                _updaterError = "";
            }
        }
        catch (Exception ex)
        {
            lock (_updaterLock)
            {
                _updaterError = ex.Message;
                _updaterStage = "更新失败";
                _updaterProgress = 0;
            }
        }
        finally
        {
            lock (_updaterLock) { _updaterBusy = false; }
            StatusChanged?.Invoke();
        }
    }
}
