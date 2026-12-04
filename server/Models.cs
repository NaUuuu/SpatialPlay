using System.Text.Json.Serialization;

namespace SpatialPlayServer;

public sealed class SubtitleItem
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("label")] public string Label { get; set; } = "";
    [JsonPropertyName("ext")] public string Ext { get; set; } = "";
    [JsonPropertyName("url")] public string Url { get; set; } = "";
    [JsonIgnore] public string FullPath { get; set; } = "";
    [JsonIgnore] public string SourceType { get; set; } = "local";
    [JsonIgnore] public string? RcloneCfgId { get; set; }
    [JsonIgnore] public string? RcloneRemote { get; set; }
    [JsonIgnore] public string? RclonePath { get; set; }
}

public sealed class VideoItem
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("relPath")] public string RelPath { get; set; } = "";
    [JsonPropertyName("folder")] public string Folder { get; set; } = "";
    [JsonIgnore] public string FullPath { get; set; } = "";
    [JsonIgnore] public string RootDir { get; set; } = "";
    [JsonPropertyName("sourceType")] public string SourceType { get; set; } = "local";
    [JsonPropertyName("sourceLabel")] public string SourceLabel { get; set; } = "本地";
    [JsonPropertyName("rcloneCfgId")] public string? RcloneCfgId { get; set; }
    [JsonPropertyName("rcloneRemote")] public string? RcloneRemote { get; set; }
    [JsonPropertyName("rclonePath")] public string? RclonePath { get; set; }
    [JsonIgnore] public string? RcloneBasePath { get; set; }
    [JsonPropertyName("ext")] public string Ext { get; set; } = "";
    [JsonPropertyName("size")] public long Size { get; set; }
    [JsonPropertyName("modTime")] public long ModTime { get; set; }
    [JsonPropertyName("watched")] public bool Watched { get; set; }
    [JsonPropertyName("favorite")] public bool Favorite { get; set; }
    [JsonPropertyName("needsHls")] public bool NeedsHls { get; set; }
    [JsonPropertyName("duration")] public double Duration { get; set; }
    [JsonPropertyName("progress")] public double Progress { get; set; }

    // Collection & TV Series metadata
    [JsonPropertyName("collectionId")] public string CollectionId { get; set; } = "";
    [JsonPropertyName("collectionName")] public string CollectionName { get; set; } = "";
    [JsonPropertyName("collectionType")] public string CollectionType { get; set; } = ""; // "", "folder", "series"
    [JsonPropertyName("seasonLabel")] public string SeasonLabel { get; set; } = "";
    [JsonPropertyName("seasonOrder")] public int SeasonOrder { get; set; }
    [JsonPropertyName("episodeIndex")] public int EpisodeIndex { get; set; }
    [JsonPropertyName("collectionCount")] public int CollectionCount { get; set; }
    [JsonPropertyName("collectionWatched")] public bool CollectionWatched { get; set; }
    [JsonIgnore] public string CollectionDirRel { get; set; } = "";

    // Matched external subtitles
    [JsonPropertyName("subtitles")] public List<SubtitleItem> Subtitles { get; set; } = new();
}

public sealed class RcloneConfig
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("rcloneExe")] public string RcloneExe { get; set; } = "";
    [JsonPropertyName("configPath")] public string ConfigPath { get; set; } = "";
    [JsonPropertyName("proxy")] public string Proxy { get; set; } = "";
    [JsonPropertyName("enabled")] public bool Enabled { get; set; } = true;
}

public sealed class RcloneSource
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("configId")] public string ConfigId { get; set; } = "";
    [JsonPropertyName("remote")] public string Remote { get; set; } = "";
    [JsonPropertyName("remotePath")] public string RemotePath { get; set; } = "";
    [JsonPropertyName("label")] public string Label { get; set; } = "";
    [JsonPropertyName("enabled")] public bool Enabled { get; set; } = true;
}

public sealed class RcloneRemoteInfo
{
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("type")] public string Type { get; set; } = "";
}

public sealed class RcloneBrowseEntry
{
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("path")] public string Path { get; set; } = "";
    [JsonPropertyName("isDir")] public bool IsDir { get; set; } = true;
    [JsonPropertyName("size")] public long Size { get; set; }
}

public sealed class DirectExportAccount
{
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("kind")] public string Kind { get; set; } = ""; // "googleDrive" | "webdav"
    [JsonPropertyName("clientId")] public string ClientId { get; set; } = "";
    [JsonPropertyName("clientSecret")] public string ClientSecret { get; set; } = "";
    [JsonPropertyName("refreshToken")] public string RefreshToken { get; set; } = "";
    [JsonPropertyName("rootFolderId")] public string RootFolderId { get; set; } = "";
    [JsonPropertyName("teamDrive")] public string TeamDrive { get; set; } = "";
    [JsonPropertyName("webdavURL")] public string WebdavURL { get; set; } = "";
    [JsonPropertyName("username")] public string Username { get; set; } = "";
    [JsonPropertyName("password")] public string Password { get; set; } = "";
}

public sealed class RcloneUpdaterStatus
{
    [JsonPropertyName("installedPath")] public string InstalledPath { get; set; } = "";
    [JsonPropertyName("managedPath")] public string ManagedPath { get; set; } = "";
    [JsonPropertyName("installedVersion")] public string InstalledVersion { get; set; } = "";
    [JsonPropertyName("latestVersion")] public string LatestVersion { get; set; } = "";
    [JsonPropertyName("hasUpdate")] public bool HasUpdate { get; set; }
    [JsonPropertyName("busy")] public bool Busy { get; set; }
    [JsonPropertyName("stage")] public string Stage { get; set; } = "";
    [JsonPropertyName("progress")] public int Progress { get; set; }
    [JsonPropertyName("lastCheck")] public long LastCheck { get; set; }
    [JsonPropertyName("autoUpdate")] public bool AutoUpdate { get; set; } = true;
    [JsonPropertyName("updateProxy")] public string UpdateProxy { get; set; } = "http://127.0.0.1:7890";
    [JsonPropertyName("lastError")] public string LastError { get; set; } = "";
}

public sealed class CollectionProgressEntry
{
    [JsonPropertyName("videoId")] public string VideoId { get; set; } = "";
    [JsonPropertyName("position")] public double Position { get; set; }
    [JsonPropertyName("updatedAt")] public long UpdatedAt { get; set; }
}

public sealed class HistoryEntry
{
    [JsonPropertyName("key")] public string Key { get; set; } = "";
    [JsonPropertyName("isCollection")] public bool IsCollection { get; set; }
    [JsonPropertyName("videoId")] public string VideoId { get; set; } = "";
    [JsonPropertyName("videoName")] public string VideoName { get; set; } = "";
    [JsonPropertyName("collectionId")] public string CollectionId { get; set; } = "";
    [JsonPropertyName("collectionName")] public string CollectionName { get; set; } = "";
    [JsonPropertyName("collectionType")] public string CollectionType { get; set; } = "";
    [JsonPropertyName("seasonLabel")] public string SeasonLabel { get; set; } = "";
    [JsonPropertyName("episodeIndex")] public int EpisodeIndex { get; set; }
    [JsonPropertyName("collectionCount")] public int CollectionCount { get; set; }
    [JsonPropertyName("sourceType")] public string SourceType { get; set; } = "local";
    [JsonPropertyName("folder")] public string Folder { get; set; } = "";
    [JsonPropertyName("position")] public double Position { get; set; }
    [JsonPropertyName("duration")] public double Duration { get; set; }
    [JsonPropertyName("playedAt")] public long PlayedAt { get; set; }
    [JsonPropertyName("explicitlyDeleted")] public bool ExplicitlyDeleted { get; set; }
    [JsonPropertyName("status")] public string Status { get; set; } = "available"; // "available", "loading", "deleted"
    [JsonPropertyName("thumbUrl")] public string ThumbUrl { get; set; } = "";
}

public sealed class PersistedState
{
    [JsonPropertyName("rootDir")] public string? RootDir { get; set; }
    [JsonPropertyName("rootDirs")] public List<string>? RootDirs { get; set; }
    [JsonPropertyName("watched")] public Dictionary<string, bool>? Watched { get; set; }
    [JsonPropertyName("completedCollections")] public Dictionary<string, bool>? CompletedCollections { get; set; }
    [JsonPropertyName("favorites")] public Dictionary<string, bool>? Favorites { get; set; }
    [JsonPropertyName("progress")] public Dictionary<string, double>? Progress { get; set; }
    [JsonPropertyName("collectionProgress")] public Dictionary<string, CollectionProgressEntry>? CollectionProgress { get; set; }
    [JsonPropertyName("history")] public List<HistoryEntry>? History { get; set; }
    [JsonPropertyName("rcloneConfigs")] public List<RcloneConfig>? RcloneConfigs { get; set; }
    [JsonPropertyName("rcloneSources")] public List<RcloneSource>? RcloneSources { get; set; }
    [JsonPropertyName("rcloneAutoUpdate")] public bool? RcloneAutoUpdate { get; set; }
    [JsonPropertyName("rcloneUpdateProxy")] public string? RcloneUpdateProxy { get; set; }
    [JsonPropertyName("lastRcloneCheck")] public long LastRcloneCheck { get; set; }
    [JsonPropertyName("lastFfmpegCheck")] public long LastFfmpegCheck { get; set; }
    [JsonPropertyName("darkTheme")] public bool? DarkTheme { get; set; }
}
