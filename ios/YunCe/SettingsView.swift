import Photos
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var cacheText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section("电脑") {
                        Text(model.serverURL.isEmpty ? "还没有连接" : model.serverURL)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                        Text("换电脑或换了网络时，重新扫描页面上的二维码，或在连接页输入地址。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                        Button("重新扫码") {
                            model.forgetServer()
                            dismiss()
                        }
                        .foregroundStyle(Theme.ink)
                    }

                    section("手机相册") {
                        Toggle("打开云册时预读相册", isOn: Binding(
                            get: { model.preloadLibrary },
                            set: { enabled in
                                if enabled {
                                    Task {
                                        if await model.ensureLibraryAccess() { model.setPreloadLibrary(true) }
                                    }
                                } else {
                                    model.setPreloadLibrary(false)
                                }
                            }
                        ))
                        .foregroundStyle(Theme.ink)
                        Text("提前读取照片和视频列表，点「＋」即可选择。只有点「上传」后才会发送到电脑。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                        if model.libraryAccess != .authorized && model.libraryAccess != .notDetermined {
                            Button(model.libraryAccess == .limited ? "仅可访问部分项目，去设置管理权限" : "未授权，去设置允许访问") {
                                openLibrarySettings()
                            }
                            .foregroundStyle(Theme.ink)
                        }
                    }

                    section("上传") {
                        Stepper(
                            value: Binding(
                                get: { model.uploadConcurrency },
                                set: { model.setUploadConcurrency($0) }
                            ),
                            in: UploadLimits.transfers
                        ) {
                            Text("最多同时上传 \(model.uploadConcurrency) 路")
                                .foregroundStyle(Theme.ink)
                        }
                        Text("默认 \(UploadLimits.defaultTransfers) 路，最多 \(UploadLimits.transfers.upperBound) 路。等待电脑确认的文件不占上传名额。部分传输反复停顿时会暂时降低并发，平稳后逐步恢复。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("本机缓存") {
                        Text(cacheText.isEmpty ? "正在计算" : cacheText)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                        Button("清除缓存") {
                            Task {
                                await model.clearCache()
                                cacheText = await model.cacheSizeText()
                            }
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
            cacheText = await model.cacheSizeText()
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
