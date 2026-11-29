import UIKit
import AVFoundation
import QuartzCore

#if canImport(Libmpv) && !targetEnvironment(simulator)
import Libmpv
#endif

/// Hosts an explicit child CAMetalLayer sublayer synchronized cleanly without implicit CoreAnimation lag
/// so rotating between Portrait and Landscape never clips or offsets MoltenVK/libmpv rendering.
final class MPVMetalSurfaceView: UIView {
    let metalLayer = CAMetalLayer()
    var onDrawableSizeChanged: ((CGSize) -> Void)?
    private var lastDrawableSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        clipsToBounds = true

        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.contentsScale = UIScreen.main.scale
        layer.addSublayer(metalLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncMetalLayer(to: bounds)
    }

    func syncMetalLayer(to rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let newDrawable = CGSize(
            width: floor(rect.width * scale),
            height: floor(rect.height * scale)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = rect
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = newDrawable
        CATransaction.commit()

        if newDrawable != lastDrawableSize {
            lastDrawableSize = newDrawable
            onDrawableSizeChanged?(newDrawable)
        }
    }
}

#if canImport(Libmpv) && !targetEnvironment(simulator)
/// Non-MainActor libmpv wrapper so C wakeup callbacks and deinit never violate UIView @MainActor isolation.
private final class MPVCore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.tiktoklan.mpv.core", qos: .userInteractive)
    private var mpv: OpaquePointer?
    private var destroyed: Bool = false
    private var active: Bool = false
    private var currentFillMode: VideoFillMode = .fit
    private var cachedPosition: Double = 0
    private var cachedDuration: Double = 0
    private var isPausedState: Bool = false

    var onTimeUpdate: ((Double, Double) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?

    deinit {
        if let handle = mpv {
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
            mpv = nil
        }
    }

    func load(urlString: String, metalLayerBitPattern: Int64, active: Bool, muted: Bool, fillMode: VideoFillMode) {
        queue.async { [weak self] in
            guard let self else { return }
            self.active = active
            self.currentFillMode = fillMode
            if self.mpv == nil || self.destroyed {
                self.initHandle(wid: metalLayerBitPattern)
            }
            guard let handle = self.mpv, !self.destroyed else { return }

            var muteFlag: Int32 = muted ? 1 : 0
            mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &muteFlag)

            var pauseFlag: Int32 = active ? 0 : 1
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            self.isPausedState = !active

            var panscan: Double = (fillMode == .fill) ? 1.0 : 0.0
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)

            self.cachedPosition = 0
            self.cachedDuration = 0
            self.sendCommand(handle, ["loadfile", urlString, "replace"])
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.active = false
            self.sendCommand(handle, ["stop"])
        }
    }

    func setActive(_ isActive: Bool, muted: Bool, rate: Double) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.active = isActive
            var pauseFlag: Int32 = isActive ? 0 : 1
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            self.isPausedState = !isActive
            if isActive {
                var muteFlag: Int32 = muted ? 1 : 0
                mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &muteFlag)
                var spd = rate
                mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &spd)
            }
        }
    }

    func togglePlayPause() -> Bool {
        var nowPaused = false
        queue.sync {
            guard let handle = self.mpv, !self.destroyed else { return }
            var paused: Int32 = 0
            mpv_get_property(handle, "pause", MPV_FORMAT_FLAG, &paused)
            var next: Int32 = paused == 0 ? 1 : 0
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &next)
            nowPaused = (next != 0)
            self.isPausedState = nowPaused
        }
        return nowPaused
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            var flag: Int32 = muted ? 1 : 0
            mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &flag)
        }
    }

    func setPlaybackRate(_ rate: Double) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            var spd = rate
            mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &spd)
        }
    }

    func setFillMode(_ mode: VideoFillMode) {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentFillMode = mode
            var panscan: Double = (mode == .fill) ? 1.0 : 0.0
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)
        }
    }

    func seek(to seconds: Double, exact: Bool) {
        let clamped = max(0, seconds)
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            let mode = exact ? "absolute+exact" : "absolute+keyframes"
            self.sendCommand(handle, ["seek", String(format: "%.3f", clamped), mode])
        }
    }

    /// Forces MoltenVK / gpu-next to immediately re-evaluate swapchain extents and redraw (especially when paused).
    func notifySurfaceResized() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            var panscan: Double = (self.currentFillMode == .fill) ? 1.0 : 0.0
            var nudge: Double = (self.currentFillMode == .fill) ? 0.999 : 0.001
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &nudge)
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)
            if self.isPausedState {
                self.sendCommand(handle, ["frame-step"])
                self.sendCommand(handle, ["frame-back-step"])
            }
        }
    }

    func teardown() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv else { return }
            self.destroyed = true
            self.mpv = nil
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
        }
    }

    private func initHandle(wid: Int64) {
        guard let handle = mpv_create() else { return }

        var widCopy = wid
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &widCopy)

        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "hwdec-codecs", "all")

        mpv_set_option_string(handle, "video-align-x", "0")
        mpv_set_option_string(handle, "video-align-y", "0")
        mpv_set_option_string(handle, "keepaspect", "yes")
        mpv_set_option_string(handle, "loop-file", "inf")
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "demuxer-max-bytes", "64MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "32MiB")
        mpv_set_option_string(handle, "network-timeout", "20")
        mpv_set_option_string(handle, "video-sync", "audio")
        mpv_set_option_string(handle, "hr-seek", "yes")
        mpv_set_option_string(handle, "ytdl", "no")

        guard mpv_initialize(handle) >= 0 else {
            mpv_destroy(handle)
            return
        }

        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)

        self.mpv = handle
        self.destroyed = false

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctxPtr in
            guard let ctxPtr else { return }
            let core = Unmanaged<MPVCore>.fromOpaque(ctxPtr).takeUnretainedValue()
            core.drainEvents()
        }, ctx)
    }

    func drainEvents() {
        queue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            while true {
                guard let eventPtr = mpv_wait_event(handle, 0) else { break }
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { break }
                if event.event_id == MPV_EVENT_PROPERTY_CHANGE, let dataPtr = event.data {
                    let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
                    if prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Double.self).pointee
                        if event.reply_userdata == 1 {
                            self.cachedPosition = val
                        } else if event.reply_userdata == 2 {
                            self.cachedDuration = val
                        }
                        if self.active {
                            let pos = self.cachedPosition
                            let dur = self.cachedDuration
                            let cb = self.onTimeUpdate
                            DispatchQueue.main.async {
                                cb?(pos, dur)
                            }
                        }
                    } else if prop.format == MPV_FORMAT_FLAG, event.reply_userdata == 3, let valPtr = prop.data {
                        let paused = valPtr.assumingMemoryBound(to: Int32.self).pointee != 0
                        self.isPausedState = paused
                        if self.active {
                            let cb = self.onPauseChanged
                            DispatchQueue.main.async {
                                cb?(paused)
                            }
                        }
                    }
                }
            }
        }
    }

    private func sendCommand(_ handle: OpaquePointer, _ args: [String]) {
        var cArgs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs {
                if let ptr {
                    free(UnsafeMutablePointer(mutating: ptr))
                }
            }
        }
        _ = mpv_command(handle, &cArgs)
    }
}
#endif

/// Unified high-performance player container:
/// - Primary engine: `libmpv` (MPVKit) with MoltenVK + Apple VideoToolbox hardware decoding.
/// - Secondary engine: Apple `AVPlayer` for 1080p HLS smooth transcode mode (or Simulator).
final class VideoSurfaceContainerView: UIView {
    var onTimeUpdate: ((Double, Double) -> Void)? {
        didSet {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.onTimeUpdate = onTimeUpdate
            #endif
        }
    }
    var onPauseChanged: ((Bool) -> Void)? {
        didSet {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.onPauseChanged = onPauseChanged
            #endif
        }
    }

    private var currentURL: URL?
    private var usingAVPlayer: Bool = false
    private var isActiveSlot: Bool = false
    private var desiredMuted: Bool = true
    private var desiredRate: Double = 1.0
    private var desiredFillMode: VideoFillMode = .fit

    private var avPlayer: AVPlayer?
    private var avPlayerLayer: AVPlayerLayer?
    private var avTimeObserver: Any?
    private var avEndObserver: NSObjectProtocol?

    #if canImport(Libmpv) && !targetEnvironment(simulator)
    private let metalView = MPVMetalSurfaceView()
    private let mpvCore = MPVCore()
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.frame = bounds
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        metalView.onDrawableSizeChanged = { [weak self] _ in
            self?.mpvCore.notifySurfaceResized()
        }
        addSubview(metalView)
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncSurfaceLayout()
    }

    func syncSurfaceLayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        avPlayerLayer?.frame = bounds
        CATransaction.commit()

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.frame = bounds
        metalView.syncMetalLayer(to: bounds)
        #endif
    }

    func load(url: URL, useHLSFallback: Bool, active: Bool, muted: Bool, fillMode: VideoFillMode) {
        desiredMuted = muted
        desiredFillMode = fillMode
        isActiveSlot = active

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        let shouldUseAV = useHLSFallback
        #else
        let shouldUseAV = true
        #endif

        if currentURL == url && usingAVPlayer == shouldUseAV {
            setActive(active)
            setMuted(muted)
            setFillMode(fillMode)
            syncSurfaceLayout()
            return
        }

        currentURL = url
        usingAVPlayer = shouldUseAV

        if shouldUseAV {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.teardown()
            metalView.isHidden = true
            #endif
            loadWithAVPlayer(url: url)
        } else {
            teardownAVPlayer()
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            metalView.isHidden = false
            syncSurfaceLayout()
            let wid = Int64(Int(bitPattern: Unmanaged.passUnretained(metalView.metalLayer).toOpaque()))
            mpvCore.load(urlString: url.absoluteString, metalLayerBitPattern: wid, active: active, muted: muted, fillMode: fillMode)
            #endif
        }
    }

    func clear() {
        currentURL = nil
        isActiveSlot = false
        teardownAVPlayer()
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        mpvCore.stop()
        #endif
    }

    func setActive(_ active: Bool) {
        isActiveSlot = active
        if usingAVPlayer {
            guard let player = avPlayer else { return }
            if active {
                player.isMuted = desiredMuted
                player.rate = Float(desiredRate)
            } else {
                player.pause()
            }
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setActive(active, muted: desiredMuted, rate: desiredRate)
            #endif
        }
    }

    func togglePlayPause() -> Bool {
        if usingAVPlayer {
            guard let player = avPlayer else { return false }
            if player.timeControlStatus == .paused {
                player.rate = Float(desiredRate)
                onPauseChanged?(false)
                return false
            } else {
                player.pause()
                onPauseChanged?(true)
                return true
            }
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            let paused = mpvCore.togglePlayPause()
            onPauseChanged?(paused)
            return paused
            #else
            return false
            #endif
        }
    }

    func setMuted(_ muted: Bool) {
        desiredMuted = muted
        if usingAVPlayer {
            avPlayer?.isMuted = muted
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setMuted(muted)
            #endif
        }
    }

    func setPlaybackRate(_ rate: Double) {
        desiredRate = rate
        if usingAVPlayer {
            if let p = avPlayer, p.timeControlStatus != .paused {
                p.rate = Float(rate)
            }
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setPlaybackRate(rate)
            #endif
        }
    }

    func setFillMode(_ mode: VideoFillMode) {
        desiredFillMode = mode
        if usingAVPlayer {
            avPlayerLayer?.videoGravity = (mode == .fill) ? .resizeAspectFill : .resizeAspect
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setFillMode(mode)
            #endif
        }
    }

    func seek(to seconds: Double, exact: Bool) {
        let clamped = max(0, seconds)
        if usingAVPlayer {
            let cm = CMTime(seconds: clamped, preferredTimescale: 600)
            let tol: CMTime = exact ? .zero : CMTime(seconds: 0.4, preferredTimescale: 600)
            avPlayer?.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.seek(to: clamped, exact: exact)
            #endif
        }
    }

    private func loadWithAVPlayer(url: URL) {
        teardownAVPlayer()

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 12
        let player = AVPlayer(playerItem: item)
        player.isMuted = desiredMuted
        player.automaticallyWaitsToMinimizeStalling = true

        let layer = AVPlayerLayer(player: player)
        layer.frame = bounds
        layer.videoGravity = (desiredFillMode == .fill) ? .resizeAspectFill : .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        self.layer.addSublayer(layer)

        avPlayer = player
        avPlayerLayer = layer

        avEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak player] _ in
            player?.seek(to: .zero)
            player?.play()
        }

        avTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self, weak player] time in
            guard let self, let player, self.isActiveSlot else { return }
            let cur = time.seconds
            let dur = player.currentItem?.duration.seconds ?? 0
            if cur.isFinite {
                self.onTimeUpdate?(cur, dur.isFinite ? dur : 0)
            }
        }

        if isActiveSlot {
            player.play()
        }
    }

    private func teardownAVPlayer() {
        if let obs = avTimeObserver, let player = avPlayer {
            player.removeTimeObserver(obs)
        }
        avTimeObserver = nil
        if let endObs = avEndObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        avEndObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
        avPlayerLayer?.removeFromSuperlayer()
        avPlayerLayer = nil
    }
}
