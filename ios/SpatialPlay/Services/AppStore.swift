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
    @Published var toastMessage: String? = nil

    private var sessionPlayedIDs: Set<String> = []
    private var toastTask: Task<Void, Never>?
    private var syncTimer: Timer?
    var onRequestSeek: ((Double, Bool) -> Void)?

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

        if savedURL.isEmpty {
            self.showServerConnect = true
        }
    }

    var currentVideo: VideoItem? {
        guard feedVideos.indices.contains(currentIndex) else { return nil }
        return feedVideos[currentIndex]
    }

    var cleanableWatchedVideos: [VideoItem] {
        allVideos.filter { $0.watched && !$0.favorite }
    }

    var cleanableWatchedBytes: Int64 {
        cleanableWatchedVideos.reduce(0) { $0 + $1.size }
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
        rootDirs = resp.rootDirs ?? []
        rcloneConfigs = resp.rcloneConfigs ?? []
        rcloneSources = resp.rcloneSources ?? []
        hasFFmpeg = resp.hasFfmpeg ?? false
        hasRclone = resp.hasRclone ?? false
        cloudScanning = resp.cloudScanning ?? false
        rebuildFeed(resetIndex: resetFeed)
    }

    func rebuildFeed(resetIndex: Bool) {
        var list = allVideos.filter { v in
            switch currentFilter {
            case .unwatched: return !v.watched
            case .favorite: return v.favorite
            case .watched: return v.watched
            case .all: return true
            }
        }

        if forbidRepeat && currentFilter != .favorite && currentFilter != .watched {
            list.removeAll { sessionPlayedIDs.contains($0.id) }
        }

        switch playOrder {
        case .random:
            list.shuffle()
        case .newest:
            list.sort { $0.modTime > $1.modTime }
        case .oldest:
            list.sort { $0.modTime < $1.modTime }
        }

        feedVideos = list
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
        feedReloadToken = UUID()
        prefetchNextCloudVideo()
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
            sessionPlayedIDs.insert(prev.id)
            if !prev.watched {
                markWatched(id: prev.id, watched: true)
            }
        }
        currentIndex = newIndex
        currentTime = 0
        duration = currentVideo?.duration ?? 0
        isPaused = false
        isBuffering = currentVideo != nil
        bufferPercent = 0
        bufferedDuration = 0
        prefetchNextCloudVideo()
    }

    func markWatched(id: String, watched: Bool) {
        if let idx = allVideos.firstIndex(where: { $0.id == id }) {
            allVideos[idx].watched = watched
        }
        if let idx = feedVideos.firstIndex(where: { $0.id == id }) {
            feedVideos[idx].watched = watched
        }
        Task {
            try? await api.markWatched(id: id, watched: watched)
        }
    }

    func toggleCurrentWatched() {
        guard let v = currentVideo else { return }
        Haptics.light()
        markWatched(id: v.id, watched: !v.watched)
        showToast(!v.watched ? "已标记为已看" : "已恢复为未看")
    }

    func toggleCurrentFavorite(forceFavorite: Bool = false) {
        guard let v = currentVideo else { return }
        let target = forceFavorite ? true : !v.favorite
        if target == v.favorite { return }
        Haptics.medium()
        if let idx = allVideos.firstIndex(where: { $0.id == v.id }) {
            allVideos[idx].favorite = target
        }
        if let idx = feedVideos.firstIndex(where: { $0.id == v.id }) {
            feedVideos[idx].favorite = target
        }
        showToast(target ? "已收藏保护" : "已取消收藏")
        Task {
            try? await api.markFavorite(id: v.id, favorite: target)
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
            allVideos.removeAll { $0.id == v.id }
            feedVideos.removeAll { $0.id == v.id }
            if currentIndex >= feedVideos.count {
                currentIndex = max(0, feedVideos.count - 1)
            }
            feedReloadToken = UUID()
            showControlSheet = false
            Haptics.success()
            showToast(v.isCloud ? "已删除网盘源文件" : "已永久删除本地文件")
        } catch {
            showToast("删除请求失败")
        }
    }

    func deleteAllWatched() async {
        do {
            let res = try await api.deleteWatched()
            let cnt = res.deletedCount ?? 0
            let mb = Double(res.freedBytes ?? 0) / 1_048_576.0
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
