import SwiftUI

enum Theme {
    static let bg = Color(red: 0.071, green: 0.067, blue: 0.059)
    static let elevated = Color(red: 0.125, green: 0.118, blue: 0.106)
    static let ink = Color(red: 0.96, green: 0.945, blue: 0.91)
    static let muted = Color(red: 0.62, green: 0.59, blue: 0.54)
    static let line = Color.white.opacity(0.10)
    static let live = Color(red: 1.0, green: 0.42, blue: 0.24)
    static let danger = Color(red: 1.0, green: 0.48, blue: 0.40)
    static let onLive = Color(red: 0.16, green: 0.07, blue: 0.04)
}

struct LiveMark: View {
    var size: CGFloat = 56

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.live, lineWidth: max(1.5, size * 0.04))
                .frame(width: size, height: size)
            Circle()
                .stroke(Theme.live.opacity(0.55), lineWidth: max(1.5, size * 0.03))
                .frame(width: size * 0.62, height: size * 0.62)
        }
        .accessibilityHidden(true)
    }
}

struct YunCeField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(Theme.ink)
    }
}

struct LiveButtonStyle: ButtonStyle {
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(enabled ? Theme.onLive : Theme.muted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                enabled ? Theme.live.opacity(configuration.isPressed ? 0.72 : 1) : Theme.elevated,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
    }
}
