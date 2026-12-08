import UIKit
import AVFoundation
import QuartzCore

#if canImport(Libmpv) && !targetEnvironment(simulator)
import Libmpv
#endif

/// Official MPVKit workaround: prevents MoltenVK from collapsing drawableSize to 1x1 during presentation
/// and ensures EDR property mutations happen safely on the main thread without deadlocking.
final class SafeMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.wantsExtendedDynamicRangeContent = newValue
                }
            }
        }
    }
}

/// Hosts SafeMetalLayer synchronized cleanly without implicit CoreAnimation lag.
/// Signals when orientation/dimensions change so libmpv can reinitialize its MoltenVK swapchain.
final class MPVMetalSurfaceView: UIView {
    let metalLayer = SafeMetalLayer()
    var onOrientationOrSizeChanged: ((CGSize, Bool) -> Void)?
    private var lastDrawableSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        clipsToBounds = true

        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.contentsScale = UIScreen.main.nativeScale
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
        guard rect.width > 1, rect.height > 1 else { return }
        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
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

        let dw = abs(newDrawable.width - lastDrawableSize.width)
        let dh = abs(newDrawable.height - lastDrawableSize.height)
        if dw > 2 || dh > 2 {
            let hadPrevious = lastDrawableSize.width > 1 && lastDrawableSize.height > 1
            let aspectFlipped = hadPrevious && ((lastDrawableSize.width > lastDrawableSize.height) != (newDrawable.width > newDrawable.height))
            lastDrawableSize = newDrawable
            if hadPrevious {
                onOrientationOrSizeChanged?(newDrawable, aspectFlipped)
            }
        }
    }
}

#if canImport(Libmpv) && !targetEnvironment(simulator)
/// Non-MainActor libmpv wrapper using a single app-wide serial engine queue so old
/// `mpv_terminate_destroy` (MoltenVK swapchain + VideoToolbox session teardown) ALWAYS finishes
/// strictly BEFORE the next video's `mpv_create` + `mpv_initialize` runs!
private final class MPVCore: @unchecked Sendable {
    /// Global serial queue guaranteeing zero concurrent MoltenVK/VideoToolbox create/destroy races.
    private static let sharedQueue = DispatchQueue(label: "com.tiktoklan.mpv.engine", qos: .userInteractive)

    private var mpv: OpaquePointer?
    private var destroyed: Bool = false
    private var active: Bool = false
    private var currentFillMode: VideoFillMode = .fit
    private var currentURLString: String?
    private var currentMuted: Bool = true
    private var currentRate: Double = 1.0
    private var currentWID: Int64 = 0
    private var currentForceSoftwareDecode: Bool = false
    private var cachedPosition: Double = 0
    private var cachedDuration: Double = 0
    private var isPausedState: Bool = false
    private var isBackgroundedState: Bool = false
    private var isBufferingState: Bool = false
    private var bufferPercent: Int = 0
    private var cacheSpeedBps: Int64 = 0
    private var bufferedDurationSec: Double = 0
    private var lastTimeEmitMonotonic: CFTimeInterval = 0
    private var lastBufEmitMonotonic: CFTimeInterval = 0
    private var lastEmittedBufferingFlag: Bool = false

    // Frozen-frame / black-screen watchdog state (detects audio playing while VO genuinely fails)
    private var stallWatchStartTimePos: Double = -1
    private var stallWatchStartMonotonic: CFTimeInterval = 0
    private var stallRecoveryCount: Int = 0

    // Subtitle & HTTP header state preserved across orientation/recovery reinit
    private var externalSubtitles: [(url: String, label: String)] = []
    private var currentHTTPHeaders: [String] = []
    private var currentSubStyle: SubtitleStyleSettings = .default
    private var currentSubDelay: Double = 0
    private var desiredSid: Int? = nil // nil = auto, 0 = off, >0 = explicit sid

    var onTimeUpdate: ((Double, Double) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?
    var onBufferingUpdate: ((Bool, Int, Int64, Double) -> Void)?
    var onSubtitleTracksUpdated: (([SubtitleTrackInfo]) -> Void)?
    var onVideoOutputStalled: ((Double, Bool) -> Void)?

    deinit {
        if let handle = mpv {
            mpv = nil
            destroyed = true
            mpv_set_wakeup_callback(handle, nil, nil)
            MPVCore.sharedQueue.async {
                mpv_terminate_destroy(handle)
            }
        }
    }

    func load(
        urlString: String,
        metalLayerBitPattern: Int64,
        keepingPreviousSurfaceAlive oldSurface: MPVMetalSurfaceView?,
        active: Bool,
        startPaused: Bool = false,
        muted: Bool,
        fillMode: VideoFillMode,
        externalSubs: [(url: String, label: String)],
        subStyle: SubtitleStyleSettings,
        subDelay: Double,
        startPosition: Double = 0,
        httpHeaders: [String] = [],
        forceSoftwareDecode: Bool = false
    ) {
        MPVCore.sharedQueue.async { [weak self] in
            defer {
                if let surf = oldSurface {
                    DispatchQueue.main.async { _ = surf }
                }
            }
            guard let self else { return }

            // Always tear down any existing handle cleanly before attaching to a brand-new SafeMetalLayer!
            // Reusing a MoltenVK VkSurfaceKHR / old mpv handle across different videos causes occasional
            // swapchain wedge or frozen previous-video frames on iOS.
            self.destroyHandleLocked()

            self.active = active
            self.currentFillMode = fillMode
            self.currentURLString = urlString
            self.currentMuted = muted
            self.currentWID = metalLayerBitPattern
            self.currentForceSoftwareDecode = forceSoftwareDecode
            self.externalSubtitles = externalSubs
            self.currentHTTPHeaders = httpHeaders
            self.currentSubStyle = subStyle
            self.currentSubDelay = subDelay
            self.desiredSid = nil
            self.isBackgroundedState = false
            self.stallWatchStartTimePos = -1
            self.stallWatchStartMonotonic = 0
            self.stallRecoveryCount = forceSoftwareDecode ? 2 : 0

            self.initHandleLocked(wid: metalLayerBitPattern, forceSoftwareDecode: forceSoftwareDecode)
            guard let handle = self.mpv, !self.destroyed else { return }

            mpv_set_property_string(handle, "http-header-fields", httpHeaders.joined(separator: ","))

            // Strict Single-Audio-Owner guard: inactive slots MUST be both muted AND paused!
            var muteFlag: Int32 = (!active || muted) ? 1 : 0
            mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &muteFlag)

            var pauseFlag: Int32 = (active && !startPaused) ? 0 : 1
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            self.isPausedState = (pauseFlag != 0)

            var panscan: Double = (fillMode == .fill) ? 1.0 : 0.0
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)

            self.applySubStyleLocked(handle, style: subStyle)
            var delayVal = subDelay
            mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &delayVal)

            self.cachedPosition = startPosition > 0 ? startPosition : 0
            self.cachedDuration = 0
            self.isBufferingState = active
            self.bufferPercent = 0
            self.bufferedDurationSec = 0
            self.emitBufferingUpdate(force: true)

            if startPosition >= 1.0 {
                let startOpt = String(format: "start=%.2f", startPosition)
                self.sendCommand(handle, ["loadfile", urlString, "replace", "-1", startOpt])
            } else {
                self.sendCommand(handle, ["loadfile", urlString, "replace"])
            }
        }
    }

    func teardown(keepingAlive surfaceToKeepAlive: MPVMetalSurfaceView? = nil) {
        MPVCore.sharedQueue.async { [weak self] in
            defer {
                if let surf = surfaceToKeepAlive {
                    DispatchQueue.main.async { _ = surf }
                }
            }
            guard let self else { return }
            self.active = false
            self.currentURLString = nil
            self.externalSubtitles = []
            self.isPausedState = true
            self.destroyHandleLocked()
        }
    }

    private func destroyHandleLocked() {
        if let oldHandle = self.mpv {
            self.destroyed = true
            self.mpv = nil
            mpv_set_wakeup_callback(oldHandle, nil, nil)
            mpv_terminate_destroy(oldHandle)
        }
    }

    func setActive(_ isActive: Bool, muted: Bool, rate: Double, subStyle: SubtitleStyleSettings, subDelay: Double) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.active = isActive
            self.currentMuted = muted
            self.currentRate = rate
            self.currentSubStyle = subStyle
            self.currentSubDelay = subDelay

            // Always mute immediately when deactivating so swiped-away cells can NEVER bleed audio!
            var muteFlag: Int32 = (!isActive || muted) ? 1 : 0
            mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &muteFlag)

            var pauseFlag: Int32 = (isActive && !self.isBackgroundedState) ? 0 : 1
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            self.isPausedState = (pauseFlag != 0)

            if isActive {
                var spd = rate
                mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &spd)
                self.applySubStyleLocked(handle, style: subStyle)
                var d = subDelay
                mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &d)
                self.emitSubtitleTracksLocked(handle)
            }
        }
    }

    func setPaused(_ paused: Bool) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
            self.isPausedState = paused
            if !paused {
                self.stallWatchStartTimePos = -1
                self.stallWatchStartMonotonic = 0
            }
        }
    }

    func setMuted(_ muted: Bool) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentMuted = muted
            var flag: Int32 = (!self.active || muted) ? 1 : 0
            mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &flag)
        }
    }

    func setPlaybackRate(_ rate: Double) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentRate = rate
            var spd = rate
            mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &spd)
        }
    }

    func setFillMode(_ mode: VideoFillMode) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentFillMode = mode
            var panscan: Double = (mode == .fill) ? 1.0 : 0.0
            mpv_set_property(handle, "panscan", MPV_FORMAT_DOUBLE, &panscan)
        }
    }

    func seek(to seconds: Double, exact: Bool) {
        let clamped = max(0, seconds)
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.isBufferingState = true
            self.stallWatchStartTimePos = -1
            self.stallWatchStartMonotonic = 0
            self.emitBufferingUpdate(force: true)
            let mode = exact ? "absolute+exact" : "absolute+keyframes"
            self.sendCommand(handle, ["seek", String(format: "%.3f", clamped), mode])
        }
    }

    func seekRelative(_ delta: Double) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.stallWatchStartTimePos = -1
            self.stallWatchStartMonotonic = 0
            self.sendCommand(handle, ["seek", String(format: "%.3f", delta), "relative+exact"])
        }
    }

    func selectSubtitle(sid: Int) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.desiredSid = sid
            if sid <= 0 {
                mpv_set_property_string(handle, "sid", "no")
            } else {
                mpv_set_property_string(handle, "sid", "\(sid)")
            }
            self.emitSubtitleTracksLocked(handle)
        }
    }

    func applySubtitleStyle(_ style: SubtitleStyleSettings) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentSubStyle = style
            self.applySubStyleLocked(handle, style: style)
        }
    }

    func setSubtitleDelay(_ delay: Double) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.currentSubDelay = delay
            var d = delay
            mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &d)
        }
    }

    /// Prevents MoltenVK from issuing Metal GPU commands while app is inactive/backgrounded
    /// (which otherwise causes iOS `kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`
    /// and permanently wedges the Vulkan video output!).
    func setBackgrounded(_ bg: Bool, restorePaused: Bool = false) {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            self.isBackgroundedState = bg
            if bg {
                var p: Int32 = 1
                mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &p)
                mpv_set_property_string(handle, "vid", "no")
            } else {
                mpv_set_property_string(handle, "vid", "auto")
                var p: Int32 = (!self.active || restorePaused) ? 1 : 0
                mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &p)
                self.isPausedState = (p != 0)
                self.stallWatchStartTimePos = -1
                self.stallWatchStartMonotonic = 0
            }
        }
    }

    /// Reinitializes libmpv cleanly onto a brand-new SafeMetalLayer while preserving exact playback position,
    /// pause state, mute state, fill mode, subtitles, and HTTP headers.
    /// Used for portrait <-> landscape rotation, foreground return, and frozen-frame self-healing!
    func rebuildVO(
        newWID: Int64,
        keepingOldSurfaceAlive oldSurface: MPVMetalSurfaceView?,
        overrideStartPos: Double? = nil,
        forceSoftwareDecode: Bool? = nil,
        preservePaused: Bool? = nil
    ) {
        MPVCore.sharedQueue.async { [weak self] in
            defer {
                if let surf = oldSurface {
                    DispatchQueue.main.async { _ = surf }
                }
            }
            guard let self, let urlStr = self.currentURLString else { return }

            var pos: Double = overrideStartPos ?? self.cachedPosition
            var pausedFlag: Int32 = (preservePaused ?? self.isPausedState) ? 1 : 0
            if let oldHandle = self.mpv, !self.destroyed {
                if overrideStartPos == nil {
                    var livePos: Double = self.cachedPosition
                    if mpv_get_property(oldHandle, "time-pos", MPV_FORMAT_DOUBLE, &livePos) >= 0,
                       livePos.isFinite, livePos >= 0 {
                        pos = livePos
                    }
                }
                if preservePaused == nil {
                    mpv_get_property(oldHandle, "pause", MPV_FORMAT_FLAG, &pausedFlag)
                }
            }

            self.destroyHandleLocked()

            let useSW = forceSoftwareDecode ?? self.currentForceSoftwareDecode
            self.currentForceSoftwareDecode = useSW
            self.currentWID = newWID
            self.isBackgroundedState = false
            self.stallWatchStartTimePos = -1
            self.stallWatchStartMonotonic = 0
            if forceSoftwareDecode == true {
                self.stallRecoveryCount = 2
            }

            self.initHandleLocked(wid: newWID, forceSoftwareDecode: useSW)
            guard let newHandle = self.mpv, !self.destroyed else { return }

            var muteFlag: Int32 = (!self.active || self.currentMuted) ? 1 : 0
            mpv_set_property(newHandle, "mute", MPV_FORMAT_FLAG, &muteFlag)

            var panscan: Double = (self.currentFillMode == .fill) ? 1.0 : 0.0
            mpv_set_property(newHandle, "panscan", MPV_FORMAT_DOUBLE, &panscan)

            var spd = self.currentRate
            mpv_set_property(newHandle, "speed", MPV_FORMAT_DOUBLE, &spd)

            self.applySubStyleLocked(newHandle, style: self.currentSubStyle)
            var d = self.currentSubDelay
            mpv_set_property(newHandle, "sub-delay", MPV_FORMAT_DOUBLE, &d)

            var shouldPause: Int32 = (!self.active || pausedFlag != 0) ? 1 : 0
            mpv_set_property(newHandle, "pause", MPV_FORMAT_FLAG, &shouldPause)
            self.isPausedState = (shouldPause != 0)

            mpv_set_property_string(newHandle, "http-header-fields", self.currentHTTPHeaders.joined(separator: ","))

            if pos >= 0.5 {
                let startOpt = String(format: "start=%.3f", pos)
                self.sendCommand(newHandle, ["loadfile", urlStr, "replace", "-1", startOpt])
            } else {
                self.sendCommand(newHandle, ["loadfile", urlStr, "replace"])
            }
        }
    }

    private func applySubStyleLocked(_ handle: OpaquePointer, style: SubtitleStyleSettings) {
        var scaleVal = max(0.4, min(2.5, style.scale))
        mpv_set_property(handle, "sub-scale", MPV_FORMAT_DOUBLE, &scaleVal)

        var boldFlag: Int32 = style.bold ? 1 : 0
        mpv_set_property(handle, "sub-bold", MPV_FORMAT_FLAG, &boldFlag)

        mpv_set_property_string(handle, "sub-color", style.colorHex)

        var posVal = Int64(max(5, min(100, style.position)))
        mpv_set_property(handle, "sub-pos", MPV_FORMAT_INT64, &posVal)

        switch style.backgroundStyle {
        case .outline:
            mpv_set_property_string(handle, "sub-back-color", "#00000000")
            var border: Double = 2.6
            mpv_set_property(handle, "sub-border-size", MPV_FORMAT_DOUBLE, &border)
            mpv_set_property_string(handle, "sub-border-color", "#DD000000")
            var shadow: Double = 1.2
            mpv_set_property(handle, "sub-shadow-offset", MPV_FORMAT_DOUBLE, &shadow)
        case .box:
            mpv_set_property_string(handle, "sub-back-color", "#9A000000")
            var border: Double = 0.0
            mpv_set_property(handle, "sub-border-size", MPV_FORMAT_DOUBLE, &border)
            var shadow: Double = 0.0
            mpv_set_property(handle, "sub-shadow-offset", MPV_FORMAT_DOUBLE, &shadow)
        case .none:
            mpv_set_property_string(handle, "sub-back-color", "#00000000")
            var border: Double = 0.8
            mpv_set_property(handle, "sub-border-size", MPV_FORMAT_DOUBLE, &border)
            mpv_set_property_string(handle, "sub-border-color", "#88000000")
            var shadow: Double = 0.0
            mpv_set_property(handle, "sub-shadow-offset", MPV_FORMAT_DOUBLE, &shadow)
        }

        mpv_set_property_string(handle, "sub-ass-override", style.overrideAssStyle ? "force" : "scale")
    }

    private func mountExternalSubtitlesLocked(_ handle: OpaquePointer) {
        for (idx, sub) in externalSubtitles.enumerated() {
            let flag = (idx == 0 && desiredSid == nil) ? "select" : "auto"
            sendCommand(handle, ["sub-add", sub.url, flag, sub.label])
        }
        if let sid = desiredSid {
            if sid <= 0 {
                mpv_set_property_string(handle, "sid", "no")
            } else {
                mpv_set_property_string(handle, "sid", "\(sid)")
            }
        }
        var d = currentSubDelay
        mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &d)
        applySubStyleLocked(handle, style: currentSubStyle)
        emitSubtitleTracksLocked(handle)
    }

    private func emitSubtitleTracksLocked(_ handle: OpaquePointer) {
        guard active else { return }
        guard let cStr = mpv_get_property_string(handle, "track-list") else { return }
        let jsonStr = String(cString: cStr)
        mpv_free(cStr)

        guard let data = jsonStr.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return
        }

        var tracks: [SubtitleTrackInfo] = []
        for item in arr {
            guard (item["type"] as? String) == "sub",
                  let sid = item["id"] as? Int else { continue }
            let title = (item["title"] as? String) ?? ""
            let lang = (item["lang"] as? String) ?? ""
            let external = (item["external"] as? Bool) ?? false
            let extFile = item["external-filename"] as? String
            let selected = (item["selected"] as? Bool) ?? false
            tracks.append(SubtitleTrackInfo(
                id: sid,
                title: title,
                lang: lang,
                isExternal: external,
                externalFilename: extFile,
                selected: selected
            ))
        }

        let cb = self.onSubtitleTracksUpdated
        DispatchQueue.main.async {
            cb?(tracks)
        }
    }

    private func initHandleLocked(wid: Int64, forceSoftwareDecode: Bool) {
        guard let handle = mpv_create() else { return }

        var widCopy = wid
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &widCopy)

        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        // True zero-copy Apple VideoToolbox -> MoltenVK IOSurface hardware decoding!
        // (Only drops to software decoding if a corrupt stream genuinely fails VO twice.)
        mpv_set_option_string(handle, "hwdec", forceSoftwareDecode ? "no" : "videotoolbox")
        mpv_set_option_string(handle, "hwdec-codecs", "all")

        mpv_set_option_string(handle, "video-align-x", "0")
        mpv_set_option_string(handle, "video-align-y", "0")
        mpv_set_option_string(handle, "keepaspect", "yes")
        mpv_set_option_string(handle, "loop-file", "inf")
        mpv_set_option_string(handle, "keep-open", "no")
        mpv_set_option_string(handle, "reset-on-next-file", "all")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "cache-secs", "20")
        mpv_set_option_string(handle, "demuxer-max-bytes", "32MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "16MiB")
        mpv_set_option_string(handle, "demuxer-readahead-secs", "15")
        mpv_set_option_string(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=2,multiple_requests=1")
        mpv_set_option_string(handle, "network-timeout", "20")
        mpv_set_option_string(handle, "video-sync", "audio")
        mpv_set_option_string(handle, "framedrop", "vo")
        mpv_set_option_string(handle, "hr-seek", "no")
        mpv_set_option_string(handle, "vd-lavc-fast", "yes")
        mpv_set_option_string(handle, "ytdl", "no")

        // Subtitle & libass defaults for crisp CJK rendering
        mpv_set_option_string(handle, "sub-auto", "no")
        mpv_set_option_string(handle, "sub-codepage", "utf8:gb18030")
        mpv_set_option_string(handle, "sub-font", "PingFang SC")
        mpv_set_option_string(handle, "sub-font-size", "46")
        mpv_set_option_string(handle, "sub-ass-force-margins", "yes")
        mpv_set_option_string(handle, "slang", "zh,chi,chs,sc,zho,en,eng")

        guard mpv_initialize(handle) >= 0 else {
            mpv_destroy(handle)
            return
        }

        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "cache-buffering-state", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 6, "cache-speed", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 7, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)

        self.mpv = handle
        self.destroyed = false

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctxPtr in
            guard let ctxPtr else { return }
            let core = Unmanaged<MPVCore>.fromOpaque(ctxPtr).takeUnretainedValue()
            core.drainEvents()
        }, ctx)
    }

    private func checkVideoOutputHealthLocked(_ handle: OpaquePointer, currentPos: Double) {
        guard self.active,
              !self.isPausedState,
              !self.isBufferingState,
              !self.isBackgroundedState,
              self.stallRecoveryCount < 2 else {
            return
        }

        // Only watch streams that actually contain an active video track
        var vid: Int64 = 0
        guard mpv_get_property(handle, "vid", MPV_FORMAT_INT64, &vid) >= 0, vid > 0 else {
            return
        }

        var voConfigured: Int32 = 1
        let voRc = mpv_get_property(handle, "vo-configured", MPV_FORMAT_FLAG, &voConfigured)
        let voFailed = (voRc >= 0 && voConfigured == 0)

        // IMPORTANT: Only trust `estimated-vf-fps` when mpv actually reports it (rc >= 0)!
        // If unavailable (rc < 0), assume healthy so we NEVER falsely downgrade healthy VideoToolbox playback to CPU!
        var estFps: Double = 0
        let fpsRc = mpv_get_property(handle, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &estFps)
        let fpsReportedZero = (fpsRc >= 0 && estFps <= 0.01)

        if !voFailed && !fpsReportedZero {
            self.stallWatchStartTimePos = -1
            self.stallWatchStartMonotonic = 0
            return
        }

        let now = CACurrentMediaTime()
        if self.stallWatchStartTimePos < 0 {
            self.stallWatchStartTimePos = currentPos
            self.stallWatchStartMonotonic = now
            return
        }

        let audioAdvanced = abs(currentPos - self.stallWatchStartTimePos)
        let elapsedWall = now - self.stallWatchStartMonotonic
        // Audio/clock clearly advancing >= 2.0s for >= 2.5s while VO is genuinely broken -> self-heal!
        if audioAdvanced >= 2.0 && elapsedWall >= 2.5 {
            self.stallRecoveryCount += 1
            // Attempt 1: rebuild fresh SafeMetalLayer while KEEPING VideoToolbox hardware decoding!
            // Attempt 2: only if hardware VO still fails, fall back to software decoding for this broken stream.
            let shouldUseSoftware = (self.stallRecoveryCount >= 2)
            let resumePos = currentPos
            let cb = self.onVideoOutputStalled
            DispatchQueue.main.async {
                cb?(resumePos, shouldUseSoftware)
            }
        }
    }

    private func emitBufferingUpdate(force: Bool = false) {
        guard self.active else { return }
        let now = CACurrentMediaTime()
        let stateFlipped = (self.isBufferingState != self.lastEmittedBufferingFlag)
        if !force && !stateFlipped && (now - self.lastBufEmitMonotonic) < 0.33 {
            return
        }
        self.lastBufEmitMonotonic = now
        self.lastEmittedBufferingFlag = self.isBufferingState
        let buf = self.isBufferingState
        let pct = self.bufferPercent
        let spd = self.cacheSpeedBps
        let dur = self.bufferedDurationSec
        let cb = self.onBufferingUpdate
        DispatchQueue.main.async {
            cb?(buf, pct, spd, dur)
        }
    }

    func drainEvents() {
        MPVCore.sharedQueue.async { [weak self] in
            guard let self, let handle = self.mpv, !self.destroyed else { return }
            while true {
                guard let eventPtr = mpv_wait_event(handle, 0) else { break }
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { break }

                switch event.event_id {
                case MPV_EVENT_START_FILE, MPV_EVENT_SEEK:
                    if !self.active {
                        var m: Int32 = 1; var p: Int32 = 1
                        mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &m)
                        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &p)
                    }
                    self.stallWatchStartTimePos = -1
                    self.stallWatchStartMonotonic = 0
                    self.isBufferingState = true
                    self.emitBufferingUpdate(force: true)
                case MPV_EVENT_FILE_LOADED:
                    if !self.active {
                        var m: Int32 = 1; var p: Int32 = 1
                        mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &m)
                        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &p)
                    }
                    self.mountExternalSubtitlesLocked(handle)
                case MPV_EVENT_PLAYBACK_RESTART:
                    if !self.active {
                        var m: Int32 = 1; var p: Int32 = 1
                        mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &m)
                        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &p)
                    }
                    self.stallWatchStartTimePos = -1
                    self.stallWatchStartMonotonic = 0
                    self.isBufferingState = false
                    self.bufferPercent = 100
                    self.emitBufferingUpdate(force: true)
                    self.emitSubtitleTracksLocked(handle)
                case MPV_EVENT_PROPERTY_CHANGE:
                    guard let dataPtr = event.data else { continue }
                    let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self).pointee
                    if prop.format == MPV_FORMAT_DOUBLE, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Double.self).pointee
                        if event.reply_userdata == 1 {
                            self.cachedPosition = val
                            if self.isBufferingState && val > 0 {
                                self.isBufferingState = false
                                self.emitBufferingUpdate(force: true)
                            }
                            if self.active {
                                let now = CACurrentMediaTime()
                                if (now - self.lastTimeEmitMonotonic) >= 0.25 {
                                    self.lastTimeEmitMonotonic = now
                                    self.checkVideoOutputHealthLocked(handle, currentPos: val)
                                    let pos = self.cachedPosition
                                    let dur = self.cachedDuration
                                    let cb = self.onTimeUpdate
                                    DispatchQueue.main.async { cb?(pos, dur) }
                                }
                            }
                        } else if event.reply_userdata == 2 {
                            self.cachedDuration = val
                            if self.active {
                                let pos = self.cachedPosition
                                let dur = self.cachedDuration
                                let cb = self.onTimeUpdate
                                DispatchQueue.main.async { cb?(pos, dur) }
                            }
                        } else if event.reply_userdata == 7 {
                            self.bufferedDurationSec = val
                            self.emitBufferingUpdate()
                        }
                    } else if prop.format == MPV_FORMAT_FLAG, let valPtr = prop.data {
                        let flag = valPtr.assumingMemoryBound(to: Int32.self).pointee != 0
                        if event.reply_userdata == 3 {
                            self.isPausedState = flag
                            if self.active && !self.isBackgroundedState {
                                let cb = self.onPauseChanged
                                DispatchQueue.main.async { cb?(flag) }
                            }
                        } else if event.reply_userdata == 4 {
                            self.isBufferingState = flag
                            self.emitBufferingUpdate()
                        }
                    } else if prop.format == MPV_FORMAT_INT64, let valPtr = prop.data {
                        let val = valPtr.assumingMemoryBound(to: Int64.self).pointee
                        if event.reply_userdata == 5 {
                            self.bufferPercent = Int(max(0, min(100, val)))
                            self.emitBufferingUpdate()
                        } else if event.reply_userdata == 6 {
                            self.cacheSpeedBps = max(0, val)
                            self.emitBufferingUpdate()
                        }
                    }
                default:
                    break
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
/// - Enforces strict Single-Active-Engine invariant: offscreen cells tear down libmpv & destroy their
///   CAMetalLayer immediately, eliminating VideoToolbox pool exhaustion and MoltenVK swapchain freezes.
/// - Allocates a brand-new SafeMetalLayer on every video load / rotation / recovery so stale frames
///   from a previously played video can NEVER remain stuck on screen!
final class VideoSurfaceContainerView: UIView {
    /// Global weak registry guaranteeing at most ONE live libmpv / MoltenVK / VideoToolbox session exists!
    private static let liveInstances = NSHashTable<VideoSurfaceContainerView>.weakObjects()

    static func teardownAllExcept(_ activeContainer: VideoSurfaceContainerView?) {
        for instance in liveInstances.allObjects {
            if instance !== activeContainer {
                instance.clear()
            }
        }
    }

    static func silenceAllExcept(_ activeContainer: VideoSurfaceContainerView?) {
        teardownAllExcept(activeContainer)
    }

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
    var onBufferingUpdate: ((Bool, Int, Int64, Double) -> Void)? {
        didSet {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.onBufferingUpdate = onBufferingUpdate
            #endif
        }
    }
    var onSubtitleTracksUpdated: (([SubtitleTrackInfo]) -> Void)? {
        didSet {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.onSubtitleTracksUpdated = onSubtitleTracksUpdated
            #endif
        }
    }

    private var currentURL: URL?
    private var currentHTTPHeaders: [String] = []
    private var usingAVPlayer: Bool = false
    private var isActiveSlot: Bool = false
    private var userPaused: Bool = false
    private var desiredMuted: Bool = true
    private var desiredRate: Double = 1.0
    private var desiredFillMode: VideoFillMode = .fit
    private var desiredSubStyle: SubtitleStyleSettings = .default
    private var desiredSubDelay: Double = 0
    private var lastKnownPosition: Double = 0
    private var needsFreshVOOnBecomeActive: Bool = false
    private var lastLoadedExternalSubs: [(url: String, label: String)] = []

    private var avPlayer: AVPlayer?
    private var avPlayerLayer: AVPlayerLayer?
    private var avTimeObserver: Any?
    private var avEndObserver: NSObjectProtocol?

    #if canImport(Libmpv) && !targetEnvironment(simulator)
    private var metalView: MPVMetalSurfaceView?
    private let mpvCore = MPVCore()
    private var pendingReinitWork: DispatchWorkItem?
    #endif

    var isLoadedWithURL: Bool { currentURL != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        Self.liveInstances.add(self)
        backgroundColor = .black
        clipsToBounds = true

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        mpvCore.onVideoOutputStalled = { [weak self] resumePos, useSoftware in
            guard let self, self.isActiveSlot, !self.usingAVPlayer, self.currentURL != nil else { return }
            self.rebuildFreshMetalVO(overrideStartPos: resumePos, forceSoftwareDecode: useSoftware)
        }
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
        if let mv = metalView {
            mv.frame = bounds
            mv.syncMetalLayer(to: bounds)
        }
        #endif
    }

    #if canImport(Libmpv) && !targetEnvironment(simulator)
    /// Replaces the current MPVMetalSurfaceView with a brand-new SafeMetalLayer so MoltenVK always gets
    /// a virgin VkSurfaceKHR with zero stale IOSurface frames from previous videos!
    private func installFreshMetalSurface() -> (newView: MPVMetalSurfaceView, oldView: MPVMetalSurfaceView?) {
        let oldView = metalView
        oldView?.onOrientationOrSizeChanged = nil
        oldView?.removeFromSuperview()

        let fresh = MPVMetalSurfaceView(frame: bounds)
        fresh.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        fresh.onOrientationOrSizeChanged = { [weak self] _, aspectFlipped in
            guard let self, !self.usingAVPlayer, self.isActiveSlot, aspectFlipped else { return }
            self.scheduleSwapchainReinit()
        }
        addSubview(fresh)
        fresh.syncMetalLayer(to: bounds)
        metalView = fresh
        return (fresh, oldView)
    }

    private func scheduleSwapchainReinit() {
        pendingReinitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.usingAVPlayer, self.isActiveSlot, self.currentURL != nil else { return }
            self.rebuildFreshMetalVO(overrideStartPos: nil, forceSoftwareDecode: nil)
        }
        pendingReinitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func rebuildFreshMetalVO(overrideStartPos: Double?, forceSoftwareDecode: Bool?) {
        pendingReinitWork?.cancel()
        let (fresh, oldView) = installFreshMetalSurface()
        let wid = Int64(Int(bitPattern: Unmanaged.passUnretained(fresh.metalLayer).toOpaque()))
        mpvCore.rebuildVO(
            newWID: wid,
            keepingOldSurfaceAlive: oldView,
            overrideStartPos: overrideStartPos,
            forceSoftwareDecode: forceSoftwareDecode,
            preservePaused: userPaused
        )
    }
    #endif

    func load(
        url: URL,
        useHLSFallback: Bool,
        active: Bool,
        muted: Bool,
        fillMode: VideoFillMode,
        externalSubtitles: [(url: String, label: String)] = [],
        subStyle: SubtitleStyleSettings = .default,
        subDelay: Double = 0,
        startPosition: Double = 0,
        httpHeaders: [String] = []
    ) {
        desiredMuted = muted
        desiredFillMode = fillMode
        desiredSubStyle = subStyle
        desiredSubDelay = subDelay
        isActiveSlot = active
        userPaused = !active
        lastLoadedExternalSubs = externalSubtitles
        lastKnownPosition = startPosition

        #if canImport(Libmpv) && !targetEnvironment(simulator)
        let shouldUseAV = useHLSFallback
        #else
        let shouldUseAV = true
        #endif

        if currentURL == url && usingAVPlayer == shouldUseAV && currentHTTPHeaders == httpHeaders {
            setActive(active)
            setMuted(muted)
            setFillMode(fillMode)
            applySubtitleStyle(subStyle)
            setSubtitleDelay(subDelay)
            syncSurfaceLayout()
            return
        }

        currentURL = url
        currentHTTPHeaders = httpHeaders
        usingAVPlayer = shouldUseAV
        needsFreshVOOnBecomeActive = false

        if shouldUseAV {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            pendingReinitWork?.cancel()
            let oldSurface = metalView
            oldSurface?.onOrientationOrSizeChanged = nil
            oldSurface?.removeFromSuperview()
            metalView = nil
            mpvCore.teardown(keepingAlive: oldSurface)
            #endif
            loadWithAVPlayer(url: url, startPosition: startPosition)
        } else {
            teardownAVPlayer()
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            pendingReinitWork?.cancel()
            let (fresh, oldSurface) = installFreshMetalSurface()
            let wid = Int64(Int(bitPattern: Unmanaged.passUnretained(fresh.metalLayer).toOpaque()))
            mpvCore.load(
                urlString: url.absoluteString,
                metalLayerBitPattern: wid,
                keepingPreviousSurfaceAlive: oldSurface,
                active: active,
                muted: muted,
                fillMode: fillMode,
                externalSubs: externalSubtitles,
                subStyle: subStyle,
                subDelay: subDelay,
                startPosition: startPosition,
                httpHeaders: httpHeaders,
                forceSoftwareDecode: false
            )
            #endif
        }
    }

    func clear() {
        currentURL = nil
        currentHTTPHeaders = []
        lastLoadedExternalSubs = []
        isActiveSlot = false
        userPaused = true
        needsFreshVOOnBecomeActive = false
        teardownAVPlayer()
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        pendingReinitWork?.cancel()
        let oldSurface = metalView
        oldSurface?.onOrientationOrSizeChanged = nil
        oldSurface?.removeFromSuperview()
        metalView = nil
        mpvCore.teardown(keepingAlive: oldSurface)
        #endif
    }

    // MARK: - iOS App Lifecycle GPU Protection

    func handleWillResignActive(currentPosition: Double) {
        if currentPosition.isFinite && currentPosition >= 0 {
            lastKnownPosition = currentPosition
        }
        guard isActiveSlot, currentURL != nil else { return }
        if usingAVPlayer {
            avPlayer?.pause()
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setBackgrounded(true)
            #endif
        }
    }

    func handleDidEnterBackground(currentPosition: Double) {
        if currentPosition.isFinite && currentPosition >= 0 {
            lastKnownPosition = currentPosition
        }
        guard isActiveSlot, currentURL != nil else { return }
        needsFreshVOOnBecomeActive = true
        if usingAVPlayer {
            avPlayer?.pause()
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            // Fully release Metal/MoltenVK & VideoToolbox before iOS freezes the process in background!
            pendingReinitWork?.cancel()
            let oldSurface = metalView
            oldSurface?.onOrientationOrSizeChanged = nil
            oldSurface?.removeFromSuperview()
            metalView = nil
            mpvCore.teardown(keepingAlive: oldSurface)
            #endif
        }
    }

    func handleDidBecomeActive() {
        guard isActiveSlot, let url = currentURL else { return }
        if usingAVPlayer {
            if !userPaused { avPlayer?.rate = Float(desiredRate) }
            return
        }
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        if needsFreshVOOnBecomeActive || metalView == nil {
            needsFreshVOOnBecomeActive = false
            let (fresh, oldSurface) = installFreshMetalSurface()
            let wid = Int64(Int(bitPattern: Unmanaged.passUnretained(fresh.metalLayer).toOpaque()))
            mpvCore.load(
                urlString: url.absoluteString,
                metalLayerBitPattern: wid,
                keepingPreviousSurfaceAlive: oldSurface,
                active: true,
                startPaused: userPaused,
                muted: desiredMuted,
                fillMode: desiredFillMode,
                externalSubs: lastLoadedExternalSubs,
                subStyle: desiredSubStyle,
                subDelay: desiredSubDelay,
                startPosition: lastKnownPosition,
                httpHeaders: currentHTTPHeaders,
                forceSoftwareDecode: false
            )
        } else {
            mpvCore.setBackgrounded(false, restorePaused: userPaused)
        }
        #endif
    }

    func setActive(_ active: Bool) {
        isActiveSlot = active
        if !active { userPaused = true }
        else { userPaused = false }

        if usingAVPlayer {
            guard let player = avPlayer else { return }
            if active {
                player.isMuted = desiredMuted
                player.rate = Float(desiredRate)
            } else {
                player.isMuted = true
                player.pause()
            }
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setActive(active, muted: active ? desiredMuted : true, rate: desiredRate, subStyle: desiredSubStyle, subDelay: desiredSubDelay)
            #endif
        }
    }

    func togglePlayPause() -> Bool {
        if usingAVPlayer {
            guard let player = avPlayer else { return false }
            if player.timeControlStatus == .paused {
                userPaused = false
                player.rate = Float(desiredRate)
                onPauseChanged?(false)
                return false
            } else {
                userPaused = true
                player.pause()
                onPauseChanged?(true)
                return true
            }
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            // Completely non-blocking toggle (never calls queue.sync on MainActor!)
            userPaused.toggle()
            mpvCore.setPaused(userPaused)
            onPauseChanged?(userPaused)
            return userPaused
            #else
            return false
            #endif
        }
    }

    func setMuted(_ muted: Bool) {
        desiredMuted = muted
        if usingAVPlayer {
            avPlayer?.isMuted = isActiveSlot ? muted : true
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.setMuted(isActiveSlot ? muted : true)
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
        lastKnownPosition = clamped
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

    func seekRelative(_ delta: Double) {
        if usingAVPlayer {
            guard let cur = avPlayer?.currentTime().seconds, cur.isFinite else { return }
            seek(to: max(0, cur + delta), exact: true)
        } else {
            #if canImport(Libmpv) && !targetEnvironment(simulator)
            mpvCore.seekRelative(delta)
            #endif
        }
    }

    func selectSubtitle(sid: Int) {
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        if !usingAVPlayer {
            mpvCore.selectSubtitle(sid: sid)
        }
        #endif
    }

    func applySubtitleStyle(_ style: SubtitleStyleSettings) {
        desiredSubStyle = style
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        if !usingAVPlayer {
            mpvCore.applySubtitleStyle(style)
        }
        #endif
    }

    func setSubtitleDelay(_ delay: Double) {
        desiredSubDelay = delay
        #if canImport(Libmpv) && !targetEnvironment(simulator)
        if !usingAVPlayer {
            mpvCore.setSubtitleDelay(delay)
        }
        #endif
    }

    private func loadWithAVPlayer(url: URL, startPosition: Double = 0) {
        teardownAVPlayer()

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 12
        let player = AVPlayer(playerItem: item)
        player.isMuted = isActiveSlot ? desiredMuted : true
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
        ) { [weak self, weak player] _ in
            guard let self, self.isActiveSlot else { return }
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
                self.lastKnownPosition = cur
                self.onTimeUpdate?(cur, dur.isFinite ? dur : 0)
            }
        }

        if startPosition >= 1.0 {
            let cm = CMTime(seconds: startPosition, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
                guard let self, self.isActiveSlot else { return }
                player?.isMuted = self.desiredMuted
                player?.play()
            }
        } else if isActiveSlot {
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
