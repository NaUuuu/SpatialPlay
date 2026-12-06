import SwiftUI
import UIKit

/// Native UIKit vertical paging feed with TikTok-grade inertia, warm adjacent preloading,
/// and full-screen tactile gesture handling (tap, double-tap heart, horizontal scrub, long-press speed, pinch clean mode).
struct FeedPagerView: UIViewControllerRepresentable {
    @EnvironmentObject var store: AppStore
    var onDoubleTapHeart: (CGPoint) -> Void
    var onAnyTouchInLandscape: () -> Void

    func makeUIViewController(context: Context) -> FeedPagerViewController {
        let vc = FeedPagerViewController(store: store)
        vc.onDoubleTapHeart = onDoubleTapHeart
        vc.onAnyTouchInLandscape = onAnyTouchInLandscape
        return vc
    }

    func updateUIViewController(_ uiViewController: FeedPagerViewController, context: Context) {
        uiViewController.onDoubleTapHeart = onDoubleTapHeart
        uiViewController.onAnyTouchInLandscape = onAnyTouchInLandscape
        uiViewController.syncFromStore()
    }
}

final class VideoFeedCell: UICollectionViewCell {
    static let reuseID = "VideoFeedCell"
    let playerContainer = VideoSurfaceContainerView()
    var representedVideoId: String?
    var headerLoadTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        contentView.backgroundColor = .black
        playerContainer.frame = contentView.bounds
        playerContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(playerContainer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        headerLoadTask?.cancel()
        headerLoadTask = nil
        representedVideoId = nil
        playerContainer.clear()
    }
}

@MainActor
final class FeedPagerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate {
    private let store: AppStore
    private var collectionView: UICollectionView!
    private var lastReloadToken: UUID = UUID()
    private var lastJumpToken: UUID = UUID()
    private var lastReportedIndex: Int = 0
    private var lastLayoutSize: CGSize = .zero

    var onDoubleTapHeart: ((CGPoint) -> Void)?
    var onAnyTouchInLandscape: (() -> Void)?

    // Horizontal scrub state
    private var scrubStartPos: Double = 0
    private var scrubDuration: Double = 0
    private var lastSeekTimestamp: TimeInterval = 0

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .black
        collectionView.isPagingEnabled = true
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.decelerationRate = .fast
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(VideoFeedCell.self, forCellWithReuseIdentifier: VideoFeedCell.reuseID)
        view.addSubview(collectionView)

        store.onRequestSeek = { [weak self] seconds, exact in
            self?.store.markUserSought()
            self?.activeCell()?.playerContainer.seek(to: seconds, exact: exact)
        }
        store.onRequestSeekRelative = { [weak self] delta in
            self?.store.markUserSought()
            self?.activeCell()?.playerContainer.seekRelative(delta)
        }
        store.onRequestSelectSubtitle = { [weak self] sid in
            self?.activeCell()?.playerContainer.selectSubtitle(sid: sid)
        }
        store.onRequestSubtitleStyle = { [weak self] style in
            self?.activeCell()?.playerContainer.applySubtitleStyle(style)
        }
        store.onRequestSubtitleDelay = { [weak self] delay in
            self?.activeCell()?.playerContainer.setSubtitleDelay(delay)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        setupGestures()
    }

    @objc private func handleAppWillResignActive() {
        store.flushCurrentPlaybackProgress()
        activeCell()?.playerContainer.handleWillResignActive(currentPosition: store.currentTime)
    }

    @objc private func handleAppDidEnterBackground() {
        store.flushCurrentPlaybackProgress()
        activeCell()?.playerContainer.handleDidEnterBackground(currentPosition: store.currentTime)
    }

    @objc private func handleAppDidBecomeActive() {
        activeCell()?.playerContainer.handleDidBecomeActive()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyLayoutSize(view.bounds.size)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.applyLayoutSize(size)
        }, completion: { [weak self] _ in
            self?.applyLayoutSize(size)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                self?.syncVisibleCellSurfaces()
            }
        })
    }

    private func applyLayoutSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = abs(size.width - lastLayoutSize.width) > 0.5 || abs(size.height - lastLayoutSize.height) > 0.5
        guard changed else { return }
        lastLayoutSize = size

        collectionView.frame = CGRect(origin: .zero, size: size)
        if let flow = collectionView.collectionViewLayout as? UICollectionViewFlowLayout {
            flow.itemSize = size
            flow.invalidateLayout()
        } else {
            collectionView.collectionViewLayout.invalidateLayout()
        }
        collectionView.layoutIfNeeded()

        let targetY = CGFloat(store.currentIndex) * size.height
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        syncVisibleCellSurfaces()
    }

    private func syncVisibleCellSurfaces() {
        let size = collectionView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        for case let cell as VideoFeedCell in collectionView.visibleCells {
            if let ip = collectionView.indexPath(for: cell) {
                cell.frame = CGRect(x: 0, y: CGFloat(ip.item) * size.height, width: size.width, height: size.height)
            }
            cell.contentView.frame = cell.bounds
            cell.playerContainer.frame = cell.contentView.bounds
            cell.playerContainer.syncSurfaceLayout()
        }
    }

    func syncFromStore() {
        guard isViewLoaded else { return }

        if store.feedReloadToken != lastReloadToken {
            lastReloadToken = store.feedReloadToken
            lastJumpToken = store.jumpScrollToken
            lastReportedIndex = store.currentIndex
            VideoSurfaceContainerView.silenceAllExcept(nil)
            collectionView.reloadData()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.store.feedVideos.isEmpty {
                    let idx = min(self.store.currentIndex, self.store.feedVideos.count - 1)
                    let y = CGFloat(idx) * max(1, self.collectionView.bounds.height)
                    self.collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                    self.activateVisibleCell(at: idx)
                }
            }
            return
        }

        if store.jumpScrollToken != lastJumpToken {
            lastJumpToken = store.jumpScrollToken
            lastReportedIndex = store.currentIndex
            VideoSurfaceContainerView.silenceAllExcept(nil)
            if !store.feedVideos.isEmpty {
                let idx = min(self.store.currentIndex, store.feedVideos.count - 1)
                let y = CGFloat(idx) * max(1, collectionView.bounds.height)
                collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                DispatchQueue.main.async { [weak self] in
                    self?.activateVisibleCell(at: idx)
                }
            }
            return
        }

        // Propagate mute / fill mode / subtitle style changes live to active cell
        if let cell = activeCell() {
            cell.playerContainer.setMuted(store.isMuted)
            cell.playerContainer.setFillMode(store.fillMode)
        }
    }

    private func activeCell() -> VideoFeedCell? {
        let ip = IndexPath(item: store.currentIndex, section: 0)
        return collectionView.cellForItem(at: ip) as? VideoFeedCell
    }

    // MARK: - Gestures

    private func setupGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        singleTap.require(toFail: doubleTap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleHorizontalPan(_:)))
        pan.delegate = self

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: view)
            // Only claim predominantly horizontal pans; let vertical swipes go to UICollectionView paging
            return abs(v.x) > abs(v.y) * 1.35
        }
        return true
    }

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        onAnyTouchInLandscape?()
        guard let cell = activeCell() else { return }
        let paused = cell.playerContainer.togglePlayPause()
        store.isPaused = paused
        if paused {
            store.flushCurrentPlaybackProgress()
        }
        Haptics.light()
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        onAnyTouchInLandscape?()
        let pt = gr.location(in: view)
        onDoubleTapHeart?(pt)
        store.toggleCurrentFavorite(forceFavorite: true)
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard let cell = activeCell() else { return }
        switch gr.state {
        case .began:
            Haptics.medium()
            store.isSpeedBoosting = true
            cell.playerContainer.setPlaybackRate(store.longPressSpeed)
        case .ended, .cancelled, .failed:
            store.isSpeedBoosting = false
            cell.playerContainer.setPlaybackRate(1.0)
        default:
            break
        }
    }

    @objc private func handleHorizontalPan(_ gr: UIPanGestureRecognizer) {
        guard let cell = activeCell(), store.duration > 0 else { return }
        let width = max(200, view.bounds.width)
        let translation = gr.translation(in: view).x

        switch gr.state {
        case .began:
            scrubStartPos = store.currentTime
            scrubDuration = store.duration
            store.isScrubbing = true
            store.scrubPreviewTime = scrubStartPos
            store.scrubDeltaSec = 0
            Haptics.light()
        case .changed:
            let span = min(scrubDuration, max(45, scrubDuration * 0.45))
            let delta = Double(translation / width) * span
            let target = max(0, min(scrubDuration, scrubStartPos + delta))
            store.scrubPreviewTime = target
            store.scrubDeltaSec = target - scrubStartPos
            store.currentTime = target

            // For cloud videos, avoid flooding the remote drive with intermediate HTTP Range seeks while dragging!
            // Seek cleanly ONCE on finger release using fast keyframe jump.
            let isCloud = store.currentVideo?.isCloud ?? false
            if !isCloud {
                let now = CACurrentMediaTime()
                if now - lastSeekTimestamp > 0.14 {
                    lastSeekTimestamp = now
                    cell.playerContainer.seek(to: target, exact: false)
                }
            }
        case .ended, .cancelled, .failed:
            let isCloud = store.currentVideo?.isCloud ?? false
            if isCloud {
                store.isBuffering = true
                store.bufferPercent = 0
            }
            store.markUserSought()
            cell.playerContainer.seek(to: store.scrubPreviewTime, exact: !isCloud)
            store.isScrubbing = false
            Haptics.light()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        guard gr.state == .ended else { return }
        if gr.scale > 1.18 && !store.isCleanMode {
            Haptics.light()
            withAnimation { store.isCleanMode = true }
            store.showToast("已进入纯享无干扰模式")
        } else if gr.scale < 0.85 && store.isCleanMode {
            Haptics.light()
            withAnimation { store.isCleanMode = false }
        }
    }

    // MARK: - UICollectionViewDataSource & Delegate

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        store.feedVideos.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: VideoFeedCell.reuseID, for: indexPath) as! VideoFeedCell
        guard store.feedVideos.indices.contains(indexPath.item) else { return cell }

        let item = store.feedVideos[indexPath.item]
        cell.headerLoadTask?.cancel()
        cell.headerLoadTask = nil
        cell.representedVideoId = item.id

        wireCallbacks(for: cell, index: indexPath.item)

        // STRICT SINGLE-ACTIVE-ENGINE INVARIANT:
        // NEVER initialize libmpv / MoltenVK / VideoToolbox for offscreen prefetched cells!
        // Only the active on-screen cell may own a live GPU/decoder session; offscreen cells stay clean black
        // until `activateVisibleCell` fires as the swipe settles.
        if indexPath.item == store.currentIndex {
            loadCell(cell, item: item, index: indexPath.item)
        } else {
            cell.playerContainer.clear()
        }
        return cell
    }

    private func wireCallbacks(for cell: VideoFeedCell, index: Int) {
        cell.playerContainer.onTimeUpdate = { [weak self] pos, dur in
            guard let self, !self.store.isScrubbing, self.store.currentIndex == index else { return }
            self.store.handlePlaybackTimeUpdate(position: pos, duration: dur)
        }
        cell.playerContainer.onPauseChanged = { [weak self] paused in
            guard let self, self.store.currentIndex == index else { return }
            self.store.isPaused = paused
        }
        cell.playerContainer.onBufferingUpdate = { [weak self] isBuf, pct, speedBps, bufDur in
            guard let self, self.store.currentIndex == index else { return }
            self.store.isBuffering = isBuf
            self.store.bufferPercent = pct
            self.store.cacheSpeedBytesPerSec = speedBps
            self.store.bufferedDuration = bufDur
        }
        cell.playerContainer.onSubtitleTracksUpdated = { [weak self] tracks in
            guard let self, self.store.currentIndex == index else { return }
            self.store.activeSubtitleTracks = tracks
        }
    }

    private func loadCell(_ cell: VideoFeedCell, item: VideoItem, index: Int) {
        cell.headerLoadTask?.cancel()
        cell.headerLoadTask = nil
        cell.representedVideoId = item.id
        wireCallbacks(for: cell, index: index)

        let useSmooth = store.shouldUseSmoothHLS(for: item)
        let hlsQ = store.effectiveHLSQuality
        guard let url = store.api.streamURL(for: item, forceSmoothHLS: useSmooth, hlsQuality: hlsQ) else { return }

        // Tear down EVERY other cell's libmpv/MoltenVK/VideoToolbox session before starting the active video!
        VideoSurfaceContainerView.teardownAllExcept(cell.playerContainer)

        let extSubs: [(url: String, label: String)] = item.externalSubtitles.compactMap { sub in
            guard let subUrl = store.api.subtitleURL(for: sub) else { return nil }
            return (url: subUrl.absoluteString, label: sub.label)
        }
        let savedDelay = store.savedDelay(for: item)
        let startPos = store.resumePosition(for: item)

        if item.isDirectCloud {
            let targetId = item.id
            let muted = store.isMuted
            let fillMode = store.fillMode
            let subStyle = store.subtitleStyle
            cell.headerLoadTask = Task { [weak self, weak cell] in
                guard let self else { return }
                let headers = await self.store.directMPVHeaders(for: item)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let cell, cell.representedVideoId == targetId, self.store.currentIndex == index else { return }
                    VideoSurfaceContainerView.teardownAllExcept(cell.playerContainer)
                    cell.playerContainer.load(
                        url: url,
                        useHLSFallback: false,
                        active: true,
                        muted: muted,
                        fillMode: fillMode,
                        externalSubtitles: extSubs,
                        subStyle: subStyle,
                        subDelay: savedDelay,
                        startPosition: startPos,
                        httpHeaders: headers
                    )
                }
            }
        } else {
            cell.playerContainer.load(
                url: url,
                useHLSFallback: false, // libmpv plays both direct stream & transcoded HLS natively while preserving full libass subtitles & speed HUD!
                active: true,
                muted: store.isMuted,
                fillMode: store.fillMode,
                externalSubtitles: extSubs,
                subStyle: store.subtitleStyle,
                subDelay: savedDelay,
                startPosition: startPos,
                httpHeaders: []
            )
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        collectionView.bounds.size
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let videoCell = cell as? VideoFeedCell {
            videoCell.headerLoadTask?.cancel()
            videoCell.headerLoadTask = nil
            videoCell.playerContainer.clear()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        handleScrollSettled()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { handleScrollSettled() }
    }

    private func handleScrollSettled() {
        let h = max(1, collectionView.bounds.height)
        let idx = max(0, min(store.feedVideos.count - 1, Int(round(collectionView.contentOffset.y / h))))
        if idx != lastReportedIndex {
            let prev = lastReportedIndex
            lastReportedIndex = idx
            store.handleSwipedFrom(oldIndex: prev, to: idx)
        }
        activateVisibleCell(at: idx)
    }

    private func activateVisibleCell(at activeIdx: Int) {
        let activeCell = collectionView.cellForItem(at: IndexPath(item: activeIdx, section: 0)) as? VideoFeedCell
        // Unconditionally tear down EVERY other VideoSurfaceContainerView in memory (zero leaked decoders/swapchains!)
        VideoSurfaceContainerView.teardownAllExcept(activeCell?.playerContainer)

        if let cell = activeCell, store.feedVideos.indices.contains(activeIdx) {
            let item = store.feedVideos[activeIdx]
            if !cell.playerContainer.isLoadedWithURL || cell.representedVideoId != item.id {
                loadCell(cell, item: item, index: activeIdx)
            } else {
                cell.playerContainer.applySubtitleStyle(store.subtitleStyle)
                cell.playerContainer.setSubtitleDelay(store.currentSubtitleDelay)
                cell.playerContainer.setMuted(store.isMuted)
                cell.playerContainer.setFillMode(store.fillMode)
                cell.playerContainer.setActive(true)
            }
        }
    }
}
