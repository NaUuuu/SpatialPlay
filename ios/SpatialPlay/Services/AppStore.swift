import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
    // Connection
    @Published var serverURL: String {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "sp_serverURL")
            api.baseURL = APIClient.normalize(serverURL)
        }
    }
    @Published var serverName: String = ""
    @Published var isConnected: Bool = false
    @Published var isLoading: Bool = false

    // Media & Sources
    @Published var allVideos: [VideoItem] = []
    @Published var feedVideos: [VideoItem] = []
    @Published var collectionProgress: [String: CollectionProgressEntry] = [:]
    @Published var currentIndex: Int = 0
    @Published var rootDirs: [String] = []
    @Published var rcloneConfigs: [RcloneConfig] = []
    @Published var rcloneSources: [RcloneSource] = []
    @Published var hasFFmpeg: Bool = false
    @Published var hasRclone: Bool = false
    @Published var cloudScanning: Bool = false

    // Playback State (Always muted by default on every app launch)
    @Published var isMuted: Bool = true
    @Published var isPaused: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isBuffering: Bool = false
    @Published var bufferPercent: Int = 0
    @Published var cacheSpeedBytesPerSec: Int64 = 0
    @Published var bufferedDuration: Double = 0
    @Published var isSpeedBoosting: Bool = false
    @Published var isScrubbing: Bool = false
    @Published var scrubPreviewTime: Double = 0
    @Published var scrubDeltaSec: Double = 0
    @Published var smoothVideoIDs: Set<String> = []
    @Published var feedReloadToken: UUID = UUID()
    @Published var jumpScrollToken: UUID = UUID()

    // Subtitle State
    @Published var subtitleStyle: SubtitleStyleSettings {
        didSet {
            if let data = try? JSONEncoder().encode(subtitleStyle) {
                UserDefaults.standard.set(data, forKey: "sp_subtitleStyle")
            }
            onRequestSubtitleStyle?(subtitleStyle)
        }
    }
    @Published var activeSubtitleTracks: [SubtitleTrackInfo] = []
    @Published var currentSubtitleDelay: Double = 0
    @Published var parsedExternalCues: [SubtitleCue] = []
    private var subtitleDelays: [String: Double] = [:]
    private var cueParseTask: Task<Void, Never>?

    // Persisted Preferences
    @Published var currentFilter: VideoFilter {
        didSet { UserDefaults.standard.set(currentFilter.rawValue, forKey: "sp_filter") }
    }
    @Published var playOrder: PlayOrder {
        didSet { UserDefaults.standard.set(playOrder.rawValue, forKey: "sp_playOrder") }
    }
    @Published var forbidRepeat: Bool {
        didSet { UserDefaults.standard.set(forbidRepeat, forKey: "sp_forbidRepeat") }
    }
    @Published var handMode: HandMode {
        didSet { UserDefaults.standard.set(handMode.rawValue, forKey: "sp_handMode") }
    }
    @Published var longPressSpeed: Double {
        didSet { UserDefaults.standard.set(longPressSpeed, forKey: "sp_longPressSpeed") }
    }
    @Published var fillMode: VideoFillMode {
        didSet { UserDefaults.standard.set(fillMode.rawValue, forKey: "sp_fillMode") }
    }
    @Published var isCleanMode: Bool {
        didSet { UserDefaults.standard.set(isCleanMode, forKey: "sp_cleanMode") }
    }
    @Published var isLandscapeMode: Bool = false

    // UI Overlays
    @Published var showControlSheet: Bool = false
    @Published var activeSheetTab: SheetTab = .controls
    @Published var showServerConnect: Bool = false
    @Published var showCollectionSheet: Bool = false
    @Published var showSubtitleSheet: Bool = false
    @Published var showSubtitleSyncOverlay: Bool = false
    @Published var toastMessage: String? = nil

    private var sessionPlayedIDs: Set<String> = []
    private var toastTask: Task<Void, Never>?
    private var syncTimer: Timer?
    private var activeViewStartTime: Date = Date()
    private var lastProgressUploadAt: Date = .distantPast
    private var userSoughtCurrentVideo: Bool = false

    // Player Command Closures wired by FeedPagerViewController
    var onRequestSeek: ((Double, Bool) -> Void)?
    var onRequestSeekRelative: ((Double) -> Void)?
    var onRequestSelectSubtitle: ((Int) -> Void)?
    var onRequestSubtitleStyle: ((SubtitleStyleSettings) -> Void)?
    var onRequestSubtitleDelay: ((Double) -> Void)?

    let api: APIClient

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "sp_serverURL") ?? ""
        self.serverURL = savedURL
        self.api = APIClient(baseURL: savedURL)

        let savedFilter = UserDefaults.standard.string(forKey: "sp_filter") ?? VideoFilter.unwatched.rawValue
        self.currentFilter = VideoFilter(rawValue: savedFilter) ?? .unwatched

        let savedOrder = UserDefaults.standard.string(forKey: "sp_playOrder") ?? PlayOrder.random.rawValue
        self.playOrder = PlayOrder(rawValue: savedOrder) ?? .random

        if UserDefaults.standard.object(forKey: "sp_forbidRepeat") == nil {
            self.forbidRepeat = true
        } else {
            self.forbidRepeat = UserDefaults.standard.bool(forKey: "sp_forbidRepeat")
        }

        let savedHand = UserDefaults.standard.string(forKey: "sp_handMode") ?? HandMode.right.rawValue
        self.handMode = HandMode(rawValue: savedHand) ?? .right

        let savedSpeed = UserDefaults.standard.double(forKey: "sp_longPressSpeed")
        self.longPressSpeed = savedSpeed > 0 ? savedSpeed : 2.0

        let savedFill = UserDefaults.standard.string(forKey: "sp_fillMode") ?? VideoFillMode.fit.rawValue
        self.fillMode = VideoFillMode(rawValue: savedFill) ?? .fit

        self.isCleanMode = UserDefaults.standard.bool(forKey: "sp_cleanMode")

        if let styleData = UserDefaults.standard.data(forKey: "sp_subtitleStyle"),
           let decoded = try? JSONDecoder().decode(SubtitleStyleSettings.self, from: styleData) {
            self.subtitleStyle = decoded
        } else {
            self.subtitleStyle = .default
        }

        if let delayDict = UserDefaults.standard.dictionary(forKey: "sp_subDelays") as? [String: Double] {
            self.subtitleDelays = delayDict
        }

        if savedURL.isEmpty {
            self.showServerConnect = true
        }
    }

    var currentVideo: VideoItem? {
        guard feedVideos.indices.contains(currentIndex) else { return nil }
        return feedVideos[currentIndex]
    }

    /// All videos that will be permanently deleted by `/api/delete-watched`:
    /// standalone watched (non-favorite) videos + all episodes of any collection that has watched episode(s) and is NOT favorited.
    var cleanableWatchedVideos: [VideoItem] {
        var watchedColIds = Set<String>()
        var favColIds = Set<String>()
        for v in allVideos where v.isCollection {
            if v.watched { watchedColIds.insert(v.safeCollectionId) }
            if v.favorite { favColIds.insert(v.safeCollectionId) }
        }
        watchedColIds.subtract(favColIds)

        return allVideos.filter { v in
            if v.isCollection {
                return watchedColIds.contains(v.safeCollectionId)
            }
            return v.watched && !v.favorite
        }
    }

    /// Grouped UI entries for the Cleanup tab (each watched collection shown cleanly as one collection card).
    var cleanableEntries: [CleanableEntry] {
        let targets = cleanableWatchedVideos
        var entries: [CleanableEntry] = []
        var colGroups: [String: [VideoItem]] = [:]

        for v in targets {
            if v.isCollection {
                colGroups[v.safeCollectionId, default: []].append(v)
            } else {
                entries.append(CleanableEntry(
                    id: v.id,
                    isCollection: false,
                    title: v.name,
                    subtitle: "\(v.badgeText) · \(v.formattedSize)",
                    totalBytes: v.size,
                    isCloud: v.isCloud,
                    videoCount: 1,
                    sampleVideoId: v.id,
                    collectionId: ""
                ))
            }
        }

        for (cid, items) in colGroups {
            guard let first = items.first else { continue }
            let totalBytes = items.reduce(Int64(0)) { $0 + $1.size }
            let kind = first.isSeries ? "剧集合集" : "文件夹合集"
            entries.append(CleanableEntry(
                id: "col_\(cid)",
                isCollection: true,
                title: first.safeCollectionName,
                subtitle: "\(kind) · 共 \(items.count) 集 · \(first.badgeText)",
                totalBytes: totalBytes,
                isCloud: first.isCloud,
                videoCount: items.count,
                sampleVideoId: first.id,
                collectionId: cid
            ))
        }

        return entries.sorted { $0.totalBytes > $1.totalBytes }
    }

    var cleanableWatchedBytes: Int64 {
        cleanableWatchedVideos.reduce(0) { $0 + $1.size }
    }

    func episodesForCurrentCollection() -> [VideoItem] {
        guard let cur = currentVideo, cur.isCollection else { return [] }
        let cid = cur.safeCollectionId
        return allVideos
            .filter { $0.safeCollectionId == cid }
            .sorted { Self.compareEpisodeOrder($0, $1) }
    }

    private static func compareEpisodeOrder(_ a: VideoItem, _ b: VideoItem) -> Bool {
        let sa = a.seasonOrder ?? 0
        let sb = b.seasonOrder ?? 0
        if sa != sb { return sa < sb }
        let la = a.safeSeasonLabel
        let lb = b.safeSeasonLabel
        if la != lb { return la.localizedStandardCompare(lb) == .orderedAscending }
        let ea = a.episodeIndex ?? 0
        let eb = b.episodeIndex ?? 0
        if ea != eb { return ea < eb }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    func savedDelay(for video: VideoItem?) -> Double {
        guard let video else { return 0 }
        if let vDelay = subtitleDelays[video.id] { return vDelay }
        if video.isCollection, let cDelay = subtitleDelays["col:\(video.safeCollectionId)"] { return cDelay }
        return 0
    }

    func setCurrentSubtitleDelay(_ newDelay: Double, persistToCollection: Bool = false) {
        let rounded = (newDelay * 100.0).rounded() / 100.0
        currentSubtitleDelay = rounded
        if let v = currentVideo {
            subtitleDelays[v.id] = rounded
            if persistToCollection && v.isCollection {
                subtitleDelays["col:\(v.safeCollectionId)"] = rounded
            }
            UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
        }
        onRequestSubtitleDelay?(rounded)
    }

    func selectSubtitleTrack(sid: Int) {
        onRequestSelectSubtitle?(sid)
    }

    func seekRelative(_ delta: Double) {
        onRequestSeekRelative?(delta)
    }

    func prepareSubtitlesForCurrentVideo() {
        let v = currentVideo
        currentSubtitleDelay = savedDelay(for: v)
        activeSubtitleTracks = []
        parsedExternalCues = []
        cueParseTask?.cancel()

        guard let v, !v.externalSubtitles.isEmpty else { return }
        let firstSub = v.externalSubtitles[0]
        loadExternalCues(for: firstSub)
    }

    func loadExternalCues(for sub: SubtitleItem) {
        cueParseTask?.cancel()
        guard let url = api.subtitleURL(for: sub) else {
            parsedExternalCues = []
            return
        }
        cueParseTask = Task {
            do {
                let text = try await api.fetchSubtitleText(url: url)
                guard !Task.isCancelled else { return }
                let cues = SubtitleParser.parse(text: text, ext: sub.ext)
                await MainActor.run {
                    self.parsedExternalCues = cues
                }
            } catch {
                await MainActor.run {
                    self.parsedExternalCues = []
                }
            }
        }
    }

    func startPeriodicSync() {
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.syncSilently()
            }
        }
    }

    func connect(to url: String, name: String = "") async -> Bool {
        let normalized = APIClient.normalize(url)
        guard !normalized.isEmpty else { return false }
        api.baseURL = normalized
        do {
            let info = try await api.fetchServerInfo()
            serverURL = normalized
            serverName = name.isEmpty ? info.name : name
            isConnected = true
            showServerConnect = false
            await refreshVideos(resetFeed: true)
            startPeriodicSync()
            showToast("已连接 \(serverName) · \(info.totalVideos) 个视频")
            return true
        } catch {
            isConnected = false
            showToast("连接失败，请确认电脑已启动 TikTokLAN")
            return false
        }
    }

    func bootstrap() async {
        guard !serverURL.isEmpty else {
            showServerConnect = true
            return
        }
        let ok = await connect(to: serverURL)
        if !ok {
            showServerConnect = true
        }
    }

    func refreshVideos(resetFeed: Bool, quick: Bool = false) async {
        guard !serverURL.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let resp = try await api.fetchVideos(quick: quick)
            applyVideosResponse(resp, resetFeed: resetFeed)
            isConnected = true
        } catch {
            showToast("获取视频列表失败")
        }
    }

    private func syncSilently() async {
        guard isConnected, !serverURL.isEmpty else { return }
        do {
            let resp = try await api.fetchVideos(quick: true)
            let incoming = resp.videos ?? []
            rootDirs = resp.rootDirs ?? []
            rcloneConfigs = resp.rcloneConfigs ?? []
            rcloneSources = resp.rcloneSources ?? []
            hasFFmpeg = resp.hasFfmpeg ?? false
            hasRclone = resp.hasRclone ?? false
            cloudScanning = resp.cloudScanning ?? false

            let oldIDs = Set(allVideos.map(\.id))
            let changed = incoming.count != allVideos.count || incoming.contains(where: { !oldIDs.contains($0.id) })
            if let cp = resp.collectionProgress {
                collectionProgress = cp
            }
            if changed {
                allVideos = incoming
                if feedVideos.isEmpty && !incoming.isEmpty {
                    rebuildFeed(resetIndex: true)
                }
            }
        } catch {}
    }

    private func applyVideosResponse(_ resp: VideosResponse, resetFeed: Bool) {
        allVideos = resp.videos ?? []
        collectionProgress = resp.collectionProgress ?? [:]
        rootDirs = resp.rootDirs ?? []
        rcloneConfigs = resp.rcloneConfigs ?? []
        rcloneSources = resp.rcloneSources ?? []
        hasFFmpeg = resp.hasFfmpeg ?? false
        hasRclone = resp.hasRclone ?? false
        cloudScanning = resp.cloudScanning ?? false
        rebuildFeed(resetIndex: resetFeed)
    }

    /// Collection-aware feed builder:
    /// - Collections act as atomic units alongside standalone videos when shuffling or sorting!
    /// - Inside each collection, episodes are strictly ordered (Season 1 Ep 1 -> ... -> Season 0 / SP last),
    ///   so swiping plays through the whole collection sequentially before advancing to the next video/collection.
    func rebuildFeed(resetIndex: Bool) {
        var filtered = allVideos.filter { v in
            switch currentFilter {
            case .unwatched: return !v.watched
            case .favorite: return v.favorite
            case .watched: return v.watched
            case .all: return true
            }
        }

        if forbidRepeat && currentFilter != .favorite && currentFilter != .watched {
            filtered.removeAll { sessionPlayedIDs.contains($0.id) }
        }

        struct FeedUnit {
            var videos: [VideoItem]
            var modTime: Int64
        }

        var units: [FeedUnit] = []
        var colBuckets: [String: [VideoItem]] = [:]

        for v in filtered {
            if v.isCollection {
                colBuckets[v.safeCollectionId, default: []].append(v)
            } else {
                units.append(FeedUnit(videos: [v], modTime: v.modTime))
            }
        }

        for (cid, bucket) in colBuckets {
            var ordered = bucket.sorted { Self.compareEpisodeOrder($0, $1) }
            // Resume collection automatically from the last played episode if saved!
            if let cp = collectionProgress[cid],
               let resumeIdx = ordered.firstIndex(where: { $0.id == cp.videoId }),
               resumeIdx > 0 {
                ordered = Array(ordered[resumeIdx...])
            }
            let maxMod = ordered.map(\.modTime).max() ?? 0
            units.append(FeedUnit(videos: ordered, modTime: maxMod))
        }

        switch playOrder {
        case .random:
            units.shuffle()
        case .newest:
            units.sort { $0.modTime > $1.modTime }
        case .oldest:
            units.sort { $0.modTime < $1.modTime }
        }

        feedVideos = units.flatMap(\.videos)
        if resetIndex {
            currentIndex = 0
        } else if currentIndex >= feedVideos.count {
            currentIndex = max(0, feedVideos.count - 1)
        }
        currentTime = 0
        duration = currentVideo?.duration ?? 0
        isPaused = false
        isBuffering = currentVideo != nil
        bufferPercent = 0
        cacheSpeedBytesPerSec = 0
        bufferedDuration = 0
        resetActiveViewTracking()
        prepareSubtitlesForCurrentVideo()
        feedReloadToken = UUID()
        announceResumeIfNeeded(for: currentVideo)
        prefetchNextCloudVideo()
    }

    func resumePosition(for video: VideoItem?) -> Double {
        guard let video else { return 0 }
        let dur = video.duration
        if dur > 0 && dur < 60.0 { return 0 }

        var pos = video.progress ?? 0
        if pos < 5.0, video.isCollection,
           let cp = collectionProgress[video.safeCollectionId],
           cp.videoId == video.id {
            pos = cp.position
        }
        guard pos >= 5.0 else { return 0 }
        if dur > 0 && (pos >= dur - 10.0 || pos / dur >= 0.95) { return 0 }
        return pos
    }

    func resetActiveViewTracking() {
        activeViewStartTime = Date()
        lastProgressUploadAt = .distantPast
        userSoughtCurrentVideo = false
    }

    func markUserSought() {
        userSoughtCurrentVideo = true
    }

    func announceResumeIfNeeded(for video: VideoItem?) {
        guard let video else { return }
        let pos = resumePosition(for: video)
        if pos >= 5.0 {
            if video.isCollection {
                showToast("合集续播 · 第 \(video.episodeIndex ?? 1) 集 \(formatSeconds(pos))")
            } else {
                showToast("已续播至 \(formatSeconds(pos))")
            }
        }
    }

    func handlePlaybackTimeUpdate(position: Double, duration dur: Double) {
        currentTime = position
        if dur > 0 {
            self.duration = dur
            if feedVideos.indices.contains(currentIndex) {
                feedVideos[currentIndex].duration = dur
            }
        }
        if let v = currentVideo {
            recordPlaybackProgress(video: v, position: position, duration: dur > 0 ? dur : v.duration, forceFlush: false)
        }
    }

    func flushCurrentPlaybackProgress() {
        guard let v = currentVideo else { return }
        let dur = duration > 0 ? duration : v.duration
        recordPlaybackProgress(video: v, position: currentTime, duration: dur, forceFlush: true)
    }

    private func recordPlaybackProgress(video: VideoItem, position: Double, duration dur: Double, forceFlush: Bool) {
        guard position.isFinite && position >= 0 else { return }
        // Ignore very short videos (< 60s)
        if dur > 0 && dur < 60.0 { return }
        // If duration is still unknown on a quick swipe, skip
        if dur <= 0 && position < 15.0 { return }

        let watchedSec = Date().timeIntervalSince(activeViewStartTime)
        let isFinished = dur > 0 && (position >= dur - 10.0 || (position / dur) >= 0.95)

        if isFinished {
            let hadProgress = (video.progress ?? 0) > 0 || (video.isCollection && collectionProgress[video.safeCollectionId]?.videoId == video.id)
            if hadProgress || forceFlush {
                if let idx = allVideos.firstIndex(where: { $0.id == video.id }) { allVideos[idx].progress = 0 }
                if let idx = feedVideos.firstIndex(where: { $0.id == video.id }) { feedVideos[idx].progress = 0 }
                if video.isCollection {
                    let cid = video.safeCollectionId
                    let nextEp = allVideos.first(where: { $0.safeCollectionId == cid && ($0.episodeIndex ?? 0) == (video.episodeIndex ?? 0) + 1 })
                    if let nextEp {
                        collectionProgress[cid] = CollectionProgressEntry(videoId: nextEp.id, position: 0, updatedAt: Int64(Date().timeIntervalSince1970))
                    } else {
                        collectionProgress.removeValue(forKey: cid)
                    }
                }
                lastProgressUploadAt = Date()
                Task {
                    try? await api.saveProgress(id: video.id, position: position, duration: dur, watchSeconds: watchedSec, clear: false)
                }
            }
            return
        }

        // Ignore quick swipes (< 6 seconds active view without deliberate seek)
        if !userSoughtCurrentVideo && watchedSec < 6.0 { return }
        if position < 5.0 { return }

        if !forceFlush && Date().timeIntervalSince(lastProgressUploadAt) < 5.0 { return }
        lastProgressUploadAt = Date()

        let rounded = (position * 10.0).rounded() / 10.0
        if let idx = allVideos.firstIndex(where: { $0.id == video.id }) { allVideos[idx].progress = rounded }
        if let idx = feedVideos.firstIndex(where: { $0.id == video.id }) { feedVideos[idx].progress = rounded }
        if video.isCollection {
            collectionProgress[video.safeCollectionId] = CollectionProgressEntry(
                videoId: video.id,
                position: rounded,
                updatedAt: Int64(Date().timeIntervalSince1970)
            )
        }
        Task {
            try? await api.saveProgress(id: video.id, position: rounded, duration: dur, watchSeconds: watchedSec, clear: false)
        }
    }

    func jumpToVideo(_ video: VideoItem) {
        flushCurrentPlaybackProgress()
        if let idx = feedVideos.firstIndex(where: { $0.id == video.id }) {
            currentIndex = idx
            currentTime = 0
            duration = video.duration
            isPaused = false
            isBuffering = true
            bufferPercent = 0
            bufferedDuration = 0
            resetActiveViewTracking()
            prepareSubtitlesForCurrentVideo()
            jumpScrollToken = UUID()
            announceResumeIfNeeded(for: video)
            prefetchNextCloudVideo()
        } else {
            let insertAt = min(feedVideos.count, max(0, currentIndex))
            feedVideos.insert(video, at: insertAt)
            currentIndex = insertAt
            currentTime = 0
            duration = video.duration
            isPaused = false
            isBuffering = true
            bufferPercent = 0
            bufferedDuration = 0
            resetActiveViewTracking()
            prepareSubtitlesForCurrentVideo()
            feedReloadToken = UUID()
            announceResumeIfNeeded(for: video)
            prefetchNextCloudVideo()
        }
    }

    func prefetchNextCloudVideo() {
        let nextIdx = currentIndex + 1
        if feedVideos.indices.contains(nextIdx), feedVideos[nextIdx].isCloud {
            api.prefetchCloudVideo(id: feedVideos[nextIdx].id)
        }
    }

    func setFilter(_ filter: VideoFilter) {
        guard currentFilter != filter else { return }
        Haptics.light()
        currentFilter = filter
        rebuildFeed(resetIndex: true)
    }

    func handleSwipedFrom(oldIndex: Int, to newIndex: Int) {
        if oldIndex != newIndex, feedVideos.indices.contains(oldIndex) {
            let prev = feedVideos[oldIndex]
            // Flush progress for the video being swiped away (automatically ignores short videos & quick swipes)
            recordPlaybackProgress(
                video: prev,
                position: currentTime,
                duration: duration > 0 ? duration : prev.duration,
                forceFlush: true
            )
            sessionPlayedIDs.insert(prev.id)
            if !prev.watched {
                // Swipe marks ONLY the single episode watched so remaining collection episodes keep playing
                markWatched(id: prev.id, watched: true, applyCollection: false)
            }
        }
        currentIndex = newIndex
        currentTime = 0
        duration = currentVideo?.duration ?? 0
        isPaused = false
        isBuffering = currentVideo != nil
        bufferPercent = 0
        bufferedDuration = 0
        resetActiveViewTracking()
        prepareSubtitlesForCurrentVideo()
        announceResumeIfNeeded(for: currentVideo)
        prefetchNextCloudVideo()
    }

    func markWatched(id: String, watched: Bool, applyCollection: Bool = false) {
        let targetColId: String? = applyCollection
            ? (allVideos.first(where: { $0.id == id })?.collectionId)
            : nil

        if let cid = targetColId, !cid.isEmpty {
            for i in allVideos.indices where allVideos[i].safeCollectionId == cid {
                allVideos[i].watched = watched
            }
            for i in feedVideos.indices where feedVideos[i].safeCollectionId == cid {
                feedVideos[i].watched = watched
            }
        } else {
            if let idx = allVideos.firstIndex(where: { $0.id == id }) {
                allVideos[idx].watched = watched
            }
            if let idx = feedVideos.firstIndex(where: { $0.id == id }) {
                feedVideos[idx].watched = watched
            }
        }

        Task {
            _ = try? await api.markWatched(id: id, watched: watched, applyCollection: applyCollection)
        }
    }

    func toggleCurrentWatched() {
        guard let v = currentVideo else { return }
        Haptics.light()
        let next = !v.watched
        markWatched(id: v.id, watched: next, applyCollection: v.isCollection)
        if v.isCollection {
            showToast(next ? "已将整个合集标为已看" : "已将整个合集恢复为未看")
        } else {
            showToast(next ? "已标记为已看" : "已恢复为未看")
        }
    }

    func toggleCurrentFavorite(forceFavorite: Bool = false) {
        guard let v = currentVideo else { return }
        let target = forceFavorite ? true : !v.favorite
        if target == v.favorite { return }
        Haptics.medium()

        if v.isCollection {
            let cid = v.safeCollectionId
            for i in allVideos.indices where allVideos[i].safeCollectionId == cid {
                allVideos[i].favorite = target
            }
            for i in feedVideos.indices where feedVideos[i].safeCollectionId == cid {
                feedVideos[i].favorite = target
            }
            let cnt = v.collectionCount ?? episodesForCurrentCollection().count
            showToast(target ? "已收藏整个合集（\(cnt) 集）" : "已取消收藏整个合集")
        } else {
            if let idx = allVideos.firstIndex(where: { $0.id == v.id }) {
                allVideos[idx].favorite = target
            }
            if let idx = feedVideos.firstIndex(where: { $0.id == v.id }) {
                feedVideos[idx].favorite = target
            }
            showToast(target ? "已收藏保护" : "已取消收藏")
        }

        Task {
            _ = try? await api.markFavorite(id: v.id, favorite: target)
        }
    }

    func toggleSmoothModeForCurrent() {
        guard let v = currentVideo else { return }
        guard hasFFmpeg else {
            showToast("电脑服务端未检测到 FFmpeg")
            return
        }
        Haptics.light()
        if smoothVideoIDs.contains(v.id) {
            smoothVideoIDs.remove(v.id)
            showToast("已切换 MPV 原画直出")
        } else {
            smoothVideoIDs.insert(v.id)
            showToast("已切换 1080p 流畅转码")
        }
        feedReloadToken = UUID()
    }

    func reshuffle() {
        Haptics.medium()
        sessionPlayedIDs.removeAll()
        playOrder = .random
        rebuildFeed(resetIndex: true)
        showToast("已重新洗牌")
    }

    func cyclePlayOrder() {
        Haptics.light()
        playOrder = playOrder.next
        rebuildFeed(resetIndex: true)
    }

    func cycleLongPressSpeed() {
        Haptics.light()
        let options = [1.5, 2.0, 2.5, 3.0]
        let idx = options.firstIndex(where: { abs($0 - longPressSpeed) < 0.05 }) ?? 1
        longPressSpeed = options[(idx + 1) % options.count]
    }

    func toggleLandscape() {
        Haptics.light()
        isLandscapeMode.toggle()
        OrientationController.shared.setLandscape(isLandscapeMode, leftHand: handMode == .left)
    }

    func deleteCurrentVideo() async {
        guard let v = currentVideo else { return }
        do {
            let res = try await api.deleteOne(id: v.id)
            if !res.ok {
                showToast("删除失败: \(res.error ?? "未知错误")")
                return
            }
            let deletedSet: Set<String>
            if let ids = res.deletedIds, !ids.isEmpty {
                deletedSet = Set(ids)
            } else if v.isCollection {
                deletedSet = Set(allVideos.filter { $0.safeCollectionId == v.safeCollectionId }.map(\.id))
            } else {
                deletedSet = [v.id]
            }

            allVideos.removeAll { deletedSet.contains($0.id) }
            feedVideos.removeAll { deletedSet.contains($0.id) }
            for did in deletedSet {
                subtitleDelays.removeValue(forKey: did)
            }
            if v.isCollection {
                collectionProgress.removeValue(forKey: v.safeCollectionId)
                subtitleDelays.removeValue(forKey: "col:\(v.safeCollectionId)")
            }
            UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
            if currentIndex >= feedVideos.count {
                currentIndex = max(0, feedVideos.count - 1)
            }
            resetActiveViewTracking()
            prepareSubtitlesForCurrentVideo()
            feedReloadToken = UUID()
            showControlSheet = false
            showCollectionSheet = false
            Haptics.success()
            if v.isCollection {
                showToast("已删除整个合集（共 \(deletedSet.count) 集并清理空目录）")
            } else {
                showToast(v.isCloud ? "已删除网盘源文件" : "已永久删除本地文件")
            }
        } catch {
            showToast("删除请求失败")
        }
    }

    func deleteAllWatched() async {
        do {
            let res = try await api.deleteWatched()
            let cnt = res.deletedCount ?? 0
            let mb = Double(res.freedBytes ?? 0) / 1_048_576.0
            if let delIds = res.deletedIds {
                let delSet = Set(delIds)
                for did in delSet { subtitleDelays.removeValue(forKey: did) }
                for (cid, cp) in collectionProgress where delSet.contains(cp.videoId) {
                    collectionProgress.removeValue(forKey: cid)
                    subtitleDelays.removeValue(forKey: "col:\(cid)")
                }
                UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
            }
            Haptics.success()
            showToast(String(format: "已清理 %d 个视频 (释放 %.1f MB)", cnt, mb))
            await refreshVideos(resetFeed: true)
        } catch {
            showToast("批量清理失败")
        }
    }

    func rescanServer(includeCloud: Bool) async {
        showToast(includeCloud ? "正在扫描本地与网盘..." : "正在扫描本地目录...")
        do {
            let resp = try await api.rescan(includeCloud: includeCloud)
            applyVideosResponse(resp, resetFeed: false)
            showToast("扫描完成，共 \(allVideos.count) 个视频")
        } catch {
            showToast("扫描失败")
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            toastMessage = message
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }
}
