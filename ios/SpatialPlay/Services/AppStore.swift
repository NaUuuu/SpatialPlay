import Foundation
import SwiftUI
import Network

/// Isolated high-frequency playback telemetry state (ticks 4x/sec during playback/buffering).
/// Keeping these properties OUTSIDE `AppStore` prevents 60fps/4Hz full-sheet SwiftUI re-render storms
/// inside ControlSheet, History, Sources, and Cleanup tabs while video plays behind them!
@MainActor
final class PlaybackHUDState: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isBuffering: Bool = false
    @Published var bufferPercent: Int = 0
    @Published var cacheSpeedBytesPerSec: Int64 = 0
    @Published var bufferedDuration: Double = 0
    @Published var isScrubbing: Bool = false
    @Published var scrubPreviewTime: Double = 0
    @Published var scrubDeltaSec: Double = 0
}

@MainActor
final class AppStore: ObservableObject {
    // Connection & Adaptive LAN / Direct Cloud Routing
    @Published var serverURL: String {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "sp_serverURL")
            api.baseURL = APIClient.normalize(serverURL)
        }
    }
    @Published var lanServerURL: String {
        didSet { UserDefaults.standard.set(lanServerURL, forKey: "sp_lanServerURL") }
    }
    @Published var routePreference: RoutePreference {
        didSet { UserDefaults.standard.set(routePreference.rawValue, forKey: "sp_routePreference") }
    }
    @Published var activeRoute: ActiveRoute = .lan
    @Published var isSwitchingRoute: Bool = false
    @Published var serverName: String = ""
    @Published var isConnected: Bool = false
    @Published var isLoading: Bool = false

    // Direct Cloud Mode (100% dormant when activeRoute == .lan — zero timers, zero scans, zero RAM!)
    @Published var directAccounts: [DirectCloudAccount] = []
    @Published var directFolders: [DirectCloudFolder] = []
    @Published var isDirectScanning: Bool = false
    @Published var directScanStatus: String = ""
    @Published var showDirectCloudSetup: Bool = false

    // Media, Sources & History
    @Published var allVideos: [VideoItem] = []
    @Published var feedVideos: [VideoItem] = []
    @Published var collectionProgress: [String: CollectionProgressEntry] = [:]
    @Published var historyItems: [HistoryEntry] = []
    @Published var isLoadingHistory: Bool = false
    @Published var currentIndex: Int = 0
    @Published var rootDirs: [String] = []
    @Published var rcloneConfigs: [RcloneConfig] = []
    @Published var rcloneSources: [RcloneSource] = []
    @Published var hasFFmpeg: Bool = false
    @Published var hasRclone: Bool = false
    @Published var cloudScanning: Bool = false
    @Published var cloudReady: Bool = true

    // High-frequency playback HUD state (intentionally NOT @Published on AppStore!)
    let hud = PlaybackHUDState()

    // Playback State (Always muted by default on every app launch)
    @Published var isMuted: Bool = true
    @Published var isPaused: Bool = false
    @Published var isSpeedBoosting: Bool = false
    @Published var smoothVideoIDs: Set<String> = []
    @Published var feedReloadToken: UUID = UUID()
    @Published var jumpScrollToken: UUID = UUID()

    // Cached Cleanup Snapshots (O(1) reads in UI — recomputed ONLY when video watched/favorite state changes!)
    @Published private(set) var cleanableWatchedVideos: [VideoItem] = []
    @Published private(set) var cleanableEntries: [CleanableEntry] = []
    @Published private(set) var cleanableWatchedBytes: Int64 = 0

    // Non-publishing live progress cache (avoids mutating @Published allVideos/feedVideos every 5s)
    private var liveProgressCache: [String: Double] = [:]

    // Direct Cloud local-only state (loaded lazily ONLY when entering .directCloud!)
    private var dcStateLoaded: Bool = false
    private var dcWatchedIDs: Set<String> = []
    private var dcFavoriteIDs: Set<String> = []
    private var dcProgressMap: [String: Double] = [:]
    private var dcCollectionProgress: [String: CollectionProgressEntry] = [:]
    private var dcHistoryItems: [HistoryEntry] = []

    // Forwarding accessors to `hud` (read/write without triggering AppStore.objectWillChange!)
    var currentTime: Double {
        get { hud.currentTime }
        set { hud.currentTime = newValue }
    }
    var duration: Double {
        get { hud.duration }
        set { hud.duration = newValue }
    }
    var isBuffering: Bool {
        get { hud.isBuffering }
        set { if hud.isBuffering != newValue { hud.isBuffering = newValue } }
    }
    var bufferPercent: Int {
        get { hud.bufferPercent }
        set { if hud.bufferPercent != newValue { hud.bufferPercent = newValue } }
    }
    var cacheSpeedBytesPerSec: Int64 {
        get { hud.cacheSpeedBytesPerSec }
        set { if hud.cacheSpeedBytesPerSec != newValue { hud.cacheSpeedBytesPerSec = newValue } }
    }
    var bufferedDuration: Double {
        get { hud.bufferedDuration }
        set { hud.bufferedDuration = newValue }
    }
    var isScrubbing: Bool {
        get { hud.isScrubbing }
        set { if hud.isScrubbing != newValue { hud.isScrubbing = newValue } }
    }
    var scrubPreviewTime: Double {
        get { hud.scrubPreviewTime }
        set { hud.scrubPreviewTime = newValue }
    }
    var scrubDeltaSec: Double {
        get { hud.scrubDeltaSec }
        set { hud.scrubDeltaSec = newValue }
    }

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

    // Network path awareness for zero-false-positive LAN vs FRP routing
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.tiktoklan.netpath")
    private var isOnWiFiOrEthernet: Bool = true
    private var isStrictlyCellular: Bool = false
    private var lastNetworkReturnCheck: Date = .distantPast

    // Player Command Closures wired by FeedPagerViewController
    var onRequestSeek: ((Double, Bool) -> Void)?
    var onRequestSeekRelative: ((Double) -> Void)?
    var onRequestSelectSubtitle: ((Int) -> Void)?
    var onRequestSubtitleStyle: ((SubtitleStyleSettings) -> Void)?
    var onRequestSubtitleDelay: ((Double) -> Void)?

    let api: APIClient

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "sp_serverURL") ?? ""
        let savedLan = UserDefaults.standard.string(forKey: "sp_lanServerURL") ?? savedURL
        let savedPref = UserDefaults.standard.string(forKey: "sp_routePreference") ?? RoutePreference.auto.rawValue

        self.serverURL = savedURL
        self.lanServerURL = savedLan
        self.routePreference = RoutePreference(rawValue: savedPref) ?? .auto
        self.api = APIClient(baseURL: savedLan.isEmpty ? savedURL : savedLan)

        if let accData = UserDefaults.standard.data(forKey: "sp_dc_accounts"),
           let decoded = try? JSONDecoder().decode([DirectCloudAccount].self, from: accData) {
            self.directAccounts = decoded
        }
        if let fldData = UserDefaults.standard.data(forKey: "sp_dc_folders"),
           let decoded = try? JSONDecoder().decode([DirectCloudFolder].self, from: fldData) {
            self.directFolders = decoded
        }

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

        if savedURL.isEmpty && savedLan.isEmpty && directAccounts.isEmpty {
            self.showServerConnect = true
        }
        startNetworkPathMonitor()
    }

    private func startNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let cellOnly = path.usesInterfaceType(.cellular) && !wifi
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasWiFi = self.isOnWiFiOrEthernet
                self.isOnWiFiOrEthernet = wifi
                self.isStrictlyCellular = cellOnly

                // When arriving home on Wi-Fi while on Direct Cloud in Auto mode, silently switch back to LAN!
                if wifi && !wasWiFi && self.routePreference == .auto && self.activeRoute == .directCloud && self.isConnected {
                    if Date().timeIntervalSince(self.lastNetworkReturnCheck) > 4.0 {
                        self.lastNetworkReturnCheck = Date()
                        await self.tryReturnToLANIfAvailable()
                    }
                }
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    var hasReadyDirectCloud: Bool {
        !directAccounts.isEmpty && directFolders.contains(where: \.enabled)
    }

    func shouldUseSmoothHLS(for item: VideoItem) -> Bool {
        if item.isDirectCloud || activeRoute == .directCloud { return false }
        return smoothVideoIDs.contains(item.id) && hasFFmpeg
    }

    var effectiveHLSQuality: String {
        "1080p"
    }

    /// Recomputes cached cleanup lists once when video watched/favorite/cloudReady state actually changes.
    /// Avoids O(N log N) dictionary grouping + sorting on every SwiftUI render pass!
    func recomputeCleanableCache() {
        var byCol: [String: [VideoItem]] = [:]
        for v in allVideos where v.isCollection {
            byCol[v.safeCollectionId, default: []].append(v)
        }
        var fullyWatchedColIds = Set<String>()
        for (cid, eps) in byCol {
            let isCloudCol = eps.contains(where: \.isCloud)
            if isCloudCol && !cloudReady { continue }
            if eps.allSatisfy(\.watched) && eps.allSatisfy({ !$0.favorite }) {
                fullyWatchedColIds.insert(cid)
            }
        }

        let targets = allVideos.filter { v in
            if v.isCollection {
                return fullyWatchedColIds.contains(v.safeCollectionId)
            }
            return v.watched && !v.favorite
        }

        var entries: [CleanableEntry] = []
        var colGroups: [String: [VideoItem]] = [:]
        var totalBytes: Int64 = 0

        for v in targets {
            totalBytes += v.size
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
            let colBytes = items.reduce(Int64(0)) { $0 + $1.size }
            let kind = first.isSeries ? "剧集合集" : "文件夹合集"
            entries.append(CleanableEntry(
                id: "col_\(cid)",
                isCollection: true,
                title: first.safeCollectionName,
                subtitle: "\(kind) · 共 \(items.count) 集 · \(first.badgeText)",
                totalBytes: colBytes,
                isCloud: first.isCloud,
                videoCount: items.count,
                sampleVideoId: first.id,
                collectionId: cid
            ))
        }

        entries.sort { $0.totalBytes > $1.totalBytes }
        cleanableWatchedVideos = targets
        cleanableEntries = entries
        cleanableWatchedBytes = totalBytes
    }

    var currentVideo: VideoItem? {
        guard feedVideos.indices.contains(currentIndex) else { return nil }
        return feedVideos[currentIndex]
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
        let directAccId = currentVideo?.isDirectCloud == true ? currentVideo?.directAccountId : nil
        let directAccount = directAccId.flatMap { id in directAccounts.first(where: { $0.id == id }) }
        cueParseTask = Task {
            do {
                var headers: [String: String] = [:]
                if let acc = directAccount {
                    headers = (try? await DirectCloudClient.shared.authHeaders(for: acc)) ?? [:]
                }
                let text = try await api.fetchSubtitleText(url: url, headers: headers)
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

    func directMPVHeaders(for item: VideoItem) async -> [String] {
        guard item.isDirectCloud,
              let accId = item.directAccountId,
              let acc = directAccounts.first(where: { $0.id == accId }) else {
            return []
        }
        return (try? await DirectCloudClient.shared.mpvHeaderFields(for: acc)) ?? []
    }

    private var lastConnectError: String = ""

    func startPeriodicSync() {
        syncTimer?.invalidate()
        guard activeRoute == .lan else { return }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.syncSilently()
            }
        }
    }

    func connect(to url: String, name: String = "") async -> Bool {
        let normalized = APIClient.normalize(url)
        guard !normalized.isEmpty else { return false }
        do {
            let info = try await api.probeServerInfo(baseURL: normalized, timeout: 4.0)
            releaseDirectCloudMemory()
            api.baseURL = normalized
            serverURL = normalized
            lanServerURL = normalized
            activeRoute = .lan
            serverName = name.isEmpty ? info.name : name
            isConnected = true
            showServerConnect = false
            await refreshVideos(resetFeed: true)
            startPeriodicSync()
            showToast("已连接 \(serverName) · 局域网原画")
            return true
        } catch {
            isConnected = false
            lastConnectError = error.localizedDescription
            showToast("连接失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Zero-False-Positive LAN-First Adaptive Connection Engine:
    /// - `.forceLAN`: strictly LAN only (saved LAN IP -> UDP discovery). Direct Cloud stays 100% dormant!
    /// - `.forceDirectCloud`: directly enters Mobile Direct Cloud Mode (Google Drive / 123 WebDAV).
    /// - `.auto`:
    ///   1. Strictly Cellular (no Wi-Fi) + configured Direct Cloud -> jump straight to Direct Cloud.
    ///   2. On Wi-Fi / Ethernet -> STRICTLY probes saved LAN IP (2.5s) -> UDP LAN discovery (1.6s)
    ///      -> 1.4s safety retry on LAN IP. ONLY falls back to Direct Cloud if ALL LAN checks fail!
    func connectAdaptive(showResultToast: Bool = true) async -> Bool {
        isSwitchingRoute = true
        defer { isSwitchingRoute = false }

        let lan = APIClient.normalize(lanServerURL)

        switch routePreference {
        case .forceLAN:
            if await tryConnectLANEndpoint(lan, timeout: 2.8) { return true }
            if let found = await ServerDiscovery.discoverFirstLANServer(timeout: 1.8) {
                lanServerURL = found.baseURL
                if await tryConnectLANEndpoint(found.baseURL, timeout: 2.5, nameOverride: found.name) {
                    return true
                }
            }
            if showResultToast { showToast("局域网连接失败，请确认处于同一 Wi-Fi 或切换直连网盘") }
            return false

        case .forceDirectCloud:
            return await enterDirectCloudMode(forceRescan: false, showResultToast: showResultToast)

        case .auto:
            // Strictly cellular (no Wi-Fi) -> instant Direct Cloud with zero LAN wait!
            if isStrictlyCellular && hasReadyDirectCloud {
                return await enterDirectCloudMode(forceRescan: false, showResultToast: showResultToast)
            }

            // On Wi-Fi / Ethernet: STRICTLY verify LAN first (NEVER race WAN!)
            if !lan.isEmpty {
                if await tryConnectLANEndpoint(lan, timeout: 2.5) { return true }
            }
            if let found = await ServerDiscovery.discoverFirstLANServer(timeout: 1.6) {
                lanServerURL = found.baseURL
                if await tryConnectLANEndpoint(found.baseURL, timeout: 2.2, nameOverride: found.name) {
                    return true
                }
            }
            // Safety retry on saved LAN IP (guards against brief iOS Wi-Fi wake-up drop)
            if !lan.isEmpty && isOnWiFiOrEthernet {
                if await tryConnectLANEndpoint(lan, timeout: 1.4) { return true }
            }

            // All LAN checks failed -> seamlessly switch to Direct Cloud if configured!
            if hasReadyDirectCloud {
                return await enterDirectCloudMode(forceRescan: false, showResultToast: showResultToast)
            }

            if showResultToast {
                if !directAccounts.isEmpty {
                    showToast("未连接局域网，请先在「直连网盘」中添加播放文件夹")
                } else {
                    let detail = lastConnectError.isEmpty ? "请检查局域网服务端或添加外网直连网盘" : lastConnectError
                    showToast("连接失败：\(detail)")
                }
            }
            return false
        }
    }

    private func tryConnectLANEndpoint(_ urlStr: String, timeout: TimeInterval, nameOverride: String = "") async -> Bool {
        let norm = APIClient.normalize(urlStr)
        guard !norm.isEmpty else { return false }
        do {
            let info = try await api.probeServerInfo(baseURL: norm, timeout: timeout)
            lastConnectError = ""
            let wasDirect = (activeRoute == .directCloud)
            releaseDirectCloudMemory()
            api.baseURL = norm
            serverURL = norm
            lanServerURL = norm
            activeRoute = .lan
            serverName = nameOverride.isEmpty ? info.name : nameOverride
            isConnected = true
            showServerConnect = false
            await refreshVideos(resetFeed: feedVideos.isEmpty || wasDirect)
            startPeriodicSync()
            showToast("已连接 \(serverName)（局域网原画）")
            return true
        } catch {
            lastConnectError = error.localizedDescription
            return false
        }
    }

    private func tryReturnToLANIfAvailable() async {
        let lan = APIClient.normalize(lanServerURL)
        if !lan.isEmpty, (try? await api.probeServerInfo(baseURL: lan, timeout: 2.0)) != nil {
            flushCurrentPlaybackProgress()
            let _ = await tryConnectLANEndpoint(lan, timeout: 2.0)
            showToast("检测到回家 Wi-Fi，已自动切回局域网原画")
            return
        }
        if let found = await ServerDiscovery.discoverFirstLANServer(timeout: 1.4),
           (try? await api.probeServerInfo(baseURL: found.baseURL, timeout: 2.0)) != nil {
            flushCurrentPlaybackProgress()
            let _ = await tryConnectLANEndpoint(found.baseURL, timeout: 2.0, nameOverride: found.name)
            showToast("检测到回家 Wi-Fi，已自动切回局域网原画")
        }
    }

    func setRoutePreference(_ pref: RoutePreference) {
        Haptics.medium()
        flushCurrentPlaybackProgress()
        routePreference = pref
        Task {
            let ok = await connectAdaptive(showResultToast: true)
            if ok {
                feedReloadToken = UUID()
            }
        }
    }

    func saveLANAddress(_ lan: String) async -> Bool {
        lanServerURL = APIClient.normalize(lan)
        return await connectAdaptive(showResultToast: true)
    }

    func bootstrap() async {
        let hasAny = !lanServerURL.isEmpty || !serverURL.isEmpty || hasReadyDirectCloud
        guard hasAny else {
            showServerConnect = true
            return
        }
        let ok = await connectAdaptive(showResultToast: false)
        if !ok {
            showServerConnect = true
        }
    }

    // MARK: - Direct Cloud Mode (Zero LAN Overhead)

    private func releaseDirectCloudMemory() {
        dcStateLoaded = false
        dcWatchedIDs.removeAll()
        dcFavoriteIDs.removeAll()
        dcProgressMap.removeAll()
        dcCollectionProgress.removeAll()
        dcHistoryItems.removeAll()
        isDirectScanning = false
        directScanStatus = ""
        Task { await DirectCloudClient.shared.clearMemoryCache() }
    }

    private func ensureDirectLocalStateLoaded() {
        guard !dcStateLoaded else { return }
        dcStateLoaded = true
        if let w = UserDefaults.standard.stringArray(forKey: "sp_dc_watched") {
            dcWatchedIDs = Set(w)
        }
        if let f = UserDefaults.standard.stringArray(forKey: "sp_dc_favorites") {
            dcFavoriteIDs = Set(f)
        }
        if let p = UserDefaults.standard.dictionary(forKey: "sp_dc_progress") as? [String: Double] {
            dcProgressMap = p
        }
        if let cpData = UserDefaults.standard.data(forKey: "sp_dc_colProgress"),
           let decoded = try? JSONDecoder().decode([String: CollectionProgressEntry].self, from: cpData) {
            dcCollectionProgress = decoded
        }
        if let hData = UserDefaults.standard.data(forKey: "sp_dc_history"),
           let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: hData) {
            dcHistoryItems = decoded
        }
    }

    private func persistDirectAccounts() {
        if let data = try? JSONEncoder().encode(directAccounts) {
            UserDefaults.standard.set(data, forKey: "sp_dc_accounts")
        }
    }

    private func persistDirectFolders() {
        if let data = try? JSONEncoder().encode(directFolders) {
            UserDefaults.standard.set(data, forKey: "sp_dc_folders")
        }
    }

    private func persistDirectLocalState() {
        UserDefaults.standard.set(Array(dcWatchedIDs), forKey: "sp_dc_watched")
        UserDefaults.standard.set(Array(dcFavoriteIDs), forKey: "sp_dc_favorites")
        UserDefaults.standard.set(dcProgressMap, forKey: "sp_dc_progress")
        if let cpData = try? JSONEncoder().encode(dcCollectionProgress) {
            UserDefaults.standard.set(cpData, forKey: "sp_dc_colProgress")
        }
        if let hData = try? JSONEncoder().encode(dcHistoryItems) {
            UserDefaults.standard.set(hData, forKey: "sp_dc_history")
        }
    }

    func saveDirectAccount(_ account: DirectCloudAccount) {
        if let idx = directAccounts.firstIndex(where: { $0.id == account.id }) {
            directAccounts[idx] = account
        } else {
            directAccounts.append(account)
        }
        persistDirectAccounts()
    }

    func removeDirectAccount(id: String) {
        let removedFolderIds = directFolders.filter { $0.accountId == id }.map(\.id)
        directAccounts.removeAll { $0.id == id }
        directFolders.removeAll { $0.accountId == id }
        persistDirectAccounts()
        persistDirectFolders()
        Task {
            for fid in removedFolderIds {
                await DirectCloudClient.shared.clearDiskCache(for: fid)
            }
        }
        if activeRoute == .directCloud {
            Task { _ = await enterDirectCloudMode(forceRescan: false, showResultToast: false) }
        }
    }

    func addDirectFolder(accountId: String, name: String, folderIdOrPath: String) {
        if directFolders.contains(where: { $0.accountId == accountId && $0.folderIdOrPath == folderIdOrPath }) {
            showToast("该文件夹已在播放列表中")
            return
        }
        let folder = DirectCloudFolder(accountId: accountId, name: name, folderIdOrPath: folderIdOrPath, enabled: true)
        directFolders.append(folder)
        persistDirectFolders()
        showToast("已添加直连文件夹：\(name)")
    }

    func addDirectFolders(accountId: String, folders: [(idOrPath: String, name: String)]) -> Int {
        var added = 0
        for item in folders {
            if !directFolders.contains(where: { $0.accountId == accountId && $0.folderIdOrPath == item.idOrPath }) {
                directFolders.append(DirectCloudFolder(accountId: accountId, name: item.name, folderIdOrPath: item.idOrPath, enabled: true))
                added += 1
            }
        }
        if added > 0 {
            persistDirectFolders()
            showToast("已批量添加 \(added) 个直连文件夹")
        } else {
            showToast("所选文件夹均已在播放列表中")
        }
        return added
    }

    func toggleDirectFolder(id: String) {
        guard let idx = directFolders.firstIndex(where: { $0.id == id }) else { return }
        directFolders[idx].enabled.toggle()
        persistDirectFolders()
        if activeRoute == .directCloud {
            Task { _ = await enterDirectCloudMode(forceRescan: false, showResultToast: false) }
        }
    }

    func removeDirectFolder(id: String) {
        directFolders.removeAll { $0.id == id }
        persistDirectFolders()
        Task { await DirectCloudClient.shared.clearDiskCache(for: id) }
        if activeRoute == .directCloud {
            Task { _ = await enterDirectCloudMode(forceRescan: false, showResultToast: false) }
        }
    }

    func importDirectAccountsFromLANPC() async -> (ok: Bool, message: String) {
        guard activeRoute == .lan, !lanServerURL.isEmpty else {
            return (false, "请先在局域网内连接电脑端 TikTokLAN")
        }
        do {
            let resp = try await api.exportDirectAccounts()
            guard resp.ok, let incoming = resp.accounts, !incoming.isEmpty else {
                return (false, resp.error ?? "电脑端 rclone.conf 未检测到可导入的 Google Drive 或 WebDAV")
            }
            var added = 0
            var updated = 0
            for dto in incoming {
                guard let kind = DirectCloudKind(rawValue: dto.kind) else { continue }
                let candidate = DirectCloudAccount(
                    name: dto.name,
                    kind: kind,
                    clientId: dto.clientId ?? "",
                    clientSecret: dto.clientSecret ?? "",
                    refreshToken: dto.refreshToken ?? "",
                    rootFolderId: dto.rootFolderId ?? "",
                    teamDrive: dto.teamDrive ?? "",
                    webdavURL: dto.webdavURL ?? "",
                    username: dto.username ?? "",
                    password: dto.password ?? ""
                )
                if let idx = directAccounts.firstIndex(where: {
                    $0.kind == candidate.kind && $0.name.caseInsensitiveCompare(candidate.name) == .orderedSame
                }) {
                    var merged = candidate
                    merged.id = directAccounts[idx].id
                    directAccounts[idx] = merged
                    updated += 1
                } else {
                    directAccounts.append(candidate)
                    added += 1
                }
            }
            persistDirectAccounts()
            if added > 0 || updated > 0 {
                let msg = "导入成功：新增 \(added) 个，更新 \(updated) 个网盘账号"
                showToast(msg)
                return (true, msg)
            }
            return (false, "未找到可识别的网盘凭证")
        } catch {
            return (false, "导入失败：请确认电脑端已升级至新版且处于同一局域网")
        }
    }

    func enterDirectCloudMode(forceRescan: Bool, showResultToast: Bool = true) async -> Bool {
        let enabledFolders = directFolders.filter { f in
            f.enabled && directAccounts.contains(where: { $0.id == f.accountId })
        }
        guard !enabledFolders.isEmpty else {
            if showResultToast {
                showToast(directAccounts.isEmpty ? "请先添加直连网盘账号" : "请先为直连网盘选择要播放的文件夹")
            }
            showDirectCloudSetup = true
            return false
        }

        syncTimer?.invalidate()
        syncTimer = nil
        ensureDirectLocalStateLoaded()

        activeRoute = .directCloud
        serverName = "外网直连网盘"
        hasFFmpeg = false
        hasRclone = false
        isConnected = true
        showServerConnect = false
        cloudReady = true
        isLoading = true
        isDirectScanning = true
        defer {
            isLoading = false
            isDirectScanning = false
            directScanStatus = ""
            cloudScanning = false
        }

        let accMap = Dictionary(uniqueKeysWithValues: directAccounts.map { ($0.id, $0) })
        let folderIds = enabledFolders.map(\.id)

        var collected: [VideoItem] = []
        var foldersToScan: [DirectCloudFolder] = []

        if forceRescan {
            foldersToScan = enabledFolders
        } else {
            let cached = await DirectCloudClient.shared.loadCachedVideos(for: folderIds)
            collected = cached.videos
            let missingSet = Set(cached.missingFolderIds)
            foldersToScan = enabledFolders.filter { missingSet.contains($0.id) }
        }

        // Instant 0ms display of cached videos before scanning any newly-added uncached folders!
        if !collected.isEmpty && !foldersToScan.isEmpty {
            applyDirectCloudVideos(collected, resetFeed: true)
        }

        var firstError: String? = nil
        for folder in foldersToScan {
            guard let acc = accMap[folder.accountId] else { continue }
            directScanStatus = "正在连接 \(acc.name) / \(folder.name)..."
            cloudScanning = true
            do {
                let scanned = try await DirectCloudClient.shared.scanFolder(
                    account: acc,
                    folder: folder,
                    maxVideos: 2000
                ) { [weak self] msg in
                    Task { @MainActor [weak self] in
                        self?.directScanStatus = msg
                    }
                }
                collected.append(contentsOf: scanned)
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }

        applyDirectCloudVideos(collected, resetFeed: true)

        if showResultToast {
            if let err = firstError, collected.isEmpty {
                showToast("直连扫描失败：\(err)")
            } else {
                let cacheTag = foldersToScan.isEmpty ? "（缓存秒开）" : ""
                showToast("外网直连就绪：共 \(allVideos.count) 个视频\(cacheTag)")
            }
        }
        return true
    }

    private func applyDirectCloudVideos(_ rawVideos: [VideoItem], resetFeed: Bool) {
        ensureDirectLocalStateLoaded()
        var hydrated = rawVideos
        var colAllWatched: [String: Bool] = [:]

        for i in hydrated.indices {
            let id = hydrated[i].id
            let w = dcWatchedIDs.contains(id)
            hydrated[i].watched = w
            hydrated[i].favorite = dcFavoriteIDs.contains(id)
            if let p = dcProgressMap[id] {
                hydrated[i].progress = p
            }
            if hydrated[i].isCollection {
                let cid = hydrated[i].safeCollectionId
                let prev = colAllWatched[cid] ?? true
                colAllWatched[cid] = prev && w
            }
        }
        for i in hydrated.indices where hydrated[i].isCollection {
            hydrated[i].collectionWatched = colAllWatched[hydrated[i].safeCollectionId] ?? false
        }

        allVideos = hydrated
        collectionProgress = dcCollectionProgress
        historyItems = dcHistoryItems
        cloudReady = true
        recomputeCleanableCache()
        rebuildFeed(resetIndex: resetFeed)
    }

    // MARK: - Playback History

    func recordCurrentVideoHistory() {
        guard isConnected, let v = currentVideo else { return }
        let pos = max(currentTime, resumePosition(for: v))
        let dur = duration > 0 ? duration : v.duration
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            let key = v.isCollection ? "col:\(v.safeCollectionId)" : "vid:\(v.id)"
            let entry = HistoryEntry(
                key: key,
                isCollection: v.isCollection,
                videoId: v.id,
                videoName: v.name,
                collectionId: v.safeCollectionId,
                collectionName: v.safeCollectionName,
                collectionType: v.collectionType ?? "",
                seasonLabel: v.safeSeasonLabel,
                episodeIndex: v.episodeIndex ?? 1,
                collectionCount: v.collectionCount ?? 1,
                sourceType: "directCloud",
                folder: v.folder,
                position: pos,
                duration: dur,
                playedAt: Int64(Date().timeIntervalSince1970),
                explicitlyDeleted: false,
                status: "available",
                thumbUrl: ""
            )
            dcHistoryItems.removeAll { $0.key == key }
            dcHistoryItems.insert(entry, at: 0)
            if dcHistoryItems.count > 80 { dcHistoryItems = Array(dcHistoryItems.prefix(80)) }
            historyItems = dcHistoryItems
            persistDirectLocalState()
            return
        }
        Task {
            try? await api.recordHistory(id: v.id, position: pos, duration: dur)
        }
    }

    func refreshHistory() async {
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            historyItems = dcHistoryItems
            return
        }
        guard isConnected, !serverURL.isEmpty else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let resp = try await api.fetchHistory()
            historyItems = resp.history ?? []
            if let cr = resp.cloudReady { cloudReady = cr }
            if let cs = resp.cloudScanning { cloudScanning = cs }
        } catch {}
    }

    func clearHistory(key: String? = nil) async {
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            if let key {
                dcHistoryItems.removeAll { $0.key == key }
            } else {
                dcHistoryItems = []
                showToast("已清空直连播放历史")
            }
            historyItems = dcHistoryItems
            persistDirectLocalState()
            return
        }
        do {
            try await api.clearHistory(key: key)
            if let key {
                historyItems.removeAll { $0.key == key }
            } else {
                historyItems = []
                showToast("已清空播放历史")
            }
        } catch {
            showToast("清理历史失败")
        }
    }

    func playFromHistory(_ entry: HistoryEntry) {
        if entry.isDeleted {
            Haptics.light()
            showToast("该视频已被删除")
            return
        }
        if entry.isLoading {
            Haptics.light()
            showToast("网盘目录加载中，请稍候片刻")
            return
        }

        // Locate target video (or collection's last episode / first episode)
        var target = allVideos.first(where: { $0.id == entry.videoId })
        if target == nil && entry.isCollection && !entry.collectionId.isEmpty {
            let eps = allVideos
                .filter { $0.safeCollectionId == entry.collectionId }
                .sorted { Self.compareEpisodeOrder($0, $1) }
            target = eps.first
        }
        guard var found = target else {
            showToast("视频尚未加载完成，请稍后重试")
            return
        }
        if entry.position >= 5.0 {
            found.progress = entry.position
            if let idx = allVideos.firstIndex(where: { $0.id == found.id }) {
                allVideos[idx].progress = entry.position
            }
            if let idx = feedVideos.firstIndex(where: { $0.id == found.id }) {
                feedVideos[idx].progress = entry.position
            }
        }
        Haptics.light()
        showControlSheet = false
        jumpToVideo(found)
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
        guard activeRoute == .lan, isConnected, !serverURL.isEmpty else { return }
        // Avoid background polling churn while user is actively interacting with the Settings sheet
        if showControlSheet { return }
        do {
            // Ultra-lightweight 200-byte change check via /api/info!
            let info = try await api.probeServerInfo(baseURL: serverURL, timeout: 3.0)
            let newScan = info.cloudScanning ?? false
            let newReady = info.cloudReady ?? !newScan
            if cloudScanning != newScan { cloudScanning = newScan }
            let readyChanged = (cloudReady != newReady)
            if readyChanged { cloudReady = newReady }

            let countChanged = info.totalVideos != allVideos.count
            if !countChanged && !allVideos.isEmpty {
                if readyChanged { recomputeCleanableCache() }
                return
            }

            let resp = try await api.fetchVideos(quick: true)
            let incoming = resp.videos ?? []
            let newRoots = resp.rootDirs ?? []
            let newCfgs = resp.rcloneConfigs ?? []
            let newSrcs = resp.rcloneSources ?? []
            let newFf = resp.hasFfmpeg ?? false
            let newRc = resp.hasRclone ?? false

            if rootDirs != newRoots { rootDirs = newRoots }
            if rcloneConfigs != newCfgs { rcloneConfigs = newCfgs }
            if rcloneSources != newSrcs { rcloneSources = newSrcs }
            if hasFFmpeg != newFf { hasFFmpeg = newFf }
            if hasRclone != newRc { hasRclone = newRc }

            let oldIDs = Set(allVideos.map(\.id))
            let changed = incoming.count != allVideos.count || incoming.contains(where: { !oldIDs.contains($0.id) })
            if let cp = resp.collectionProgress, cp != collectionProgress {
                collectionProgress = cp
            }
            if changed {
                allVideos = incoming
                recomputeCleanableCache()
                if feedVideos.isEmpty && !incoming.isEmpty {
                    rebuildFeed(resetIndex: true)
                }
            } else if readyChanged {
                recomputeCleanableCache()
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
        cloudReady = resp.cloudReady ?? !cloudScanning
        recomputeCleanableCache()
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
            case .watched: return v.isCollection ? v.isCollectionFullyWatched : v.watched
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
        recordCurrentVideoHistory()
        announceResumeIfNeeded(for: currentVideo)
        prefetchNextCloudVideo()
    }

    func resumePosition(for video: VideoItem?) -> Double {
        guard let video else { return 0 }
        let dur = video.duration
        if dur > 0 && dur < 60.0 { return 0 }

        var pos = liveProgressCache[video.id] ?? (video.progress ?? 0)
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
        hud.currentTime = position
        if dur > 0 {
            if abs(hud.duration - dur) > 0.5 {
                hud.duration = dur
            }
            // Only write duration back to @Published feedVideos ONCE when it was previously unknown (0)
            if feedVideos.indices.contains(currentIndex), feedVideos[currentIndex].duration <= 0 {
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
                if activeRoute == .directCloud {
                    ensureDirectLocalStateLoaded()
                    dcProgressMap.removeValue(forKey: video.id)
                    dcCollectionProgress = collectionProgress
                    persistDirectLocalState()
                } else {
                    Task {
                        try? await api.saveProgress(id: video.id, position: position, duration: dur, watchSeconds: watchedSec, clear: false)
                    }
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
        // Store in non-publishing live cache so mid-playback ticks NEVER trigger full-sheet SwiftUI redraws!
        liveProgressCache[video.id] = rounded
        if forceFlush {
            if let idx = allVideos.firstIndex(where: { $0.id == video.id }) { allVideos[idx].progress = rounded }
            if let idx = feedVideos.firstIndex(where: { $0.id == video.id }) { feedVideos[idx].progress = rounded }
            if video.isCollection {
                collectionProgress[video.safeCollectionId] = CollectionProgressEntry(
                    videoId: video.id,
                    position: rounded,
                    updatedAt: Int64(Date().timeIntervalSince1970)
                )
            }
        }
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            dcProgressMap[video.id] = rounded
            if video.isCollection {
                dcCollectionProgress[video.safeCollectionId] = CollectionProgressEntry(
                    videoId: video.id,
                    position: rounded,
                    updatedAt: Int64(Date().timeIntervalSince1970)
                )
            }
            persistDirectLocalState()
        } else {
            Task {
                try? await api.saveProgress(id: video.id, position: rounded, duration: dur, watchSeconds: watchedSec, clear: false)
            }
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
            recordCurrentVideoHistory()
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
            recordCurrentVideoHistory()
            announceResumeIfNeeded(for: video)
            prefetchNextCloudVideo()
        }
    }

    func prefetchNextCloudVideo() {
        guard activeRoute == .lan else { return }
        let nextIdx = currentIndex + 1
        if feedVideos.indices.contains(nextIdx), feedVideos[nextIdx].isCloud, !feedVideos[nextIdx].isDirectCloud {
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
        recordCurrentVideoHistory()
        announceResumeIfNeeded(for: currentVideo)
        prefetchNextCloudVideo()
    }

    func markWatched(id: String, watched: Bool, applyCollection: Bool = false) {
        let itemColId = allVideos.first(where: { $0.id == id })?.safeCollectionId ?? ""

        if applyCollection && !itemColId.isEmpty {
            for i in allVideos.indices where allVideos[i].safeCollectionId == itemColId {
                allVideos[i].watched = watched
                allVideos[i].collectionWatched = watched
            }
            for i in feedVideos.indices where feedVideos[i].safeCollectionId == itemColId {
                feedVideos[i].watched = watched
                feedVideos[i].collectionWatched = watched
            }
        } else {
            if let idx = allVideos.firstIndex(where: { $0.id == id }) {
                allVideos[idx].watched = watched
            }
            if let idx = feedVideos.firstIndex(where: { $0.id == id }) {
                feedVideos[idx].watched = watched
            }
            if !itemColId.isEmpty {
                let allW = allVideos.filter { $0.safeCollectionId == itemColId }.allSatisfy(\.watched)
                for i in allVideos.indices where allVideos[i].safeCollectionId == itemColId {
                    allVideos[i].collectionWatched = allW
                }
                for i in feedVideos.indices where feedVideos[i].safeCollectionId == itemColId {
                    feedVideos[i].collectionWatched = allW
                }
            }
        }

        recomputeCleanableCache()
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            if applyCollection && !itemColId.isEmpty {
                for v in allVideos where v.safeCollectionId == itemColId {
                    if watched { dcWatchedIDs.insert(v.id) } else { dcWatchedIDs.remove(v.id) }
                }
            } else {
                if watched { dcWatchedIDs.insert(id) } else { dcWatchedIDs.remove(id) }
            }
            persistDirectLocalState()
        } else {
            Task {
                _ = try? await api.markWatched(id: id, watched: watched, applyCollection: applyCollection)
            }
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

        recomputeCleanableCache()
        if activeRoute == .directCloud {
            ensureDirectLocalStateLoaded()
            if v.isCollection {
                let cid = v.safeCollectionId
                for item in allVideos where item.safeCollectionId == cid {
                    if target { dcFavoriteIDs.insert(item.id) } else { dcFavoriteIDs.remove(item.id) }
                }
            } else {
                if target { dcFavoriteIDs.insert(v.id) } else { dcFavoriteIDs.remove(v.id) }
            }
            persistDirectLocalState()
        } else {
            Task {
                _ = try? await api.markFavorite(id: v.id, favorite: target)
            }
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
        if activeRoute == .directCloud {
            let targets: [VideoItem] = v.isCollection
                ? allVideos.filter { $0.safeCollectionId == v.safeCollectionId }
                : [v]
            var deletedSet = Set<String>()
            for item in targets {
                guard let accId = item.directAccountId,
                      let acc = directAccounts.first(where: { $0.id == accId }) else { continue }
                do {
                    try await DirectCloudClient.shared.deleteVideo(account: acc, video: item)
                    await DirectCloudClient.shared.removeCachedVideo(id: item.id)
                    deletedSet.insert(item.id)
                } catch {
                    showToast("网盘删除失败：\(error.localizedDescription)")
                }
            }
            guard !deletedSet.isEmpty else { return }
            ensureDirectLocalStateLoaded()
            allVideos.removeAll { deletedSet.contains($0.id) }
            feedVideos.removeAll { deletedSet.contains($0.id) }
            for did in deletedSet {
                dcWatchedIDs.remove(did)
                dcFavoriteIDs.remove(did)
                dcProgressMap.removeValue(forKey: did)
                subtitleDelays.removeValue(forKey: did)
                liveProgressCache.removeValue(forKey: did)
            }
            if v.isCollection {
                dcCollectionProgress.removeValue(forKey: v.safeCollectionId)
                collectionProgress.removeValue(forKey: v.safeCollectionId)
                subtitleDelays.removeValue(forKey: "col:\(v.safeCollectionId)")
            }
            persistDirectLocalState()
            UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
            recomputeCleanableCache()
            if currentIndex >= feedVideos.count {
                currentIndex = max(0, feedVideos.count - 1)
            }
            resetActiveViewTracking()
            prepareSubtitlesForCurrentVideo()
            feedReloadToken = UUID()
            showControlSheet = false
            showCollectionSheet = false
            Haptics.success()
            showToast(v.isCollection ? "已从网盘删除整个合集（\(deletedSet.count) 集）" : "已从网盘删除该文件")
            return
        }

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
                liveProgressCache.removeValue(forKey: did)
            }
            if v.isCollection {
                collectionProgress.removeValue(forKey: v.safeCollectionId)
                subtitleDelays.removeValue(forKey: "col:\(v.safeCollectionId)")
            }
            UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
            recomputeCleanableCache()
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
        if activeRoute == .directCloud {
            let targets = cleanableWatchedVideos
            guard !targets.isEmpty else { return }
            var deletedIds = Set<String>()
            var freedBytes: Int64 = 0
            for item in targets {
                guard let accId = item.directAccountId,
                      let acc = directAccounts.first(where: { $0.id == accId }) else { continue }
                if (try? await DirectCloudClient.shared.deleteVideo(account: acc, video: item)) != nil {
                    await DirectCloudClient.shared.removeCachedVideo(id: item.id)
                    deletedIds.insert(item.id)
                    freedBytes += item.size
                }
            }
            ensureDirectLocalStateLoaded()
            allVideos.removeAll { deletedIds.contains($0.id) }
            for did in deletedIds {
                dcWatchedIDs.remove(did)
                dcProgressMap.removeValue(forKey: did)
                subtitleDelays.removeValue(forKey: did)
            }
            persistDirectLocalState()
            UserDefaults.standard.set(subtitleDelays, forKey: "sp_subDelays")
            recomputeCleanableCache()
            rebuildFeed(resetIndex: true)
            Haptics.success()
            let mb = Double(freedBytes) / 1_048_576.0
            showToast(String(format: "已从网盘清理 %d 个已看视频 (%.1f MB)", deletedIds.count, mb))
            return
        }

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
        if activeRoute == .directCloud {
            _ = await enterDirectCloudMode(forceRescan: true, showResultToast: true)
            return
        }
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
