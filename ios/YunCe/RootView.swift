import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            switch model.phase {
            case .booting:
                BootView()
            case .connect:
                ConnectView()
            case .library:
                LibraryView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .task { await model.bootstrap() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            model.noteBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.noteForeground()
        }
        .onReceive(NotificationCenter.default.publisher(for: .yunceUploadsNeedRefresh)) { _ in
            guard model.phase == .library else { return }
            Task { await model.reload() }
        }
    }
}

struct BootView: View {
    var body: some View {
        VStack(spacing: 18) {
            LiveMark(size: 68)
            Text("云册")
                .font(.system(size: 28, weight: .semibold, design: .serif))
                .foregroundStyle(Theme.ink)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
    }
}
