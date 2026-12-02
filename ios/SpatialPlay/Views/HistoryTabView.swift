import SwiftUI
import UIKit

/// Fast in-memory LRU cache for extracted video frame thumbnails so switching back to History is 0ms instant!
private final class ThumbnailImageCache {
    static let shared = ThumbnailImageCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 160
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()

    func image(for url: URL) -> UIImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func set(_ img: UIImage, for url: URL) {
        let cost = Int(img.size.width * img.size.height * img.scale * 4)
        cache.setObject(img, forKey: url.absoluteString as NSString, cost: cost)
    }
}

private struct CachedThumbView: View {
    let url: URL?
    let isCollection: Bool
    @State private var loadedImage: UIImage? = nil

    var body: some View {
        Group {
            if let img = loadedImage ?? (url.flatMap { ThumbnailImageCache.shared.image(for: $0) }) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color.white.opacity(0.12), Color.white.opacity(0.04)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: isCollection ? "square.stack.fill" : "film")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
        }
        .task(id: url?.absoluteString ?? "") {
            guard let url else { return }
            if let cached = ThumbnailImageCache.shared.image(for: url) {
                loadedImage = cached
                return
            }
            var req = URLRequest(url: url)
            req.cachePolicy = .returnCacheDataElseLoad
            req.timeoutInterval = 18
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let img = UIImage(data: data) {
                ThumbnailImageCache.shared.set(img, for: url)
                loadedImage = img
            }
        }
    }
}

struct HistoryTabView: View {
    @EnvironmentObject var store: AppStore
    @State private var confirmClearAll: Bool = false
    @State private var lastAutoRefreshAt: Date = .distantPast

    var body: some View {
        LazyVStack(spacing: 10) {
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
                    Task {
                        lastAutoRefreshAt = Date()
                        await store.refreshHistory()
                    }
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
            .sheetCardStyle(cornerRadius: 18, tint: .white.opacity(0.07), borderOpacity: 0.16)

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
                ForEach(store.historyItems) { entry in
                    historyRow(entry)
                }
            }
        }
        .task {
            if store.historyItems.isEmpty || Date().timeIntervalSince(lastAutoRefreshAt) > 4.0 {
                lastAutoRefreshAt = Date()
                await store.refreshHistory()
            }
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
                ZStack(alignment: .bottomLeading) {
                    CachedThumbView(
                        url: store.api.thumbURL(for: entry.videoId),
                        isCollection: entry.isCollection
                    )
                    .frame(width: 112, height: 68)
                    .clipped()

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
                            Rectangle()
                                .fill(.white.opacity(0.28))
                                .frame(width: 112, height: 3)
                                .overlay(alignment: .leading) {
                                    Rectangle()
                                        .fill(Color.cyan)
                                        .frame(width: 112 * entry.progressRatio, height: 3)
                                }
                        }
                    }

                    if entry.isCollection {
                        VStack {
                            HStack {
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
                                Spacer()
                            }
                            Spacer()
                        }
                    }
                }
                .frame(width: 112, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.7)
                )
                .opacity(entry.isDeleted ? 0.45 : 1.0)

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
            .sheetCardStyle(cornerRadius: 15, tint: .white.opacity(entry.isDeleted ? 0.03 : 0.07), borderOpacity: entry.isDeleted ? 0.06 : 0.12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
