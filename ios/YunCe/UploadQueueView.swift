import SwiftUI

struct UploadQueueView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCancelPaused = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    UploadSummary()
                        .padding(.bottom, 8)
                    Text("任务")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.live)
                    if model.uploads.isEmpty {
                        Text("从相册选好的照片会出现在这里。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.muted)
                    } else {
                        ForEach(model.uploads) { job in
                            UploadTaskRow(job: job)
                                .task(id: job.id) { await model.resolveTitle(job) }
                        }
                    }
                    UploadLogs()
                        .padding(.top, 8)
                }
                .padding(22)
            }
            .background(Theme.bg)
            .navigationTitle("上传")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.uploadsPaused {
                        Button("取消待传", role: .destructive) { confirmCancelPaused = true }
                            .confirmationDialog("取消全部已暂停的任务？", isPresented: $confirmCancelPaused, titleVisibility: .visible) {
                                Button("取消 \(model.waitingCount) 个任务", role: .destructive) { model.cancelQueued() }
                                Button("保留任务", role: .cancel) {}
                            } message: {
                                Text("将丢弃这些任务的上传进度，不影响手机相册里的原文件。")
                            }
                    } else if model.waitingCount > 0 {
                        Button("取消等待") { model.cancelQueued() }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if model.uploadsPaused {
                        Button("全部继续") { model.resumeAllUploads() }
                    } else if model.hasPendingUpload {
                        Button("全部暂停") { model.pauseAllUploads() }
                    }
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct UploadSummary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.uploadsPaused {
                Text("\(model.waitingCount) 项已暂停")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("点“全部继续”后，将从服务器已收到的位置续传。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            } else if model.runningCount > 1 {
                Text("同时上传 \(model.runningCount) 项")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text(combinedSpeed)
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.live)
                    .monospacedDigit()
                Text("每项的速度和进度在下面。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            } else if let active = model.activeJob {
                Text(active.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text(active.speedText.isEmpty ? active.phase : active.speedText)
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.live)
                    .monospacedDigit()
                Text(active.detail(paused: model.uploadsPaused))
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                ProgressView(value: active.progress)
                    .tint(Theme.live)
            } else if model.confirmingCount > 0 {
                Text("\(model.confirmingCount) 项正在确认")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            } else if model.checkingCount > 0 {
                Text("\(model.checkingCount) 项正在核对断点")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            } else if model.waitingCount > 0 {
                Text(model.waitingForNetwork ? "等待重连" : "等待上传")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("\(model.waitingCount) 项还在等待。恢复后会自动从服务器已收到的位置继续。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                Button("立即重试") { model.resumeUploads() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.live)
            } else if failedCount > 0 {
                Text("\(failedCount) 项失败")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            } else {
                Text("没有上传任务")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            }
            if model.uploadsPaused && failedCount > 0 {
                Text("\(model.uploads.count) 项 · 已暂停 \(model.waitingCount) · 失败 \(failedCount)")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            } else if !model.uploadsPaused {
                let checks = model.checkingCount > 0 ? " · 核对 \(model.checkingCount)" : ""
                Text("\(model.uploads.count) 项 · 上传 \(model.runningCount) · 确认 \(model.confirmingCount)\(checks) · 等待 \(model.waitingCount) · 失败 \(failedCount)")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var failedCount: Int {
        model.failedCount
    }

    private var combinedSpeed: String {
        let running = model.runningJobs
        let rate = running.reduce(0) { $0 + $1.speedBytes }
        if rate > 1 { return YunCeFormat.speed(rate) }
        if running.contains(where: { $0.phase == "正在上传" && !$0.speedText.isEmpty }) {
            return YunCeFormat.speed(rate)
        }
        if running.contains(where: { $0.phase == "正在上传" }) {
            return "正在上传"
        }
        return "正在读取原文件"
    }
}

private struct UploadTaskRow: View {
    @Environment(AppModel.self) private var model
    let job: UploadJob

    var body: some View {
        let running = model.isRunning(job.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(job.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if job.error != nil {
                    Button(model.uploadsPaused ? "加入队列" : "重试") { model.retry(job) }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.live)
                } else if running, !job.speedText.isEmpty {
                    Text(job.speedText)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Theme.live)
                } else {
                    Text("\(Int(job.progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.muted)
                }
                Button {
                    model.cancelJob(job.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel(running ? "跳过并上传下一项" : "取消")
            }
            Text(job.error ?? job.detail(paused: model.uploadsPaused))
                .font(.caption)
                .foregroundStyle(job.error == nil ? Theme.muted : Theme.danger)
                .lineLimit(2)
            ProgressView(value: job.progress)
                .tint(job.error == nil ? Theme.live : Theme.danger)
        }
    }
}

private struct UploadLogs: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("日志")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.live)
                Spacer()
                if !model.logs.isEmpty {
                    Button(model.submittingLogs ? "提交中" : "提交") { model.submitLogs() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .disabled(model.submittingLogs)
                    Button("清空") { model.logs.removeAll() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if model.logs.isEmpty {
                            Text("上传时的步骤会记在这里。")
                                .font(.caption)
                                .foregroundStyle(Theme.muted)
                        } else {
                            ForEach(model.logs) { line in
                                Text("\(YunCeFormat.clock(line.time))  \(line.message)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Theme.ink.opacity(0.9))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
                .onChange(of: model.logs.last?.id) { _, last in
                    if let last {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
        }
    }
}

private extension UploadJob {
    func detail(paused: Bool) -> String {
        let status = paused ? "已暂停" : phase
        if bytesExpected > 0 {
            let sent = ByteCountFormatter.string(fromByteCount: bytesSent, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: bytesExpected, countStyle: .file)
            return "\(status) · \(sent) / \(total)"
        }
        return status
    }
}
