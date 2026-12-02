import SwiftUI

struct SubtitleSheetView: View {
    @EnvironmentObject var store: AppStore

    private let colorSwatches: [(name: String, hex: String, color: Color)] = [
        ("纯白", "#FFFFFF", .white),
        ("暖黄", "#FFE066", Color(red: 1.0, green: 0.88, blue: 0.40)),
        ("天青", "#66E0FF", Color(red: 0.40, green: 0.88, blue: 1.0)),
        ("柔绿", "#80F29D", Color(red: 0.50, green: 0.95, blue: 0.62)),
        ("淡粉", "#FFA6C9", Color(red: 1.0, green: 0.65, blue: 0.79))
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // Launch Floating Live Time Calibrator CTA
                    Button {
                        Haptics.medium()
                        store.showSubtitleSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                                store.showSubtitleSyncOverlay = true
                            }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "waveform.and.magnifyingglass")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.cyan)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(.cyan.opacity(0.2)))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("可视化听声时间校准")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                                Text("边看视频边校准 · 听声踩点 / 选句对齐 / 阻尼滚轮")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.7))
                            }

                            Spacer()

                            VStack(alignment: .trailing, spacing: 2) {
                                Text(formatSubDelay(store.currentSubtitleDelay))
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(abs(store.currentSubtitleDelay) > 0.005 ? .orange : .cyan)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                        }
                        .padding(14)
                        .liquidGlass(cornerRadius: 20, tint: .cyan.opacity(0.18), borderOpacity: 0.42)
                    }
                    .buttonStyle(.plain)

                    // Subtitle Tracks (Embedded + Auto-matched External)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("字幕轨道（内封 + 外挂自动识别）", systemImage: "captions.bubble.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Text("\(store.activeSubtitleTracks.count) 条")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.5))
                        }

                        let anySelected = store.activeSubtitleTracks.contains(where: \.selected)

                        trackRow(
                            title: "关闭字幕",
                            badge: nil,
                            isSelected: !anySelected
                        ) {
                            Haptics.light()
                            store.selectSubtitleTrack(sid: 0)
                        }

                        if store.activeSubtitleTracks.isEmpty {
                            Text("当前视频未检测到内封或同目录匹配的外挂字幕")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            ForEach(store.activeSubtitleTracks) { track in
                                trackRow(
                                    title: track.displayTitle,
                                    badge: track.isExternal ? "外挂" : "内封",
                                    isSelected: track.selected
                                ) {
                                    Haptics.light()
                                    store.selectSubtitleTrack(sid: track.id)
                                    // If user picks an external track, load its cues for Pick-Line-to-Sync
                                    if track.isExternal,
                                       let v = store.currentVideo,
                                       let matched = v.externalSubtitles.first(where: { track.title.contains($0.label) || (track.externalFilename?.contains($0.id) ?? false) }) ?? v.externalSubtitles.first {
                                        store.loadExternalCues(for: matched)
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)

                    // Subtitle Appearance Settings
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Label("字幕外观设置", systemImage: "textformat.size")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Button("恢复默认") {
                                Haptics.light()
                                store.subtitleStyle = .default
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.cyan)
                        }

                        // Font Size
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("字体大小")
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                                Text("\(Int(round(store.subtitleStyle.scale * 100)))%")
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.cyan)
                            }
                            Slider(value: $store.subtitleStyle.scale, in: 0.5...2.0, step: 0.05)
                                .tint(.cyan)
                        }

                        Divider().opacity(0.18)

                        // Bold Toggle
                        Toggle(isOn: $store.subtitleStyle.bold) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("字体加粗")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("提升暗场与高亮画面中的字幕清晰度")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.52))
                            }
                        }
                        .tint(.cyan)

                        Divider().opacity(0.18)

                        // Color Swatches
                        VStack(alignment: .leading, spacing: 8) {
                            Text("字幕颜色")
                                .font(.system(size: 13, weight: .semibold))
                            HStack(spacing: 12) {
                                ForEach(colorSwatches, id: \.hex) { item in
                                    let active = store.subtitleStyle.colorHex.caseInsensitiveCompare(item.hex) == .orderedSame
                                    Button {
                                        Haptics.light()
                                        store.subtitleStyle.colorHex = item.hex
                                    } label: {
                                        VStack(spacing: 4) {
                                            Circle()
                                                .fill(item.color)
                                                .frame(width: 28, height: 28)
                                                .overlay(
                                                    Circle()
                                                        .strokeBorder(active ? Color.cyan : Color.white.opacity(0.3), lineWidth: active ? 3 : 1)
                                                )
                                            Text(item.name)
                                                .font(.system(size: 10, weight: active ? .bold : .regular))
                                                .foregroundStyle(active ? .cyan : .white.opacity(0.65))
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        Divider().opacity(0.18)

                        // Background Style
                        VStack(alignment: .leading, spacing: 8) {
                            Text("背景与描边")
                                .font(.system(size: 13, weight: .semibold))
                            Picker("背景样式", selection: $store.subtitleStyle.backgroundStyle) {
                                ForEach(SubtitleBackgroundStyle.allCases) { bg in
                                    Text(bg.title).tag(bg)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        Divider().opacity(0.18)

                        // Vertical Position
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("垂直位置（底部 → 顶部）")
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                                Text("\(store.subtitleStyle.position)%")
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.cyan)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.subtitleStyle.position) },
                                    set: { store.subtitleStyle.position = Int($0.rounded()) }
                                ),
                                in: 15...100,
                                step: 1
                            )
                            .tint(.cyan)
                        }

                        Divider().opacity(0.18)

                        // Override ASS Style
                        Toggle(isOn: $store.subtitleStyle.overrideAssStyle) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("覆盖 ASS 特效字幕样式")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("开启后强制让字号/颜色/背景对 .ass 字幕生效")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.52))
                            }
                        }
                        .tint(.cyan)
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color.black.opacity(0.72).ignoresSafeArea())
            .navigationTitle("字幕与样式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        store.showSubtitleSheet = false
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
            }
        }
    }

    private func trackRow(title: String, badge: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? .cyan : .white.opacity(0.4))

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.82))
                    .lineLimit(1)

                Spacer()

                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(badge == "外挂" ? .cyan : .purple)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill((badge == "外挂" ? Color.cyan : Color.purple).opacity(0.2)))
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.cyan.opacity(0.14) : Color.white.opacity(0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
