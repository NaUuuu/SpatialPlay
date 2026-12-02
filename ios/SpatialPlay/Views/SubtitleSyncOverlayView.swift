import SwiftUI

/// Intuitive 3-in-1 Floating Visual Subtitle Time Calibrator docked cleanly over live video:
/// 1. 听声踩点 (Tap-to-Sync): Tap "听到台词" and "看到字幕" in ANY order — auto-computes exact Δ with zero sign confusion!
/// 2. 选句对齐 (Pick-Line-to-Sync): Tap the exact subtitle line currently being spoken — locks delay instantaneously!
/// 3. 精密滚轮 (Haptic Jog-Wheel): Tactile ruler with 50ms haptic ticks labeled in plain Chinese ("← 字幕提前 | 字幕推迟 →")!
struct SubtitleSyncOverlayView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var hud: PlaybackHUDState

    enum SyncTab: String, CaseIterable, Identifiable {
        case tapSync = "听声踩点"
        case pickLine = "选句对齐"
        case jogWheel = "精密滚轮"
        var id: String { rawValue }
    }

    @State private var activeTab: SyncTab = .tapSync
    @State private var heardStamp: Double? = nil
    @State private var seenStamp: Double? = nil
    @State private var tapFeedbackText: String? = nil
    @State private var applyToCollection: Bool = true

    // Jog-wheel drag tracking
    @State private var dragStartDelay: Double = 0
    @State private var lastTickIndex: Int = 0
    @State private var isDraggingWheel: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            // Top Status & Quick Controls Row
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "timer")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.cyan)
                    Text(delayDescription(store.currentSubtitleDelay))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(.white.opacity(0.12)))

                Spacer()

                // Instant -3s Replay Verification Button
                Button {
                    Haptics.light()
                    store.seekRelative(-3.0)
                } label: {
                    Label("倒回3秒验收", systemImage: "gobackward")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(.cyan.opacity(0.18)))
                }
                .buttonStyle(.plain)

                if abs(store.currentSubtitleDelay) > 0.005 {
                    Button {
                        Haptics.light()
                        heardStamp = nil
                        seenStamp = nil
                        tapFeedbackText = nil
                        store.setCurrentSubtitleDelay(0, persistToCollection: applyToCollection)
                    } label: {
                        Text("归零")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(.orange.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    Haptics.light()
                    withAnimation(.easeOut(duration: 0.22)) {
                        store.showSubtitleSyncOverlay = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }

            // 3-Mode Selector Pill
            HStack(spacing: 4) {
                ForEach(SyncTab.allCases) { tab in
                    Button {
                        Haptics.light()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activeTab = tab
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(activeTab == tab ? .black : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                Capsule().fill(activeTab == tab ? Color.cyan : Color.white.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Active Calibration Tool Area
            switch activeTab {
            case .tapSync:
                tapToSyncSection
            case .pickLine:
                pickLineSection
            case .jogWheel:
                jogWheelSection
            }

            // Optional Collection-Wide Persistence Toggle (when inside a series/collection)
            if let v = store.currentVideo, v.isCollection {
                HStack(spacing: 6) {
                    Image(systemName: applyToCollection ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13))
                        .foregroundStyle(applyToCollection ? .cyan : .white.opacity(0.5))
                    Text("同步记忆到整个合集「\(v.safeCollectionName)」")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.light()
                    applyToCollection.toggle()
                    store.setCurrentSubtitleDelay(store.currentSubtitleDelay, persistToCollection: applyToCollection)
                }
            }
        }
        .padding(14)
        .liquidGlass(cornerRadius: 24, tint: .black.opacity(0.55), borderOpacity: 0.28)
    }

    // MARK: - Mode 1: Tap-to-Sync (听声踩点一键对齐)

    private var tapToSyncSection: some View {
        VStack(spacing: 9) {
            Text(tapFeedbackText ?? "听到人物开口点左侧，看到对应字幕点右侧（不分先后顺序）")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tapFeedbackText != nil ? .green : .white.opacity(0.72))
                .lineLimit(2)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button {
                    handleTapStamp(isAudio: true)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                        Text("听到台词了")
                            .font(.system(size: 13, weight: .bold))
                        if let t = heardStamp {
                            Text(String(format: "%.2fs", t))
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.cyan)
                        } else {
                            Text("声音出现瞬间点我")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(heardStamp != nil ? Color.cyan.opacity(0.28) : Color.white.opacity(0.1))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(heardStamp != nil ? Color.cyan : Color.white.opacity(0.18), lineWidth: 1.2)
                            )
                    )
                }
                .buttonStyle(.plain)

                Button {
                    handleTapStamp(isAudio: false)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 22, weight: .semibold))
                        Text("看到字幕了")
                            .font(.system(size: 13, weight: .bold))
                        if let t = seenStamp {
                            Text(String(format: "%.2fs", t))
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.orange)
                        } else {
                            Text("文字出现瞬间点我")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(seenStamp != nil ? Color.orange.opacity(0.28) : Color.white.opacity(0.1))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(seenStamp != nil ? Color.orange : Color.white.opacity(0.18), lineWidth: 1.2)
                            )
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func handleTapStamp(isAudio: Bool) {
        let nowPos = store.currentTime
        Haptics.medium()
        if isAudio {
            heardStamp = nowPos
        } else {
            seenStamp = nowPos
        }

        if let tAudio = heardStamp, let tSub = seenStamp {
            // Core zero-mental-math formula:
            // If subtitle appeared at 10.0s and voice happened at 11.5s -> delta = +1.5s (delay subtitle by +1.5s)
            // If voice happened at 10.0s and subtitle appeared at 11.5s -> delta = -1.5s (advance subtitle by -1.5s)
            let delta = tAudio - tSub
            let nextDelay = store.currentSubtitleDelay + delta
            store.setCurrentSubtitleDelay(nextDelay, persistToCollection: applyToCollection)
            Haptics.success()

            let dir = delta >= 0 ? "推迟" : "提前"
            tapFeedbackText = String(format: "已精准校准（%@ %.2fs）· 点右上角「倒回3秒」验收", dir, abs(delta))
            heardStamp = nil
            seenStamp = nil
        } else {
            tapFeedbackText = isAudio
                ? "已记录声音时刻，请在对应字幕出现时点右侧「看到字幕了」"
                : "已记录字幕时刻，请在人物说出这句时点左侧「听到台词了」"
        }
    }

    // MARK: - Mode 2: Pick-Line-to-Sync (选句即刻对齐)

    private var pickLineSection: some View {
        let nearby = nearbySubtitleCues()
        return VStack(spacing: 8) {
            if store.parsedExternalCues.isEmpty {
                VStack(spacing: 4) {
                    Text("当前轨道为内封字幕或暂无外挂文本解析")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("可直接使用「听声踩点」或「精密滚轮」，同样支持任意内封/外挂字幕！")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .padding(.vertical, 14)
            } else {
                Text("直接点击「刚刚听到」的那一句台词，即刻锁定对齐")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(nearby) { cue in
                            let displayedStart = cue.start + store.currentSubtitleDelay
                            let isCurrent = abs(displayedStart - hud.currentTime) < 1.8
                            Button {
                                // Align this exact line's start time to the current video playback moment!
                                let newDelay = hud.currentTime - cue.start
                                store.setCurrentSubtitleDelay(newDelay, persistToCollection: applyToCollection)
                                Haptics.success()
                                store.showToast("已对齐到「\(String(cue.text.prefix(12)))」(\(formatSubDelay(newDelay)))")
                            } label: {
                                HStack(spacing: 8) {
                                    Text(formatSeconds(cue.start))
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(isCurrent ? .cyan : .white.opacity(0.5))
                                        .frame(width: 44, alignment: .leading)

                                    Text(cue.text)
                                        .font(.system(size: 12, weight: isCurrent ? .bold : .medium))
                                        .foregroundStyle(isCurrent ? .white : .white.opacity(0.82))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    Spacer()

                                    Text("对齐")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.cyan)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(.cyan.opacity(0.18)))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(isCurrent ? Color.cyan.opacity(0.18) : Color.white.opacity(0.07))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 118)
            }
        }
    }

    private func nearbySubtitleCues() -> [SubtitleCue] {
        let cues = store.parsedExternalCues
        guard !cues.isEmpty else { return [] }
        // Search around raw subtitle timeline position corresponding to current playback time
        let approxRawTime = hud.currentTime - store.currentSubtitleDelay
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, c) in cues.enumerated() {
            let d = abs(c.start - approxRawTime)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        let low = max(0, bestIdx - 6)
        let high = min(cues.count - 1, bestIdx + 8)
        return Array(cues[low...high])
    }

    // MARK: - Mode 3: Apple-Camera-Style Haptic Precision Jog-Wheel (精密阻尼刻度滚轮)

    private var jogWheelSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("← 字幕提前")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.cyan.opacity(0.85))
                Spacer()
                Text("左右滑动精调（每格 0.05 秒）")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.58))
                Spacer()
                Text("字幕推迟 →")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.orange.opacity(0.85))
            }

            // Interactive Tactile Ruler
            GeometryReader { _ in
                let tickSpacing: CGFloat = 10.0 // 10pt = 0.05s (200pt = 1.00s)
                let offsetSteps = store.currentSubtitleDelay / 0.05

                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.08))

                    Canvas { context, size in
                        let midX = size.width / 2
                        let totalTicks = Int(size.width / tickSpacing) + 4
                        let centerTick = Int(round(offsetSteps))

                        for delta in -totalTicks...totalTicks {
                            let tickVal = centerTick + delta
                            let frac = Double(tickVal) - offsetSteps
                            let x = midX + CGFloat(frac) * tickSpacing
                            if x < 6 || x > size.width - 6 { continue }

                            let isMajor = (tickVal % 10 == 0) // every 0.5s
                            let isHalf = (tickVal % 5 == 0)   // every 0.25s
                            let h: CGFloat = isMajor ? 22 : (isHalf ? 15 : 9)
                            let alpha: Double = isMajor ? 0.9 : (isHalf ? 0.55 : 0.3)

                            var path = Path()
                            path.move(to: CGPoint(x: x, y: (size.height - h) / 2))
                            path.addLine(to: CGPoint(x: x, y: (size.height + h) / 2))
                            context.stroke(path, with: .color(.white.opacity(alpha)), lineWidth: isMajor ? 1.8 : 1.1)
                        }
                    }

                    // Fixed Center Indicator Needle
                    Capsule()
                        .fill(Color.cyan)
                        .frame(width: 2.8, height: 32)
                        .shadow(color: .cyan.opacity(0.9), radius: 5)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            if !isDraggingWheel {
                                isDraggingWheel = true
                                dragStartDelay = store.currentSubtitleDelay
                                lastTickIndex = Int(round(dragStartDelay / 0.05))
                            }
                            // Drag right -> delay increases (字幕推迟); drag left -> delay decreases (字幕提前)
                            let deltaSec = Double(value.translation.width / tickSpacing) * 0.05
                            let snapped = (round((dragStartDelay + deltaSec) / 0.05)) * 0.05
                            let tickIdx = Int(round(snapped / 0.05))
                            if tickIdx != lastTickIndex {
                                lastTickIndex = tickIdx
                                Haptics.selection()
                                store.setCurrentSubtitleDelay(snapped, persistToCollection: applyToCollection)
                            }
                        }
                        .onEnded { _ in
                            isDraggingWheel = false
                        }
                )
            }
            .frame(height: 44)

            // Micro-nudge buttons for effortless 50ms / 250ms fine taps
            HStack(spacing: 8) {
                nudgeButton("-0.25s", delta: -0.25)
                nudgeButton("-0.05s", delta: -0.05)
                nudgeButton("+0.05s", delta: 0.05)
                nudgeButton("+0.25s", delta: 0.25)
            }
        }
    }

    private func nudgeButton(_ label: String, delta: Double) -> some View {
        Button {
            Haptics.selection()
            store.setCurrentSubtitleDelay(store.currentSubtitleDelay + delta, persistToCollection: applyToCollection)
        } label: {
            Text(label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.11)))
        }
        .buttonStyle(.plain)
    }

    private func delayDescription(_ d: Double) -> String {
        if abs(d) < 0.005 { return "已对齐 0.00s" }
        if d > 0 { return String(format: "推迟 +%.2fs", d) }
        return String(format: "提前 %.2fs", d)
    }
}
