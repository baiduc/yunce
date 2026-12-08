import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var cacheText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let account = model.account {
                        section("账号") {
                            Text(account.name)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                            Text(account.email)
                                .font(.subheadline)
                                .foregroundStyle(Theme.muted)
                        }
                    }

                    section("服务器") {
                        Text(model.serverURL.isEmpty ? "还没有填写" : model.serverURL)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                        Text("更换地址时退出登录，再用新地址重新登录。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    }

                    section("本机缓存") {
                        Text(cacheText.isEmpty ? "正在计算" : cacheText)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                        Button("清除缓存") {
                            model.clearCache()
                            cacheText = model.cacheSizeText()
                        }
                        .foregroundStyle(Theme.ink)
                    }

                    section("实况图") {
                        Text("上传时会原样带走静图和配套视频，不转成普通照片或普通视频。在云册里按住画面就能播放。保存回系统相册后，「照片」里会显示实况标记，按住同样能播，声音也在。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("如果实况图还在 iCloud，上传前会先把原片下载到手机，请保持网络畅通。编辑过的实况图按你现在看到的效果保存。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button("退出登录", role: .destructive) {
                        model.signOut()
                        dismiss()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text("云册 \(version)")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
                .padding(22)
            }
            .background(Theme.bg)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task {
            cacheText = model.cacheSizeText()
        }
    }

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.live)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
