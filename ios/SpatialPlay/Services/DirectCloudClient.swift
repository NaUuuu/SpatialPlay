import Foundation

enum DirectCloudError: LocalizedError {
    case invalidConfig(String)
    case authFailed(String)
    case networkError(String)
    case parseError(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let m): return m
        case .authFailed(let m): return m
        case .networkError(let m): return m
        case .parseError(let m): return m
        }
    }
}

private struct GoogleTokenResponse: Decodable {
    let access_token: String?
    let expires_in: Int?
    let error: String?
    let error_description: String?
}

private struct GoogleFileListResponse: Decodable {
    let nextPageToken: String?
    let files: [GoogleFileDTO]?
}

private struct GoogleFileDTO: Decodable {
    let id: String
    let name: String
    let mimeType: String?
    let size: String?
    let modifiedTime: String?
}

private struct DirectCloudFolderCache: Codable {
    let folderId: String
    let updatedAt: Int64
    let videos: [VideoItem]
}

/// Off-main-thread Direct Cloud Engine supporting Google Drive API v3 and standard WebDAV (123网盘 / OpenList).
/// Remains 100% dormant when the app is operating on LAN.
actor DirectCloudClient {
    static let shared = DirectCloudClient()

    private static let supportedVideoExts: Set<String> = [
        ".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".flv", ".wmv", ".ts", ".m2ts", ".mts", ".3gp", ".rmvb", ".mpg", ".mpeg"
    ]
    private static let supportedSubtitleExts: Set<String> = [
        ".ass", ".ssa", ".srt", ".vtt", ".sub", ".sup", ".lrc", ".smi"
    ]
    private static let folderMime = "application/vnd.google-apps.folder"
    private static let maxFoldersPerScan = 400
    private static let maxDepthPerScan = 8

    private let session: URLSession
    private var tokenCache: [String: (token: String, expiresAt: Date)] = [:]
    private var diskCache: [String: DirectCloudFolderCache]?

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Auth & Headers

    func validGoogleAccessToken(for account: DirectCloudAccount) async throws -> String {
        guard account.kind == .googleDrive else {
            throw DirectCloudError.invalidConfig("非 Google Drive 账号")
        }
        if let cached = tokenCache[account.id], cached.expiresAt > Date().addingTimeInterval(300) {
            return cached.token
        }
        let refresh = account.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refresh.isEmpty else {
            throw DirectCloudError.authFailed("缺少 Google Drive refresh_token")
        }
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else {
            throw DirectCloudError.invalidConfig("OAuth URL 无效")
        }

        var params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refresh)
        ]
        let cid = account.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = account.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cid.isEmpty { params.append(("client_id", cid)) }
        if !csec.isEmpty { params.append(("client_secret", csec)) }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = params
            .map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(GoogleTokenResponse.self, from: data)

        guard status == 200, let access = decoded?.access_token, !access.isEmpty else {
            let reason = decoded?.error_description ?? decoded?.error ?? "HTTP \(status)"
            throw DirectCloudError.authFailed("Google 授权刷新失败：\(reason)")
        }

        let expiresIn = TimeInterval(max(600, decoded?.expires_in ?? 3600))
        tokenCache[account.id] = (access, Date().addingTimeInterval(expiresIn))
        return access
    }

    func authHeaders(for account: DirectCloudAccount) async throws -> [String: String] {
        switch account.kind {
        case .googleDrive:
            let token = try await validGoogleAccessToken(for: account)
            return ["Authorization": "Bearer \(token)"]
        case .webdav:
            let u = account.username
            let p = account.password
            if u.isEmpty && p.isEmpty { return [:] }
            let raw = "\(u):\(p)"
            let b64 = Data(raw.utf8).base64EncodedString()
            return ["Authorization": "Basic \(b64)"]
        }
    }

    func mpvHeaderFields(for account: DirectCloudAccount) async throws -> [String] {
        let headers = try await authHeaders(for: account)
        return headers.map { "\($0.key): \($0.value)" }
    }

    func clearMemoryCache() {
        diskCache = nil
    }

    // MARK: - Connection Test

    func testAccount(_ account: DirectCloudAccount) async -> (ok: Bool, message: String) {
        do {
            switch account.kind {
            case .googleDrive:
                let _ = try await validGoogleAccessToken(for: account)
                let rootId = account.rootFolderId.isEmpty ? "root" : account.rootFolderId
                let dirs = try await browseGoogleDriveFolders(account: account, parentId: rootId)
                return (true, "连接成功（发现 \(dirs.count) 个根目录文件夹）")
            case .webdav:
                let dirs = try await browseWebDAVFolders(account: account, path: "")
                return (true, "连接成功（发现 \(dirs.count) 个根目录文件夹）")
            }
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - On-Demand Folder Browsing

    func browseFolders(account: DirectCloudAccount, parentIdOrPath: String) async throws -> [DirectCloudBrowseItem] {
        switch account.kind {
        case .googleDrive:
            return try await browseGoogleDriveFolders(account: account, parentId: parentIdOrPath)
        case .webdav:
            return try await browseWebDAVFolders(account: account, path: parentIdOrPath)
        }
    }

    func browseGoogleDriveFolders(account: DirectCloudAccount, parentId: String) async throws -> [DirectCloudBrowseItem] {
        let token = try await validGoogleAccessToken(for: account)
        let targetParent: String
        if !parentId.isEmpty {
            targetParent = parentId
        } else if !account.rootFolderId.isEmpty {
            targetParent = account.rootFolderId
        } else if !account.teamDrive.isEmpty {
            targetParent = account.teamDrive
        } else {
            targetParent = "root"
        }

        let escaped = targetParent.replacingOccurrences(of: "'", with: "\\'")
        let query = "'\(escaped)' in parents and mimeType = '\(Self.folderMime)' and trashed = false"

        var items: [DirectCloudBrowseItem] = []
        var pageToken: String? = nil
        var pages = 0

        repeat {
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var qItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name)"),
                URLQueryItem(name: "orderBy", value: "name"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true")
            ]
            if !account.teamDrive.isEmpty {
                qItems.append(URLQueryItem(name: "corpora", value: "drive"))
                qItems.append(URLQueryItem(name: "driveId", value: account.teamDrive))
            }
            if let pt = pageToken, !pt.isEmpty {
                qItems.append(URLQueryItem(name: "pageToken", value: pt))
            }
            comps.queryItems = qItems

            var req = URLRequest(url: comps.url!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                tokenCache.removeValue(forKey: account.id)
                throw DirectCloudError.authFailed("Google 访问令牌已失效，请重试")
            }
            guard (200...299).contains(code) else {
                throw DirectCloudError.networkError("Google Drive 目录加载失败（HTTP \(code)）")
            }

            let decoded = try JSONDecoder().decode(GoogleFileListResponse.self, from: data)
            for f in decoded.files ?? [] {
                items.append(DirectCloudBrowseItem(id: f.id, name: f.name, isDir: true, size: 0))
            }
            pageToken = decoded.nextPageToken
            pages += 1
        } while pageToken != nil && pages < 5

        return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Folder-Scoped Scanning (Performance-Safe)

    func scanFolder(
        account: DirectCloudAccount,
        folder: DirectCloudFolder,
        maxVideos: Int = 2000,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> [VideoItem] {
        let items: [VideoItem]
        switch account.kind {
        case .googleDrive:
            items = try await scanGoogleDriveFolder(account: account, folder: folder, maxVideos: maxVideos, onProgress: onProgress)
        case .webdav:
            items = try await scanWebDAVFolder(account: account, folder: folder, maxVideos: maxVideos, onProgress: onProgress)
        }
        saveCachedVideos(folderId: folder.id, videos: items)
        return items
    }

    private func scanGoogleDriveFolder(
        account: DirectCloudAccount,
        folder: DirectCloudFolder,
        maxVideos: Int,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> [VideoItem] {
        let startId: String
        if !folder.folderIdOrPath.isEmpty {
            startId = folder.folderIdOrPath
        } else if !account.rootFolderId.isEmpty {
            startId = account.rootFolderId
        } else if !account.teamDrive.isEmpty {
            startId = account.teamDrive
        } else {
            startId = "root"
        }

        let isoFmt = ISO8601DateFormatter()
        isoFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFmtPlain = ISO8601DateFormatter()

        var queue: [(id: String, relDir: String, depth: Int)] = [(startId, "", 0)]
        var visitedDirs = Set<String>([startId])
        var scannedDirs = 0
        var collected: [VideoItem] = []

        while !queue.isEmpty && collected.count < maxVideos && scannedDirs < Self.maxFoldersPerScan {
            let current = queue.removeFirst()
            scannedDirs += 1
            let token = try await validGoogleAccessToken(for: account)

            let escaped = current.id.replacingOccurrences(of: "'", with: "\\'")
            let query = "'\(escaped)' in parents and trashed = false"

            var dirFiles: [GoogleFileDTO] = []
            var pageToken: String? = nil
            var pages = 0

            repeat {
                var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
                var qItems = [
                    URLQueryItem(name: "q", value: query),
                    URLQueryItem(name: "pageSize", value: "1000"),
                    URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime)"),
                    URLQueryItem(name: "supportsAllDrives", value: "true"),
                    URLQueryItem(name: "includeItemsFromAllDrives", value: "true")
                ]
                if !account.teamDrive.isEmpty {
                    qItems.append(URLQueryItem(name: "corpora", value: "drive"))
                    qItems.append(URLQueryItem(name: "driveId", value: account.teamDrive))
                }
                if let pt = pageToken, !pt.isEmpty {
                    qItems.append(URLQueryItem(name: "pageToken", value: pt))
                }
                comps.queryItems = qItems

                var req = URLRequest(url: comps.url!)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 {
                    tokenCache.removeValue(forKey: account.id)
                    throw DirectCloudError.authFailed("Google 授权已过期，请检查凭证")
                }
                guard (200...299).contains(code) else {
                    throw DirectCloudError.networkError("扫描 Google Drive 失败（HTTP \(code)）")
                }

                let decoded = try JSONDecoder().decode(GoogleFileListResponse.self, from: data)
                dirFiles.append(contentsOf: decoded.files ?? [])
                pageToken = decoded.nextPageToken
                pages += 1
            } while pageToken != nil && pages < 5 && collected.count < maxVideos

            var videoEntries: [GoogleFileDTO] = []
            var subEntries: [GoogleFileDTO] = []

            for f in dirFiles {
                if f.mimeType == Self.folderMime {
                    if current.depth < Self.maxDepthPerScan && !visitedDirs.contains(f.id) {
                        visitedDirs.insert(f.id)
                        let childRel = current.relDir.isEmpty ? f.name : "\(current.relDir)/\(f.name)"
                        queue.append((f.id, childRel, current.depth + 1))
                    }
                    continue
                }
                let ext = Self.fileExtension(f.name)
                if Self.supportedVideoExts.contains(ext) {
                    videoEntries.append(f)
                } else if Self.supportedSubtitleExts.contains(ext) {
                    subEntries.append(f)
                }
            }

            let scopeKey = "gd_\(account.id)_\(folder.id)"
            for v in videoEntries {
                if collected.count >= maxVideos { break }
                let relPath = current.relDir.isEmpty ? v.name : "\(current.relDir)/\(v.name)"
                let ext = Self.fileExtension(v.name)
                let sizeVal = Int64(v.size ?? "0") ?? 0
                let modTs: Int64
                if let m = v.modifiedTime {
                    if let d = isoFmt.date(from: m) ?? isoFmtPlain.date(from: m) {
                        modTs = Int64(d.timeIntervalSince1970)
                    } else {
                        modTs = 0
                    }
                } else {
                    modTs = 0
                }

                let matchedSubs: [SubtitleItem] = subEntries
                    .filter { Self.isSubtitleMatch(videoFileName: v.name, subtitleFileName: $0.name) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    .map { s in
                        let sExt = Self.fileExtension(s.name)
                        return SubtitleItem(
                            id: "dc_gd_sub_\(s.id)",
                            name: s.name,
                            label: Self.buildSubtitleLabel(videoFileName: v.name, subtitleFileName: s.name),
                            ext: sExt,
                            url: "https://www.googleapis.com/drive/v3/files/\(s.id)?alt=media"
                        )
                    }

                let colMeta = Self.assignCollectionMetadata(rootScopeKey: scopeKey, relPath: relPath)
                let folderBadge = current.relDir.isEmpty ? folder.name : "\(folder.name)/\(current.relDir)"
                let item = VideoItem(
                    id: "dc_gd_\(v.id)",
                    name: v.name,
                    relPath: relPath,
                    folder: folderBadge,
                    sourceType: "directCloud",
                    sourceLabel: account.name,
                    rcloneCfgId: nil,
                    rcloneRemote: nil,
                    rclonePath: nil,
                    ext: ext,
                    size: sizeVal,
                    modTime: modTs,
                    watched: false,
                    favorite: false,
                    needsHls: false,
                    duration: 0,
                    progress: nil,
                    collectionId: colMeta.collectionId.isEmpty ? nil : colMeta.collectionId,
                    collectionName: colMeta.collectionName.isEmpty ? nil : colMeta.collectionName,
                    collectionType: colMeta.collectionType.isEmpty ? nil : colMeta.collectionType,
                    seasonLabel: colMeta.seasonLabel.isEmpty ? nil : colMeta.seasonLabel,
                    seasonOrder: colMeta.seasonOrder > 0 ? colMeta.seasonOrder : nil,
                    episodeIndex: nil,
                    collectionCount: nil,
                    collectionWatched: nil,
                    subtitles: matchedSubs.isEmpty ? nil : matchedSubs,
                    directStreamURL: "https://www.googleapis.com/drive/v3/files/\(v.id)?alt=media",
                    directAccountId: account.id,
                    directFileId: v.id
                )
                collected.append(item)
            }

            if scannedDirs == 1 || scannedDirs % 4 == 0 {
                onProgress("正在扫描 \(folder.name)：已发现 \(collected.count) 个视频（\(scannedDirs) 个目录）")
            }
        }

        return Self.computeCollectionOrdering(collected)
    }

    // MARK: - WebDAV (123网盘 / OpenList)

    func browseWebDAVFolders(account: DirectCloudAccount, path: String) async throws -> [DirectCloudBrowseItem] {
        let entries = try await propfindWebDAV(account: account, relativePath: path)
        return entries
            .filter { $0.isDir }
            .map { DirectCloudBrowseItem(id: $0.relativePath, name: $0.name, isDir: true, size: 0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func scanWebDAVFolder(
        account: DirectCloudAccount,
        folder: DirectCloudFolder,
        maxVideos: Int,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> [VideoItem] {
        let rootRel = folder.folderIdOrPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var queue: [(webdavPath: String, relDir: String, depth: Int)] = [(rootRel, "", 0)]
        var visited = Set<String>([rootRel.lowercased()])
        var scannedDirs = 0
        var collected: [VideoItem] = []

        while !queue.isEmpty && collected.count < maxVideos && scannedDirs < Self.maxFoldersPerScan {
            // Bounded concurrency: at most 2 parallel PROPFIND calls to protect 123/OpenList rate limits & iPhone RAM
            var batch: [(webdavPath: String, relDir: String, depth: Int)] = []
            while batch.count < 2 && !queue.isEmpty && (scannedDirs + batch.count) < Self.maxFoldersPerScan {
                batch.append(queue.removeFirst())
            }
            scannedDirs += batch.count

            let batchResults: [((webdavPath: String, relDir: String, depth: Int), [WebDAVEntry])] = try await withThrowingTaskGroup(
                of: ((webdavPath: String, relDir: String, depth: Int), [WebDAVEntry]).self
            ) { group in
                for item in batch {
                    group.addTask {
                        let entries = try await self.propfindWebDAV(account: account, relativePath: item.webdavPath)
                        return (item, entries)
                    }
                }
                var out: [((webdavPath: String, relDir: String, depth: Int), [WebDAVEntry])] = []
                for try await res in group {
                    out.append(res)
                }
                return out
            }

            let scopeKey = "wd_\(account.id)_\(folder.id)"
            for (dirInfo, entries) in batchResults {
                var videoEntries: [WebDAVEntry] = []
                var subEntries: [WebDAVEntry] = []

                for e in entries {
                    if e.isDir {
                        let key = e.relativePath.lowercased()
                        if dirInfo.depth < Self.maxDepthPerScan && !visited.contains(key) {
                            visited.insert(key)
                            let childRel = dirInfo.relDir.isEmpty ? e.name : "\(dirInfo.relDir)/\(e.name)"
                            queue.append((e.relativePath, childRel, dirInfo.depth + 1))
                        }
                        continue
                    }
                    let ext = Self.fileExtension(e.name)
                    if Self.supportedVideoExts.contains(ext) {
                        videoEntries.append(e)
                    } else if Self.supportedSubtitleExts.contains(ext) {
                        subEntries.append(e)
                    }
                }

                for v in videoEntries {
                    if collected.count >= maxVideos { break }
                    let relPath = dirInfo.relDir.isEmpty ? v.name : "\(dirInfo.relDir)/\(v.name)"
                    let ext = Self.fileExtension(v.name)

                    let matchedSubs: [SubtitleItem] = subEntries
                        .filter { Self.isSubtitleMatch(videoFileName: v.name, subtitleFileName: $0.name) }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                        .map { s in
                            SubtitleItem(
                                id: "dc_wd_sub_\(Self.stableHash(account.id + "|" + s.fullURL))",
                                name: s.name,
                                label: Self.buildSubtitleLabel(videoFileName: v.name, subtitleFileName: s.name),
                                ext: Self.fileExtension(s.name),
                                url: s.fullURL
                            )
                        }

                    let colMeta = Self.assignCollectionMetadata(rootScopeKey: scopeKey, relPath: relPath)
                    let folderBadge = dirInfo.relDir.isEmpty ? folder.name : "\(folder.name)/\(dirInfo.relDir)"
                    let item = VideoItem(
                        id: "dc_wd_\(Self.stableHash(account.id + "|" + v.fullURL))",
                        name: v.name,
                        relPath: relPath,
                        folder: folderBadge,
                        sourceType: "directCloud",
                        sourceLabel: account.name,
                        rcloneCfgId: nil,
                        rcloneRemote: nil,
                        rclonePath: nil,
                        ext: ext,
                        size: v.size,
                        modTime: v.modTime,
                        watched: false,
                        favorite: false,
                        needsHls: false,
                        duration: 0,
                        progress: nil,
                        collectionId: colMeta.collectionId.isEmpty ? nil : colMeta.collectionId,
                        collectionName: colMeta.collectionName.isEmpty ? nil : colMeta.collectionName,
                        collectionType: colMeta.collectionType.isEmpty ? nil : colMeta.collectionType,
                        seasonLabel: colMeta.seasonLabel.isEmpty ? nil : colMeta.seasonLabel,
                        seasonOrder: colMeta.seasonOrder > 0 ? colMeta.seasonOrder : nil,
                        episodeIndex: nil,
                        collectionCount: nil,
                        collectionWatched: nil,
                        subtitles: matchedSubs.isEmpty ? nil : matchedSubs,
                        directStreamURL: v.fullURL,
                        directAccountId: account.id,
                        directFileId: v.fullURL
                    )
                    collected.append(item)
                }
            }

            if scannedDirs <= 2 || scannedDirs % 4 == 0 {
                onProgress("正在扫描 \(folder.name)：已发现 \(collected.count) 个视频（\(scannedDirs) 个目录）")
            }
        }

        return Self.computeCollectionOrdering(collected)
    }

    private struct WebDAVEntry {
        let name: String
        let relativePath: String
        let fullURL: String
        let isDir: Bool
        let size: Int64
        let modTime: Int64
    }

    private func propfindWebDAV(account: DirectCloudAccount, relativePath: String) async throws -> [WebDAVEntry] {
        guard let baseURL = Self.normalizedWebDAVBaseURL(account.webdavURL) else {
            throw DirectCloudError.invalidConfig("WebDAV 地址格式无效")
        }
        let targetURL = Self.webDAVURL(base: baseURL, relativePath: relativePath, isDir: true)
        var req = URLRequest(url: targetURL)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let headers = try await authHeaders(for: account)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:resourcetype/>
            <D:getcontentlength/>
            <D:getlastmodified/>
          </D:prop>
        </D:propfind>
        """
        req.httpBody = body.data(using: .utf8)

        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 {
            throw DirectCloudError.authFailed("WebDAV 认证失败（HTTP \(code)），请检查账号密码")
        }
        guard (200...299).contains(code) else {
            throw DirectCloudError.networkError("WebDAV 目录访问失败（HTTP \(code)）")
        }

        let rawItems = WebDAVPropfindParser.parse(data: data)
        let basePathDecoded = Self.decodedPath(baseURL.path)
        let currentDirDecoded = Self.decodedPath(targetURL.path)

        var results: [WebDAVEntry] = []
        for raw in rawItems {
            guard !raw.href.isEmpty else { continue }
            let itemURL: URL
            let safeHref = raw.href.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? raw.href
            if let abs = URL(string: raw.href), abs.scheme != nil {
                itemURL = abs
            } else if let rel = URL(string: raw.href, relativeTo: targetURL)?.absoluteURL {
                itemURL = rel
            } else if let relEnc = URL(string: safeHref, relativeTo: targetURL)?.absoluteURL {
                itemURL = relEnc
            } else {
                continue
            }

            let itemPathDecoded = Self.decodedPath(itemURL.path)
            if itemPathDecoded == currentDirDecoded {
                continue // Skip the queried folder itself
            }

            // Compute relative path under baseURL
            let relPath: String
            if !basePathDecoded.isEmpty && itemPathDecoded.hasPrefix(basePathDecoded + "/") {
                relPath = String(itemPathDecoded.dropFirst(basePathDecoded.count + 1))
            } else if itemPathDecoded == basePathDecoded {
                continue
            } else {
                relPath = itemPathDecoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            if relPath.isEmpty { continue }

            let fallbackName = relPath.split(separator: "/").last.map(String.init) ?? relPath
            let name = raw.displayName.isEmpty ? fallbackName : raw.displayName

            results.append(WebDAVEntry(
                name: name,
                relativePath: relPath,
                fullURL: itemURL.absoluteString,
                isDir: raw.isDir,
                size: raw.size,
                modTime: raw.modTime
            ))
        }
        return results
    }

    // MARK: - Safe Cloud Delete

    func deleteVideo(account: DirectCloudAccount, video: VideoItem) async throws {
        guard let fileId = video.directFileId, !fileId.isEmpty else {
            throw DirectCloudError.invalidConfig("缺少网盘文件标识")
        }
        switch account.kind {
        case .googleDrive:
            let token = try await validGoogleAccessToken(for: account)
            guard let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(fileId)?supportsAllDrives=true") else {
                throw DirectCloudError.invalidConfig("文件 ID 无效")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "PATCH"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = #"{"trashed":true}"#.data(using: .utf8)
            let (_, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                throw DirectCloudError.networkError("移入 Google Drive 回收站失败（HTTP \(code)）")
            }
        case .webdav:
            guard let url = URL(string: fileId) else {
                throw DirectCloudError.invalidConfig("WebDAV 文件 URL 无效")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            let headers = try await authHeaders(for: account)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let (_, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) || code == 404 else {
                throw DirectCloudError.networkError("WebDAV 删除失败（HTTP \(code)）")
            }
        }
    }

    // MARK: - Local Disk Cache (0ms Instant Reopen)

    private static var cacheFileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("direct_cloud_cache.json")
    }

    private func ensureDiskCacheLoaded() -> [String: DirectCloudFolderCache] {
        if let loaded = diskCache { return loaded }
        if let data = try? Data(contentsOf: Self.cacheFileURL),
           let decoded = try? JSONDecoder().decode([String: DirectCloudFolderCache].self, from: data) {
            diskCache = decoded
            return decoded
        }
        diskCache = [:]
        return [:]
    }

    func loadCachedVideos(for folderIds: [String]) -> (videos: [VideoItem], missingFolderIds: [String]) {
        let map = ensureDiskCacheLoaded()
        var out: [VideoItem] = []
        var missing: [String] = []
        for fid in folderIds {
            if let entry = map[fid] {
                out.append(contentsOf: entry.videos)
            } else {
                missing.append(fid)
            }
        }
        return (out, missing)
    }

    func saveCachedVideos(folderId: String, videos: [VideoItem]) {
        var map = ensureDiskCacheLoaded()
        map[folderId] = DirectCloudFolderCache(
            folderId: folderId,
            updatedAt: Int64(Date().timeIntervalSince1970),
            videos: videos
        )
        diskCache = map
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: Self.cacheFileURL, options: .atomic)
        }
    }

    func removeCachedVideo(id videoId: String) {
        var map = ensureDiskCacheLoaded()
        var changed = false
        for (fid, entry) in map {
            let filtered = entry.videos.filter { $0.id != videoId }
            if filtered.count != entry.videos.count {
                map[fid] = DirectCloudFolderCache(folderId: fid, updatedAt: entry.updatedAt, videos: filtered)
                changed = true
            }
        }
        if changed {
            diskCache = map
            if let data = try? JSONEncoder().encode(map) {
                try? data.write(to: Self.cacheFileURL, options: .atomic)
            }
        }
    }

    func clearDiskCache(for folderId: String? = nil) {
        if let fid = folderId {
            var map = ensureDiskCacheLoaded()
            map.removeValue(forKey: fid)
            diskCache = map
            if let data = try? JSONEncoder().encode(map) {
                try? data.write(to: Self.cacheFileURL, options: .atomic)
            }
        } else {
            diskCache = [:]
            try? FileManager.default.removeItem(at: Self.cacheFileURL)
        }
    }

    // MARK: - rclone.conf Snippet Parser (Manual Paste Fallback)

    nonisolated static func parseRcloneConfSnippet(_ text: String) -> [DirectCloudAccount] {
        var sections: [(String, [String: String])] = []
        var currentName = ""
        var currentKv: [String: String] = [:]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                if !currentName.isEmpty {
                    sections.append((currentName, currentKv))
                }
                currentName = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                currentKv = [:]
                continue
            }
            if let eq = line.firstIndex(of: "=") {
                let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                currentKv[k] = v
            }
        }
        if !currentName.isEmpty {
            sections.append((currentName, currentKv))
        }

        var result: [DirectCloudAccount] = []
        for (name, kv) in sections {
            let type = (kv["type"] ?? "").lowercased()
            if type == "drive" {
                var refreshToken = ""
                if let tokenStr = kv["token"],
                   let data = tokenStr.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let rt = json["refresh_token"] as? String {
                    refreshToken = rt
                }
                guard !refreshToken.isEmpty else { continue }
                result.append(DirectCloudAccount(
                    name: name,
                    kind: .googleDrive,
                    clientId: kv["client_id"] ?? "",
                    clientSecret: kv["client_secret"] ?? "",
                    refreshToken: refreshToken,
                    rootFolderId: kv["root_folder_id"] ?? "",
                    teamDrive: kv["team_drive"] ?? ""
                ))
            } else if type == "webdav" {
                let url = kv["url"] ?? ""
                guard !url.isEmpty else { continue }
                result.append(DirectCloudAccount(
                    name: name,
                    kind: .webdav,
                    webdavURL: url,
                    username: kv["user"] ?? "",
                    password: kv["pass"] ?? ""
                ))
            }
        }
        return result
    }

    // MARK: - Collection & Subtitle Matching Helpers (Server Parity)

    private struct CollectionMeta {
        let collectionId: String
        let collectionName: String
        let collectionType: String
        let seasonLabel: String
        let seasonOrder: Int
    }

    private static let chineseNumeralSeason: [Character: Int] = [
        "零": 0, "〇": 0, "一": 1, "二": 2, "三": 3, "四": 4,
        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10
    ]

    private static func parseSeasonFolder(_ dirName: String) -> (isSeason: Bool, order: Int, label: String) {
        let trimmed = dirName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (false, 0, "") }

        let normalized = trimmed.replacingOccurrences(of: #"[_\-\.]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let lower = normalized.lowercased()

        let spPattern = #"^(?:specials?|sp\d*|sps|ova\d*|oad\d*|extras?|bonus|特别篇|番外篇?|特典|第\s*0+\s*季|season\s*0+|s0+)$"#
        if lower.range(of: spPattern, options: .regularExpression) != nil {
            return (true, 9999, trimmed)
        }

        if let regex = try? NSRegularExpression(pattern: #"^(?:season|s|series|第)\s*0*(\d{1,3})\s*(?:季)?$"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
           let numRange = Range(match.range(at: 1), in: normalized),
           let num = Int(normalized[numRange]) {
            return (true, num == 0 ? 9999 : num, trimmed)
        }

        let chars = Array(normalized)
        if chars.count == 3 && chars[0] == "第" && chars[2] == "季", let cn = chineseNumeralSeason[chars[1]] {
            return (true, cn == 0 ? 9999 : cn, trimmed)
        }
        return (false, 0, "")
    }

    private static func assignCollectionMetadata(rootScopeKey: String, relPath: String) -> CollectionMeta {
        let parts = relPath.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        if parts.count <= 1 {
            return CollectionMeta(collectionId: "", collectionName: "", collectionType: "", seasonLabel: "", seasonOrder: 0)
        }
        let dirParts = Array(parts.dropLast())
        let nearest = dirParts.last ?? ""
        let season = parseSeasonFolder(nearest)
        if season.isSeason && dirParts.count >= 2 {
            let seriesRel = dirParts.dropLast().joined(separator: "/")
            let seriesName = dirParts[dirParts.count - 2]
            return CollectionMeta(
                collectionId: "dc_col_\(stableHash("\(rootScopeKey)/\(seriesRel)"))",
                collectionName: seriesName,
                collectionType: "series",
                seasonLabel: season.label,
                seasonOrder: season.order
            )
        } else {
            let colRel = dirParts.joined(separator: "/")
            return CollectionMeta(
                collectionId: "dc_col_\(stableHash("\(rootScopeKey)/\(colRel)"))",
                collectionName: nearest,
                collectionType: "folder",
                seasonLabel: "",
                seasonOrder: 0
            )
        }
    }

    private static func computeCollectionOrdering(_ videos: [VideoItem]) -> [VideoItem] {
        var result = videos
        var groups: [String: [Int]] = [:]
        for idx in result.indices {
            let cid = result[idx].safeCollectionId
            if !cid.isEmpty {
                groups[cid, default: []].append(idx)
            }
        }
        for (_, indices) in groups {
            let sortedIndices = indices.sorted { a, b in
                let va = result[a]
                let vb = result[b]
                let oa = va.seasonOrder ?? 0
                let ob = vb.seasonOrder ?? 0
                if oa != ob { return oa < ob }
                let sa = va.safeSeasonLabel
                let sb = vb.safeSeasonLabel
                if sa != sb { return sa.localizedStandardCompare(sb) == .orderedAscending }
                return va.name.localizedStandardCompare(vb.name) == .orderedAscending
            }
            let total = sortedIndices.count
            for (pos, idx) in sortedIndices.enumerated() {
                let v = result[idx]
                result[idx] = VideoItem(
                    id: v.id,
                    name: v.name,
                    relPath: v.relPath,
                    folder: v.folder,
                    sourceType: v.sourceType,
                    sourceLabel: v.sourceLabel,
                    rcloneCfgId: v.rcloneCfgId,
                    rcloneRemote: v.rcloneRemote,
                    rclonePath: v.rclonePath,
                    ext: v.ext,
                    size: v.size,
                    modTime: v.modTime,
                    watched: v.watched,
                    favorite: v.favorite,
                    needsHls: v.needsHls,
                    duration: v.duration,
                    progress: v.progress,
                    collectionId: v.collectionId,
                    collectionName: v.collectionName,
                    collectionType: v.collectionType,
                    seasonLabel: v.seasonLabel,
                    seasonOrder: v.seasonOrder,
                    episodeIndex: pos + 1,
                    collectionCount: total,
                    collectionWatched: v.collectionWatched,
                    subtitles: v.subtitles,
                    directStreamURL: v.directStreamURL,
                    directAccountId: v.directAccountId,
                    directFileId: v.directFileId
                )
            }
        }
        return result
    }

    private static func fileExtension(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty ? "" : ".\(ext)"
    }

    private static func fileStem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSubtitleMatch(videoFileName: String, subtitleFileName: String) -> Bool {
        let vStem = fileStem(videoFileName)
        let sStem = fileStem(subtitleFileName)
        if vStem.isEmpty || sStem.isEmpty { return false }
        if sStem.caseInsensitiveCompare(vStem) == .orderedSame { return true }
        return sStem.range(of: vStem, options: .caseInsensitive) != nil
    }

    private static func buildSubtitleLabel(videoFileName: String, subtitleFileName: String) -> String {
        let vStem = fileStem(videoFileName)
        let sStem = fileStem(subtitleFileName)
        let ext = (subtitleFileName as NSString).pathExtension.uppercased()
        var suffix = ""
        if let range = sStem.range(of: vStem, options: .caseInsensitive) {
            let trimSet = CharacterSet(charactersIn: "._- []")
            let before = String(sStem[..<range.lowerBound]).trimmingCharacters(in: trimSet)
            let after = String(sStem[range.upperBound...]).trimmingCharacters(in: trimSet)
            suffix = after.isEmpty ? before : after
        }
        let low = suffix.lowercased()
        let friendly: String
        if low.isEmpty {
            friendly = ""
        } else if low.contains("sc") || low.contains("chs") || low.contains("zh-hans") || low.contains("gb") || low.contains("简") {
            friendly = (low.contains("jp") || low.contains("ja") || low.contains("日")) ? "简日双语" : "简体中文"
        } else if low.contains("tc") || low.contains("cht") || low.contains("zh-hant") || low.contains("big5") || low.contains("繁") {
            friendly = (low.contains("jp") || low.contains("ja") || low.contains("日")) ? "繁日双语" : "繁体中文"
        } else if low.contains("zh") || low.contains("chi") || low.contains("cn") {
            friendly = "中文"
        } else if low.contains("jp") || low.contains("ja") || low.contains("jpn") {
            friendly = "日语"
        } else if low.contains("en") || low.contains("eng") {
            friendly = "英语"
        } else {
            friendly = suffix.count > 14 ? String(suffix.prefix(14)) : suffix
        }
        return friendly.isEmpty ? "外挂 (\(ext))" : "\(friendly) (\(ext))"
    }

    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?:")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func normalizedWebDAVBaseURL(_ raw: String) -> URL? {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.isEmpty { return nil }
        if !str.lowercased().hasPrefix("http://") && !str.lowercased().hasPrefix("https://") {
            str = "https://" + str
        }
        if !str.hasSuffix("/") { str += "/" }
        return URL(string: str)
    }

    private static func webDAVURL(base: URL, relativePath: String, isDir: Bool) -> URL {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty { return base }
        var url = base
        for seg in trimmed.split(separator: "/").map(String.init) {
            url.appendPathComponent(seg, isDirectory: false)
        }
        if isDir && !url.absoluteString.hasSuffix("/") {
            if let withSlash = URL(string: url.absoluteString + "/") {
                return withSlash
            }
        }
        return url
    }

    private static func decodedPath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        return decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func stableHash(_ input: String) -> String {
        // Deterministic FNV-1a 64-bit hash (stable across launches unlike Swift Hasher)
        var hash: UInt64 = 14695981039346656037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

// MARK: - WebDAV PROPFIND XML Parser

private struct WebDAVRawItem {
    var href: String = ""
    var displayName: String = ""
    var isDir: Bool = false
    var size: Int64 = 0
    var modTime: Int64 = 0
}

private final class WebDAVPropfindParser: NSObject, XMLParserDelegate {
    private var items: [WebDAVRawItem] = []
    private var current: WebDAVRawItem?
    private var textBuffer = ""
    private var insideResourceType = false

    private static let rfc1123Fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    static func parse(data: Data) -> [WebDAVRawItem] {
        let delegate = WebDAVPropfindParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    private func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        textBuffer = ""
        if name == "response" {
            current = WebDAVRawItem()
        } else if name == "resourcetype" {
            insideResourceType = true
        } else if name == "collection" && insideResourceType {
            current?.isDir = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        switch name {
        case "href":
            if current?.href.isEmpty == true { current?.href = trimmed }
        case "displayname":
            if !trimmed.isEmpty { current?.displayName = trimmed }
        case "getcontentlength":
            if let sz = Int64(trimmed) { current?.size = sz }
        case "getlastmodified":
            if let d = Self.rfc1123Fmt.date(from: trimmed) {
                current?.modTime = Int64(d.timeIntervalSince1970)
            }
        case "resourcetype":
            insideResourceType = false
        case "response":
            if let item = current { items.append(item) }
            current = nil
        default:
            break
        }
        textBuffer = ""
    }
}
