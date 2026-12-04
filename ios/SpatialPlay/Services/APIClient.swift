import Foundation

final class APIClient {
    var baseURL: String

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    init(baseURL: String) {
        self.baseURL = APIClient.normalize(baseURL)
    }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty else { return "" }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "http://" + s
        }
        // Only auto-append :25251 for plain HTTP bare IPv4 LAN addresses without a port;
        // preserve https:// and public FRP domains/custom ports verbatim!
        if s.hasPrefix("http://"), let url = URL(string: s), url.port == nil, let host = url.host {
            let isIPv4 = host.split(separator: ".").count == 4 && host.allSatisfy { $0.isNumber || $0 == "." }
            if isIPv4 {
                s += ":25251"
            }
        }
        return s
    }

    func streamURL(for item: VideoItem, forceSmoothHLS: Bool, hlsQuality: String = "1080p") -> URL? {
        if let direct = item.directStreamURL, !direct.isEmpty {
            return URL(string: direct)
        }
        if forceSmoothHLS {
            let q = hlsQuality.isEmpty ? "1080p" : hlsQuality
            return URL(string: "\(baseURL)/api/hls/\(item.id)/index.m3u8?mode=transcode&q=\(q)")
        }
        return URL(string: "\(baseURL)/api/stream/\(item.id)")
    }

    func thumbURL(for videoId: String) -> URL? {
        guard !baseURL.isEmpty, !videoId.isEmpty else { return nil }
        return URL(string: "\(baseURL)/api/thumb/\(videoId)")
    }

    func probeServerInfo(baseURL targetURL: String, timeout: TimeInterval) async throws -> ServerInfo {
        let norm = APIClient.normalize(targetURL)
        guard let url = URL(string: norm + "/api/info") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(ServerInfo.self, from: data)
    }

    func subtitleURL(for sub: SubtitleItem) -> URL? {
        if sub.url.hasPrefix("http://") || sub.url.hasPrefix("https://") {
            return URL(string: sub.url)
        }
        return URL(string: baseURL + sub.url)
    }

    func fetchSubtitleText(url: URL, headers: [String: String] = [:]) async throws -> String {
        var req = URLRequest(url: url)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        let gbEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gbEnc)) { return gb }
        return String(decoding: data, as: UTF8.self)
    }

    func exportDirectAccounts() async throws -> DirectExportResponse {
        try await get("/api/rclone/export-direct")
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        guard let url = URL(string: baseURL + path) else {
            throw URLError(.badURL)
        }
        let (data, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func post<Body: Encodable, T: Decodable>(_ path: String, body: Body) async throws -> T {
        guard let url = URL(string: baseURL + path) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func fetchServerInfo() async throws -> ServerInfo {
        try await get("/api/info")
    }

    func fetchVideos(quick: Bool = false) async throws -> VideosResponse {
        let q = quick ? "?quick=1&t=\(Int(Date().timeIntervalSince1970))" : "?t=\(Int(Date().timeIntervalSince1970))"
        return try await get("/api/videos" + q)
    }

    func fetchHistory() async throws -> HistoryResponse {
        try await get("/api/history?t=\(Int(Date().timeIntervalSince1970))")
    }

    func recordHistory(id: String, position: Double, duration: Double) async throws {
        struct Payload: Encodable { let id: String; let position: Double; let duration: Double }
        let _: SimpleOKResponse = try await post("/api/history", body: Payload(id: id, position: position, duration: duration))
    }

    func clearHistory(key: String? = nil) async throws {
        struct Payload: Encodable { let key: String? }
        let _: SimpleOKResponse = try await post("/api/history/clear", body: Payload(key: key))
    }

    func saveProgress(id: String, position: Double, duration: Double, watchSeconds: Double, clear: Bool = false) async throws {
        struct Payload: Encodable {
            let id: String
            let position: Double
            let duration: Double
            let watchSeconds: Double
            let clear: Bool
        }
        let _: SimpleOKResponse = try await post(
            "/api/progress",
            body: Payload(id: id, position: position, duration: duration, watchSeconds: watchSeconds, clear: clear)
        )
    }

    func markWatched(id: String, watched: Bool, applyCollection: Bool = false) async throws -> SimpleOKResponse {
        struct Payload: Encodable { let id: String; let watched: Bool; let applyCollection: Bool }
        return try await post("/api/watched", body: Payload(id: id, watched: watched, applyCollection: applyCollection))
    }

    func markFavorite(id: String, favorite: Bool) async throws -> SimpleOKResponse {
        struct Payload: Encodable { let id: String; let favorite: Bool }
        return try await post("/api/favorite", body: Payload(id: id, favorite: favorite))
    }

    func deleteOne(id: String) async throws -> SimpleOKResponse {
        struct Payload: Encodable { let id: String }
        return try await post("/api/delete-one", body: Payload(id: id))
    }

    func deleteWatched() async throws -> DeleteWatchedResponse {
        struct Empty: Encodable {}
        return try await post("/api/delete-watched", body: Empty())
    }

    func rescan(includeCloud: Bool = true) async throws -> VideosResponse {
        return try await get(includeCloud ? "/api/rescan" : "/api/rescan?cloud=0")
    }

    func manageLocalDir(action: String, dir: String) async throws -> DirsResponse {
        struct Payload: Encodable { let action: String; let dir: String }
        return try await post("/api/dirs", body: Payload(action: action, dir: dir))
    }

    // MARK: - Rclone Cloud APIs

    func detectRclone() async throws -> RcloneDetectResponse {
        try await get("/api/rclone/detect")
    }

    func fetchRcloneConfigs() async throws -> RcloneConfigsResponse {
        try await get("/api/rclone/configs")
    }

    func saveRcloneConfig(
        action: String,
        id: String = "",
        name: String,
        rcloneExe: String,
        configPath: String,
        proxy: String,
        enabled: Bool = true
    ) async throws -> RcloneConfigsResponse {
        struct Payload: Encodable {
            let action: String
            let id: String
            let name: String
            let rcloneExe: String
            let configPath: String
            let proxy: String
            let enabled: Bool
        }
        return try await post(
            "/api/rclone/configs",
            body: Payload(
                action: action,
                id: id,
                name: name,
                rcloneExe: rcloneExe,
                configPath: configPath,
                proxy: proxy,
                enabled: enabled
            )
        )
    }

    func deleteRcloneConfig(id: String) async throws -> RcloneConfigsResponse {
        struct Payload: Encodable { let action: String; let id: String }
        return try await post("/api/rclone/configs", body: Payload(action: "delete", id: id))
    }

    func fetchRcloneRemotes(configId: String) async throws -> RcloneRemotesResponse {
        let q = configId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? configId
        return try await get("/api/rclone/remotes?configId=\(q)")
    }

    func browseRclone(configId: String, remote: String, path: String) async throws -> RcloneBrowseResponse {
        var comps = URLComponents(string: baseURL + "/api/rclone/browse")!
        comps.queryItems = [
            URLQueryItem(name: "configId", value: configId),
            URLQueryItem(name: "remote", value: remote),
            URLQueryItem(name: "path", value: path)
        ]
        guard let url = comps.url else { throw URLError(.badURL) }
        let (data, _) = try await session.data(from: url)
        return try JSONDecoder().decode(RcloneBrowseResponse.self, from: data)
    }

    func addRcloneSource(configId: String, remote: String, remotePath: String, label: String) async throws -> RcloneSourcesResponse {
        struct Payload: Encodable {
            let action: String
            let configId: String
            let remote: String
            let remotePath: String
            let label: String
        }
        return try await post(
            "/api/rclone/sources",
            body: Payload(action: "add", configId: configId, remote: remote, remotePath: remotePath, label: label)
        )
    }

    func removeRcloneSource(id: String) async throws -> RcloneSourcesResponse {
        struct Payload: Encodable { let action: String; let id: String }
        return try await post("/api/rclone/sources", body: Payload(action: "remove", id: id))
    }

    func rescanRclone() async throws {
        struct Empty: Encodable {}
        guard let url = URL(string: baseURL + "/api/rclone/rescan") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONEncoder().encode(Empty())
        _ = try await session.data(for: req)
    }

    func prefetchCloudVideo(id: String) {
        guard let url = URL(string: "\(baseURL)/api/prefetch/\(id)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        Task.detached(priority: .utility) { [session] in
            _ = try? await session.data(for: req)
        }
    }
}
