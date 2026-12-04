import SwiftUI

struct MainFeedView: View {
    @EnvironmentObject var store: AppStore
    @State private var heartBursts: [HeartBurstItem] = []
    @State private var landscapeHUDVisible: Bool = true
    @State private var landscapeFadeTask: Task<Void, Never>?

    private var shouldHideHUD: Bool {
        store.isCleanMode || (store.isLandscapeMode && !landscapeHUDVisible)
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscapeLayout = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                // Native UIKit TikTok-Physics Paging Feed + MPVKit Video Engine
                if !store.feedVideos.isEmpty {
                    FeedPagerView(
                        onDoubleTapHeart: { pt in
                            spawnHeart(at: pt)
                        },
                        onAnyTouchInLandscape: {
                            bumpLandscapeHUD()
                        }
                    )
                    .ignoresSafeArea()
                } else {
                    emptyStateView
                }

                // Subtle Cinematic Top/Bottom Vignettes
                if !shouldHideHUD {
                    VStack {
                        LinearGradient(colors: [.black.opacity(0.46), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: isLandscapeLayout ? 76 : 110)
                        Spacer()
                        LinearGradient(colors: [.clear, .black.opacity(0.64)], startPoint: .top, endPoint: .bottom)
                            .frame(height: isLandscapeLayout ? 110 : 168)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Double-tap Heart Bursts
                ForEach(heartBursts) { burst in
                    HeartBurstView(point: burst.point)
                }

                // Center Pause Glyph OR Live Loading Progress + Network Speed Capsule (isolated observer)
                PlaybackCenterOverlayView(
                    hud: store.hud,
                    isPaused: store.isPaused,
                    hasVideos: !store.feedVideos.isEmpty
                )

                // Minimalist Main HUD (Generous hit targets so taps NEVER fall through to video)
                if store.showSubtitleSyncOverlay {
                    VStack {
                        Spacer()
                        SubtitleSyncOverlayView(hud: store.hud)
                            .environmentObject(store)
                            .padding(.horizontal, isLandscapeLayout ? 48 : 14)
                            .padding(.bottom, isLandscapeLayout ? 10 : 18)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !shouldHideHUD {
                    VStack(spacing: 0) {
                        topBar(compact: isLandscapeLayout)
                            .padding(.top, isLandscapeLayout ? 4 : 6)
                            .padding(.horizontal, isLandscapeLayout ? 20 : 14)

                        Spacer(minLength: 4)

                        HStack(alignment: .bottom, spacing: 12) {
                            if store.handMode == .left {
                                sideRail(compact: isLandscapeLayout)
                                Spacer(minLength: 8)
                                bottomMetaBlock(alignment: .trailing)
                            } else {
                                bottomMetaBlock(alignment: .leading)
                                Spacer(minLength: 8)
                                sideRail(compact: isLandscapeLayout)
                            }
                        }
                        .padding(.horizontal, isLandscapeLayout ? 22 : 14)
                        .padding(.bottom, isLandscapeLayout ? 10 : 16)

                        HairlineScrubberView(
                            hud: store.hud,
                            isCloud: store.currentVideo?.isCloud ?? false,
                            onSeek: { target, exact in
                                store.onRequestSeek?(target, exact)
                            }
                        )
                        .padding(.horizontal, isLandscapeLayout ? 22 : 14)
                        .padding(.bottom, isLandscapeLayout ? 4 : 6)
                    }
                    .transition(.opacity)
                } else if store.isCleanMode {
                    VStack {
                        Spacer()
                        HStack {
                            if store.handMode == .right { Spacer() }
                            Button {
                                Haptics.light()
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    store.isCleanMode = false
                                }
                            } label: {
                                Image(systemName: "eye")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .frame(width: 44, height: 44)
                                    .liquidGlass(cornerRadius: 22, tint: .white.opacity(0.12))
                                    .frame(width: 56, height: 56)
                                    .background(Color.black.opacity(0.001))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(0.55)
                            if store.handMode == .left { Spacer() }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 30)
                    }
                }

                // Floating Status Capsules (Speed Boost, Scrub Bubble, Toast)
                VStack {
                    if store.isSpeedBoosting {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text(String(format: "%.1fx 快进中", store.longPressSpeed))
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .liquidGlass(cornerRadius: 999, tint: .cyan.opacity(0.22))
                        .padding(.top, isLandscapeLayout ? 48 : 56)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                    } else if let toast = store.toastMessage {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.14))
                            .padding(.top, isLandscapeLayout ? 48 : 56)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    Spacer()

                    ScrubBubbleOverlayView(hud: store.hud, isLandscapeLayout: isLandscapeLayout)
                }
                .allowsHitTesting(false)
            }
        }
        .onChange(of: store.isLandscapeMode) { landscape in
            if landscape {
                bumpLandscapeHUD()
            } else {
                landscapeFadeTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) {
                    landscapeHUDVisible = true
                }
            }
        }
        .sheet(isPresented: $store.showControlSheet) {
            ControlSheetView()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showCollectionSheet) {
            CollectionSheetView()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showSubtitleSheet) {
            SubtitleSheetView()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showServerConnect) {
            ServerConnectView()
                .environmentObject(store)
                .interactiveDismissDisabled(!store.isConnected && store.serverURL.isEmpty && !store.hasReadyDirectCloud)
        }
        .sheet(isPresented: $store.showDirectCloudSetup) {
            DirectCloudSetupSheet()
                .environmentObject(store)
        }
    }

    // MARK: - Top Minimalist Bar (Only 2 Elements)

    private func topBar(compact: Bool) -> some View {
        ZStack {
            HStack(spacing: 2) {
                ForEach([VideoFilter.unwatched, .favorite, .all]) { f in
                    Button {
                        bumpLandscapeHUD()
                        store.setFilter(f)
                    } label: {
                        Text(f.title)
                            .font(.system(size: compact ? 12 : 13, weight: .semibold))
                            .foregroundStyle(store.currentFilter == f ? .white : .white.opacity(0.68))
                            .padding(.horizontal, compact ? 12 : 15)
                            .padding(.vertical, compact ? 6 : 8)
                            .background(
                                Capsule()
                                    .fill(
                                        store.currentFilter == f
                                        ? (f == .favorite ? Color(red: 1.0, green: 0.22, blue: 0.37).opacity(0.55) : Color.white.opacity(0.24))
                                        : Color.black.opacity(0.001)
                                    )
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.10))

            HStack {
                if store.handMode == .right { Spacer() }
                Button {
                    bumpLandscapeHUD()
                    Haptics.light()
                    store.activeSheetTab = .sources
                    store.showControlSheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.12))

                        let cnt = store.cleanableWatchedVideos.count
                        if cnt > 0 {
                            Text(cnt > 99 ? "99+" : "\(cnt)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(Capsule().fill(Color(red: 1.0, green: 0.22, blue: 0.37)))
                                .offset(x: 4, y: -4)
                        }
                    }
                    .frame(width: 50, height: 46)
                    .background(Color.black.opacity(0.001))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if store.handMode == .left { Spacer() }
            }
        }
    }

    // MARK: - Minimalist 4-Glyph Side Rail (Adaptive & Large Solid Hit Targets)

    private func sideRail(compact: Bool) -> some View {
        let isFav = store.currentVideo?.favorite ?? false
        return VStack(spacing: compact ? 6 : 14) {
            railButton(
                icon: isFav ? "heart.fill" : "heart",
                label: isFav ? "已收藏" : "收藏",
                tint: isFav ? Color(red: 1.0, green: 0.22, blue: 0.37) : .white,
                activeTint: isFav ? Color(red: 1.0, green: 0.22, blue: 0.37).opacity(0.32) : .white.opacity(0.10),
                compact: compact
            ) {
                bumpLandscapeHUD()
                store.toggleCurrentFavorite()
            }

            railButton(
                icon: store.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                label: store.isMuted ? "静音" : "有声",
                tint: store.isMuted ? .yellow : .white,
                activeTint: store.isMuted ? .orange.opacity(0.24) : .white.opacity(0.10),
                compact: compact
            ) {
                bumpLandscapeHUD()
                Haptics.light()
                store.isMuted.toggle()
            }

            railButton(
                icon: store.isLandscapeMode ? "rectangle.portrait" : "rectangle.landscape.rotate",
                label: store.isLandscapeMode ? "竖屏" : "横屏",
                tint: .white,
                activeTint: store.isLandscapeMode ? .cyan.opacity(0.28) : .white.opacity(0.10),
                compact: compact
            ) {
                store.toggleLandscape()
            }

            railButton(
                icon: "ellipsis",
                label: "更多",
                tint: .white,
                activeTint: .white.opacity(0.12),
                compact: compact
            ) {
                landscapeFadeTask?.cancel()
                Haptics.light()
                store.activeSheetTab = .controls
                store.showControlSheet = true
            }
        }
        // Solid hit-test backing across the entire side rail column prevents accidental video pause
        .background(Color.black.opacity(0.001))
        .contentShape(Rectangle())
    }

    private func railButton(
        icon: String,
        label: String,
        tint: Color,
        activeTint: Color,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: compact ? 2 : 4) {
                Image(systemName: icon)
                    .font(.system(size: compact ? 18 : 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 2)
                    .frame(width: compact ? 40 : 46, height: compact ? 40 : 46)
                    .liquidGlass(cornerRadius: compact ? 20 : 23, tint: activeTint, borderOpacity: 0.24)

                Text(label)
                    .font(.system(size: compact ? 9 : 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
            }
            .frame(minWidth: compact ? 54 : 58, minHeight: compact ? 50 : 62)
            .background(Color.black.opacity(0.001))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Minimal Bottom Info Block (With Interactive Collection & Subtitle Pills)

    private func bottomMetaBlock(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 6) {
            if let video = store.currentVideo {
                // Tappable Collection Picker Pill (when video belongs to a subfolder or TV series collection)
                if video.isCollection {
                    Button {
                        bumpLandscapeHUD()
                        Haptics.light()
                        store.showCollectionSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: video.isSeries ? "tv.fill" : "square.stack.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.cyan)
                            Text(video.collectionBadgeText)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .liquidGlass(cornerRadius: 999, tint: .cyan.opacity(0.24), borderOpacity: 0.34)
                        .background(Color.black.opacity(0.001))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: video.isCloud ? "icloud.fill" : "folder.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(video.badgeText)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .liquidGlass(
                        cornerRadius: 999,
                        tint: video.isCloud ? .blue.opacity(0.28) : .white.opacity(0.12),
                        borderOpacity: 0.22
                    )
                    .allowsHitTesting(false)

                    Text("\(store.currentIndex + 1)/\(store.feedVideos.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.76))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(.black.opacity(0.32)))
                        .allowsHitTesting(false)

                    if store.activeRoute == .directCloud {
                        Button {
                            bumpLandscapeHUD()
                            Haptics.light()
                            store.activeSheetTab = .controls
                            store.showControlSheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "icloud.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("直连网盘")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .liquidGlass(cornerRadius: 999, tint: .orange.opacity(0.24), borderOpacity: 0.3)
                            .background(Color.black.opacity(0.001))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if !store.activeSubtitleTracks.isEmpty || !video.externalSubtitles.isEmpty {
                        Button {
                            bumpLandscapeHUD()
                            Haptics.light()
                            store.showSubtitleSheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "captions.bubble.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                if abs(store.currentSubtitleDelay) > 0.005 {
                                    Text(formatSubDelay(store.currentSubtitleDelay))
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                } else {
                                    Text("字幕")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                            }
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .liquidGlass(cornerRadius: 999, tint: .purple.opacity(0.28), borderOpacity: 0.26)
                            .background(Color.black.opacity(0.001))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text(video.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.85), radius: 4, y: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            if store.isDirectScanning {
                ProgressView()
                    .scaleEffect(1.3)
                    .tint(.cyan)
                    .frame(width: 72, height: 72)
                    .liquidGlass(cornerRadius: 36, tint: .cyan.opacity(0.16))

                Text("正在扫描直连网盘目录...")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)

                Text(store.directScanStatus.isEmpty ? "正在按需拉取选定文件夹（首次扫描后将自动缓存秒开）" : store.directScanStatus)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            } else {
                Image(systemName: store.isConnected ? "film.stack" : "wifi.exclamationmark")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 72, height: 72)
                    .liquidGlass(cornerRadius: 36, tint: .white.opacity(0.12))

                Text(store.isConnected ? "当前列表没有可播放视频" : "尚未连接到服务端或直连网盘")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)

                Text(store.isConnected ? "可切换顶部筛选、添加局域网目录或直连网盘文件夹" : "在家可连电脑端 TikTokLAN，外出可配置直连网盘")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.62))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                HStack(spacing: 10) {
                    if store.isConnected {
                        Button("查看全部") {
                            store.setFilter(.all)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.12))

                        Button(store.activeRoute == .directCloud ? "管理直连目录" : "片源与网盘") {
                            if store.activeRoute == .directCloud {
                                store.showDirectCloudSetup = true
                            } else {
                                store.activeSheetTab = .sources
                                store.showControlSheet = true
                            }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlass(cornerRadius: 999, tint: .blue.opacity(0.32))
                    } else {
                        Button("连接电脑 / 直连网盘") {
                            store.showServerConnect = true
                        }
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .liquidGlass(cornerRadius: 999, tint: .blue.opacity(0.36))
                    }
                }
            }
        }
    }

    private func spawnHeart(at point: CGPoint) {
        let item = HeartBurstItem(point: point)
        heartBursts.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
            heartBursts.removeAll { $0.id == item.id }
        }
    }

    private func bumpLandscapeHUD() {
        guard store.isLandscapeMode else { return }
        landscapeFadeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            landscapeHUDVisible = true
        }
        landscapeFadeTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, store.isLandscapeMode else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                landscapeHUDVisible = false
            }
        }
    }
}

// MARK: - Isolated High-Frequency HUD Micro-Views (Only these redraw on time/buffer ticks!)

private struct PlaybackCenterOverlayView: View {
    @ObservedObject var hud: PlaybackHUDState
    let isPaused: Bool
    let hasVideos: Bool

    var body: some View {
        if hud.isBuffering && !hud.isScrubbing && hasVideos {
            HStack(spacing: 10) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(0.95)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hud.bufferPercent > 0 && hud.bufferPercent < 100
                         ? "加载中 \(hud.bufferPercent)%"
                         : "缓冲加载中...")
                        .font(.system(size: 13, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text(formatTransferSpeed(hud.cacheSpeedBytesPerSec))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.cyan.opacity(0.95))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .liquidGlass(cornerRadius: 999, tint: .black.opacity(0.32), borderOpacity: 0.28)
            .allowsHitTesting(false)
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        } else if isPaused && hasVideos {
            Image(systemName: "play.fill")
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 72, height: 72)
                .liquidGlass(cornerRadius: 36, tint: .white.opacity(0.14))
                .allowsHitTesting(false)
                .transition(.scale(scale: 0.82).combined(with: .opacity))
        }
    }
}

private struct ScrubBubbleOverlayView: View {
    @ObservedObject var hud: PlaybackHUDState
    let isLandscapeLayout: Bool

    var body: some View {
        if hud.isScrubbing {
            let sign = hud.scrubDeltaSec >= 0 ? "+" : ""
            Text("\(formatSeconds(hud.scrubPreviewTime)) / \(formatSeconds(hud.duration))  (\(sign)\(Int(hud.scrubDeltaSec))s)")
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.16))
                .padding(.bottom, isLandscapeLayout ? 60 : 92)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
    }
}

private struct HairlineScrubberView: View {
    @ObservedObject var hud: PlaybackHUDState
    let isCloud: Bool
    let onSeek: (Double, Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            let progress = hud.duration > 0 ? min(1, max(0, hud.currentTime / hud.duration)) : 0
            let bufferedRatio = hud.duration > 0
                ? min(1, max(progress, (hud.currentTime + hud.bufferedDuration) / hud.duration))
                : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.22))
                    .frame(height: hud.isScrubbing ? 6 : 3)

                if bufferedRatio > progress {
                    Capsule()
                        .fill(.white.opacity(0.42))
                        .frame(width: max(0, geo.size.width * bufferedRatio), height: hud.isScrubbing ? 6 : 3)
                }

                Capsule()
                    .fill(.white.opacity(0.96))
                    .frame(width: max(0, geo.size.width * progress), height: hud.isScrubbing ? 6 : 3)

                if hud.isScrubbing {
                    Circle()
                        .fill(.white)
                        .frame(width: 14, height: 14)
                        .shadow(color: .white.opacity(0.8), radius: 6)
                        .offset(x: max(0, min(geo.size.width - 14, geo.size.width * progress - 7)))
                }
            }
            .frame(maxHeight: .infinity)
            .background(Color.black.opacity(0.001))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        guard hud.duration > 0 else { return }
                        if !hud.isScrubbing {
                            hud.isScrubbing = true
                            Haptics.light()
                        }
                        let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        let target = ratio * hud.duration
                        hud.scrubDeltaSec = target - hud.currentTime
                        hud.scrubPreviewTime = target
                        hud.currentTime = target
                        if !isCloud {
                            onSeek(target, false)
                        }
                    }
                    .onEnded { value in
                        guard hud.duration > 0 else { return }
                        let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        let target = ratio * hud.duration
                        hud.currentTime = target
                        if isCloud {
                            hud.isBuffering = true
                            hud.bufferPercent = 0
                        }
                        onSeek(target, !isCloud)
                        hud.isScrubbing = false
                        Haptics.light()
                    }
            )
        }
        .frame(height: 18)
    }
}
