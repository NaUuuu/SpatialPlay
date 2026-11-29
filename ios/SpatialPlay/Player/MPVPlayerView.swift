import UIKit
import AVFoundation
import QuartzCore

#if canImport(Libmpv) && !targetEnvironment(simulator)
import Libmpv
#endif

/// Dedicated CAMetalLayer-backed UIView for zero-copy MoltenVK + VideoToolbox rendering.
final class MPVMetalSurfaceView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer {
        // swiftlint:disable:next force_cast
        layer as! CAMetalLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        metalLayer.isOpaque = true
        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.framebufferOnly = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * contentsScale),
            height: max(1, bounds.height * contentsScale)
        )
    }
}

/// Unified high-performance player container:
/// - Primary engine: `libmpv` (MPVKit) with MoltenVK + Apple VideoToolbox hardware decoding (plays MKV/MP4/MOV/AVI/FLV/TS/HEVC directly with instant seek).
/// - Secondary engine: Apple `AVPlayer` when user explicitly enables 1080p HLS smooth transcode mode (or on Simulator).
final class VideoSurfaceContainerView: UIView {
    var onTimeUpdate: ((Double, Double) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?

    private var currentURL: URL?
    private var usingAVPlayer: Bool = false
    private var isActiveSlot: Bool = false
    private var desiredMuted: Bool = true
    private var desiredRate: Double = 1.0
    private var desiredFillMode: VideoFillMode = .fit

    // MARK: - AVPlayer (HLS smooth mode / Simulator fallback)
    private var avPlayer: AVPlayer?
    private var avPlayerLayer: AVPlayerLayer?
    private var avTimeObserver: Any?
    private var avEndObserver: NSObjectProtocol?

    // MARK: - libmpv (Primary Hardware Engine)
    #if canImport(Libmpv) && !targetEnvironment(simulator)
    private let metalView = MPVMetalSurfaceView()
    private let mpvQueue = DispatchQueue(label: "com.tiktoklan.mpv.slot", qos: .userInteractive)
    private var mpv: OpaquePointer?
    private var cachedDuration: Double = 0
    private var cachedPosition: Double = 0
    private var isMpvDestroyed: Bool = false
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.frame = bounds
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(metalView)
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        avPlayerLayer?.frame = bounds
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.frame = bounds
        #endif
    }

    deinit {
        teardownAll()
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
            return
        }

        currentURL = url
        usingAVPlayer = shouldUseAV

        if shouldUseAV {
            teardownMPV()
            loadWithAVPlayer(url: url)
        } else {
            teardownAVPlayer()
            loadWithMPV(url: url)
        }
    }

    func clear() {
        currentURL = nil
        isActiveSlot = false
        teardownAVPlayer()
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
            self.mpvCommand(mpv, ["stop"])
        }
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
            mpvQueue.async { [weak self] in
                guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
                var flag: Int32 = active ? 0 : 1
                mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
                if active {
                    var muteFlag: Int32 = self.desiredMuted ? 1 : 0
                    mpv_set_property(mpv, "mute", MPV_FORMAT_FLAG, &muteFlag)
                    var spd = self.desiredRate
                    mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &spd)
                }
            }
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
            var nowPaused = false
            mpvQueue.sync {
                guard let mpv = self.mpv, !self.isMpvDestroyed else { return }
                var paused: Int32 = 0
                mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &paused)
                var next: Int32 = paused == 0 ? 1 : 0
                mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &next)
                nowPaused = (next != 0)
            }
            onPauseChanged?(nowPaused)
            return nowPaused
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
            mpvQueue.async { [weak self] in
                guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
                var flag: Int32 = muted ? 1 : 0
                mpv_set_property(mpv, "mute", MPV_FORMAT_FLAG, &flag)
            }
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
            mpvQueue.async { [weak self] in
                guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
                var spd = rate
                mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &spd)
            }
            #endif
        }
    }

    func setFillMode(_ mode: VideoFillMode) {
        desiredFillMode = mode
        if usingAVPlayer {
            avPlayerLayer?.videoGravity = (mode == .fill) ? .resizeAspectFill : .resizeAspect
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvQueue.async { [weak self] in
                guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
                var panscan: Double = (mode == .fill) ? 1.0 : 0.0
                mpv_set_property(mpv, "panscan", MPV_FORMAT_DOUBLE, &panscan)
            }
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
            mpvQueue.async { [weak self] in
                guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
                let mode = exact ? "absolute+exact" : "absolute+keyframes"
                self.mpvCommand(mpv, ["seek", String(format: "%.3f", clamped), mode])
            }
            #endif
        }
    }

    func teardownAll() {
        teardownAVPlayer()
        teardownMPV()
    }

    // MARK: - Private AVPlayer Implementation

    private func loadWithAVPlayer(url: URL) {
        teardownAVPlayer()
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.isHidden = true
        #endif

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

    // MARK: - Private libmpv Implementation

    private func loadWithMPV(url: URL) {
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        metalView.isHidden = false
        let layerPtr = Unmanaged.passUnretained(metalView.metalLayer).toOpaque()
        let urlStr = url.absoluteString
        let startActive = isActiveSlot
        let startMuted = desiredMuted
        let startFill = desiredFillMode

        mpvQueue.async { [weak self] in
            guard let self else { return }
            if self.mpv == nil || self.isMpvDestroyed {
                self.initMPVOnQueue(metalLayerPtr: layerPtr)
            }
            guard let mpv = self.mpv, !self.isMpvDestroyed else { return }

            var muteFlag: Int32 = startMuted ? 1 : 0
            mpv_set_property(mpv, "mute", MPV_FORMAT_FLAG, &muteFlag)

            var pauseFlag: Int32 = startActive ? 0 : 1
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)

            var panscan: Double = (startFill == .fill) ? 1.0 : 0.0
            mpv_set_property(mpv, "panscan", MPV_FORMAT_DOUBLE, &panscan)

            self.cachedPosition = 0
            self.cachedDuration = 0
            self.mpvCommand(mpv, ["loadfile", urlStr, "replace"])
        }
        #endif
    }

    private func teardownMPV() {
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            self.isMpvDestroyed = true
            self.mpv = nil
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
        }
        #endif
    }

    #if canImport(Libmpv) && !targetEnvironment(simulator)
    private func initMPVOnQueue(metalLayerPtr: UnsafeMutableRawPointer) {
        guard let handle = mpv_create() else { return }

        var wid = Int64(Int(bitPattern: metalLayerPtr))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

        // Apple Metal via MoltenVK + VideoToolbox Hardware Decoding
        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "hwdec-codecs", "all")

        // Smooth LAN / Rclone streaming & instant looping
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
        self.isMpvDestroyed = false

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctxPtr in
            guard let ctxPtr else { return }
            let view = Unmanaged<VideoSurfaceContainerView>.fromOpaque(ctxPtr).takeUnretainedValue()
            view.drainMPVEvents()
        }, ctx)
    }

    private func drainMPVEvents() {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, !self.isMpvDestroyed else { return }
            while true {
                guard let eventPtr = mpv_wait_event(mpv, 0) else { break }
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
                        if self.isActiveSlot {
                            let pos = self.cachedPosition
                            let dur = self.cachedDuration
                            DispatchQueue.main.async { [weak self] in
                                self?.onTimeUpdate?(pos, dur)
                            }
                        }
                    } else if prop.format == MPV_FORMAT_FLAG, event.reply_userdata == 3, let valPtr = prop.data {
                        let paused = valPtr.assumingMemoryBound(to: Int32.self).pointee != 0
                        if self.isActiveSlot {
                            DispatchQueue.main.async { [weak self] in
                                self?.onPauseChanged?(paused)
                            }
                        }
                    }
                }
            }
        }
    }

    private func mpvCommand(_ handle: OpaquePointer, _ args: [String]) {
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
    #endif
}
