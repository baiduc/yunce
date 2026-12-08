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
