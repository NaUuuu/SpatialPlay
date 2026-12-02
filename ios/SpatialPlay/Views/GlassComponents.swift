import SwiftUI
import UIKit

enum Haptics {
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

struct LiquidGlassStyle: ViewModifier {
    var cornerRadius: CGFloat = 999
    var tint: Color = .white.opacity(0.12)
    var borderOpacity: Double = 0.28

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint), in: .rect(cornerRadius: cornerRadius))
        } else {
            fallbackGlass(content)
        }
        #else
        fallbackGlass(content)
        #endif
    }

    private func fallbackGlass(_ content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [tint.opacity(1.2), tint.opacity(0.35)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(borderOpacity), .white.opacity(borderOpacity * 0.25)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.7
                    )
            )
            .shadow(color: .black.opacity(0.38), radius: 14, x: 0, y: 6)
    }
}

extension View {
    func liquidGlass(cornerRadius: CGFloat = 999, tint: Color = .white.opacity(0.10), borderOpacity: Double = 0.28) -> some View {
        modifier(LiquidGlassStyle(cornerRadius: cornerRadius, tint: tint, borderOpacity: borderOpacity))
    }

    /// Lightweight translucent card surface for inside Modal Sheets (already sitting over a blurred backdrop),
    /// eliminating expensive nested offscreen GPU blur passes so tab switches stay locked at 120fps.
    func sheetCardStyle(cornerRadius: CGFloat = 20, tint: Color = .white.opacity(0.08), borderOpacity: Double = 0.16) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(tint)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(borderOpacity), lineWidth: 0.7)
            )
    }
}

struct HeartBurstItem: Identifiable {
    let id = UUID()
    let point: CGPoint
}

struct HeartBurstView: View {
    let point: CGPoint
    @State private var animate = false

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 76, weight: .bold))
            .foregroundStyle(
                LinearGradient(
                    colors: [Color(red: 1.0, green: 0.22, blue: 0.37), Color(red: 1.0, green: 0.42, blue: 0.56)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .shadow(color: Color(red: 1.0, green: 0.22, blue: 0.37).opacity(0.75), radius: 18)
            .scaleEffect(animate ? 1.28 : 0.35)
            .opacity(animate ? 0.0 : 0.96)
            .rotationEffect(.degrees(animate ? 8 : -10))
            .position(x: point.x, y: point.y - (animate ? 48 : 0))
            .allowsHitTesting(false)
            .onAppear {
                withAnimation(.easeOut(duration: 0.68)) {
                    animate = true
                }
            }
    }
}
