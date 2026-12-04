import SwiftUI

struct ControlSheetView: View {
    @EnvironmentObject var store: AppStore
    @State private var newLocalDir: String = ""
    @State private var confirmDeleteCurrent: Bool = false
    @State private var confirmDeleteWatched: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // Ultra-responsive custom segmented bar (instant zero-lag tab switch)
                HStack(spacing: 4) {
                    ForEach(SheetTab.allCases) { tab in
                        let selected = (store.activeSheetTab == tab)
                        Button {
                            guard store.activeSheetTab != tab else { return }
                            Haptics.selection()
                            store.activeSheetTab = tab
                        } label: {
                            Text(tab.rawValue)
                                .font(.system(size: 13, weight: selected ? .bold : .semibold))
                                .foregroundStyle(selected ? .white : .white.opacity(0.65))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(selected ? Color.white.opacity(0.22) : Color.clear)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.08)))
                .padding(.horizontal, 16)
                .padding(.top, 8)

                ScrollView {
                    LazyVStack(spacing: 14) {
                        switch store.activeSheetTab {
                        case .controls:
                            controlsTab
                        case .history:
                            HistoryTabView()
                                .environmentObject(store)
                        case .sources:
                            sourcesTab
                        case .cleanup:
                            cleanupTab
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
            }
            .background(Color.black.opacity(0.65).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(store.serverName.isEmpty ? "SpatialPlay 控制中心" : store.serverName)
                        .font(.system(size: 15, weight: .bold))
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        store.showControlSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            store.showServerConnect = true
                        }
                    } label: {
                        Label("线路/地址", systemImage: store.activeRoute == .directCloud ? "icloud.fill" : "desktopcomputer")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        store.showControlSheet = false
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
            }
            .alert((store.currentVideo?.isCollection ?? false) ? "确定永久删除整个合集？" : "确定永久删除当前视频？", isPresented: $confirmDeleteCurrent) {
                Button("取消", role: .cancel) {}
                Button("永久删除", role: .destructive) {
                    Task { await store.deleteCurrentVideo() }
                }
            } message: {
                if let v = store.currentVideo {
                    if v.isCollection {
                        let cnt = v.collectionCount ?? store.episodesForCurrentCollection().count
                        Text("将永久删除合集「\(v.safeCollectionName)」的全部 \(cnt) 个视频及外挂字幕，并自动清理空文件夹。")
                    } else {
                        Text("\(v.isCloud ? "【网盘源文件】" : "【本地文件】")\(v.name)")
                    }
                }
            }
            .alert("确认一键清理已看视频？", isPresented: $confirmDeleteWatched) {
                Button("取消", role: .cancel) {}
                Button("全部永久删除", role: .destructive) {
                    Task { await store.deleteAllWatched() }
                }
            } message: {
                let list = store.cleanableWatchedVideos
                let cloudCnt = list.filter(\.isCloud).count
                Text("将永久删除 \(list.count) 个视频（含网盘 \(cloudCnt) 个，涉及已看合集将整套删除并清理空文件夹），已收藏内容已自动保护。")
            }
        }
    }

    // MARK: - Tab 1: iOS Control Center Tiles & Preferences

    private var controlsTab: some View {
        let curVideo = store.currentVideo
        let isWatched = curVideo?.watched ?? false
        let isSmooth = curVideo.map { store.smoothVideoIDs.contains($0.id) } ?? false
        let isCol = curVideo?.isCollection ?? false

        return VStack(spacing: 14) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                controlTile(
                    icon: store.isCleanMode ? "eye.slash.fill" : "sparkles",
                    title: "清爽纯享",
                    active: store.isCleanMode
                ) {
                    Haptics.light()
                    store.isCleanMode.toggle()
                    store.showControlSheet = false
                }

                controlTile(
                    icon: store.fillMode == .fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: store.fillMode.title,
                    active: store.fillMode == .fill
                ) {
                    Haptics.light()
                    store.fillMode = (store.fillMode == .fit) ? .fill : .fit
                }

                controlTile(icon: "shuffle", title: "换一批", active: false) {
                    store.reshuffle()
                    store.showControlSheet = false
                }

                controlTile(
                    icon: "captions.bubble.fill",
                    title: "字幕与样式",
                    active: !store.activeSubtitleTracks.isEmpty
                ) {
                    Haptics.light()
                    store.showControlSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        store.showSubtitleSheet = true
                    }
                }

                controlTile(
                    icon: "waveform.and.magnifyingglass",
                    title: "字幕校准",
                    active: abs(store.currentSubtitleDelay) > 0.005
                ) {
                    Haptics.light()
                    store.showControlSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            store.showSubtitleSyncOverlay = true
                        }
                    }
                }

                controlTile(
                    icon: (curVideo?.isSeries ?? false) ? "tv.fill" : "square.stack.fill",
                    title: isCol ? "合集选集" : "单集视频",
                    active: isCol
                ) {
                    if isCol {
                        Haptics.light()
                        store.showControlSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            store.showCollectionSheet = true
                        }
                    } else {
                        store.showToast("当前视频不属于子文件夹合集")
                    }
                }

                controlTile(
                    icon: isWatched ? "checkmark.circle.fill" : "checkmark.circle",
                    title: isCol ? (isWatched ? "合集已看" : "合集标已看") : (isWatched ? "已看" : "标为已看"),
                    active: isWatched
                ) {
                    store.toggleCurrentWatched()
                }

                controlTile(
                    icon: "bolt.fill",
                    title: isSmooth ? "1080p流畅" : "MPV原画",
                    active: isSmooth
                ) {
                    store.toggleSmoothModeForCurrent()
                }

                controlTile(icon: "trash.fill", title: isCol ? "删除合集" : "删除当前", active: false, destructive: true) {
                    if store.currentVideo != nil {
                        confirmDeleteCurrent = true
                    }
                }
            }

            // Adaptive / Manual Route Switcher Card (LAN vs Mobile Direct Cloud)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(store.activeRoute == .lan ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text("当前线路：\(store.activeRoute == .lan ? "局域网原画直连" : "外网直连网盘（免电脑）")")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    if store.isSwitchingRoute || store.isDirectScanning {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Button("管理直连网盘") {
                            store.showControlSheet = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                store.showDirectCloudSetup = true
                            }
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.cyan)
                    }
                }

                Picker("线路切换", selection: Binding(
                    get: { store.routePreference },
                    set: { store.setRoutePreference($0) }
                )) {
                    ForEach(RoutePreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 6) {
                    Image(systemName: store.activeRoute == .lan ? "bolt.shield.fill" : "icloud.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(store.activeRoute == .lan ? .green : .orange)
                    Text(
                        store.activeRoute == .lan
                        ? "局域网模式下手机直连网盘已完全休眠，零额外性能开销"
                        : "已直连 \(store.directFolders.filter(\.enabled).count) 个选定网盘目录（不依赖电脑开机）"
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.62))
                }
            }
            .padding(13)
            .sheetCardStyle(cornerRadius: 20, tint: store.activeRoute == .directCloud ? .orange.opacity(0.14) : .white.opacity(0.08), borderOpacity: 0.22)

            VStack(spacing: 0) {
                prefRow(title: "查看已看列表", subtitle: "单独浏览历史已看视频") {
                    Button("只看已看") {
                        store.setFilter(.watched)
                        store.showControlSheet = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider().opacity(0.2)

                prefRow(title: "跨源播放顺序", subtitle: "混合本地与全部网盘目录") {
                    Button(store.playOrder.title) {
                        store.cyclePlayOrder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider().opacity(0.2)

                prefRow(title: "禁止已播视频重复", subtitle: "刷过的视频不再重复出现") {
                    Toggle("", isOn: Binding(
                        get: { store.forbidRepeat },
                        set: { val in
                            store.forbidRepeat = val
                            store.rebuildFeed(resetIndex: false)
                        }
                    ))
                    .labelsHidden()
                }

                Divider().opacity(0.2)

                prefRow(title: "单手交互位置", subtitle: "同步切换侧边栏与横屏方向") {
                    Button(store.handMode.title) {
                        Haptics.light()
                        store.handMode = (store.handMode == .right) ? .left : .right
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider().opacity(0.2)

                prefRow(title: "长按屏幕快进倍速", subtitle: "按住视频画面时的加速倍率") {
                    Button(String(format: "%.1fx", store.longPressSpeed)) {
                        store.cycleLongPressSpeed()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)
        }
    }

    private func controlTile(
        icon: String,
        title: String,
        active: Bool,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(destructive ? Color(red: 1.0, green: 0.45, blue: 0.55) : .white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .sheetCardStyle(
                cornerRadius: 18,
                tint: destructive
                    ? Color.red.opacity(0.18)
                    : (active ? Color.cyan.opacity(0.26) : Color.white.opacity(0.09)),
                borderOpacity: active ? 0.45 : 0.16
            )
        }
        .buttonStyle(.plain)
    }

    private func prefRow<Control: View>(title: String, subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            control()
        }
        .padding(.vertical, 11)
    }

    // MARK: - Tab 2: Sources & Rclone Cloud Drives

    private var sourcesTab: some View {
        VStack(spacing: 14) {
            if store.activeRoute == .directCloud {
                DirectCloudManagerSection()
                    .environmentObject(store)
            } else {
                // Quick banner to configure Mobile Direct Cloud (1-tap LAN credential import!)
                HStack(spacing: 10) {
                    Image(systemName: "icloud.and.arrow.down.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外网手机直连网盘（免电脑）")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                        Text("可一键导入电脑 rclone.conf，外出时自动切直连")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Spacer()
                    Button("配置") {
                        store.showControlSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            store.showDirectCloudSetup = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                }
                .padding(13)
                .sheetCardStyle(cornerRadius: 20, tint: .orange.opacity(0.10), borderOpacity: 0.24)

                RcloneManagerView()
                    .environmentObject(store)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("本地电脑视频目录", systemImage: "folder.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.82))
                        Spacer()
                        Button("扫描本地") {
                            Task { await store.rescanServer(includeCloud: false) }
                        }
                        .font(.system(size: 12, weight: .semibold))
                    }

                    if store.rootDirs.isEmpty {
                        Text("尚未添加本地文件夹")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.5))
                    } else {
                        ForEach(store.rootDirs, id: \.self) { dir in
                            HStack {
                                Text(dir)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button("移除") {
                                    Task {
                                        if let res = try? await store.api.manageLocalDir(action: "remove", dir: dir), res.ok {
                                            await store.refreshVideos(resetFeed: false)
                                        }
                                    }
                                }
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.red.opacity(0.9))
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("输入电脑本地路径 如 D:\\Videos", text: $newLocalDir)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                        Button("添加") {
                            let d = newLocalDir.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !d.isEmpty else { return }
                            Task {
                                if let res = try? await store.api.manageLocalDir(action: "add", dir: d) {
                                    if res.ok {
                                        newLocalDir = ""
                                        await store.refreshVideos(resetFeed: false)
                                        store.showToast("已添加本地目录")
                                    } else {
                                        store.showToast(res.error ?? "路径无效")
                                    }
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(14)
                .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)
            }
        }
    }

    // MARK: - Tab 3: Cleanup Watched (Top-Placed Delete CTA + Lazy List for 120fps)

    private var cleanupTab: some View {
        let cleanable = store.cleanableWatchedVideos
        let entries = store.cleanableEntries
        let totalMB = Double(store.cleanableWatchedBytes) / 1_048_576.0

        return LazyVStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("仅列已全部看完的未收藏内容（含未看集的合集不会出现）")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                        Text(String(format: "%d 项 · %d 个视频 (%.1f MB)", entries.count, cleanable.count, totalMB))
                            .font(.system(size: 17, weight: .bold))
                    }
                    Spacer()
                    Button("全部重扫") {
                        Task { await store.rescanServer(includeCloud: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                // Prominent Delete CTA pinned cleanly at the TOP above the list!
                Button(role: .destructive) {
                    confirmDeleteWatched = true
                } label: {
                    Label(
                        cleanable.isEmpty ? "暂无可清理的已看视频" : "一键永久删除所有已看（\(cleanable.count) 个文件）",
                        systemImage: "trash.fill"
                    )
                    .font(.system(size: 14, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 1.0, green: 0.22, blue: 0.37))
                .disabled(cleanable.isEmpty)
            }
            .padding(14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)

            if entries.isEmpty {
                Text("所有未收藏的已看视频已清理完毕")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ForEach(entries) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: entry.isCollection ? "square.stack.fill" : (entry.isCloud ? "icloud.fill" : "folder.fill"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(entry.isCollection ? .cyan : (entry.isCloud ? .blue : .white.opacity(0.75)))
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            Text("\(entry.subtitle) · \(entry.formattedSize)")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("保留") {
                            Haptics.light()
                            store.markWatched(id: entry.sampleVideoId, watched: false, applyCollection: entry.isCollection)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(10)
                    .sheetCardStyle(cornerRadius: 14, tint: .white.opacity(0.07), borderOpacity: 0.12)
                }
            }
        }
    }
}
