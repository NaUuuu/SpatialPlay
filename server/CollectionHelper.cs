using System.IO;
using System.Text.RegularExpressions;

namespace SpatialPlayServer;

public static class CollectionHelper
{
    public static readonly HashSet<string> SubtitleExts = new(StringComparer.OrdinalIgnoreCase)
    {
        ".ass", ".ssa", ".srt", ".vtt", ".sub", ".sup", ".lrc", ".smi"
    };

    private static readonly Regex SeasonNumberRegex = new(
        @"^(?:season|s|series|第)\s*0*(\d{1,3})\s*(?:季)?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex SpecialSeasonRegex = new(
        @"^(?:specials?|sp\d*|sps|ova\d*|oad\d*|extras?|bonus|特别篇|番外篇?|特典|第\s*0+\s*季|season\s*0+|s0+)$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Dictionary<char, int> ChineseNumeralSeason = new()
    {
        ['零'] = 0, ['〇'] = 0, ['一'] = 1, ['二'] = 2, ['三'] = 3, ['四'] = 4,
        ['五'] = 5, ['六'] = 6, ['七'] = 7, ['八'] = 8, ['九'] = 9, ['十'] = 10
    };

    /// <summary>
    /// Detects whether a directory name represents a standard TV Season folder.
    /// Regular seasons return Order = seasonNumber (1, 2, 3...);
    /// Season 0 / Special / SP / OVA return Order = 9999 so they always play LAST.
    /// </summary>
    public static (bool IsSeason, int SeasonOrder, string SeasonLabel) ParseSeasonFolder(string dirName)
    {
        var trimmed = (dirName ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed)) return (false, 0, "");

        var normalized = Regex.Replace(trimmed, @"[_\-\.]+", " ").Trim();

        if (SpecialSeasonRegex.IsMatch(normalized))
        {
            return (true, 9999, trimmed);
        }

        var m = SeasonNumberRegex.Match(normalized);
        if (m.Success && int.TryParse(m.Groups[1].Value, out int num))
        {
            if (num == 0) return (true, 9999, trimmed);
            return (true, num, trimmed);
        }

        // Chinese numeral seasons like "第一季", "第二季", "第零季"
        if (normalized.Length == 3 && normalized[0] == '第' && normalized[2] == '季' &&
            ChineseNumeralSeason.TryGetValue(normalized[1], out int cnNum))
        {
            return (true, cnNum == 0 ? 9999 : cnNum, trimmed);
        }

        return (false, 0, "");
    }

    /// <summary>
    /// Assigns CollectionId / CollectionName / Season metadata to a video based on its relative path inside an added root.
    /// - Videos directly inside the added root have NO collection (standalone).
    /// - Videos inside subfolders belong to their nearest subfolder (no overlap with deeper subfolders).
    /// - Exception: If the nearest subfolder is a standard Season folder (Season 1 / S1 / Season 0 / SP / Special)
    ///   AND there is a parent Series folder inside the added root, the entire Series folder is the collection!
    /// </summary>
    public static void AssignCollectionMetadata(VideoItem v, string rootScopeKey, string relPath)
    {
        var cleanRel = (relPath ?? "").Replace('\\', '/').Trim('/');
        var parts = cleanRel.Split('/', StringSplitOptions.RemoveEmptyEntries);

        // Directly inside added root directory -> standalone video (NOT a collection)
        if (parts.Length <= 1)
        {
            v.CollectionId = "";
            v.CollectionName = "";
            v.CollectionType = "";
            v.SeasonLabel = "";
            v.SeasonOrder = 0;
            v.CollectionDirRel = "";
            return;
        }

        // Folder segments excluding the filename itself
        var dirParts = parts[..^1];
        var nearestDir = dirParts[^1];
        var (isSeason, seasonOrder, seasonLabel) = ParseSeasonFolder(nearestDir);

        if (isSeason && dirParts.Length >= 2)
        {
            // Standard TV Series layout: .../SeriesName/Season 1/episode.mp4
            var seriesDirRel = string.Join('/', dirParts[..^1]);
            var seriesName = dirParts[^2];
            v.CollectionId = ServerCore.MakeId($"col://{rootScopeKey}/{seriesDirRel}");
            v.CollectionName = seriesName;
            v.CollectionType = "series";
            v.SeasonLabel = seasonLabel;
            v.SeasonOrder = seasonOrder;
            v.CollectionDirRel = seriesDirRel;
        }
        else
        {
            // Regular subfolder collection: nearest directory containing the video
            var colDirRel = string.Join('/', dirParts);
            v.CollectionId = ServerCore.MakeId($"col://{rootScopeKey}/{colDirRel}");
            v.CollectionName = nearestDir;
            v.CollectionType = "folder";
            v.SeasonLabel = "";
            v.SeasonOrder = 0;
            v.CollectionDirRel = colDirRel;
        }
    }

    /// <summary>
    /// Assigns EpisodeIndex (1-based) and CollectionCount across all videos sharing the same CollectionId.
    /// Sorts by SeasonOrder ascending (1, 2, ..., 9999 for S0/SP) then NaturalSort(Name).
    /// </summary>
    public static void ComputeCollectionOrdering(List<VideoItem> videos)
    {
        foreach (var group in videos.Where(v => !string.IsNullOrEmpty(v.CollectionId)).GroupBy(v => v.CollectionId))
        {
            var ordered = group
                .OrderBy(v => v.SeasonOrder)
                .ThenBy(v => v.SeasonLabel, NaturalStringComparer.Instance)
                .ThenBy(v => v.Name, NaturalStringComparer.Instance)
                .ToList();

            int count = ordered.Count;
            for (int i = 0; i < count; i++)
            {
                ordered[i].EpisodeIndex = i + 1;
                ordered[i].CollectionCount = count;
            }
        }
    }

    /// <summary>
    /// Matches external subtitle files in the same directory as a video:
    /// Matches when subtitle stem equals video stem OR subtitle stem contains video stem
    /// (e.g. "柯南S01E01.mp4" matches "柯南S01E01.ass", "柯南S01E01.sc.ass", "[Sub]柯南S01E01.chs.srt").
    /// </summary>
    public static bool IsSubtitleMatch(string videoFileName, string subtitleFileName)
    {
        var videoStem = System.IO.Path.GetFileNameWithoutExtension(videoFileName).Trim();
        var subStem = System.IO.Path.GetFileNameWithoutExtension(subtitleFileName).Trim();
        if (string.IsNullOrEmpty(videoStem) || string.IsNullOrEmpty(subStem)) return false;

        if (subStem.Equals(videoStem, StringComparison.OrdinalIgnoreCase)) return true;
        if (subStem.Contains(videoStem, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    public static string BuildSubtitleLabel(string videoFileName, string subtitleFileName)
    {
        var videoStem = System.IO.Path.GetFileNameWithoutExtension(videoFileName).Trim();
        var subStem = System.IO.Path.GetFileNameWithoutExtension(subtitleFileName).Trim();
        var ext = System.IO.Path.GetExtension(subtitleFileName).TrimStart('.').ToUpperInvariant();

        string suffix = "";
        int idx = subStem.IndexOf(videoStem, StringComparison.OrdinalIgnoreCase);
        if (idx >= 0)
        {
            var before = subStem[..idx].Trim('.', '_', '-', ' ', '[', ']');
            var after = subStem[(idx + videoStem.Length)..].Trim('.', '_', '-', ' ', '[', ']');
            suffix = string.IsNullOrEmpty(after) ? before : after;
        }

        var friendly = MapLanguageTag(suffix);
        return string.IsNullOrEmpty(friendly) ? $"外挂 ({ext})" : $"{friendly} ({ext})";
    }

    private static string MapLanguageTag(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "";
        var low = raw.ToLowerInvariant();
        if (low.Contains("sc") || low.Contains("chs") || low.Contains("zh-hans") || low.Contains("gb") || low.Contains("简"))
            return low.Contains("jp") || low.Contains("ja") || low.Contains("日") ? "简日双语" : "简体中文";
        if (low.Contains("tc") || low.Contains("cht") || low.Contains("zh-hant") || low.Contains("big5") || low.Contains("繁"))
            return low.Contains("jp") || low.Contains("ja") || low.Contains("日") ? "繁日双语" : "繁体中文";
        if (low.Contains("zh") || low.Contains("chi") || low.Contains("cn")) return "中文";
        if (low.Contains("jp") || low.Contains("ja") || low.Contains("jpn")) return "日语";
        if (low.Contains("en") || low.Contains("eng")) return "英语";
        return raw.Length > 14 ? raw[..14] : raw;
    }

    private static readonly HashSet<string> JunkFiles = new(StringComparer.OrdinalIgnoreCase)
    {
        "thumbs.db", "desktop.ini", ".ds_store"
    };

    /// <summary>
    /// Safely deletes empty directories left behind after deleting a local video/collection,
    /// climbing upward through single-child empty folder chains while STRICTLY stopping before rootDir.
    /// Never deletes any directory that still contains other videos or sibling collection folders!
    /// </summary>
    public static void CleanupEmptyLocalDirectories(IEnumerable<string> startingDirs, string rootDir, string? collectionRootDir = null)
    {
        if (string.IsNullOrWhiteSpace(rootDir)) return;
        var normRoot = NormalizeDirPath(rootDir);
        var normColRoot = string.IsNullOrWhiteSpace(collectionRootDir) ? "" : NormalizeDirPath(collectionRootDir);

        // Sort deepest directories first so child season folders are removed before parent series folder
        var ordered = startingDirs
            .Where(d => !string.IsNullOrWhiteSpace(d))
            .Select(NormalizeDirPath)
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderByDescending(d => d.Length)
            .ToList();

        foreach (var startDir in ordered)
        {
            var cur = startDir;
            while (!string.IsNullOrEmpty(cur))
            {
                if (cur.Equals(normRoot, StringComparison.OrdinalIgnoreCase)) break;
                if (!cur.StartsWith(normRoot, StringComparison.OrdinalIgnoreCase)) break;
                if (!Directory.Exists(cur))
                {
                    cur = GetParentDir(cur);
                    continue;
                }

                try
                {
                    bool hasSubDirs = Directory.EnumerateDirectories(cur).Any();
                    if (hasSubDirs) break;

                    bool insideCollection = !string.IsNullOrEmpty(normColRoot) &&
                        (cur.Equals(normColRoot, StringComparison.OrdinalIgnoreCase) ||
                         cur.StartsWith(normColRoot + System.IO.Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));

                    bool canDelete;
                    if (insideCollection)
                    {
                        // Inside the deleted collection folder itself: safe to remove if no remaining videos
                        bool hasRemainingVideos = Directory.EnumerateFiles(cur)
                            .Any(f => ServerCore.SupportedExts.Contains(System.IO.Path.GetExtension(f).ToLowerInvariant()));
                        canDelete = !hasRemainingVideos;
                    }
                    else
                    {
                        // Ancestor wrapper folder above collection: only remove if truly empty (except OS junk)
                        bool hasMeaningfulFiles = Directory.EnumerateFiles(cur)
                            .Any(f => !JunkFiles.Contains(System.IO.Path.GetFileName(f)));
                        canDelete = !hasMeaningfulFiles;
                    }

                    if (canDelete)
                    {
                        Directory.Delete(cur, recursive: true);
                        cur = GetParentDir(cur);
                    }
                    else
                    {
                        break;
                    }
                }
                catch
                {
                    break;
                }
            }
        }
    }

    private static string NormalizeDirPath(string path)
    {
        var full = System.IO.Path.GetFullPath(path.Trim()).TrimEnd('\\', '/');
        if (full.EndsWith(':')) full += "\\";
        return full;
    }

    private static string GetParentDir(string path)
    {
        var parent = System.IO.Path.GetDirectoryName(path.TrimEnd('\\', '/'));
        return string.IsNullOrEmpty(parent) ? "" : NormalizeDirPath(parent);
    }
}

public sealed class NaturalStringComparer : IComparer<string>
{
    public static readonly NaturalStringComparer Instance = new();
    private static readonly Regex TokenRegex = new(@"(\d+|\D+)", RegexOptions.Compiled);

    public int Compare(string? x, string? y)
    {
        if (ReferenceEquals(x, y)) return 0;
        if (x == null) return -1;
        if (y == null) return 1;

        var mx = TokenRegex.Matches(x);
        var my = TokenRegex.Matches(y);
        int count = Math.Min(mx.Count, my.Count);

        for (int i = 0; i < count; i++)
        {
            var sx = mx[i].Value;
            var sy = my[i].Value;
            if (char.IsDigit(sx[0]) && char.IsDigit(sy[0]) &&
                long.TryParse(sx, out long nx) && long.TryParse(sy, out long ny))
            {
                int cmp = nx.CompareTo(ny);
                if (cmp != 0) return cmp;
            }
            else
            {
                int cmp = StringComparer.OrdinalIgnoreCase.Compare(sx, sy);
                if (cmp != 0) return cmp;
            }
        }
        return mx.Count.CompareTo(my.Count);
    }
}
