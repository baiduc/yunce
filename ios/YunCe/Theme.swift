import SwiftUI

enum Theme {
    static let bg = Color(uiColor: .systemBackground)
    static let elevated = Color.primary.opacity(0.06)
    static let ink = Color.primary
    static let muted = Color.secondary
    static let line = Color.primary.opacity(0.18)
    static let live = Color.primary
    static let danger = Color.primary
    static let onLive = Color(uiColor: .systemBackground)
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
