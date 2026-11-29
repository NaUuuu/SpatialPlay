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
                    LinearGradient(colors: [.black.opacity(0.50), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 110)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.66)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 170)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Double-tap Heart Bursts
            ForEach(heartBursts) { burst in
                HeartBurstView(point: burst.point)
            }

            // Center Pause Glyph
            if store.isPaused && !store.feedVideos.isEmpty {
                Image(systemName: "play.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 72, height: 72)
                    .liquidGlass(cornerRadius: 36, tint: .white.opacity(0.14))
                    .allowsHitTesting(false)
                    .transition(.scale(scale: 0.82).combined(with: .opacity))
            }

            // Minimalist Main HUD
            if !shouldHideHUD {
                VStack(spacing: 0) {
                    topBar
                        .padding(.top, 6)
                        .padding(.horizontal, 14)

                    Spacer()

                    HStack(alignment: .bottom, spacing: 12) {
                        if store.handMode == .left {
                            sideRail
                            Spacer(minLength: 8)
                            bottomMetaBlock(alignment: .trailing)
                        } else {
                            bottomMetaBlock(alignment: .leading)
                            Spacer(minLength: 8)
                            sideRail
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)

                    hairlineScrubber
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                }
                .transition(.opacity)
            } else if store.isCleanMode {
                // Single subtle restore button when in Pure Clean Mode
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
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 40, height: 40)
                                .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.10))
                        }
                        .opacity(0.48)
                        if store.handMode == .left { Spacer() }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 34)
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
                    .padding(.top, 56)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                } else if let toast = store.toastMessage {
                    Text(toast)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.14))
                        .padding(.top, 56)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if store.isScrubbing {
                    let sign = store.scrubDeltaSec >= 0 ? "+" : ""
                    Text("\(formatSeconds(store.scrubPreviewTime)) / \(formatSeconds(store.duration))  (\(sign)\(Int(store.scrubDeltaSec))s)")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.16))
                        .padding(.bottom, 92)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }
            }
            .allowsHitTesting(false)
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
        .sheet(isPresented: $store.showServerConnect) {
            ServerConnectView()
                .environmentObject(store)
                .interactiveDismissDisabled(!store.isConnected && store.serverURL.isEmpty)
        }
    }

    // MARK: - Top Minimalist Bar (Only 2 Elements)

    private var topBar: some View {
        ZStack {
            HStack(spacing: 2) {
                ForEach([VideoFilter.unwatched, .favorite, .all]) { f in
                    Button {
                        store.setFilter(f)
                    } label: {
                        Text(f.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(store.currentFilter == f ? .white : .white.opacity(0.65))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(
                                        store.currentFilter == f
                                        ? (f == .favorite ? Color(red: 1.0, green: 0.22, blue: 0.37).opacity(0.55) : Color.white.opacity(0.24))
                                        : Color.clear
                                    )
                            )
                    }
                }
            }
            .padding(3)
            .liquidGlass(cornerRadius: 999, tint: .white.opacity(0.10))

            HStack {
                if store.handMode == .right { Spacer() }
                Button {
                    Haptics.light()
                    store.activeSheetTab = .sources
                    store.showControlSheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .liquidGlass(cornerRadius: 18, tint: .white.opacity(0.10))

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
                }
                if store.handMode == .left { Spacer() }
            }
        }
    }

    // MARK: - Minimalist 4-Glyph Side Rail

    private var sideRail: some View {
        let isFav = store.currentVideo?.favorite ?? false
        return VStack(spacing: 18) {
            railButton(
                icon: isFav ? "heart.fill" : "heart",
                label: isFav ? "已收藏" : "收藏",
                tint: isFav ? Color(red: 1.0, green: 0.22, blue: 0.37) : .white,
                activeTint: isFav ? Color(red: 1.0, green: 0.22, blue: 0.37).opacity(0.32) : .white.opacity(0.08)
            ) {
                store.toggleCurrentFavorite()
            }

            railButton(
                icon: store.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                label: store.isMuted ? "静音" : "有声",
                tint: store.isMuted ? .yellow : .white,
                activeTint: store.isMuted ? .orange.opacity(0.22) : .white.opacity(0.08)
            ) {
                Haptics.light()
                store.isMuted.toggle()
            }

            railButton(
                icon: store.isLandscapeMode ? "rectangle.portrait" : "rectangle.landscape.rotate",
                label: store.isLandscapeMode ? "竖屏" : "横屏",
                tint: .white,
                activeTint: store.isLandscapeMode ? .cyan.opacity(0.26) : .white.opacity(0.08)
            ) {
                store.toggleLandscape()
            }

            railButton(
                icon: "ellipsis",
                label: "更多",
                tint: .white,
                activeTint: .white.opacity(0.08)
            ) {
                Haptics.light()
                store.activeSheetTab = .controls
                store.showControlSheet = true
            }
        }
    }

    private func railButton(
        icon: String,
        label: String,
        tint: Color,
        activeTint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 2)
                    .frame(width: 44, height: 44)
                    .liquidGlass(cornerRadius: 22, tint: activeTint, borderOpacity: 0.22)

                Text(label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Minimal Bottom Info Block

    private func bottomMetaBlock(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 5) {
            if let video = store.currentVideo {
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

                    Text("\(store.currentIndex + 1)/\(store.feedVideos.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.76))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(.black.opacity(0.32)))
                }

                Text(video.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.85), radius: 4, y: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
    }

    // MARK: - Hairline Interactive Scrubber

    private var hairlineScrubber: some View {
        GeometryReader { geo in
            let progress = store.duration > 0 ? min(1, max(0, store.currentTime / store.duration)) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.25))
                    .frame(height: store.isScrubbing ? 6 : 3)

                Capsule()
                    .fill(.white.opacity(0.95))
                    .frame(width: max(0, geo.size.width * progress), height: store.isScrubbing ? 6 : 3)

                if store.isScrubbing {
                    Circle()
                        .fill(.white)
                        .frame(width: 14, height: 14)
                        .shadow(color: .white.opacity(0.8), radius: 6)
                        .offset(x: max(0, min(geo.size.width - 14, geo.size.width * progress - 7)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard store.duration > 0 else { return }
                        if !store.isScrubbing {
                            store.isScrubbing = true
                            Haptics.light()
                        }
                        let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        let target = ratio * store.duration
                        store.scrubDeltaSec = target - store.currentTime
                        store.scrubPreviewTime = target
                        store.currentTime = target
                        store.onRequestSeek?(target, false)
                    }
                    .onEnded { value in
                        guard store.duration > 0 else { return }
                        let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        let target = ratio * store.duration
                        store.currentTime = target
                        store.onRequestSeek?(target, true)
                        store.isScrubbing = false
                        Haptics.light()
                    }
            )
        }
        .frame(height: 22)
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: store.isConnected ? "film.stack" : "wifi.exclamationmark")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 72, height: 72)
                .liquidGlass(cornerRadius: 36, tint: .white.opacity(0.12))

            Text(store.isConnected ? "当前列表没有可播放视频" : "尚未连接到电脑服务端")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)

            Text(store.isConnected ? "可切换顶部筛选、添加本地或 Rclone 网盘目录" : "请确认 Windows 电脑已运行 TikTokLAN.exe")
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

                    Button("片源与网盘") {
                        store.activeSheetTab = .sources
                        store.showControlSheet = true
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .liquidGlass(cornerRadius: 999, tint: .blue.opacity(0.32))
                } else {
                    Button("搜索并连接电脑") {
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
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, store.isLandscapeMode else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                landscapeHUDVisible = false
            }
        }
    }
}
