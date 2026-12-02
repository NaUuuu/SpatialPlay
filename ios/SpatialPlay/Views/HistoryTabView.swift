import SwiftUI

struct HistoryTabView: View {
    @EnvironmentObject var store: AppStore
    @State private var confirmClearAll: Bool = false

    var body: some View {
        VStack(spacing: 12) {
            // Header Card
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("播放历史记录")
                        .font(.system(size: 15, weight: .bold))
                    Text(store.cloudScanning ? "网盘目录加载中，请勿误判状态..." : "点击记录可直接按上次进度续播")
                        .font(.system(size: 11))
                        .foregroundStyle(store.cloudScanning ? .cyan : .white.opacity(0.58))
                }
                Spacer()
                Button {
                    Task { await store.refreshHistory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !store.historyItems.isEmpty {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        Text("清空")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .liquidGlass(cornerRadius: 18, tint: .white.opacity(0.06), borderOpacity: 0.16)

            if store.isLoadingHistory && store.historyItems.isEmpty {
                ProgressView("加载历史记录...")
                    .tint(.cyan)
                    .padding(.vertical, 36)
            } else if store.historyItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("暂无播放历史")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Text("观看过的视频和合集会自动记录在这里并生成画面缩略图")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(store.historyItems) { entry in
                        historyRow(entry)
                    }
                }
            }
        }
        .onAppear {
            Task { await store.refreshHistory() }
        }
        .alert("确认清空全部播放历史？", isPresented: $confirmClearAll) {
            Button("取消", role: .cancel) {}
            Button("清空历史", role: .destructive) {
                Task { await store.clearHistory(key: nil) }
            }
        } message: {
            Text("仅清空历史展示记录，不会删除视频文件或已看标记。")
        }
    }

    private func historyRow(_ entry: HistoryEntry) -> some View {
        Button {
            store.playFromHistory(entry)
        } label: {
            HStack(spacing: 11) {
                // Extracted Video Frame Thumbnail (16:10) with Progress Bar Overlay
                ZStack(alignment: .bottomLeading) {
                    if let url = store.api.thumbURL(for: entry.videoId) {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .scaledToFill()
                            default:
                                placeholderThumb(entry)
                            }
                        }
                    } else {
                        placeholderThumb(entry)
                    }

                    // Bottom dark gradient + progress bar + timestamp
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        if entry.position >= 5.0 {
                            Text(entry.duration > 0 ? "\(formatSeconds(entry.position)) / \(formatSeconds(entry.duration))" : formatSeconds(entry.position))
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                        } else if entry.duration > 0 {
                            Text(formatSeconds(entry.duration))
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 5)
                        }

                        if entry.progressRatio > 0.01 {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(.white.opacity(0.28))
                                    Rectangle()
                                        .fill(Color.cyan)
                                        .frame(width: geo.size.width * entry.progressRatio)
                                }
                            }
                            .frame(height: 3)
                        }
                    }

                    // Top-left collection badge or deleted veil
                    VStack {
                        HStack {
                            if entry.isCollection {
                                HStack(spacing: 3) {
                                    Image(systemName: entry.isSeries ? "tv.fill" : "square.stack.fill")
                                        .font(.system(size: 8, weight: .bold))
                                    Text("合集")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.cyan.opacity(0.78)))
                                .padding(4)
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                }
                .frame(width: 112, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.7)
                )
                .opacity(entry.isDeleted ? 0.45 : 1.0)

                // Metadata Column
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.displayTitle)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(entry.isDeleted ? .white.opacity(0.5) : .white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text(entry.displaySubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if entry.isDeleted {
                            Text("已删除")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.52))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.red.opacity(0.22)))
                        } else if entry.isLoading {
                            HStack(spacing: 4) {
                                ProgressView().scaleEffect(0.6)
                                Text("网盘加载中")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.cyan.opacity(0.16)))
                        } else if entry.position >= 5.0 {
                            Text("续播 \(formatSeconds(entry.position))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.cyan)
                        }

                        Spacer()

                        Text(formatRelativeTime(entry.playedAt))
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(Color.white.opacity(entry.isDeleted ? 0.03 : 0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Color.white.opacity(entry.isDeleted ? 0.06 : 0.12), lineWidth: 0.7)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func placeholderThumb(_ entry: HistoryEntry) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color.white.opacity(0.12), Color.white.opacity(0.04)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: entry.isCollection ? "square.stack.fill" : "film")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.35))
        }
    }
}
