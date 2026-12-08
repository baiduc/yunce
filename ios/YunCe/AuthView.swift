import SwiftUI

struct AuthView: View {
    @Environment(AppModel.self) private var model
    @State private var server = ""
    @State private var email = ""
    @State private var password = ""
    @State private var name = ""
    @State private var registering = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                LiveMark(size: 62)
                    .padding(.top, 28)
                VStack(alignment: .leading, spacing: 8) {
                    Text("云册")
                        .font(.system(size: 42, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.ink)
                    Text("自己的相册云盘。实况图会连同动态和声音一起保存，取回来仍然是实况图。")
                        .font(.body)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Picker("方式", selection: $registering) {
                    Text("登录").tag(false)
                    Text("注册").tag(true)
                }
                .pickerStyle(.segmented)

                VStack(spacing: 12) {
                    labeled("服务器") {
                        TextField("http://电脑IP:8787", text: $server, prompt: Text("http://电脑IP:8787").foregroundStyle(Theme.muted))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .modifier(YunCeField())
                    }
                    if registering {
                        labeled("名称") {
                            TextField("怎么称呼你", text: $name, prompt: Text("怎么称呼你").foregroundStyle(Theme.muted))
                                .textContentType(.name)
                                .modifier(YunCeField())
                        }
                    }
                    labeled("邮箱") {
                        TextField("邮箱", text: $email, prompt: Text("邮箱").foregroundStyle(Theme.muted))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .modifier(YunCeField())
                    }
                    labeled("密码") {
                        SecureField("至少 6 位", text: $password, prompt: Text("至少 6 位").foregroundStyle(Theme.muted))
                            .textContentType(registering ? .newPassword : .password)
                            .modifier(YunCeField())
                    }
                }

                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button(action: submit) {
                    if busy {
                        ProgressView().tint(Theme.onLive)
                    } else {
                        Text(registering ? "创建云册" : "进入云册")
                    }
                }
                .buttonStyle(LiveButtonStyle(enabled: canSubmit && !busy))
                .disabled(!canSubmit || busy)

                Text("先在电脑上启动云册服务器。手机和电脑连同一个 Wi-Fi，地址填电脑的局域网 IP。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .onAppear {
            if server.isEmpty { server = model.serverURL }
            if email.isEmpty { email = model.draftEmail }
        }
    }

    private var canSubmit: Bool {
        ServerURL.normalize(server) != nil && email.contains("@") && password.count >= 6
    }

    private func labeled(_ title: String, @ViewBuilder field: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.muted)
            field()
        }
    }

    private func submit() {
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                if registering {
                    try await model.register(name: name, email: email, password: password, server: server)
                } else {
                    try await model.login(email: email, password: password, server: server)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

#Preview("登录") {
    let model = AppModel()
    model.phase = .signedOut
    return AuthView()
        .environment(model)
        .preferredColorScheme(.dark)
}
