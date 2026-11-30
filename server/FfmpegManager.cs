using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace SpatialPlayServer;

public sealed class FfmpegManager
{
    private readonly ServerCore _core;
    private readonly object _lock = new();

    private bool _busy;
    private string _stage = "";
    private int _progress;
    private string _latestVersion = "";
    private string _lastError = "";

    public event Action? StatusChanged;

    public FfmpegManager(ServerCore core)
    {
        _core = core;
    }

    public string ManagedFfmpegPath => System.IO.Path.Combine(_core.ExeDir, "bin", "ffmpeg.exe");
    public string ManagedFfprobePath => System.IO.Path.Combine(_core.ExeDir, "bin", "ffprobe.exe");
    public bool HasManagedPair => File.Exists(ManagedFfmpegPath) && File.Exists(ManagedFfprobePath);

    public string? ResolveFfmpegExe() => ResolveTool("ffmpeg.exe", ManagedFfmpegPath);
    public string? ResolveFfprobeExe() => ResolveTool("ffprobe.exe", ManagedFfprobePath);

    public (bool Found, string FfmpegPath, string FfprobePath) CheckAvailability()
    {
        var ff = ResolveFfmpegExe();
        var fp = ResolveFfprobeExe();
        return (ff != null && fp != null, ff ?? "", fp ?? "");
    }

    private string? ResolveTool(string fileName, string managedPath)
    {
        if (File.Exists(managedPath)) return managedPath;
        var besideExe = System.IO.Path.Combine(_core.ExeDir, fileName);
        if (File.Exists(besideExe)) return besideExe;

        var env = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in env.Split(System.IO.Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                var p = System.IO.Path.Combine(dir.Trim(), fileName);
                if (File.Exists(p)) return p;
            }
            catch { }
        }
        return null;
    }

    public string GetInstalledVersion(string exePath)
    {
        if (string.IsNullOrWhiteSpace(exePath) || !File.Exists(exePath)) return "";
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exePath,
                Arguments = "-version",
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var p = Process.Start(psi);
            if (p == null) return "";
            var line = p.StandardOutput.ReadLine() ?? "";
            p.WaitForExit(3000);
            // Parse "ffmpeg version 9.1-essentials_build-..." or "ffmpeg version 2024-07-24-git-..."
            var m = Regex.Match(line, @"ffmpeg\s+version\s+([A-Za-z0-9\._-]+)", RegexOptions.IgnoreCase);
            if (m.Success)
            {
                var raw = m.Groups[1].Value;
                var dash = raw.IndexOf("-essentials", StringComparison.OrdinalIgnoreCase);
                if (dash > 0) raw = raw[..dash];
                var full = raw.IndexOf("-full", StringComparison.OrdinalIgnoreCase);
                if (full > 0) raw = raw[..full];
                return raw.Trim();
            }
            return line.Trim();
        }
        catch { return ""; }
    }

    public RcloneUpdaterStatus GetUpdaterStatus()
    {
        var (ok, ffPath, _) = CheckAvailability();
        var installedVer = ok ? GetInstalledVersion(ffPath) : "";
        var (autoUp, upProxy, _) = _core.GetUpdaterSettings();
        var lastCheck = _core.GetLastFfmpegCheck();

        lock (_lock)
        {
            bool hasUp = (!HasManagedPair && !string.IsNullOrEmpty(_latestVersion)) ||
                         (HasManagedPair && !string.IsNullOrEmpty(_latestVersion) && !string.IsNullOrEmpty(installedVer) &&
                          !string.Equals(NormalizeVer(_latestVersion), NormalizeVer(installedVer), StringComparison.OrdinalIgnoreCase));

            return new RcloneUpdaterStatus
            {
                InstalledPath = ffPath,
                ManagedPath = ManagedFfmpegPath,
                InstalledVersion = installedVer,
                LatestVersion = _latestVersion,
                HasUpdate = hasUp,
                Busy = _busy,
                Stage = _stage,
                Progress = _progress,
                LastCheck = lastCheck,
                AutoUpdate = autoUp,
                UpdateProxy = upProxy,
                LastError = _lastError
            };
        }
    }

    private static string NormalizeVer(string v) => v.Trim().TrimStart('v', 'V', 'n', 'N');

    public void StartAutoUpdateLoop(CancellationToken ct)
    {
        _ = Task.Run(async () =>
        {
            try { await Task.Delay(4500, ct); } catch { return; }

            var (autoUp, _, _) = _core.GetUpdaterSettings();
            var lastCheck = _core.GetLastFfmpegCheck();
            var age = DateTimeOffset.UtcNow - DateTimeOffset.FromUnixTimeSeconds(lastCheck);

            // Auto-download into tool's bin\ folder if managed ffmpeg/ffprobe are missing!
            if (!HasManagedPair)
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
                var (au, _, _) = _core.GetUpdaterSettings();
                var lc = _core.GetLastFfmpegCheck();
                if (au && DateTimeOffset.UtcNow - DateTimeOffset.FromUnixTimeSeconds(lc) > TimeSpan.FromDays(7))
                {
                    await CheckOrUpdateAsync(downloadIfNeeded: true, ct);
                }
            }
        }, ct);
    }

    private static HttpClient CreateClient(string proxyStr, TimeSpan timeout)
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
        lock (_lock)
        {
            if (_busy) return;
            _busy = true;
            _stage = "正在检查 FFmpeg 最新版本...";
            _progress = 5;
            _lastError = "";
        }
        StatusChanged?.Invoke();

        try
        {
            var (_, upProxy, _) = _core.GetUpdaterSettings();
            using var apiClient = CreateClient(upProxy, TimeSpan.FromSeconds(25));
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.github.com/repos/GyanD/codexffmpeg/releases/latest");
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
                if (name.EndsWith("essentials_build.zip"))
                {
                    dlUrl = asset.GetProperty("browser_download_url").GetString() ?? "";
                    break;
                }
            }
            if (string.IsNullOrEmpty(dlUrl))
                throw new Exception("未找到 FFmpeg Windows 官方 essentials zip 包");

            lock (_lock)
            {
                _latestVersion = tag;
                _progress = 12;
            }
            _core.SetLastFfmpegCheck(DateTimeOffset.UtcNow.ToUnixTimeSeconds());

            var curVer = HasManagedPair ? GetInstalledVersion(ManagedFfmpegPath) : "";
            bool upToDate = HasManagedPair && string.Equals(NormalizeVer(curVer), NormalizeVer(tag), StringComparison.OrdinalIgnoreCase);

            if (!downloadIfNeeded || upToDate)
            {
                lock (_lock)
                {
                    _stage = upToDate ? $"已是最新版本 ({tag})" : $"发现新版本 {tag}（当前 {(string.IsNullOrEmpty(curVer) ? "未托管" : curVer)}）";
                    _progress = 100;
                }
                return;
            }

            lock (_lock)
            {
                _stage = $"正在下载 FFmpeg {tag} ...";
                _progress = 15;
            }
            StatusChanged?.Invoke();

            var binDir = System.IO.Path.Combine(_core.ExeDir, "bin");
            Directory.CreateDirectory(binDir);
            var tmpZip = System.IO.Path.Combine(binDir, "ffmpeg_download.zip");

            using var dlClient = CreateClient(upProxy, TimeSpan.FromMinutes(10));
            using (var dlResp = await dlClient.GetAsync(dlUrl, HttpCompletionOption.ResponseHeadersRead, ct))
            {
                dlResp.EnsureSuccessStatusCode();
                long total = dlResp.Content.Headers.ContentLength ?? -1;
                long written = 0;
                await using var netStream = await dlResp.Content.ReadAsStreamAsync(ct);
                await using var fs = File.Create(tmpZip);
                var buf = new byte[65536];
                int n;
                int lastReported = 15;
                while ((n = await netStream.ReadAsync(buf, ct)) > 0)
                {
                    await fs.WriteAsync(buf.AsMemory(0, n), ct);
                    written += n;
                    if (total > 0)
                    {
                        int pct = 15 + (int)(written * 70 / total);
                        if (pct != lastReported)
                        {
                            lastReported = pct;
                            double mbDone = written / 1048576.0;
                            double mbTotal = total / 1048576.0;
                            lock (_lock)
                            {
                                _progress = pct;
                                _stage = $"正在下载 FFmpeg {tag} ({mbDone:F1} / {mbTotal:F1} MB)...";
                            }
                            StatusChanged?.Invoke();
                        }
                    }
                }
            }

            lock (_lock)
            {
                _stage = "正在解压 ffmpeg.exe 与 ffprobe.exe ...";
                _progress = 88;
            }
            StatusChanged?.Invoke();

            var tmpFf = ManagedFfmpegPath + ".new";
            var tmpFp = ManagedFfprobePath + ".new";
            using (var zip = ZipFile.OpenRead(tmpZip))
            {
                var ffEntry = zip.Entries.FirstOrDefault(e => e.Name.Equals("ffmpeg.exe", StringComparison.OrdinalIgnoreCase))
                              ?? throw new Exception("压缩包中未找到 ffmpeg.exe");
                var fpEntry = zip.Entries.FirstOrDefault(e => e.Name.Equals("ffprobe.exe", StringComparison.OrdinalIgnoreCase))
                              ?? throw new Exception("压缩包中未找到 ffprobe.exe");
                ffEntry.ExtractToFile(tmpFf, overwrite: true);
                fpEntry.ExtractToFile(tmpFp, overwrite: true);
            }
            try { File.Delete(tmpZip); } catch { }

            ReplaceFileSafely(tmpFf, ManagedFfmpegPath);
            ReplaceFileSafely(tmpFp, ManagedFfprobePath);

            _core.RefreshFfmpegAvailability();
            lock (_lock)
            {
                _stage = $"已更新至 FFmpeg {tag}";
                _progress = 100;
                _lastError = "";
            }
        }
        catch (Exception ex)
        {
            lock (_lock)
            {
                _lastError = ex.Message;
                _stage = "更新失败";
                _progress = 0;
            }
        }
        finally
        {
            lock (_lock) { _busy = false; }
            StatusChanged?.Invoke();
        }
    }

    private static void ReplaceFileSafely(string newPath, string targetPath)
    {
        var bak = targetPath + ".bak";
        try { File.Delete(bak); } catch { }
        if (File.Exists(targetPath)) File.Move(targetPath, bak, true);
        File.Move(newPath, targetPath, true);
        try { File.Delete(bak); } catch { }
    }
}
