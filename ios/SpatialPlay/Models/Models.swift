import Foundation

struct SubtitleItem: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let label: String
    let ext: String
    let url: String
}

struct SubtitleTrackInfo: Identifiable, Hashable {
    let id: Int // mpv sid
    let title: String
    let lang: String
    let isExternal: Bool
    let externalFilename: String?
    let selected: Bool

    var displayTitle: String {
        let prefix = isExternal ? "外挂" : "内封"
        if !title.isEmpty {
            return "\(prefix) · \(title)"
        }
        if !lang.isEmpty {
            return "\(prefix) · \(lang.uppercased())"
        }
        return "\(prefix)字幕 #\(id)"
    }
}

enum SubtitleBackgroundStyle: String, CaseIterable, Codable, Identifiable {
    case outline = "outline"
    case box = "box"
    case none = "none"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .outline: return "描边"
        case .box: return "黑底框"
        case .none: return "无背景"
        }
    }
}

struct SubtitleStyleSettings: Codable, Equatable {
    var scale: Double = 1.0          // 0.5 ... 2.0
    var bold: Bool = false
    var colorHex: String = "#FFFFFF"
    var backgroundStyle: SubtitleBackgroundStyle = .outline
    var position: Int = 94           // 10 ... 100 (100 = bottom)
    var overrideAssStyle: Bool = false

    static let `default` = SubtitleStyleSettings()
}

struct SubtitleCue: Identifiable, Hashable {
    let id: Int
    let start: Double
    let end: Double
    let text: String
}

struct CleanableEntry: Identifiable, Hashable {
    let id: String
    let isCollection: Bool
    let title: String
    let subtitle: String
    let totalBytes: Int64
    let isCloud: Bool
    let videoCount: Int
    let sampleVideoId: String
    let collectionId: String

    var formattedSize: String {
        let gb = Double(totalBytes) / 1_073_741_824.0
        if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        return String(format: "%.1f MB", Double(totalBytes) / 1_048_576.0)
    }
}

struct VideoItem: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let relPath: String
    let folder: String
    let sourceType: String?
    let sourceLabel: String?
    let rcloneCfgId: String?
    let rcloneRemote: String?
    let rclonePath: String?
    let ext: String
    let size: Int64
    let modTime: Int64
    var watched: Bool
    var favorite: Bool
    let needsHls: Bool
    var duration: Double
    var progress: Double?

    // Collection & TV Series metadata
    let collectionId: String?
    let collectionName: String?
    let collectionType: String?
    let seasonLabel: String?
    let seasonOrder: Int?
    let episodeIndex: Int?
    let collectionCount: Int?

    // Matched external subtitles
    let subtitles: [SubtitleItem]?

    var isCloud: Bool { sourceType == "rclone" }
    var isCollection: Bool { !(collectionId ?? "").isEmpty }
    var isSeries: Bool { collectionType == "series" }
    var safeCollectionId: String { collectionId ?? "" }
    var safeCollectionName: String { collectionName ?? "" }
    var safeSeasonLabel: String { seasonLabel ?? "" }
    var externalSubtitles: [SubtitleItem] { subtitles ?? [] }

    var formattedSize: String {
        let gb = Double(size) / 1_073_741_824.0
        if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        return String(format: "%.1f MB", Double(size) / 1_048_576.0)
    }

    var badgeText: String {
        if isCloud {
            return folder.isEmpty ? (sourceLabel ?? "网盘") : folder
        }
        return folder.isEmpty ? "本地" : folder
    }

    var collectionBadgeText: String {
        let ep = episodeIndex ?? 1
        let total = collectionCount ?? 1
        if isSeries && !safeSeasonLabel.isEmpty {
            return "\(safeCollectionName) · \(safeSeasonLabel) · \(ep)/\(total)"
        }
        return "\(safeCollectionName) · \(ep)/\(total)"
    }
}

struct RcloneConfig: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var rcloneExe: String
    var configPath: String
    var proxy: String
    var enabled: Bool
}

struct RcloneSource: Identifiable, Codable, Hashable {
    let id: String
    let configId: String
    let remote: String
    let remotePath: String
    let label: String
    var enabled: Bool
}

struct RcloneRemoteInfo: Identifiable, Codable, Hashable {
    var id: String { name }
    let name: String
    let type: String
}

struct RcloneBrowseEntry: Identifiable, Codable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let isDir: Bool
    let size: Int64?
}

struct ServerInfo: Codable {
    let name: String
    let app: String
    let version: String
    let ip: String
    let port: Int
    let totalVideos: Int
    let localVideos: Int
    let cloudVideos: Int
    let hasFfmpeg: Bool
    let hasRclone: Bool
}

struct CollectionProgressEntry: Codable, Hashable {
    let videoId: String
    let position: Double
    let updatedAt: Int64
}

struct VideosResponse: Codable {
    let rootDirs: [String]?
    let hasFfmpeg: Bool?
    let hasRclone: Bool?
    let cloudScanning: Bool?
    let rcloneConfigs: [RcloneConfig]?
    let rcloneSources: [RcloneSource]?
    let collectionProgress: [String: CollectionProgressEntry]?
    let videos: [VideoItem]?
}

struct RcloneDetectResponse: Codable {
    let hasRclone: Bool
    let defaultExe: String
    let detectedConfs: [String]?
}

struct RcloneConfigsResponse: Codable {
    let ok: Bool?
    let error: String?
    let configs: [RcloneConfig]?
    let sources: [RcloneSource]?
    let remotes: [RcloneRemoteInfo]?
    let scanning: Bool?
    let lastError: String?
    let cloudCount: Int?
}

struct RcloneRemotesResponse: Codable {
    let ok: Bool
    let error: String?
    let remotes: [RcloneRemoteInfo]?
}

struct RcloneBrowseResponse: Codable {
    let ok: Bool
    let error: String?
    let path: String?
    let entries: [RcloneBrowseEntry]?
}

struct RcloneSourcesResponse: Codable {
    let ok: Bool
    let error: String?
    let sources: [RcloneSource]?
}

struct SimpleOKResponse: Codable {
    let ok: Bool
    let error: String?
    let affectedIds: [String]?
    let deletedIds: [String]?
    let deletedCount: Int?
}

struct DirsResponse: Codable {
    let ok: Bool
    let error: String?
    let rootDirs: [String]?
}

struct DeleteWatchedResponse: Codable {
    let ok: Bool
    let deletedCount: Int?
    let deletedIds: [String]?
    let freedBytes: Int64?
    let failedFiles: [String]?
}

struct DiscoveredServer: Identifiable, Hashable {
    var id: String { baseURL }
    let name: String
    let host: String
    let port: Int
    var baseURL: String { "http://\(host):\(port)" }
}

enum VideoFilter: String, CaseIterable, Identifiable {
    case unwatched = "unwatched"
    case favorite = "favorite"
    case all = "all"
    case watched = "watched"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .unwatched: return "未看"
        case .favorite: return "收藏"
        case .all: return "全部"
        case .watched: return "已看"
        }
    }
}

enum PlayOrder: String, CaseIterable {
    case random = "random"
    case newest = "newest"
    case oldest = "oldest"

    var title: String {
        switch self {
        case .random: return "完全随机"
        case .newest: return "最新优先"
        case .oldest: return "最早优先"
        }
    }

    var next: PlayOrder {
        switch self {
        case .random: return .newest
        case .newest: return .oldest
        case .oldest: return .random
        }
    }
}

enum HandMode: String {
    case right = "right"
    case left = "left"

    var title: String { self == .right ? "右手模式" : "左手模式" }
}

enum VideoFillMode: String {
    case fit = "fit"
    case fill = "fill"

    var title: String { self == .fit ? "自适应" : "铺满裁剪" }
}

enum SheetTab: String, CaseIterable, Identifiable {
    case controls = "控制中心"
    case sources = "片源与网盘"
    case cleanup = "清理已看"
    var id: String { rawValue }
}

func formatSeconds(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}

func formatTransferSpeed(_ bytesPerSec: Int64) -> String {
    guard bytesPerSec > 0 else { return "0 KB/s" }
    let kb = Double(bytesPerSec) / 1024.0
    if kb >= 1024.0 {
        return String(format: "%.1f MB/s", kb / 1024.0)
    }
    return String(format: "%.0f KB/s", kb)
}

func formatSubDelay(_ delay: Double) -> String {
    if abs(delay) < 0.005 { return "0.00s" }
    return String(format: "%+.2fs", delay)
}
