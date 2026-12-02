import SwiftUI

struct CollectionSheetView: View {
    @EnvironmentObject var store: AppStore
    @State private var confirmDeleteCollection: Bool = false

    private struct SeasonGroup: Identifiable {
        let id: String
        let title: String
        let order: Int
        let episodes: [VideoItem]
    }

    var body: some View {
        let episodes = store.episodesForCurrentCollection()
        let cur = store.currentVideo
        let isSeries = cur?.isSeries ?? false
        let isFav = cur?.favorite ?? false
        let allWatched = !episodes.isEmpty && episodes.allSatisfy(\.watched)

        NavigationStack {
            VStack(spacing: 12) {
                // Header Summary Card
                if let cur {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isSeries ? "tv.fill" : "square.stack.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.cyan)
                                .frame(width: 42, height: 42)
                                .liquidGlass(cornerRadius: 12, tint: .cyan.opacity(0.22))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(cur.safeCollectionName)
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)

                                let totalBytes = episodes.reduce(Int64(0)) { $0 + $1.size }
                                let sizeStr = formatBytes(totalBytes)
                                Text("\(isSeries ? "剧集合集" : "文件夹合集") · 共 \(episodes.count) 集 · \(sizeStr)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            Spacer()
                        }

                        // Collection-wide Quick Actions
                        HStack(spacing: 8) {
                            Button {
                                store.toggleCurrentFavorite()
                            } label: {
                                Label(isFav ? "已收藏合集" : "收藏合集", systemImage: isFav ? "heart.fill" : "heart")
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(isFav ? Color(red: 1.0, green: 0.22, blue: 0.37) : Color.white.opacity(0.16))

                            Button {
                                store.markWatched(id: cur.id, watched: !allWatched, applyCollection: true)
                                Haptics.light()
                                store.showToast(!allWatched ? "已将整个合集标为已看" : "已将整个合集恢复为未看")
                            } label: {
                                Label(allWatched ? "全部未看" : "全部已看", systemImage: allWatched ? "arrow.uturn.backward" : "checkmark.circle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.bordered)

                            Button(role: .destructive) {
                                confirmDeleteCollection = true
                            } label: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(red: 0.9, green: 0.18, blue: 0.3))
                        }
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.18)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }

                // Scrollable Episodes / Seasons List
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if isSeries {
                                ForEach(buildSeasonGroups(episodes)) { grp in
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            Text(grp.title)
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(grp.order >= 9999 ? .orange : .cyan)
                                            if grp.order >= 9999 {
                                                Text("特别篇 · 末尾播放")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.orange.opacity(0.9))
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(Capsule().fill(.orange.opacity(0.18)))
                                            }
                                            Spacer()
                                            Text("\(grp.episodes.count) 集")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.white.opacity(0.5))
                                        }
                                        .padding(.horizontal, 4)
                                        .padding(.top, 4)

                                        ForEach(grp.episodes) { ep in
                                            episodeRow(ep, isCurrent: ep.id == cur?.id)
                                                .id(ep.id)
                                        }
                                    }
                                }
                            } else {
                                ForEach(episodes) { ep in
                                    episodeRow(ep, isCurrent: ep.id == cur?.id)
                                        .id(ep.id)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                    }
                    .onAppear {
                        if let curId = cur?.id {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                withAnimation {
                                    proxy.scrollTo(curId, anchor: .center)
                                }
                            }
                        }
                    }
                }
            }
            .background(Color.black.opacity(0.72).ignoresSafeArea())
            .navigationTitle("合集选集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        store.showCollectionSheet = false
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
            }
            .alert("永久删除整个合集？", isPresented: $confirmDeleteCollection) {
                Button("取消", role: .cancel) {}
                Button("删除全部 \(episodes.count) 集", role: .destructive) {
                    Task { await store.deleteCurrentVideo() }
                }
            } message: {
                if let cur {
                    Text("将永久删除合集「\(cur.safeCollectionName)」的全部 \(episodes.count) 个视频及外挂字幕，并自动清理空文件夹（不会误删其他合集）。")
                }
            }
        }
    }

    private func episodeRow(_ ep: VideoItem, isCurrent: Bool) -> some View {
        Button {
            Haptics.light()
            store.jumpToVideo(ep)
            store.showCollectionSheet = false
        } label: {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isCurrent ? Color.cyan.opacity(0.28) : Color.white.opacity(0.08))
                        .frame(width: 38, height: 34)
                    if isCurrent {
                        Image(systemName: "waveform")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.cyan)
                    } else {
                        Text("\(ep.episodeIndex ?? 1)")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(ep.watched ? .white.opacity(0.45) : .white.opacity(0.9))
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(ep.name)
                        .font(.system(size: 13, weight: isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? .cyan : (ep.watched ? .white.opacity(0.55) : .white))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 8) {
                        Text(ep.formattedSize)
                        if !ep.externalSubtitles.isEmpty {
                            Label("\(ep.externalSubtitles.count) 字幕", systemImage: "captions.bubble.fill")
                                .foregroundStyle(.cyan.opacity(0.85))
                        }
                        if ep.watched {
                            Text("已看")
                                .foregroundStyle(.green.opacity(0.8))
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                }

                Spacer()

                if isCurrent {
                    Text("播放中")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(.cyan.opacity(0.18)))
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isCurrent ? Color.cyan.opacity(0.12) : Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isCurrent ? Color.cyan.opacity(0.55) : Color.white.opacity(0.08), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func buildSeasonGroups(_ episodes: [VideoItem]) -> [SeasonGroup] {
        var map: [String: (order: Int, list: [VideoItem])] = [:]
        for ep in episodes {
            let label = ep.safeSeasonLabel.isEmpty ? "正片" : ep.safeSeasonLabel
            let ord = ep.seasonOrder ?? 0
            if var existing = map[label] {
                existing.list.append(ep)
                map[label] = existing
            } else {
                map[label] = (order: ord, list: [ep])
            }
        }
        return map.map { SeasonGroup(id: $0.key, title: $0.key, order: $0.value.order, episodes: $0.value.list) }
            .sorted { a, b in
                if a.order != b.order { return a.order < b.order }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
